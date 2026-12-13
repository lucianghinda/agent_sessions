# frozen_string_literal: true

require_relative "test_helper"

class PromptTest < Minitest::Test
  def session
    Agent::Sessions::Session.new(
      agent: :claude, id: "prompt-test", path: "/tmp/prompt-test", started_at: Time.at(0),
      updated_at: Time.at(0), bytes: 0, format: :jsonl, fidelity: :full
    )
  end

  def test_prompt_is_a_value_object
    prompt = Agent::Sessions::Prompt.new(text: "hello", at: Time.at(1), source: :user)

    assert_equal "hello", prompt.text
    assert_equal Time.at(1), prompt.at
    assert_equal :user, prompt.source
    assert prompt.frozen?
  end

  def test_base_reader_reports_unsupported_prompt_extraction
    reader = Agent::Sessions::Readers::Base.new(session)

    error = assert_raises(Agent::Sessions::Error) { reader.each_prompt.to_a }
    assert_match(/prompt extraction is not supported/, error.message)
  end

  def test_session_prompt_methods_read_a_claude_transcript
    Dir.mktmpdir("claude_prompts") do |dir|
      path = File.join(dir, "session.jsonl")
      timestamp = "2026-12-13T10:00:00Z"
      File.write(path, { type: "user", timestamp: timestamp,
                         message: { content: "hello from the transcript" } }.to_json + "\n")
      transcript_session = Agent::Sessions::Session.new(
        agent: :claude, id: "prompt-test", path: path, started_at: Time.iso8601(timestamp),
        updated_at: Time.iso8601(timestamp), bytes: File.size(path), format: :jsonl, fidelity: :full
      )

      prompts = transcript_session.prompts
      assert_equal ["hello from the transcript"], prompts.map(&:text)
      assert_equal [Time.iso8601(timestamp)], prompts.map(&:at)
      assert_equal [:transcript], prompts.map(&:source)
      assert_equal prompts, transcript_session.each_prompt.to_a

      collected = []
      transcript_session.each_prompt { |prompt| collected << prompt }
      assert_equal prompts, collected
    end
  end
end
