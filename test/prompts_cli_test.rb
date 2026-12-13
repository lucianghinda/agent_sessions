# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

class PromptsCliTest < Minitest::Test
  include FixtureHelpers

  SESSION_ID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
  CODEX_SESSION_ID = "019d352d-1d88-7ed3-b0cc-dfab5f37ecd9"

  def test_prints_claude_prompts_as_plain_json_and_markdown
    with_home do |home, env|
      fixture(home)

      stdout, stderr, status = run_cli(["prompts", "claude", SESSION_ID], env)
      assert_equal 0, status
      assert_equal "first prompt\nsecond prompt\n", stdout
      assert_equal "", stderr

      stdout, = run_cli(["prompts", "claude", SESSION_ID, "--json"], env)
      rows = JSON.parse(stdout)
      assert_equal(["first prompt", "second prompt"], rows.map { |row| row.fetch("text") })
      assert_equal(%w[transcript transcript], rows.map { |row| row.fetch("source") })
      assert(rows.all? { |row| row.key?("at") })

      stdout, = run_cli(["prompts", "claude", SESSION_ID, "--markdown"], env)
      assert_equal "## 1\n\nfirst prompt\n\n## 2\n\nsecond prompt\n\n", stdout
    end
  end

  def test_json_is_an_empty_array_for_sessions_without_prompts
    with_home do |home, env|
      path = File.join(home, ".claude", "projects", "-Users-you-app", "#{SESSION_ID}.jsonl")
      write("", path)
      stdout, stderr, status = run_cli(["prompts", "claude", SESSION_ID, "--json"], env)
      assert_equal 0, status
      assert_equal [], JSON.parse(stdout)
      assert_equal "", stderr
    end
  end

  def test_json_streams_each_prompt_and_closes_array_when_reader_warns
    with_home do |home, env|
      fixture(home)
      output = StringIO.new
      stderr = StringIO.new
      reader = Object.new
      reader.define_singleton_method(:warnings) { [] }
      reader.define_singleton_method(:each_prompt) do
        Enumerator.new do |yielder|
          yielder << Agent::Sessions::Prompt.new(text: "first", at: nil, source: :test)
          raise "prompt JSON was buffered" unless output.string.include?(%q[{"text":"first","at":null,"source":"test"}])

          yielder << Agent::Sessions::Prompt.new(text: "second\n\"quoted\"", at: nil, source: :test)
          yielder << Agent::Sessions::Prompt.new(text: "bad\xFF".dup.force_encoding(Encoding::UTF_8), at: nil, source: :test)
          yielder << Agent::Sessions::Prompt.new(text: "later prompt", at: nil, source: :test)
        end
      end

      Agent::Sessions.stub(:read, reader) do
        status = Agent::Sessions::CLI.new(["prompts", "claude", SESSION_ID, "--json"],
                                          env: env, stdout: output, stderr: stderr).run
        assert_equal 0, status
      end
      assert_equal [
        { "text" => "first", "at" => nil, "source" => "test" },
        { "text" => "second\n\"quoted\"", "at" => nil, "source" => "test" },
        { "text" => "bad?", "at" => nil, "source" => "test" },
        { "text" => "later prompt", "at" => nil, "source" => "test" }
      ], JSON.parse(output.string)
      assert_equal "", stderr.string
    end
  end

  def test_json_output_stays_valid_and_reports_reader_warning
    with_home do |home, env|
      path = fixture(home)
      File.open(path, "a") { |file| file.puts("not json") }

      stdout, stderr, status = run_cli(["prompts", "claude", SESSION_ID, "--json"], env)
      assert_equal 1, status
      assert_equal(["first prompt", "second prompt"], JSON.parse(stdout).map { |row| row.fetch("text") })
      assert_includes stderr, "not valid JSON"
    end
  end

  def test_json_scrubs_invalid_utf8_and_keeps_later_prompts
    with_home do |home, env|
      fixture(home)
      output, stderr, status = run_cli(["prompts", "claude", SESSION_ID, "--json"], env)
      assert_equal 0, status
      prompts = JSON.parse(output)
      assert_equal "first prompt", prompts.first.fetch("text")
      assert_equal "second prompt", prompts.last.fetch("text")
      assert_equal "", stderr
    end
  end

  def test_current_uses_only_present_session_environment_id
    with_home do |home, env|
      fixture(home)
      stdout, stderr, status = run_cli(["prompts", "--current"], env.merge("CLAUDE_CODE_SESSION_ID" => SESSION_ID))
      assert_equal 0, status
      assert_equal "first prompt\nsecond prompt\n", stdout
      assert_equal "", stderr
    end
  end

  def test_current_reads_codex_thread_id
    with_home do |home, env|
      codex_fixture(home)
      stdout, stderr, status = run_cli(["prompts", "--current"], env.merge("CODEX_THREAD_ID" => CODEX_SESSION_ID))
      assert_equal 0, status
      assert_equal "Codex prompt\n", stdout
      assert_equal "", stderr
    end
  end

  def test_current_fails_when_missing_or_ambiguous
    stdout, stderr, status = run_cli(["prompts", "--current"], {})
    assert_equal 1, status
    assert_equal "", stdout
    assert_includes stderr, "no current session id"

    _stdout, stderr, status = run_cli(["prompts", "--current"],
                                     { "CODEX_THREAD_ID" => "one", "CLAUDE_CODE_SESSION_ID" => "two" })
    assert_equal 1, status
    assert_includes stderr, "ambiguous current session"

    _stdout, stderr, status = run_cli(["prompts", "--current", "claude", SESSION_ID], {})
    assert_equal 1, status
    assert_includes stderr, "cannot be combined"
  end

  def test_explicit_id_uses_supported_prefix_and_current_requires_exact_id
    with_home do |home, env|
      fixture(home)
      stdout, _stderr, status = run_cli(["prompts", "claude", SESSION_ID[0, 8]], env)
      assert_equal 0, status
      assert_equal "first prompt\nsecond prompt\n", stdout

      _stdout, stderr, status = run_cli(["prompts", "--current"], env.merge("CLAUDE_CODE_SESSION_ID" => SESSION_ID[0, 8]))
      assert_equal 1, status
      assert_includes stderr, "no claude session with exact id"

      _stdout, stderr, status = run_cli(["prompts", "claude", "short"], env)
      assert_equal 1, status
      assert_includes stderr, "shorter than"
    end
  end

  def test_unreadable_log_reports_warning_and_nonzero_status
    with_home do |home, env|
      path = fixture(home)
      File.unlink(path)
      Dir.mkdir(path)

      stdout, stderr, status = run_cli(["prompts", "claude", SESSION_ID], env)
      assert_equal 1, status
      assert_equal "", stdout
      assert_includes stderr, "could not be read"
    end
  end

  private

  def fixture(home)
    path = File.join(home, ".claude", "projects", "-Users-you-app", "#{SESSION_ID}.jsonl")
    records = %w[first\ prompt second\ prompt].map do |text|
      { type: "user", timestamp: "2026-01-02T03:04:05Z", cwd: "/Users/you/app",
        message: { content: text } }
    end
    write(records.map { |record| JSON.generate(record) }.join("\n") + "\n", path)
    path
  end

  def codex_fixture(home)
    path = File.join(home, ".codex", "sessions", "2026", "12", "13",
                     "rollout-2026-12-13T09-12-03-#{CODEX_SESSION_ID}.jsonl")
    records = [
      { type: "session_meta", timestamp: "2026-12-13T09:12:03Z",
        payload: { id: CODEX_SESSION_ID, cwd: "/Users/you/app", cli_version: "0.0.0" } },
      { type: "event_msg", timestamp: "2026-12-13T09:12:04Z",
        payload: { type: "item_completed",
                   item: { type: "UserMessage", content: [{ type: "text", text: "Codex prompt" }] } } }
    ]
    write(records.map { |record| JSON.generate(record) }.join("\n") + "\n", path)
  end

  def run_cli(args, env)
    stdout = StringIO.new
    stderr = StringIO.new
    status = Agent::Sessions::CLI.new(args, env: env, stdout: stdout, stderr: stderr).run
    [stdout.string, stderr.string, status]
  end
end
