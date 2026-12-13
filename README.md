# agent_sessions

Where do AI coding agents store their session logs? This gem knows.

<img width="1200" height="620" alt="demo" src="https://github.com/user-attachments/assets/d13e7c68-0cb4-404c-bb31-d2c3b24d3522" />

Resolves session store paths for Claude Code, Codex CLI, Cursor (CLI and IDE), Amp CLI, opencode, pi, Gemini CLI, GitHub Copilot CLI, Qwen Code, and Grok Build. Verifies those paths against disk. Audits whether plaintext transcripts sit inside anything that syncs.

Read-only by design. Runtime dependencies: `agent_homedir` and `zeitwerk`.

Most of these eleven layouts are undocumented, or only partly documented, by their vendors and can move in any release — Copilot CLI's moved from JSONL files to SQLite, and Cursor IDE's was found in a different directory than the one previously believed. Each adapter carries the date its claims were last checked against a real install, and `agent-sessions doctor` reports both that date and what disk says now.

Two adapters, Qwen Code and Grok Build, are marked provisional: no such store existed on the machine they were written against, so they follow another tool's working parser of the same format rather than direct observation. They say so at runtime.

## Installation

Use Ruby 3.2 or newer.

Install the CLI directly:

```sh
gem install agent_sessions
```

Or add to your application's Gemfile:

```ruby
gem "agent_sessions"
```

Enumerating the SQLite-backed agents — opencode, Cursor IDE, and GitHub Copilot CLI — needs the optional `sqlite3` gem. Every other adapter works without it.

## Quick start

```sh
agent-sessions where
agent-sessions doctor
agent-sessions audit
agent-sessions list --since 30d
agent-sessions du --by project
```

Add `--json` to `where`, `doctor`, `audit`, `list`, or `du` for machine-readable output. `list` reads Codex's optional session-name index once per adapter instance. Resolving project paths for `--project` or `du --by project` pays a bounded read per session for file-based agents; SQLite-backed adapters use their stored metadata.

`list` shows agent, ID, update time, size, and session name. Names longer than 30 characters are displayed as the first 29 plus `…`; missing names appear as `—`. For example:

```text
codex  12345678-1234-1234-1234-123456789abc  2026-09-10 12:00  4.0 KB  Fix parser error
```

Names currently come from Codex's `session_index.jsonl`; other agents and unindexed sessions have no name. `list --json` includes the full `name` or `null`. Display truncation respects Unicode grapheme boundaries, though wide characters can occupy more than one terminal column.

Extract user prompts from Codex or Claude sessions:

```sh
agent-sessions prompts codex 12345678-1234-1234-1234-123456789abc
agent-sessions prompts claude aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa --markdown
agent-sessions prompts --current
agent-sessions prompts --current --json
```

`--current` uses `CODEX_THREAD_ID` for Codex or `CLAUDE_CODE_SESSION_ID` for Claude, and works only when that variable is exported. The command never guesses a current session. Plain output prints prompt text; `--markdown` emits Markdown, while `--json` emits an array of objects with `text`, `at`, and `source` fields.

## Supported agents

Use the bare name in CLI arguments and the symbol in Ruby calls:

| Agent | CLI | Ruby |
| --- | --- | --- |
| Claude Code | `claude` | `:claude` |
| Codex CLI | `codex` | `:codex` |
| Cursor CLI | `cursor` | `:cursor` |
| Cursor IDE | `cursor_ide` | `:cursor_ide` |
| Amp CLI | `amp` | `:amp` |
| opencode | `opencode` | `:opencode` |
| pi | `pi` | `:pi` |
| Gemini CLI | `gemini` | `:gemini` |
| GitHub Copilot CLI | `copilot` | `:copilot` |
| Qwen Code | `qwen` | `:qwen` |
| Grok Build | `grok` | `:grok` |

Ruby callers passing any other symbol get `Agent::Sessions::UnknownAgent`; its message lists the valid names. The CLI catches that error, prints its message, and exits with status 1.

## Ruby API

<img width="1200" height="620" alt="demo-ruby" src="https://github.com/user-attachments/assets/a0dd54b6-d597-4dad-85ae-97ce07aba2a4" />

