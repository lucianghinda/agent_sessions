# frozen_string_literal: true

require_relative "test_helper"

# Every fixture record here is shaped after real ones: 128,987 records across
# 415 rollout files were inventoried on 2026-08-12, and the payload key sets
# below are the ones that corpus actually contains, in the proportions it
# contains them (response_item 57%, event_msg 38%, compacted 18 occurrences).
class CodexReaderTest < Minitest::Test
  include FixtureHelpers
  include ReaderConformance

  def test_reads_user_and_assistant_messages_in_order
    with_session([user_message("hello"), assistant_message("hi there")]) do |reader|
      roles = reader.messages.map(&:role)
      assert_equal %i[user assistant], roles
      assert_equal ["hello", "hi there"], reader.messages.map(&:text)
    end
  end

  def test_extracts_prompts_from_completed_user_message_items
    records = [user_prompt_item("same\nmultiline"), user_prompt_item("same\nmultiline")]
    with_session(records) do |reader|
      prompts = reader.each_prompt.to_a
      assert_equal ["same\nmultiline", "same\nmultiline"], prompts.map(&:text)
      assert_equal [Time.iso8601(STAMP), Time.iso8601(STAMP)], prompts.map(&:at)
      assert_equal [:item_completed, :item_completed], prompts.map(&:source)
    end
  end

  def test_extracts_prompts_from_legacy_user_message_events
    with_session([legacy_user_prompt("hello\nthere")]) do |reader|
      prompt = reader.each_prompt.first
      assert_equal "hello\nthere", prompt.text
      assert_equal :user_message, prompt.source
    end
  end

  def test_ignores_response_items_without_replaying_them_as_prompts
    records = [user_message("message event"), assistant_message("reply"),
               user_prompt_item("recorded prompt")]
    with_session(records) do |reader|
      assert_equal ["recorded prompt"], reader.each_prompt.map(&:text)
    end
  end

  def test_warns_when_user_prompt_records_have_no_usable_prompt
    unusable = { type: "event_msg", timestamp: STAMP,
                 payload: { type: "item_completed", item: { type: "UserMessage", content: [{ type: "image" }] } } }
    with_session([unusable]) do |reader|
      assert_empty reader.each_prompt.to_a
      assert(reader.warnings.any? { |warning| warning.include?("user records") && warning.include?("prompt") })
    end
  end

  def test_warns_when_a_user_response_item_has_no_prompt_event
    with_session([user_message("harness context")]) do |reader|
      assert_empty reader.each_prompt.to_a
      assert(reader.warnings.any? { |warning| warning.include?("user records") && warning.include?("prompt") })
    end
  end

  def test_ignores_nonstring_text_parts_and_empty_legacy_prompt_text
    records = [legacy_user_prompt(""),
               { type: "event_msg", timestamp: STAMP,
                 payload: { type: "item_completed", item: { type: "UserMessage", content: [
                   { type: "text", text: 17 }, { type: "text", text: "usable" }
                 ] } } }]
    with_session(records) do |reader|
      assert_equal ["usable"], reader.each_prompt.map(&:text)
      assert(reader.warnings.any? { |warning| warning.include?("line 3") && warning.include?("text part") })
    end
  end

  def test_warns_for_an_empty_legacy_prompt_record
    with_session([legacy_user_prompt("")]) do |reader|
      assert_empty reader.each_prompt.to_a
      assert(reader.warnings.any? { |warning| warning.include?("user records") && warning.include?("prompt") })
    end
  end

  def test_each_prompt_yields_before_reading_the_rest_of_the_file
    content = [session_meta, legacy_user_prompt("first"), event_msg("token_count")].map { |record| JSON.generate(record) }.join("\n")
    with_raw_file(content + "\nnot json\n") do |reader|
      assert_equal "first", reader.each_prompt.first.text
      assert_empty reader.warnings
    end
  end

  def test_collapses_matching_legacy_and_modern_representations_only
    records = [legacy_user_prompt("same", STAMP), user_prompt_item("same", STAMP),
               legacy_user_prompt("same", "2026-07-21T09:12:04.000Z")]
    with_session(records) do |reader|
      prompts = reader.each_prompt.to_a
      assert_equal ["same", "same"], prompts.map(&:text)
      assert_equal [:user_message, :user_message], prompts.map(&:source)
    end
  end

  def test_warns_about_a_nonstring_legacy_prompt_and_continues
    malformed = legacy_user_prompt("ignored")
    malformed[:payload][:message] = 7
    with_session([legacy_user_prompt("before"), malformed, legacy_user_prompt("after")]) do |reader|
      assert_equal ["before", "after"], reader.each_prompt.map(&:text)
      assert(reader.warnings.any? { |warning| warning.include?("line 3") && warning.include?("prompt") })
    end
  end

  def test_invalid_utf8_record_warns_and_does_not_stop_later_prompts
    malformed = "{\"type\":\"event_msg\",\"timestamp\":\"#{STAMP}\",\"payload\":{\"type\":\"user_message\",\"message\":\"\xFF\"}}"
    content = [session_meta, legacy_user_prompt("before")].map { |record| JSON.generate(record) }.join("\n")
    content += "\n#{malformed}\n#{JSON.generate(legacy_user_prompt("after"))}\n"

    with_raw_file(content) do |reader|
      assert_equal ["before", "after"], reader.each_prompt.map(&:text)
      assert(reader.warnings.any? { |warning| warning.include?("line 3") && warning.include?("invalid encoding") })
    end
  end

  # Codex says "developer" where the normalized vocabulary says :system. The
  # spec pins four roles; raw keeps the original word for anyone who needs it.
  def test_developer_role_normalizes_to_system
    with_session([message_record("developer", "input_text", "be terse")]) do |reader|
      assert_equal :system, reader.messages.first.role
      assert_equal "developer", reader.messages.first.raw.dig("payload", "role")
    end
  end

  # reasoning carries encrypted_content the gem cannot read plus a readable
  # summary. The summary is what becomes a :thinking part; claiming to expose
  # reasoning the gem cannot decrypt would be a lie about fidelity.
  def test_reasoning_becomes_a_thinking_part_from_the_summary
    with_session([reasoning("considering the options")]) do |reader|
      part = reader.messages.first.parts.first
      assert_equal :thinking, part.type
      assert_equal "considering the options", part.text
      assert_equal :assistant, reader.messages.first.role
    end
  end

  def test_tool_call_becomes_a_tool_use_part_on_an_assistant_message
    with_session([tool_call("shell", "call_abc", '{"command":"ls"}')]) do |reader|
      message = reader.messages.first
      assert_equal :assistant, message.role
      part = message.parts.first
      assert_equal :tool_use, part.type
      assert_equal "shell", part.name
      assert_equal "call_abc", part.call_id
    end
  end

  def test_tool_output_becomes_a_tool_result_part_on_a_tool_message
    with_session([tool_output("call_abc", "file-a\nfile-b")]) do |reader|
      message = reader.messages.first
      assert_equal :tool, message.role
      part = message.parts.first
      assert_equal :tool_result, part.type
      assert_equal "call_abc", part.call_id
      assert_equal "file-a\nfile-b", part.text
    end
  end

  def test_an_image_part_is_typed_rather_than_flattened_into_text
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "message", role: "user",
                          content: [{ type: "input_image", image_url: "data:image/png;base64,AAAA" }] } }
    with_session([record]) do |reader|
      assert_equal [:image], reader.messages.first.parts.map(&:type)
      assert_equal "", reader.messages.first.text
    end
  end

  # event_msg is 38% of the corpus and is UI-level: token counts, rate limits,
  # task_started. Including it by default would triple every message count.
  def test_event_messages_are_skipped_by_default_and_available_on_request
    records = [user_message("hi"), event_msg("token_count"), event_msg("task_complete")]

    with_session(records) do |reader|
      assert_equal 1, reader.messages.size
    end
    with_session(records, include_events: true) do |reader|
      assert_equal 3, reader.messages.size
      assert_equal %i[user system system], reader.messages.map(&:role)
    end
  end

  # The double-counting trap, in the shape the real records have: a compacted
  # record carries replacement_history, a restatement of turns already read.
  # Expanding it would report the same conversation twice.
  def test_compaction_is_a_boundary_and_its_replacement_history_is_not_replayed
    records = [user_message("first"), compacted(%w[first second]), user_message("third")]

    with_session(records) do |reader|
      assert_equal %w[first third], reader.messages.map(&:text)
      assert_equal 1, reader.compactions.size
      assert_equal 2, reader.compactions.first.replaced_count
      assert_equal Time.utc(2026, 7, 21, 9, 12, 3), reader.compactions.first.at
    end
  end

  def test_messages_carry_the_record_timestamp
    with_session([user_message("hi")]) do |reader|
      assert_equal Time.utc(2026, 7, 21, 9, 12, 3), reader.messages.first.at
    end
  end

  # Rule 1 of the Layer 3 spec: raw is never dropped, so a caller can escape a
  # normalization that is wrong or incomplete instead of forking the gem.
  def test_raw_is_always_the_original_parsed_record
    with_session([user_message("hi")]) do |reader|
      raw = reader.messages.first.raw
      assert_equal "response_item", raw["type"]
      assert_equal "hi", raw.dig("payload", "content", 0, "text")
    end
  end

  # Rule 2: an unrecognized record becomes an :unknown part and a warning,
  # never an exception. Codex added world_state and
  # inter_agent_communication_metadata in July 2026 without asking anyone.
  def test_an_unknown_payload_type_becomes_an_unknown_part_with_a_warning
    record = { type: "response_item", timestamp: STAMP, payload: { type: "telepathy_item", data: 1 } }
    with_session([record]) do |reader|
      part = reader.messages.first.parts.first
      assert_equal :unknown, part.type
      assert(reader.warnings.any? { |w| w.include?("telepathy_item") })
    end
  end

  # The next five shapes were invisible until the reader ran over all 415 real
  # files: a 25-file sample showed none of them. They are why the first reader
  # had to be written against an agent whose store is actually populated.

  # 129 real records. Codex's multi-agent traffic is a message with author and
  # recipient instead of role — conversation, not bookkeeping, and it was
  # landing in :unknown.
  def test_an_agent_message_is_read_as_conversation
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "agent_message", author: "agent", recipient: "orchestrator",
                          content: [{ type: "output_text", text: "found it" }] } }
    with_session([record]) do |reader|
      message = reader.messages.first
      assert_equal :assistant, message.role
      assert_equal "found it", message.text
      assert_empty reader.warnings
    end
  end

  # 288 real records, and unlike custom_tool_call it carries neither a name nor
  # a call_id — the name has to come from the record type itself.
  def test_a_web_search_call_is_a_tool_use_with_a_name_derived_from_its_type
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "web_search_call", status: "completed",
                          action: { type: "search", url: "https://example.com" } } }
    with_session([record]) do |reader|
      part = reader.messages.first.parts.first
      assert_equal :tool_use, part.type
      assert_equal "web_search", part.name
      assert_includes part.text, "https://example.com"
      assert_empty reader.warnings
    end
  end

  def test_a_tool_search_call_and_its_output_pair_by_call_id
    call = { type: "response_item", timestamp: STAMP,
             payload: { type: "tool_search_call", call_id: "call_9", status: "completed",
                        arguments: { limit: 5, query: "grep" } } }
    output = { type: "response_item", timestamp: STAMP,
               payload: { type: "tool_search_output", call_id: "call_9", status: "completed",
                          tools: [{ name: "grep", description: "search" }] } }
    with_session([call, output]) do |reader|
      use, result = reader.messages.map { |m| m.parts.first }
      assert_equal %i[tool_use tool_result], [use.type, result.type]
      assert_equal "call_9", use.call_id
      assert_equal "call_9", result.call_id
      assert_includes use.text, "grep"
      assert_empty reader.warnings
    end
  end

  # The one real image_generation_call carried a 2.5 MB base64 result. It stays
  # in raw: an :image part that inlined it would make every message carrying one
  # cost megabytes to hold, and the reader has no business decoding pixels.
  def test_an_image_generation_call_is_an_image_part_and_keeps_its_result_in_raw
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "image_generation_call", id: "ig_1", status: "completed",
                          revised_prompt: "a cat", result: "AAAABBBB" } }
    with_session([record]) do |reader|
      message = reader.messages.first
      assert_equal [:image], message.parts.map(&:type)
      assert_equal "", message.text
      assert_equal "AAAABBBB", message.raw.dig("payload", "result")
      assert_empty reader.warnings
    end
  end

  # 197 real records of internal git snapshot state. Not conversation, and
  # warning about a record the gem has deliberately classified would teach a
  # caller that warnings are noise.
  def test_a_ghost_snapshot_is_neither_a_message_nor_a_warning
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "ghost_snapshot", ghost_commit: { id: "abc", parent: "def" } } }
    with_session([user_message("hi"), record]) do |reader|
      assert_equal 1, reader.messages.size
      assert_empty reader.warnings
    end
  end

  # 80 real content items the model encrypted. The gem cannot read them and
  # never will, so they are :unknown — but they are RECOGNIZED, and warning
  # about a permanent, understood condition would be noise on every read.
  def test_encrypted_content_is_unknown_without_a_warning
    record = { type: "response_item", timestamp: STAMP,
               payload: { type: "message", role: "assistant",
                          content: [{ type: "encrypted_content", data: "gAAAAA" },
                                    { type: "output_text", text: "the answer" }] } }
    with_session([record]) do |reader|
      message = reader.messages.first
      assert_equal %i[unknown text], message.parts.map(&:type)
      assert_equal "the answer", message.text
      assert_empty reader.warnings
    end
  end

  def test_a_record_that_is_not_json_warns_instead_of_raising
    with_raw_file("{\"type\":\"response_item\"\nnot json at all\n") do |reader|
      assert_empty reader.messages
      assert(reader.warnings.any? { |w| w.match?(/line 1|line 2/) })
    end
  end

  # 14 records in the real corpus exceed 1 MB and the largest is 2.41 MB, so a
  # reader that skipped oversized records would drop real messages. It must
  # read them; only a record beyond all plausibility is refused, and loudly.
  def test_a_record_larger_than_the_layer_2_scan_cap_is_still_read
    big = "x" * 1_200_000
    with_session([user_message(big)]) do |reader|
      assert_equal 1, reader.messages.size
      assert_equal big.bytesize, reader.messages.first.text.bytesize
      assert_empty reader.warnings
    end
  end

  def test_a_record_beyond_the_hard_cap_is_reported_not_silently_dropped
    with_session([user_message("y" * 9_000_000)]) do |reader|
      assert_empty reader.messages
      assert(reader.warnings.any? { |w| w.include?("too large") })
    end
  end

  # Streaming, rule 3: each_message must yield before the file is exhausted.
  def test_each_message_yields_without_reading_the_whole_file
    records = Array.new(50) { |i| user_message("m#{i}") }
    with_session(records) do |reader|
      first = nil
      reader.each_message { |message| first = message; break }
      assert_equal "m0", first.text
    end
  end

  # Shapes and semantics from a real rollout on this machine (2026-08-24):
  # total_token_usage is a running total, so the LAST token_count record is
  # the session — an earlier record's smaller totals must not survive — and
  # its input_tokens includes cached_input_tokens, so the reader subtracts to
  # match Usage's disjoint contract (33,431 including 19,200 in the sample).
  def test_usage_is_the_last_token_count_with_cached_input_made_disjoint
    records = [user_message("hi"),
               token_count(input: 33_431, cached: 19_200, output: 320, reasoning: 213),
               token_count(input: 68_554, cached: 51_712, cache_write: 40, output: 581, reasoning: 281)]
    with_session(records) do |reader|
      usage = reader.usage
      assert_equal 68_554 - 51_712, usage.input
      assert_equal 51_712, usage.cache_read
      assert_equal 40, usage.cache_creation
      assert_equal 581, usage.output
      assert_equal 281, usage.reasoning
      assert_nil usage.cost, "Codex reports no cost; nil must not become zero"
    end
  end

  def test_usage_is_nil_without_a_token_count_record
    with_session([user_message("hi"), event_msg("task_started")]) { |reader| assert_nil reader.usage }
  end

  def test_token_usage_records_are_accounting_metadata
    with_session([assistant_message("hi"), token_usage_record]) do |reader|
      assert_equal ["hi"], reader.messages.map(&:text)
      assert_equal 1, reader.round_trips.size
      assert_empty reader.warnings
    end
  end

  def test_token_usage_records_are_skipped_when_events_are_included
    with_session([assistant_message("hi"), token_usage_record], include_events: true) do |reader|
      assert_equal ["hi"], reader.messages.map(&:text)
      round_trip = reader.round_trips.first
      assert_equal 1, reader.round_trips.size
      refute round_trip.recorded
      assert_empty reader.warnings
    end
  end

  def test_accounting_record_preserves_tool_order_and_call_id
    records = [tool_call("shell", "call_1", '{"command":"ls"}'), token_usage_record,
               tool_output("call_1", "done")]
    with_session(records) do |reader|
      assert_equal %i[tool_use tool_result], reader.messages.map { |m| m.parts.first.type }
      assert_equal ["call_1", "call_1"], reader.messages.map { |m| m.parts.first.call_id }
      assert_empty reader.warnings
    end
  end

  def test_usage_reads_new_token_usage_records
    with_session([token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4)]) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [90, 90, 12, 4], usage_values(usage)
    end
  end

  def test_usage_uses_the_latest_valid_cumulative_record_across_formats
    records = [token_count(input: 100, cached: 40, output: 5, reasoning: 2),
               token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4),
               token_count(input: 250, cached: 120, output: 18, reasoning: 6)]
    with_session(records) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [130, 120, 18, 6], usage_values(usage)
    end
  end

  def test_usage_accepts_a_new_format_record_as_the_final_valid_total
    records = [token_count(input: 100, cached: 40, output: 5, reasoning: 2),
               token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4)]
    with_session(records) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [90, 90, 12, 4], usage_values(usage)
    end
  end

  def test_usage_does_not_double_count_repeated_cumulative_totals
    records = [token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4),
               token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4)]
    with_session(records) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [90, 90, 12, 4], usage_values(usage)
    end
  end

  def test_usage_ignores_per_response_and_turn_totals
    record = token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4)
    record[:payload].delete(:thread_token_usage)
    record[:payload][:usage] = { input_tokens: 999, cached_input_tokens: 999,
                                 output_tokens: 999, reasoning_output_tokens: 999 }
    record[:payload][:turn_token_usage] = record[:payload][:usage]
    with_session([record]) { |reader| assert_nil reader.usage }
  end

  def test_malformed_accounting_records_do_not_warn_or_crash
    malformed = [
      { type: "token_usage_record", timestamp: STAMP, payload: nil },
      { type: "token_usage_record", timestamp: STAMP, payload: [] },
      { type: "token_usage_record", timestamp: STAMP, payload: "not a hash" },
      { type: "token_usage_record", timestamp: STAMP },
      { type: "token_usage_record", timestamp: STAMP, payload: { thread_token_usage: nil } },
      { type: "token_usage_record", timestamp: STAMP, payload: { thread_token_usage: [] } },
      { type: "token_usage_record", timestamp: STAMP,
        payload: { thread_token_usage: { total_tokens: 180 } } },
      { type: "token_usage_record", timestamp: STAMP, payload: { thread_token_usage: { input_tokens: "180" } } },
      { type: "event_msg", timestamp: STAMP, payload: nil },
      { type: "event_msg", timestamp: STAMP, payload: [] },
      { type: "event_msg", timestamp: STAMP, payload: "not a hash" },
      { type: "event_msg", timestamp: STAMP, payload: { type: "token_count", info: nil } },
      { type: "event_msg", timestamp: STAMP, payload: { type: "token_count", info: [] } },
      { type: "event_msg", timestamp: STAMP, payload: { type: "token_count", info: "not a hash" } },
      { type: "event_msg", timestamp: STAMP, payload: { type: "token_count", info: { total_token_usage: nil } } }
    ]
    with_session(malformed) do |reader|
      assert_nil reader.usage
      assert_empty reader.warnings
      assert_empty reader.messages
    end
  end

  def test_malformed_legacy_accounting_does_not_crash_when_events_are_included
    records = [{ type: "event_msg", timestamp: STAMP, payload: nil },
               { type: "event_msg", timestamp: STAMP, payload: [] },
               { type: "event_msg", timestamp: STAMP, payload: { type: "token_count", info: [] } }]
    with_session(records, include_events: true) do |reader|
      assert_equal 3, reader.messages.size
      assert_empty reader.warnings
      assert_nil reader.usage
    end
  end

  def test_new_usage_normalizes_cache_buckets_and_preserves_missing_dimensions
    record = token_usage_record(input: nil, cached: 4, output: nil, reasoning: nil, cache_write: 2)
    with_session([record]) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_nil usage.input
      assert_equal 4, usage.cache_read
      assert_equal 2, usage.cache_creation
      assert_nil usage.output
      assert_nil usage.reasoning
    end
  end

  def test_invalid_trailing_totals_do_not_erase_earlier_valid_totals
    with_session([token_usage_record, token_usage_record(input: "bad", cached: nil, output: [], reasoning: {}, cache_write: nil)]) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [90, 90, 12, 4], usage_values(usage)
    end
  end

  def test_invalid_trailing_legacy_totals_do_not_erase_earlier_valid_totals
    invalid = { type: "event_msg", timestamp: STAMP,
                payload: { type: "token_count", info: { total_token_usage: { output_tokens: "bad" } } } }
    with_session([token_count(input: 180, cached: 90, output: 12, reasoning: 4), invalid]) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal [90, 90, 12, 4], usage_values(usage)
    end
  end

  def test_new_cumulative_totals_clamp_input_and_preserve_missing_dimensions
    records = [token_usage_record(input: 100, cached: 40, output: 12, reasoning: 4),
               token_usage_record(input: 3, cached: 5, output: nil, reasoning: nil, cache_write: nil)]
    with_session(records) do |reader|
      usage = reader.usage
      refute_nil usage
      assert_equal 0, usage.input
      assert_equal 5, usage.cache_read
      assert_nil usage.output
      assert_nil usage.reasoning
    end
  end

  def test_an_unknown_top_level_record_still_warns_and_becomes_unknown
    record = { type: "future_accounting_record", timestamp: STAMP, payload: {} }
    with_session([record]) do |reader|
      assert_equal :unknown, reader.messages.first.role
      assert(reader.warnings.any? { |warning| warning.include?("future_accounting_record") })
    end
  end

  # Codex writes no usage on the messages themselves — the totals live in
  # token_count event records — so a message-level nil is the format speaking,
  # not this reader failing to look.
  def test_messages_carry_no_usage_or_model
    with_session([assistant_message("hi")]) do |reader|
      assert_nil reader.messages.first.usage
      assert_nil reader.messages.first.model
    end
  end

  # Codex names no round-trip id, so round_trip_id_for stays the base
  # class's nil default and grouping falls back to one message per round
  # trip — the honest assumption, never a silent "this session has none".
  def test_a_format_with_no_round_trip_id_falls_back_to_one_per_message
    records = [reasoning("considering the options"), tool_call("shell", "call_abc", '{"command":"ls"}')]
    with_session(records) do |reader|
      round_trips = reader.round_trips
      assert_equal 2, round_trips.size
      round_trips.each { |round_trip| refute round_trip.recorded }
      refute reader.round_trips_recorded?
    end
  end

  def test_reader_reports_the_adapter_fidelity_and_is_not_partial
    with_session([user_message("hi")]) do |reader|
      assert_equal :full, reader.fidelity
      refute_predicate reader, :partial?
    end
  end

  # Most real outputs are content-item arrays. Their text is the result, not
  # the JSON spelling of the array, so an exit line arrives unescaped.
  def test_an_array_output_is_flattened_to_its_text
    output = [{ type: "input_text", text: "Exit code: 0\n" }, { type: "input_text", text: "done" }]
    with_session([tool_output("call_abc", output)]) do |reader|
      assert_equal "Exit code: 0\ndone", reader.messages.first.parts.first.text
    end
  end

  def test_an_array_output_keeps_images_in_raw_and_only_text_in_text
    output = [{ type: "input_image", image_url: "data:image/png;base64,AAAA" }, { type: "input_text", text: "seen" }]
    with_session([tool_output("call_abc", output)]) do |reader|
      message = reader.messages.first
      assert_equal "seen", message.parts.first.text
      assert_equal "input_image", message.raw.dig("payload", "output", 0, "type")
    end
  end

  def test_an_audio_item_in_an_output_is_not_text
    output = [{ type: "input_text", text: "heard" }, { type: "input_audio", data: "AAAA" }]
    with_session([tool_output("call_abc", output)]) do |reader|
      assert_equal "heard", reader.messages.first.parts.first.text
      assert_empty reader.warnings
    end
  end

  def test_an_image_only_output_has_empty_text
    with_session([tool_output("call_abc", [{ type: "input_image", image_url: "data:," }])]) do |reader|
      assert_equal "", reader.messages.first.parts.first.text
    end
  end

  # tool_search_output's list is data, not content items, and stays JSON.
  def test_an_array_of_other_hashes_stays_json
    output = [{ name: "shell" }]
    with_session([tool_output("call_abc", output)]) do |reader|
      assert_equal JSON.generate(output), reader.messages.first.parts.first.text
    end
  end

  def test_a_tool_result_without_a_recorded_outcome_has_no_error_flag
    with_session([tool_output("call_abc", "Exit code: 1\nOutput:\nboom")]) do |reader|
      assert_nil reader.messages.first.parts.first.error?
    end
  end

  def test_a_failed_mcp_item_marks_its_output_as_an_error
    records = [mcp_item("call_mcp", status: "failed", is_error: true), function_output("call_mcp", "boom")]
    with_session(records) do |reader|
      assert_same true, reader.messages.first.parts.first.error?
    end
  end

  def test_a_completed_mcp_item_marks_its_output_as_a_success
    records = [mcp_item("call_mcp", status: "completed", is_error: false), function_output("call_mcp", "ok")]
    with_session(records) do |reader|
      assert_same false, reader.messages.first.parts.first.error?
    end
  end

  def test_an_mcp_item_without_is_error_falls_back_to_its_status
    records = [mcp_item("call_mcp", status: "failed", is_error: nil), function_output("call_mcp", "boom")]
    with_session(records) do |reader|
      assert_same true, reader.messages.first.parts.first.error?
    end
  end

  def test_an_mcp_item_without_a_result_uses_its_status
    item = mcp_item("call_mcp", status: "failed", is_error: nil)
    item[:payload][:item].delete(:result)
    with_session([item, function_output("call_mcp", "boom")]) do |reader|
      assert_same true, reader.messages.first.parts.first.error?
    end
  end

  def test_an_mcp_item_with_no_usable_signal_sets_no_flag
    records = [mcp_item("call_mcp", status: "inProgress", is_error: nil), function_output("call_mcp", "?")]
    with_session(records) do |reader|
      assert_nil reader.messages.first.parts.first.error?
    end
  end

  # A command's exit code is not the tool call's: its id matches no call_id.
  def test_a_command_execution_item_is_never_paired_with_a_call
    command = { type: "event_msg", timestamp: STAMP,
                payload: { type: "item_completed",
                           item: { type: "CommandExecution", id: "call_abc", exit_code: 1, status: "failed" } } }
    with_session([command, tool_output("call_abc", "x")]) do |reader|
      assert_nil reader.messages.first.parts.first.error?
    end
  end

  def test_the_legacy_mcp_end_event_marks_an_err_result
    records = [mcp_end("call_mcp", { Err: "user rejected MCP tool call" }), function_output("call_mcp", "x")]
    with_session(records) do |reader|
      assert_same true, reader.messages.first.parts.first.error?
    end
  end

  def test_the_legacy_mcp_end_event_reads_is_error_from_an_ok_result
    records = [mcp_end("call_a", { Ok: { content: [], isError: true } }), function_output("call_a", "x"),
               mcp_end("call_b", { Ok: { content: [] } }), function_output("call_b", "y"),
               mcp_end("call_c", "not a result"), function_output("call_c", "z"),
               mcp_end("call_d", { Ok: "not a tool result" }), function_output("call_d", "w")]
    with_session(records) do |reader|
      assert_equal([true, false, nil, nil], reader.messages.map { |message| message.parts.first.error? })
    end
  end

  def test_the_legacy_json_exit_code_sets_the_flag
    failed = JSON.generate(output: "boom", metadata: { exit_code: 2, duration_seconds: 0.1 })
    passed = JSON.generate(output: "ok", metadata: { exit_code: 0, duration_seconds: 0.1 })
    records = [function_output("a", failed), function_output("b", passed),
               function_output("c", "{not json"), function_output("d", '{"metadata":"x"}'),
               function_output("e", '{"metadata":{"exit_code":"0"}}')]
    with_session(records) do |reader|
      assert_equal([true, false, nil, nil, nil], reader.messages.map { |message| message.parts.first.error? })
    end
  end

  # An outcome seen in one pass must not leak into a pass nested inside it.
  def test_a_nested_pass_keeps_its_own_outcomes
    records = [mcp_item("call_mcp", status: "failed", is_error: true), function_output("call_mcp", "boom")]
    with_session(records, include_events: true) do |reader|
      flags = []
      reader.each_message do |message|
        reader.each_message { |_inner| nil }
        flags << message.parts.first.error? if message.role == :tool
      end
      assert_equal [true], flags
    end
  end

  def test_interruptions_are_read_from_turn_aborted_events_without_include_events
    aborted = { type: "event_msg", timestamp: STAMP,
                payload: { type: "turn_aborted", turn_id: "turn-1", reason: "interrupted" } }
    malformed = { type: "event_msg", timestamp: STAMP, payload: { type: "turn_aborted", reason: 7 } }
    with_session([user_message("go"), aborted, malformed]) do |reader|
      assert_equal 1, reader.messages.size
      interruptions = reader.interruptions
      assert_equal([%w[interrupted turn-1], [nil, nil]], interruptions.map { |i| [i.reason, i.turn_id] })
      assert_equal Time.iso8601(STAMP), interruptions.first.at
      assert_equal "turn_aborted", interruptions.first.raw.dig("payload", "type")
    end
  end

  def test_no_interruptions_is_an_empty_list
    with_session([user_message("go")]) { |reader| assert_equal [], reader.interruptions }
  end

  def test_first_message_at_skips_untimed_records
    untimed = message_record("user", "input_text", "early").except(:timestamp)
    with_session([untimed, user_message("later")]) do |reader|
      assert_equal Time.iso8601(STAMP), reader.first_message_at
    end
  end

  def test_first_message_at_is_nil_without_a_timestamped_message
    with_session([message_record("user", "input_text", "x").except(:timestamp)]) do |reader|
      assert_nil reader.first_message_at
    end
  end

  # resolve_spills is Claude's; read accepts it for Codex and ignores it.
  def test_read_ignores_a_shared_option_codex_does_not_take
    with_session([user_message("hi")], resolve_spills: false) do |reader|
      assert_equal ["hi"], reader.messages.map(&:text)
    end
  end

  private

  # --- reader conformance fixtures ---

  def conformance_hello(**options, &block)
    with_session([user_message("hello")], **options, &block)
  end

  def conformance_unknown(&block)
    with_session([{ type: "response_item", timestamp: STAMP, payload: { type: "telepathy_item" } }], &block)
  end

  def conformance_broken(&block)
    with_raw_file("not json at all\n", &block)
  end

    STAMP = "2026-07-21T09:12:03.000Z"
    UUID = "00000000-0000-4000-8000-000000000001"

    # Not `message`: Minitest::Assertions defines its own `message`, and
    # overriding it breaks every assertion failure this file could report.
  def message_record(role, content_type, text)
    { type: "response_item", timestamp: STAMP,
      payload: { type: "message", role: role, content: [{ type: content_type, text: text }] } }
  end

  def user_message(text) = message_record("user", "input_text", text)
  def assistant_message(text) = message_record("assistant", "output_text", text)

  def user_prompt_item(text, timestamp = STAMP)
    { type: "event_msg", timestamp: timestamp,
      payload: { type: "item_completed",
                 item: { type: "UserMessage", content: [{ type: "text", text: text }] } } }
  end

  def legacy_user_prompt(text, timestamp = STAMP)
    { type: "event_msg", timestamp: timestamp,
      payload: { type: "user_message", message: text } }
  end

  def reasoning(text)
    { type: "response_item", timestamp: STAMP,
      payload: { type: "reasoning", encrypted_content: "gAAAAA", content: nil,
                 summary: [{ type: "summary_text", text: text }] } }
  end

  def tool_call(name, call_id, input)
    { type: "response_item", timestamp: STAMP,
      payload: { type: "custom_tool_call", name: name, call_id: call_id,
                 input: input, status: "completed" } }
  end

  def tool_output(call_id, output)
    { type: "response_item", timestamp: STAMP,
      payload: { type: "custom_tool_call_output", call_id: call_id, output: output } }
  end

  def function_output(call_id, output)
    { type: "response_item", timestamp: STAMP,
      payload: { type: "function_call_output", call_id: call_id, output: output } }
  end

  # Paginated history: one item_completed per finished item, shaped as the
  # Codex 0.172 McpToolCall items are.
  def mcp_item(id, status:, is_error:)
    result = is_error.nil? ? { content: [] } : { content: [], isError: is_error }
    { type: "event_msg", timestamp: STAMP,
      payload: { type: "item_completed",
                 item: { type: "McpToolCall", id: id, server: "s", tool: "t", status: status, result: result } } }
  end

  # Legacy history: McpToolCallEndEvent, whose result is a serde Result.
  def mcp_end(call_id, result)
    { type: "event_msg", timestamp: STAMP,
      payload: { type: "mcp_tool_call_end", call_id: call_id, invocation: {}, duration: "1s", result: result } }
  end

  def event_msg(type)
    { type: "event_msg", timestamp: STAMP, payload: { type: type, info: {} } }
  end

  # The running-total record, shaped as observed: totals under
  # info.total_token_usage, the per-turn slice beside it ignored by the reader.
  def token_count(input:, cached:, output:, reasoning:, cache_write: 0)
    { type: "event_msg", timestamp: STAMP,
      payload: { type: "token_count",
                 info: { total_token_usage: {
                   input_tokens: input, cached_input_tokens: cached,
                   cache_write_input_tokens: cache_write, output_tokens: output,
                   reasoning_output_tokens: reasoning,
                   total_tokens: input + output
                 }, model_context_window: 258_400 } } }
  end

  def token_usage_record(input: 180, cached: 90, output: 12, reasoning: 4, cache_write: 0)
    { type: "token_usage_record", timestamp: STAMP,
      payload: { thread_token_usage: {
        input_tokens: input, cached_input_tokens: cached,
        cache_write_input_tokens: cache_write, output_tokens: output,
        reasoning_output_tokens: reasoning, total_tokens: input.is_a?(Integer) ? input + output.to_i : nil
      }, usage: {}, turn_token_usage: {} } }
  end

  def usage_values(usage)
    [usage.input, usage.cache_read, usage.output, usage.reasoning]
  end

  def compacted(texts)
    history = texts.map { |t| { type: "message", role: "user", content: t } }
    { type: "compacted", timestamp: STAMP,
      payload: { message: "", replacement_history: history } }
  end

  def session_meta
    { type: "session_meta", timestamp: STAMP,
      payload: { id: UUID, cwd: "/Users/you/app", cli_version: "0.0.0" } }
  end

  def with_session(records, **options)
    content = ([session_meta] + records).map { |r| JSON.generate(r) }.join("\n") + "\n"
    with_raw_file(content, **options) { |reader| yield reader }
  end

  def with_raw_file(content, **options)
    with_home do |home, env|
      write(content, home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-#{UUID}.jsonl")
      session = Agent::Sessions.sessions(:codex, env: env).first
      yield Agent::Sessions.read(session, **options)
    end
  end
end
