# frozen_string_literal: true

require "json"
require "date"
require "uri"
require "time"

require "agent_homedir"
require "zeitwerk"

module Agent
  module Sessions
    LOADER = Zeitwerk::Loader.for_gem_extension(Agent)
    LOADER.inflector.inflect("cli" => "CLI")
    LOADER.setup
    private_constant :LOADER

    STALE_AFTER_DAYS = 90

    # Shortest id prefix Agent::Sessions.find accepts. 8 hex characters is the
    # first group of a UUID, the length people copy from a listing.
    MIN_PREFIX = 8

    class << self
      # Re-registering a name deliberately replaces it, so a consumer can ship a
      # corrected adapter for an agent whose layout moved before the gem catches up.
      def register(adapter_class)
        name = adapter_class.agent_name
        raise Error, "#{adapter_class.inspect} declares no agent name" if name.nil?

        registry[name] = adapter_class
      end

      def registry
        @registry ||= {}
      end

      def agents = registry.keys

      def locate(agent, env: ENV)
        adapter_for(agent).new(env: env).locate
      end

      def all(env: ENV)
        registry.keys.map { |agent| locate(agent, env: env) }
      end

      def installed(env: ENV)
        all(env: env).select(&:installed?)
      end

      # Lazy: consuming N sessions stats N files, never more. `since`, when given,
      # must be a Time (or anything Time#>= accepts) — comparing updated_at (always
      # a Time; every adapter populates it, from mtime or store metadata) against a
      # Date, Integer, or String raises ArgumentError("comparison of Time with ...
      # failed"), which already names the mistake, so no extra guard is added here.
      # That raise happens on enumeration, not on this call, because the filter
      # itself is lazy — `sessions(:x, since: bad).first(1)` can raise from inside
      # `first`, not from this line.
      # Raises MissingDependency or UnreadableStore for opencode under the same
      # conditions described on for_project below.
      #
      # until: is the matching upper bound, also on updated_at, and EXCLUSIVE:
      # since: is >=, until: is <, so back-to-back windows (one week, then the
      # next) never count a session twice. Same type rule and same lazy raise as
      # since:. `until` is a Ruby keyword, so the value is read through binding.
      def sessions(agent, env: ENV, since: nil, until: nil)
        before = binding.local_variable_get(:until)
        list = adapter_for(agent).new(env: env).sessions
        list = list.select { |session| session.updated_at >= since } if since
        list = list.select { |session| session.updated_at < before } if before
        list
      end

      # One session by id, by an id prefix, or by path. An exact id wins; else a
      # prefix of at least MIN_PREFIX characters must match exactly one id; a
      # String containing "/" (or starting with "~") is a path and matches
      # Session#path. nil when nothing matches. Raises AmbiguousSession when more
      # than one does — which a path always does for the SQLite-backed agents
      # (opencode, copilot, cursor_ide), where every session shares the database
      # path; look those up by id. Raises ArgumentError for a prefix shorter than
      # MIN_PREFIX that is not an exact id.
      #
      # Stat-only, like sessions. Claude and Codex filter candidate paths by their
      # filename-derived IDs before statting them; other adapters enumerate all
      # sessions. Every matching candidate is still needed to establish uniqueness.
      def find(agent, id_or_prefix, env: ENV)
        key = id_or_prefix.to_s
        path_lookup = key.include?("/") || key.start_with?("~")
        adapter = adapter_for(agent).new(env: env)
        list = if !path_lookup && adapter.respond_to?(:sessions_for_id_prefix)
                 adapter.sessions_for_id_prefix(key)
               else
                 adapter.sessions
               end
        matches = matching_sessions(list, key)
        return matches.first if matches.size <= 1

        raise AmbiguousSession.new("#{matches.size} #{agent} sessions match #{key.inspect}: " \
                                   "#{matches.map(&:id).join(", ")}", candidates: matches)
      end

      # One project across every agent (or the agents: subset), lazily: adapters
      # earlier in the sweep satisfy `first(n)` without the later ones ever being
      # asked. Within one adapter, though, laziness cannot skip non-matching
      # sessions — sessions_for_project must still stat and check each candidate
      # to know it does not match, so an adapter with zero matches costs a full
      # scan of its store before the sweep moves on. True of the six Base-driven
      # adapters; opencode pushes the filter into SQL (WHERE directory = ?) and
      # stats nothing.
      #
      # Deliberately does NOT rescue MissingDependency or UnreadableStore: opencode
      # without the sqlite3 gem, or with a corrupt/locked database, raises. Since
      # `flat_map` is lazy, that raise surfaces only once enumeration reaches the
      # failing adapter — possibly after other agents' sessions have already been
      # yielded to the caller mid-iteration, and possibly not at all if `first(n)`
      # is satisfied first. Silently omitting an agent's sessions is this gem's
      # worst failure mode (design doc decision 11), so this method never trades
      # a raised, attributable error for a quietly incomplete list. A caller that
      # wants the sweep to survive one bad agent should rescue per call, e.g. by
      # driving `agents:` itself and catching around each adapter; a caller who
      # just wants to route around a known-bad agent can pass `agents:` naming
      # every registered agent except it. The CLI (Task 10) does the former,
      # turning the same exceptions into per-agent "skipped" lines instead of one
      # failed sweep. Note a rescue cannot resume this enumerator: re-calling each
      # after a raise re-raises from the same adapter. The only recovery is a
      # fresh call with a narrower `agents:`.
      # Adapters are resolved eagerly, so an unknown name in `agents:` raises here
      # rather than mid-sweep. The deferral above is about DATA conditions, where
      # the raise carries information about a store; a typo'd agent symbol is a
      # programmer error knowable before any I/O, and `agents: [:claude, :nope]`
      # otherwise hands back Claude's sessions and then crashes. Base#initialize
      # only stores @env, so constructing all seven up front costs nothing, and
      # the sweep stays lazy — first(n) still stops at the first matching adapter.
      def for_project(dir, env: ENV, agents: nil)
        dir = File.expand_path(dir)
        adapters = (agents || registry.keys).map { |name| adapter_for(name).new(env: env) }
        adapters.lazy.flat_map { |adapter| adapter.sessions_for_project(dir) }
      end

      # Eager, unlike sessions/for_project: project_paths already reads every
      # session to answer (design doc section 7 — the on-disk encodings are lossy,
      # so the recorded cwd is the only reliable source), sorts, and dedupes, so a
      # lazy return type here would promise a laziness the work underneath cannot
      # honor. Returns a plain, already-sorted Array.
      # Raises MissingDependency or UnreadableStore for opencode, as sessions does.
      def projects(agent, env: ENV)
        adapter_for(agent).new(env: env).project_paths
      end

      # Companion to `projects`/`project_paths`, which both exclude a session
      # whose project could not be resolved rather than counting it (design doc
      # section 7) — so "this agent genuinely records no projects" and "this
      # agent's project resolution is broken" read identically from the
      # outside. Three of seven adapters can legitimately return a nil
      # project_path (Amp threads with no `trees`, cursor_ide by design, pi
      # whenever its unverified header assumption is wrong); this counts it for
      # any of them, uniformly, using only the public `sessions` enumerator —
      # no adapter needs to know this exists. Eager and a second full sweep of
      # the store, same cost class as `projects` itself, so it is opt-in
      # (called by the CLI only under `list --project`, never under plain
      # `list`) rather than folded into `projects`' own return value, which is
      # a documented, tested plain Array and would otherwise need a shape
      # change to carry both numbers.
      # Raises MissingDependency or UnreadableStore for opencode, as sessions does.
      def unresolved_project_count(agent, env: ENV)
        adapter_for(agent).new(env: env).sessions.count { |session| session.project_path.nil? }
      end

      # Layer 3. Takes a Session (from `sessions`, `for_project`), not an agent
      # name, because reading is per-session — the adapter comes from the session
      # itself. Raises UnsupportedFormat for an agent with no reader yet, rather
      # than returning a reader that yields nothing: "this gem cannot read that
      # format" and "that session has no messages" must never look alike.
      #
      # include_events: true adds the agent's UI-level records to the stream where
      # an adapter has them. They are excluded by default because they are
      # bookkeeping, not conversation, and they outnumber real messages.
      #
      # Options are shared across agents: an option some reader takes
      # (resolve_spills: is Claude's) is accepted for every agent and dropped for
      # a reader that does not take it, so one call works for a mixed list. A key
      # no reader takes still raises ArgumentError, so a typo is not ignored.
      # read_options(agent) says which options actually apply.
      def read(session, **options)
        klass = reader_class_for(session.agent)
        ignored = shared_read_options - klass.options
        klass.new(session, **options.except(*ignored))
      end

      # The read options this agent's reader acts on, e.g. [:include_events,
      # :resolve_spills] for Claude. Raises UnsupportedFormat for an agent with
      # no reader, as read does.
      def read_options(agent) = reader_class_for(agent).options

      def verify(agent = nil, env: ENV)
        targets = agent ? [adapter_for(agent)] : registry.values
        targets.flat_map { |klass| klass.new(env: env).verify }
      end

      def doctor(agent = nil, env: ENV, today: Date.today)
        targets = agent ? [adapter_for(agent)] : registry.values
        staleness = targets.map do |klass|
          age = (today - klass.verified_on_date).to_i
          if age > STALE_AFTER_DAYS
            Check.new(agent: klass.agent_name, status: :drift, claim: "verified within #{STALE_AFTER_DAYS} days",
                      detail: "last verified #{klass.verified_on_date} (#{age} days ago)")
          else
            Check.new(agent: klass.agent_name, status: :pass, claim: "verified within #{STALE_AFTER_DAYS} days",
                      detail: "last verified #{klass.verified_on_date}")
          end
        end
        verify(agent, env: env) + staleness
      end

      def audit(env: ENV)
        Audit.new(all(env: env), env: env).report
      end

      private

      def reader_class_for(agent)
        adapter = adapter_for(agent)
        adapter.reader_class or
          raise UnsupportedFormat, "no reader for #{agent} yet; Session#fidelity says #{adapter.fidelity_value}"
      end

      def shared_read_options
        registry.values.filter_map(&:reader_class).flat_map(&:options).uniq
      end

      def matching_sessions(list, key)
        return sessions_at_path(list, File.expand_path(key)) if key.include?("/") || key.start_with?("~")

        exact, prefixed = list.select { |session| session.id.to_s.start_with?(key) }
                              .partition { |session| session.id.to_s == key }
        exact.any? ? exact : checked_prefix(key, prefixed)
      end

      def sessions_at_path(list, path) = list.select { |session| session.path == path }.to_a

      def checked_prefix(key, matches)
        return matches if key.length >= MIN_PREFIX

        raise ArgumentError, "id prefix #{key.inspect} is shorter than #{MIN_PREFIX} characters"
      end

      def adapter_for(agent)
        registry.fetch(agent) do
          raise UnknownAgent, "unknown agent: #{agent.inspect} (known: #{registry.keys.join(", ")})"
        end
      end
    end

    register(Adapters::Claude)
    register(Adapters::Codex)
    register(Adapters::Pi)
    register(Adapters::Amp)
    register(Adapters::Opencode)
    register(Adapters::Cursor)
    register(Adapters::CursorIde)
    register(Adapters::Gemini)
    register(Adapters::Qwen)
    register(Adapters::Copilot)
    register(Adapters::Grok)

    # The oldest verified_on among the built-in adapters. A claim about somebody
    # else's software is only as current as its weakest link, so this is the honest
    # answer to "when was this last known to be true".
    VERIFIED_ON = registry.values.map(&:verified_on_date).min
  end
end