Browse the [generated API documentation](https://github.com/lucianghinda/agent_sessions/blob/main/doc/Agent/Sessions.md) or the consolidated [`llm.txt`](https://github.com/lucianghinda/agent_sessions/blob/main/llm.txt) reference.

```ruby
require "agent_sessions" # compatibility shim for Agent::Sessions

store = Agent::Sessions.locate(:codex)
store.effective.path   # => "/Users/you/.codex/sessions"
store.format           # => :jsonl
store.documented?      # => false
store.retention        # => nil ("grows forever")
```

List agents:

```ruby
Agent::Sessions.all        # every supported agent
Agent::Sessions.installed  # only agents present on this machine
```

Verify claims against disk:

```ruby
Agent::Sessions.verify(:codex)
# => [#<Check status: :pass, claim: "store sessions exists", ...>]
```

Resolve for an environment that is not your own:

```ruby
Agent::Sessions.locate(:codex, env: { "CODEX_HOME" => "/tmp/x" })
```

Enumerate sessions and map them to projects:

```ruby
Agent::Sessions.sessions(:claude).first(5)      # lazy; stats files, never parses them
Agent::Sessions.for_project(Dir.pwd)            # every agent's sessions for one project
Agent::Sessions.projects(:codex)                # distinct recorded project paths (reads headers)
```

`Session#name` returns the full recorded name or `nil`. Names resolve lazily and share an index snapshot within each Codex adapter instance. A fresh enumeration through `Agent::Sessions.sessions(:codex)` uses a new adapter and sees subsequent index updates. For repeated entries, the last valid nonblank name in file order wins; malformed entries do not erase earlier names. Missing or unreadable name indexes do not prevent session listing.

Among the SQLite-backed agents, readers exist for opencode and Copilot CLI; Cursor IDE remains metadata-only.

Read a session's messages and token usage (Claude, Codex, Amp, opencode, pi, Gemini CLI, Copilot CLI, Qwen and Grok):

```ruby
reader = Agent::Sessions.read(session)
reader.each_message { |m| puts "#{m.role}: #{m.text}" }  # streams; raw is never dropped
reader.usage                                  # session token totals, or nil if not recorded
reader.usage&.input                           # disjoint buckets: input, output, cache_read,
                                              #   cache_creation, reasoning, cost
```

Codex and Claude also expose recorded user prompts. `Session#prompts` and `session.each_prompt` open a reader for that session; `reader.each_prompt` streams prompt values, and `reader.prompts` collects them into an array:

```ruby
session = Agent::Sessions.find(:codex, ENV.fetch("CODEX_THREAD_ID"))
session.each_prompt { |prompt| puts "#{prompt.at}: #{prompt.text}" }
reader = Agent::Sessions.read(session)
reader.each_prompt { |prompt| puts "#{prompt.source}: #{prompt.text}" }
reader.warnings
```

Each prompt has `text`, `at`, and `source` (`:item_completed` or `:user_message` for Codex; `:transcript` for Claude). Codex reads completed user-message items and legacy `user_message` events; it does not fall back to `response_item` records. Claude extracts user prompts from transcript records on a best-effort basis. Multiline text and repeated prompts are preserved. Check `reader.warnings` for prompt records that could not be interpreted; extraction reflects what the session store records and may not include prompts absent from the transcript.

Run the synthetic prompt benchmark with `ruby script/benchmark_prompts.rb`. It compares exact lookup across 100, 1,000, and 10,000 session files, then plain and JSON CLI output for 2,000 and 20,000 1 KiB prompts per agent. It writes only under a temporary directory; timings are local measurements, not release thresholds.

`Usage` is normalized across agents: `input` never includes cached tokens (Codex counts them inclusively; the reader subtracts), and a `nil` dimension means the format does not record it — never zero. `cost` is only ever what the agent itself reported; this gem ships no pricing table.

`Session#bytes` is what that session occupies on disk, not just its transcript. Claude Code writes a sidecar directory beside each transcript — `<id>/subagents/`, `<id>/tool-results/` — and those bytes belong to the session that produced them, which is why `du` and `audit` agree on the same store.

### Round trips

A round trip is one model response, however many records the store split it across:

```ruby
reader.round_trips                     # eager: an Array of RoundTrip
reader.each_round_trip { |trip| ... }  # streams; breaking early reads one group, not the file
reader.round_trips_recorded?           # true only where the store names its own groups
```

A `RoundTrip` carries `index`, `messages`, `usage`, and `recorded`, and derives `parts` (every part, in file order), `calls` (its `:tool_use` parts), and `roles` (the distinct roles seen, first-seen order).

Claude names its groups (`message.id`); every other reader falls back to one round trip per message, and `round_trips_recorded?` answers `false` there — "not recorded" must never read as "none".

### Finding sessions

```ruby
monday = Time.utc(2026, 11, 30)
Agent::Sessions.sessions(:codex, since: monday, until: monday + 7 * 86_400)  # lazy, stat-only
Agent::Sessions.find(:claude, "aaaaaaaa")             # exact id, unique prefix (8+ chars), or path
```

`since:` and `until:` filter on `updated_at`. `since:` is inclusive and `until:` is exclusive, so back-to-back weeks never count a session twice. `find` returns `nil` when nothing matches. It raises `Agent::Sessions::AmbiguousSession` (with `#candidates`) when more than one session matches, and `ArgumentError` for a prefix shorter than 8 characters that is not an exact id. For the SQLite-backed agents (opencode, Copilot CLI, Cursor IDE) every session shares the database path, so look those up by id.

`Session#started_at` comes from a stat or a filename, never from the transcript. For Claude it is the file's birthtime: `nil` on filesystems that do not record one, and impossible to set in a test. For Codex it is the local-clock timestamp in the filename. When the session's own clock matters, read it from the transcript:

```ruby
Agent::Sessions.read(session).first_message_at  # timestamp of the first message; reads a few records
```

### Read options

`Agent::Sessions.read` takes the same options for every agent. An option a reader does not use is ignored, so one call works on a mixed list. A key that no reader knows still raises `ArgumentError`.

```ruby
Agent::Sessions.read(session, include_events: false, resolve_spills: false)  # fine for Codex too
Agent::Sessions.read_options(:claude)  # => [:include_events, :resolve_spills]
Agent::Sessions.read_options(:codex)   # => [:include_events]
```

### Tool results, errors and interruptions

A `:tool_result` part's `text` is the tool's output as plain text. Codex often records output as an array of `input_text` items; the reader joins their text, as it does for Claude. Images stay in `raw`.

`Part#error?` is `true`, `false`, or `nil`. `nil` means the agent did not record whether the tool failed. It never means success, so test `part.error? == true`. The flag is never guessed from the output text.

| Agent | Where `error?` comes from |
| --- | --- |
| Claude | `tool_result.is_error`. It is absent on about a third of real results, and those stay `nil`. |
| Codex | MCP tool calls: the `McpToolCall` item's `result.isError` or `status`, or the legacy `mcp_tool_call_end` result. Codex 0.131 and older: the `metadata.exit_code` in a shell output. |
| Others | Not read yet (`nil`). |

Most Codex 0.132+ tool results have `error? == nil`. Codex writes `Exit code: N` only as text. Its `CommandExecution` items do have an exit code, but they describe commands run inside a tool and do not name the tool call they belong to.

```ruby
reader.interruptions  # Codex: Array of Interruption(at, reason, turn_id, raw); nil where not recorded
```

Codex records every turn that ended early as a `turn_aborted` event, and `reader.interruptions` returns all of them without `include_events: true`. Not all of them are user stops. `reason` is Codex's own word: `interrupted` (the user stopped it), `replaced`, `review_ended` or `budget_limited`, so filter on `reason == "interrupted"` to count user interruptions. Readers that know of no structured record return `nil` (Claude marks an interruption only in message text).

What Codex does not record, checked against the Codex source at rust-v0.172.0 (2026-12-04):

- **Approval decisions.** Approval requests and the user's reply are never written to the rollout. A denied call leaves only the text sent back to the model (for example `exec command rejected by user`). Codex also writes a `declined` status on `patch_apply_end` (legacy history) and on `CommandExecution` / `FileChange` items (paginated history). Codex's own code notes that the same rejection also covers some failures that are not user denials, so this gem does not report it as a denial.
- **Hook blocks.** `hook_started` and `hook_completed` events are never persisted. A PreToolUse block leaves only text in the tool output (`Command blocked by PreToolUse hook: …`). A UserPromptSubmit hook's stop reason is discarded, so a blocked prompt leaves no structured record either. Content that a hook added carries `provenance: {type: "harness", hook: true}` in the message metadata, which is attribution, not a decision. All of it stays readable in `raw`.

Pairing a call with the result that answers it, and rendering a session as a loop, live in the sibling [`agent_session_context`](https://github.com/lucianghinda/agent_session_context) gem, via its `agent-session-context loop` command.

### Errors

Every domain-specific error the gem raises descends from `Agent::Sessions::Error`:

- Catch `Agent::Sessions::UnknownAgent` for a name outside the supported-agents table; the message lists valid names.
- Catch `Agent::Sessions::MissingDependency` when a SQLite-backed agent is enumerated without the optional `sqlite3` gem installed.
- Catch `Agent::Sessions::UnsupportedFormat` when `read` is called on a session whose format has no reader (Cursor CLI and Cursor IDE).
- Catch `Agent::Sessions::UnreadableStore` when a store exists but cannot be opened.
- Catch `Agent::Sessions::AmbiguousSession` when `find` matches more than one session; `#candidates` lists them.

## Roadmap

- 0.2: enumerate sessions, map them to projects (`list`, `du`)
- **0.3 (this release):** read and normalize messages; Ruby API renamed to `Agent::Sessions` while `require "agent_sessions"` stays as the compatibility shim, and base-dir resolution delegates to `agent_homedir`
- 0.4: a reader for Cursor IDE, which is metadata-only today
- 0.5: `export` with secret redaction

## Contributing

Activate Ruby 3.2 or newer.

Run the tests before sending a change:

```sh
bundle install
bundle exec rake test
```

Before a release, run:

```sh
bin/prepare_release
```

It runs the test suite, regenerates the API documentation and `llm.txt`, and builds the gem without publishing it.

## License

MIT

## History

View the [changelog](CHANGELOG.md).
