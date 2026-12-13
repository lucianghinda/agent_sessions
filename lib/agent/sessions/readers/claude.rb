# frozen_string_literal: true

module Agent
  module Sessions
        module Readers
          # Claude Code transcripts. Written against 142 real transcripts, 29,688
          # records, inventoried 2026-08-12.
          #
          # The content vocabulary is a straight match for this gem's: text, thinking,
          # tool_use, tool_result and image are exactly the five part types the design
          # doc names, so nothing here has to invent a mapping. What Claude adds is
          # everything *around* the conversation — a third of all records are session
          # state, and two more kinds carry context the model saw without being a turn
          # anyone took.
          class Claude < Base
            # State, not conversation, and together 11,000+ of the records written.
            # Skipped in silence: warning about a record deliberately classified would
            # teach a caller that warnings are noise.
            #
            # atis-latch and bridge-session postdate the corpus above — found by
            # running this reader over a live 2026-08-24 transcript and reading its
            # own warnings (23 and 17 records), the same way Codex's tool list grew.
            # Both are session plumbing: a latch marker, and the record tying a
            # local transcript to its cloud session id (bridgeSessionId, owner
            # uuids). Neither is a turn anyone took.
            NON_MESSAGE_TYPES = %w[ai-title mode permission-mode agent-name last-prompt
                                   file-history-snapshot file-history-delta queue-operation
                                   pr-link summary atis-latch bridge-session].freeze

            # Context the model saw, but not a turn: `system` is turn_duration,
            # stop_hook_summary, away_summary, local_command; `attachment` is hook
            # output, skill listings, task reminders, pasted files. Same judgement
            # Codex's event_msg gets — available on request, never on by default.
            EVENT_TYPES = %w[system attachment].freeze

            CONTENT_PARTS = { "text" => :text, "thinking" => :thinking, "tool_use" => :tool_use,
                              "tool_result" => :tool_result, "image" => :image }.freeze

            # How Claude Code points at output too large to inline. It is prose, not a
            # structured field — 24 real tool_result parts and 149 attachments carry
            # this sentence — so the path has to be matched out of the text.
            SPILL = /Full output saved to:\s*(\S+)/

            # A spilled file is read whole. The largest observed is well under this;
            # the cap exists because the pointer says nothing about the size.
            MAX_SPILL_BYTES = 4_000_000

            # Every uuid-bearing record names the record it followed, and 380 branch
            # points sit across 85 of 151 real transcripts — a turn edited and re-run
            # leaves two children under one parent. Exactly one root per file and no
            # orphaned parent link was found in that corpus, so the links are
            # trustworthy enough to build a tree from.
            def branching? = true

            def round_trips_recorded? = true

            def self.options = super + %i[resolve_spills]

            def initialize(session, resolve_spills: true, **rest)
              super(session, **rest)
              @resolve_spills = resolve_spills
            end

            # The transcripts of agents this session spawned, as readers of their own.
            # Exposed rather than inlined, per design doc 8.1: a subagent's turns are
            # not the parent's turns, and merging them would break every count taken
            # from this reader. 124 of these sit beside real sessions on this machine.
            #
            # isSidechain is false on all 22,072 records in the main transcripts, so
            # there is nothing to filter out there — the separation is already how
            # Claude Code writes them.
            def subagents
              entries = begin
                Dir.children(File.join(sidecar_root, "subagents"))
              rescue SystemCallError
                return []
              end

              entries.sort.filter_map do |name|
                next unless File.extname(name) == ".jsonl"

                child = child_session(File.join(sidecar_root, "subagents", name))
                child && self.class.new(child, resolve_spills: @resolve_spills, include_events: include_events)
              end
            end

            # Session totals, summed over assistant records but deduplicated by
            # message.id first — and the dedup is most of the number. One API
            # response streams into one record PER CONTENT BLOCK, each carrying the
            # same message.id and the same usage: in one real transcript on this
            # machine (2026-08-24), 260 assistant records share 124 message ids, 94
            # of which repeat with byte-identical usage. A naive sum reports roughly
            # double what Anthropic billed. An id-less record (not observed, but
            # rule 2 says formats drift) is counted rather than dropped: overcounting
            # a novelty beats silently ignoring it.
            def usage
              seen = {}
              total = nil
              each_record do |record, _line_number|
                usage = usage_from(record)
                next unless usage

                id = record.dig("message", "id")
                next if id && seen[id]

                seen[id] = true if id
                total = total ? total + usage : usage
              end
              total
            end

            # User turns are the only transcript records that represent a prompt
            # written in this session. Claude also stores user-shaped records for
            # tool results and injected context; neither is an authored prompt.
            # Preserve text verbatim (including multiline and repeated turns) and
            # stream directly from the public record iterator without resolving any
            # tool-result spill files.
            def each_prompt
              return enum_for(:each_prompt) unless block_given?

              each_record do |record, line_number|
                next unless record["type"] == "user"
                next if record["isMeta"] || record["isSidechain"] ||
                        record["isCompactSummary"] || record["isVisibleInTranscriptOnly"]

                message = record["message"]
                next unless message.is_a?(Hash)

                text = prompt_text(message["content"])
                next unless text
                unless text.valid_encoding?
                  warn_about("line #{line_number} contains invalid UTF-8 prompt text; skipped")
                  next
                end
                next if text.strip.empty?
                next if generated_prompt_text?(text)

                text = command_prompt_text(text)

                yield Prompt.new(text: text, at: time_from(record["timestamp"]), source: :transcript)
              end
            end

            private

            def prompt_text(content)
              return content if content.is_a?(String)
              return unless content.is_a?(Array)

              content.filter_map do |item|
                item["text"] if item.is_a?(Hash) && item["type"] == "text" && item["text"].is_a?(String)
              end.join
            end

            def generated_prompt_text?(text)
              text.match?(%r{\A[ \t\r\n]*<local-command-(?:stdout|stderr|caveat)>}) ||
                text.match?(/\A\[Request interrupted by user[^\]]*\]\z/)
            end

            # Claude stores slash commands as markup in some transcript versions.
            # Recover the command that was entered while leaving ordinary text
            # untouched when the tags are absent or malformed.
            def command_prompt_text(text)
              markup = text.match(%r{
                \A \s*
                (?: <command-message> .*? </command-message> \s* )?
                <command-name> (.*?) </command-name>
                (?: \s* <command-message> .*? </command-message> )?
                (?: \s* <command-args> (.*?) </command-args> )?
                \s* \z
              }mx)
              name, arguments = markup&.captures
              return text unless name && name.match?(%r{\A/[\w-]+(?::[\w-]+)*\z})

              arguments = arguments.to_s.strip
              arguments.empty? ? name : "#{name} #{arguments}"
            end

            attr_reader :resolve_spills

            def node_id_for(record) = record["uuid"]
            def parent_id_for(record) = record["parentUuid"]

            # message.id is the id Anthropic's API gives one response; Claude
            # Code writes one record PER CONTENT BLOCK, all repeating it. The
            # reader already dedups session usage by exactly this id (usage,
            # above), so the fact is known and only needs exposing. A record
            # with no message.id (a user turn, an event) yields nil and becomes
            # its own assumed round trip.
            def round_trip_id_for(record) = record.dig("message", "id")

            def message_for(record, line_number)
              type = record["type"]
              return nil if NON_MESSAGE_TYPES.include?(type)
              return event_message(record, type) if EVENT_TYPES.include?(type)

              unless %w[user assistant].include?(type)
                warn_about("line #{line_number}: unrecognized record type #{type.inspect}")
                return build(record, :unknown, [Part.new(type: :unknown)])
              end

              build(record, type.to_sym, content_parts(record, line_number))
            end

            # content is an Array of parts in 17,408 real messages and a bare String
            # in 636. The String spelling is the same thing said shorter.
            def content_parts(record, line_number)
              content = record.dig("message", "content")
              return [Part.new(type: :text, text: content)] if content.is_a?(String)

              Array(content).map { |item| part_for(item, line_number) }
            end

            def part_for(item, line_number)
              return Part.new(type: :unknown) unless item.is_a?(Hash)

              case CONTENT_PARTS[item["type"]]
              when :text then Part.new(type: :text, text: item["text"].to_s)
              when :thinking then Part.new(type: :thinking, text: item["thinking"].to_s)
              when :image then Part.new(type: :image)
              when :tool_use
                Part.new(type: :tool_use, name: item["name"], call_id: item["id"],
                         text: stringify(item["input"]))
              when :tool_result
                Part.new(type: :tool_result, call_id: item["tool_use_id"],
                         text: spilled(flatten_result(item["content"])), error: error_flag(item))
              else
                warn_about("line #{line_number}: unrecognized content part #{item["type"].inspect}")
                Part.new(type: :unknown, text: item["text"])
              end
            end

            # A tool_result's content is a String, or an array of parts the same shape
            # as a message's. Only its text is kept here; raw holds the rest.
            def flatten_result(content)
              return content if content.is_a?(String)

              Array(content).filter_map { |item| item["text"] if item.is_a?(Hash) && item["type"] == "text" }.join
            end

            # is_error is a boolean on most real tool_results and absent on the
            # rest: 126 true, 1,828 false, 1,089 absent across the 40 most recent
            # transcripts on this machine (2026-12-04). Absent stays nil, because
            # "not recorded" is not "succeeded".
            def error_flag(item)
              flag = item["is_error"]
              [true, false].include?(flag) ? flag : nil
            end

            def event_message(record, type)
              return nil unless include_events

              label = type == "system" ? record["subtype"] : record.dig("attachment", "type")
              build(record, :system, [Part.new(type: :unknown, text: label)])
            end

            def build(record, role, parts)
              model = record.dig("message", "model")
              Message.new(role: role, at: time_from(record["timestamp"]), parts: parts, raw: record,
                          usage: usage_from(record), model: model.is_a?(String) ? model : nil)
            end

            # message.usage sits on assistant records; user and event records dig to
            # nil and carry none. Key names verified against a real transcript on
            # this machine (2026-08-24): input_tokens is already DISJOINT from the
            # two cache counts (input_tokens 2 beside cache_read_input_tokens
            # 24,332 in the sample — Anthropic semantics, no subtraction needed),
            # and thinking tokens hide one level down in output_tokens_details.
            # A usage hash whose every mapped key fails count_from yields nil, not
            # an all-nil Usage: an empty answer should look absent, not present.
            def usage_from(record)
              usage = record.dig("message", "usage")
              return nil unless usage.is_a?(Hash)

              mapped = Usage.new(input: count_from(usage["input_tokens"]),
                                 output: count_from(usage["output_tokens"]),
                                 cache_read: count_from(usage["cache_read_input_tokens"]),
                                 cache_creation: count_from(usage["cache_creation_input_tokens"]),
                                 reasoning: count_from(usage.dig("output_tokens_details", "thinking_tokens")))
              mapped.to_h.each_value.any? ? mapped : nil
            end

            def stringify(value)
              value.is_a?(String) || value.nil? ? value.to_s : JSON.generate(value)
            end

            # Replaces "Output too large … Full output saved to: <path>" with what the
            # file actually holds, so a :tool_result carries content rather than a
            # pointer (design doc 8.1).
            #
            # The path is read out of tool output, which is untrusted: a transcript
            # can say anything, including that its spill lives in /etc/passwd or in
            # another project's directory. Resolving it blindly would turn this reader
            # into a file-read primitive driven by content. Only the session's own
            # sidecar directory is readable, checked before the path is opened and
            # again through realpath so a symlink inside it cannot lead out.
            def spilled(text)
              return text unless resolve_spills && text.is_a?(String)

              path = text[SPILL, 1]
              return text unless path

              candidate = File.expand_path(path)
              unless readable_spill?(candidate)
                return warn_about("spill path is outside this session's sidecar tree " \
                                  "and was not read: #{path}") || text
              end

              read_spill(candidate) || text
            end

            # The trees a spill may legitimately live in. Own sidecar always; plus the
            # enclosing one when this transcript is itself a subagent, because a
            # subagent has no sidecar of its own — its oversized output spills to
            # <parent-id>/tool-results/. Running this over 124 real subagent
            # transcripts is what found that; a boundary drawn at the subagent's own
            # id refused every spill they reference.
            def spill_roots
              @spill_roots ||= begin
                roots = [sidecar_root]
                roots << File.dirname(File.dirname(session.path)) if subagent_transcript?
                roots
              end
            end

            def subagent_transcript? = File.basename(File.dirname(session.path)) == "subagents"

            def readable_spill?(candidate)
              root = spill_roots.find { |dir| candidate.start_with?("#{dir}/") }
              return false unless root

              # Again through realpath, so a symlink planted inside the tree cannot
              # lead out of it. A path that will not resolve is left to the read
              # below to report, rather than being called a security problem.
              File.realpath(candidate).start_with?("#{File.realpath(root)}/")
            rescue SystemCallError
              true
            end

            def read_spill(path)
              return warn_about("spill file is larger than #{MAX_SPILL_BYTES} bytes; " \
                                "left as a pointer: #{path}") if File.size(path) > MAX_SPILL_BYTES

              File.read(path)
            rescue SystemCallError
              warn_about("spill file could not be read; left as a pointer: #{path}")
            end

            # The directory Claude Code names after the session id, holding
            # subagents/ and tool-results/. Base#bytes_for already counts what is in
            # it; this is the same convention read rather than measured.
            def sidecar_root
              @sidecar_root ||= session.path.delete_suffix(File.extname(session.path))
            end

            def child_session(path)
              stat = File.stat(path)
              Session.new(agent: session.agent, id: File.basename(path, ".jsonl"), path: path,
                          started_at: nil, updated_at: stat.mtime, bytes: stat.size,
                          format: session.format, fidelity: session.fidelity)
            rescue SystemCallError
              nil
            end
          end
        end
  end
end
