# frozen_string_literal: true

module Agent
  module Sessions
        module Readers
          # Codex rollout files. Every mapping here was written against a real corpus
          # rather than from the format notes: 415 files, 128,987 records, inventoried
          # 2026-08-12. The distribution is the reason for several decisions below —
          # response_item 57%, event_msg 38%, turn_context 4%, session_meta 416,
          # world_state 182, inter_agent_communication_metadata 129, compacted 18.
          #
          # Codex was chosen as the first reader for exactly this reason. pi was the
          # planned reference implementation, but its store held no session files at
          # all on the machine available, so every claim about its content would have
          # been inference. A reference implementation has to be falsifiable.
          class Codex < Base
            # Known, and deliberately not messages: the session header, per-turn
            # configuration, state records, and cumulative token accounting.
            # Silence here is a judgement, not an oversight —
            # these are not conversation, and warning about them would train a
            # caller to ignore warnings.
            NON_MESSAGE_TYPES = %w[session_meta turn_context world_state
                                   inter_agent_communication_metadata token_usage_record].freeze

            # "developer" is what Codex writes where the normalized vocabulary says
            # :system. It is 101 of 292 role-bearing records in the sample, so this is
            # the common path, not an edge case.
            ROLES = { "user" => :user, "assistant" => :assistant, "developer" => :system,
                      "system" => :system, "tool" => :tool }.freeze

            # encrypted_content maps to :unknown deliberately, not for want of a
            # better bucket: 80 real content items are encrypted by the model and this
            # gem will never read them. Recognized-and-unreadable is a different thing
            # from unrecognized, and only the second deserves a warning — a warning
            # that fires on a permanent, understood condition is noise on every read.
            # input_audio is the same judgement: a tool output item type in the
            # Codex source (rust-v0.172.0) with no part type here to hold it.
            CONTENT_PARTS = { "input_text" => :text, "output_text" => :text, "text" => :text,
                              "summary_text" => :text, "input_image" => :image,
                              "output_image" => :image, "encrypted_content" => :unknown,
                              "input_audio" => :unknown }.freeze

            # Every entry past the first three in each list came from running this
            # reader over all 415 files and reading its own warnings: a 25-file sample
            # showed none of them. Counts in that corpus: web_search_call 288,
            # ghost_snapshot 197, agent_message 129, tool_search_call and
            # tool_search_output 26 each, image_generation_call 1.
            TOOL_CALLS = %w[custom_tool_call function_call local_shell_call
                            web_search_call tool_search_call].freeze
            TOOL_OUTPUTS = %w[custom_tool_call_output function_call_output local_shell_call_output
                              tool_search_output].freeze

            # Internal state that happens to travel as a response_item. Skipped in
            # silence for the same reason turn_context is: it is not conversation, and
            # a warning a caller must learn to ignore is worse than no warning.
            NON_MESSAGE_ITEMS = %w[ghost_snapshot].freeze

            # Where a tool call keeps what it was called with. custom_tool_call uses
            # input, function_call uses arguments, web_search_call uses action, and
            # tool_search_call uses arguments as a Hash rather than a String.
            CALL_INPUTS = %w[input arguments action].freeze

            # And where an output keeps its result.
            CALL_OUTPUTS = %w[output tools].freeze

            # Session totals. Codex writes no usage on its messages; it writes
            # token_count events with info.total_token_usage, or token_usage_record
            # records with thread_token_usage (observed 2026-09-10). Both hold
            # cumulative totals. The legacy format was verified on 2026-08-24:
            # consecutive records report total 33,751 then 69,135 while their
            # last_token_usage differ, so the latest usable record is the session
            # and summing would multiply-count every earlier turn.
            #
            # Two normalizations, both from that same file:
            #
            #   input_tokens INCLUDES cached_input_tokens (33,431 including 19,200
            #   in the sample) — the opposite of Claude's disjoint spelling — so the
            #   cached share is subtracted to make Usage#input mean one thing across
            #   agents. Clamped at zero: a count that went negative would mean the
            #   two fields disagree, and a wrong zero beats a negative token count.
            #
            #   cache_write_input_tokens maps to cache_creation. total_tokens is
            #   deliberately not mapped anywhere: it restates the other fields, and
            #   any bucket it landed in would be double-counted by a caller summing
            #   buckets.
            def usage
              mapped = nil
              each_record do |record, _line_number|
                candidate = cumulative_usage(record)
                mapped = candidate if candidate
              end
              mapped
            end

            # Streams as Base does, with one addition: the tool outcomes Codex
            # records in item_completed events are collected during this pass, so
            # a later tool output can carry its error flag. The map is saved and
            # restored rather than shared, so a pass nested inside another (a
            # caller reading the same session twice at once) cannot clear it.
            def each_message(&block)
              return enum_for(:each_message) unless block

              outer = @tool_errors
              @tool_errors = {}
              begin
                super
              ensure
                @tool_errors = outer
              end
            end

            # Each turn that ended early, as an Interruption. Codex writes an
            # event_msg of type turn_aborted for it (4 on this machine, all with
            # reason "interrupted", 2026-12-04). Not every one is a user stop:
            # reason may also be replaced, review_ended or budget_limited, so a
            # caller counting user interruptions filters on "interrupted". Its own pass, like compactions:
            # these are events, so `each_message` hides them unless
            # include_events is set, and a caller asking only for them should not
            # need to turn on all events.
            def interruptions
              found = []
              each_record { |record, _line| (interruption = interruption_for(record)) && found << interruption }
              found
            end

            # Codex stores the submitted prompt in its UI event stream. The
            # response_item UserMessage is harness context and is intentionally
            # not replayed here: it can contain expanded context rather than the
            # text the user entered.
            def each_prompt
              return enum_for(:each_prompt) unless block_given?

              saw_user_record = false
              found_prompt = false
              previous_prompt = nil
              each_record do |record, line_number|
                saw_user_record ||= user_response_item?(record)
                next unless record["type"] == "event_msg"

                payload = record["payload"]
                next unless payload.is_a?(Hash)

                text, source = prompt_event(payload, line_number)
                next unless source

                saw_user_record = true
                next unless text

                prompt = Prompt.new(text: text, at: time_from(record["timestamp"]), source: source)
                if duplicate_prompt_event?(previous_prompt, prompt, line_number)
                  previous_prompt = nil
                  next
                end

                yield prompt
                previous_prompt = [prompt, line_number]
                found_prompt = true
              end

              warn_about("Codex user records were found but no usable prompt event was available") if saw_user_record && !found_prompt
            end

            private

            def user_response_item?(record)
              payload = record["payload"]
              record["type"] == "response_item" && payload.is_a?(Hash) &&
                payload["type"] == "message" && payload["role"] == "user"
            end

            def prompt_event(payload, line_number)
              case payload["type"]
              when "user_message"
                text = payload["message"]
                unless text.is_a?(String)
                  warn_about("line #{line_number}: malformed Codex user prompt; message is not text")
                  return [nil, :user_message]
                end
                unless text.valid_encoding?
                  warn_about("line #{line_number}: malformed Codex user prompt; message has invalid encoding")
                  return [nil, :user_message]
                end

                [text.empty? ? nil : text, :user_message]
              when "item_completed"
                item = payload["item"]
                return unless item.is_a?(Hash) && item["type"] == "UserMessage"

                [prompt_item_text(item["content"], line_number), :item_completed]
              end
            end

            def prompt_item_text(content, line_number)
              return unless content.is_a?(Array)

              text = content.filter_map do |part|
                next unless part.is_a?(Hash) && part["type"] == "text"

                value = part["text"]
                if value.is_a?(String) && value.valid_encoding?
                  value
                else
                  warn_about("line #{line_number}: malformed Codex user prompt; text part is not valid text")
                  nil
                end
              end.join
              text unless text.empty?
            end

            # A matching timestamp and text in adjacent prompt events from the
            # two wire formats is the only evidence used to collapse a resumed
            # session's duplicate representation. Same-format repeats remain.
            def duplicate_prompt_event?(previous, current, line_number)
              return false unless previous

              previous_prompt, previous_line = previous
              previous_line == line_number - 1 && previous_prompt.at && current.at &&
                previous_prompt.source != current.source && previous_prompt.at == current.at &&
                previous_prompt.text == current.text
            end

            # Empty outside a message pass, so a stray write goes nowhere.
            def tool_errors = @tool_errors || {}

            def message_for(record, line_number)
              type = record["type"]
              return nil if NON_MESSAGE_TYPES.include?(type) || type == "compacted"
              return note_outcome(record) || event_message(record) if type == "event_msg"

              payload = record["payload"]
              unless type == "response_item" && payload.is_a?(Hash)
                return warn_about("line #{line_number}: unrecognized record type #{type.inspect}") ||
                       unknown_message(record)
              end

              item_message(record, payload, line_number)
            end

            def item_message(record, payload, line_number)
              case payload["type"]
              when "message" then text_message(record, payload, line_number)
              # Multi-agent traffic: author and recipient instead of role, but the
              # content array is a normal one. Conversation, so it is read as such.
              when "agent_message" then build(record, :assistant, content_parts(payload, line_number))
              when "reasoning" then reasoning_message(record, payload)
              when *TOOL_CALLS then tool_call_message(record, payload)
              when *TOOL_OUTPUTS then tool_output_message(record, payload)
              when *NON_MESSAGE_ITEMS then nil
              # The result is base64 and was 2.5 MB in the one real occurrence. It
              # stays in raw: inlining it would make holding the message cost
              # megabytes, and decoding pixels is not this layer's job.
              when "image_generation_call" then build(record, :assistant, [Part.new(type: :image)])
              else
                warn_about("line #{line_number}: unrecognized response_item type #{payload["type"].inspect}")
                unknown_message(record)
              end
            end

            def text_message(record, payload, line_number)
              build(record, role_for(payload["role"], line_number), content_parts(payload, line_number))
            end

            def content_parts(payload, line_number)
              Array(payload["content"]).map do |item|
                next Part.new(type: :unknown) unless item.is_a?(Hash)

                kind = CONTENT_PARTS[item["type"]]
                next Part.new(type: kind, text: %i[image unknown].include?(kind) ? nil : item["text"].to_s) if kind

                warn_about("line #{line_number}: unrecognized content part #{item["type"].inspect}")
                Part.new(type: :unknown, text: item["text"])
              end
            end

            # content is null on every reasoning record observed; the readable text is
            # in summary. encrypted_content holds the rest and this gem cannot decrypt
            # it, so exposing a :thinking part built from summary alone is the honest
            # maximum — claiming more would misreport fidelity.
            def reasoning_message(record, payload)
              parts = Array(payload["summary"]).filter_map do |item|
                Part.new(type: :thinking, text: item["text"].to_s) if item.is_a?(Hash)
              end
              build(record, :assistant, parts)
            end

            # The call is the assistant's act; the output is the tool answering.
            #
            # Not every call carries a name: web_search_call and tool_search_call
            # identify themselves only by record type, so the type minus its "_call"
            # suffix is the name. That is a derivation, not a guess — it produces
            # exactly the name the agent would use ("web_search", "tool_search").
            def tool_call_message(record, payload)
              name = payload["name"] || payload["type"].to_s.sub(/_call\z/, "")
              part = Part.new(type: :tool_use, name: name, call_id: payload["call_id"],
                              text: stringify(payload, CALL_INPUTS))
              build(record, :assistant, [part])
            end

            def tool_output_message(record, payload)
              call_id = payload["call_id"]
              part = Part.new(type: :tool_result, call_id: call_id,
                              text: output_text(payload), error: error_for(call_id, payload["output"]))
              build(record, :tool, [part])
            end

            def error_for(call_id, output)
              flag = tool_errors[call_id]
              flag.nil? ? exit_code_flag(output) : flag
            end

            # Codex up to 0.131 wrote shell output as a JSON string,
            # {"output": ..., "metadata": {"exit_code": N, "duration_seconds": F}}
            # (format_exec_output_for_model_structured, removed in 0.132). The
            # exit code is structured there, so it counts. Newer versions write
            # "Exit code: N" as prose, which is never parsed: that would be a guess
            # from text. No such record is left on this machine (2026-12-04).
            def exit_code_flag(output)
              return unless output.is_a?(String) && output.start_with?("{")

              code = JSON.parse(output).dig("metadata", "exit_code")
              code.is_a?(Integer) ? !code.zero? : nil
            rescue JSON::ParserError, TypeError
              nil
            end

            # Most real outputs are not a String: 1,120 of 1,138 custom_tool_call
            # outputs and 87 of 301 function_call outputs on this machine
            # (2026-12-04, Codex 0.172) are an array of content items, mostly
            # input_text, sometimes with an input_image. Their text is joined the
            # way Claude's tool_result arrays are, with no separator; images stay
            # in raw. An array holding anything else (tool_search_output's tool
            # list) is not content and keeps the JSON spelling below.
            def output_text(payload)
              value = payload["output"]
              return stringify(payload, CALL_OUTPUTS) unless content_items?(value)

              value.filter_map { |item| item["text"].to_s if CONTENT_PARTS[item["type"]] == :text }.join
            end

            def content_items?(value)
              value.is_a?(Array) && !value.empty? &&
                value.all? { |item| item.is_a?(Hash) && CONTENT_PARTS.key?(item["type"]) }
            end

            # A call's input is a String for some record types and a Hash for others
            # (tool_search_call's arguments, web_search_call's action). Serializing the
            # Hash keeps the value readable and lossless rather than rendering it as
            # Ruby's inspect output; raw still holds the original either way.
            def stringify(payload, keys)
              key = keys.find { |candidate| payload.key?(candidate) }
              value = key && payload[key]
              value.is_a?(String) || value.nil? ? value.to_s : JSON.generate(value)
            end

            # Opt-in only: event_msg is 38% of the corpus and is UI bookkeeping (token
            # counts, rate limits, task_started). Including it by default would inflate
            # every message count a caller made. No warning — the caller asked.
            def event_message(record)
              return nil unless include_events

              payload = record["payload"]
              type = payload.is_a?(Hash) ? payload["type"] : nil
              build(record, :system, [Part.new(type: :unknown, text: type)])
            end

            # Codex 0.172 writes an item_completed event for each finished item.
            # Only McpToolCall items share their id with a tool call's call_id
            # (54 of 54 on this machine, 2026-12-04, each written before the
            # output). CommandExecution items carry an exit_code too, but their
            # ids match no call_id (0 of 1,288): they are commands run inside a
            # tool, not the tool call, so pairing them would be a guess.
            # Always returns nil, so the event itself is still handled as one.
            #
            # Rollouts in the default "legacy" history mode (session_meta
            # history_mode) write mcp_tool_call_end instead, with call_id and a
            # serde Result: {"Ok": CallToolResult} or {"Err": String}. Read from
            # the Codex source (protocol.rs McpToolCallEndEvent, rust-v0.172.0);
            # every rollout on this machine is "paginated", so no real one was seen.
            def note_outcome(record)
              id, flag = outcome_of(record["payload"])
              tool_errors[id] = flag if id.is_a?(String) && !flag.nil?
              nil
            end

            def outcome_of(payload)
              return unless payload.is_a?(Hash)

              case payload["type"]
              when "item_completed"
                item = payload["item"]
                [item["id"], mcp_error_flag(item)] if item.is_a?(Hash) && item["type"] == "McpToolCall"
              when "mcp_tool_call_end"
                [payload["call_id"], mcp_end_flag(payload["result"])]
              end
            end

            def mcp_end_flag(result)
              return unless result.is_a?(Hash)
              return true if result.key?("Err")

              ok = result["Ok"]
              ok.is_a?(Hash) ? ok["isError"] == true : nil
            end

            # result.isError is MCP's own flag. status is the fallback: on the
            # real records "failed" and isError true always came together.
            def mcp_error_flag(item)
              flag = item.dig("result", "isError") if item["result"].is_a?(Hash)
              return flag if [true, false].include?(flag)

              { "failed" => true, "completed" => false }[item["status"]]
            end

            def interruption_for(record)
              payload = record["payload"]
              return unless record["type"] == "event_msg" && payload.is_a?(Hash) && payload["type"] == "turn_aborted"

              Interruption.new(at: time_from(record["timestamp"]), reason: string_or_nil(payload["reason"]),
                               turn_id: string_or_nil(payload["turn_id"]), raw: record)
            end

            def string_or_nil(value) = value.is_a?(String) ? value : nil

            def cumulative_usage(record)
              source = case record["type"]
                       when "event_msg"
                         payload = record["payload"]
                         info = payload["info"] if payload.is_a?(Hash) && payload["type"] == "token_count"
                         info["total_token_usage"] if info.is_a?(Hash)
                       when "token_usage_record"
                         payload = record["payload"]
                         payload["thread_token_usage"] if payload.is_a?(Hash)
                       end
              return unless source.is_a?(Hash)

              input = count_from(source["input_tokens"])
              cached = count_from(source["cached_input_tokens"])
              result = Usage.new(input: input && cached ? [input - cached, 0].max : input,
                                 output: count_from(source["output_tokens"]),
                                 cache_read: cached,
                                 cache_creation: count_from(source["cache_write_input_tokens"]),
                                 reasoning: count_from(source["reasoning_output_tokens"]))
              result if result.to_h.each_value.any?
            end

            def unknown_message(record)
              build(record, :unknown, [Part.new(type: :unknown)])
            end

            def build(record, role, parts)
              Message.new(role: role, at: time_from(record["timestamp"]), parts: parts, raw: record)
            end

            def role_for(role, line_number)
              ROLES.fetch(role) do
                warn_about("line #{line_number}: unrecognized role #{role.inspect}")
                :unknown
              end
            end

            # replacement_history is a restatement of turns already yielded, so it is
            # counted, never replayed. A reader that expanded it would report the same
            # conversation twice — the miscount the design doc warns about, arriving
            # through the reader instead of through a naive line count.
            def compaction_for(record)
              return nil unless record["type"] == "compacted"

              history = record.dig("payload", "replacement_history")
              Compaction.new(at: time_from(record["timestamp"]),
                             replaced_count: history.is_a?(Array) ? history.size : 0,
                             raw: record)
            end
          end
        end
  end
end
