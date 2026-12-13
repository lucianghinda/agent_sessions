# frozen_string_literal: true

require "fileutils"
require "benchmark"
require "json"
require "rbconfig"
require "tmpdir"
require "tempfile"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "agent_sessions"

module PromptBenchmark
  ROOT = File.expand_path("..", __dir__)
  LIB = File.join(ROOT, "lib")
  LOOKUP_SIZES = [100, 1_000, 10_000].freeze
  PROMPT_SIZES = [2_000, 20_000].freeze
  PROMPT_TEXT = "x" * 1_024
  STAMP = "2026-12-13T12:00:00Z"

  module_function

  def run
    Dir.mktmpdir("agent-sessions-prompts-benchmark-") do |dir|
      lookup_homes = { claude: File.join(dir, "lookup-claude"), codex: File.join(dir, "lookup-codex") }
      lookup_homes.each_value { |home| FileUtils.mkdir_p(home) }
      benchmark_lookup(lookup_homes)
      benchmark_cli(dir)
    end
  end

  def benchmark_lookup(homes)
    puts "Exact session lookup (in process; target is last in file order)"
    LOOKUP_SIZES.each do |size|
      %i[claude codex].each do |agent|
        id = write_sessions(agent, homes.fetch(agent), size)
        env = agent == :claude ? { "CLAUDE_CONFIG_DIR" => homes.fetch(agent) } : { "CODEX_HOME" => homes.fetch(agent) }
        elapsed = Benchmark.realtime { raise "session not found" unless Agent::Sessions.find(agent, id, env: env) }
        puts Kernel.format("  %-34s %8.3f s  peak RSS not measured", "#{agent} #{size} files", elapsed)
      end
    end
    puts
  end

  def benchmark_cli(dir)
    puts "Prompt CLI (fresh Ruby process; each prompt is 1 KiB; output discarded)"
    PROMPT_SIZES.each do |count|
      %i[claude codex].each do |agent|
        home = File.join(dir, "cli-#{agent}-#{count}")
        FileUtils.mkdir_p(home)
        id = write_prompt_session(agent, home, count)
        %w[plain json].each do |format|
          measure_cli(agent, home, id, format, count)
        end
      end
    end
  end

  def write_sessions(agent, home, count)
    id = nil
    count.times do |index|
      id = session_id(index)
      path = session_path(agent, home, id, index)
      FileUtils.mkdir_p(File.dirname(path))
      record = if agent == :claude
                 { type: "user", timestamp: STAMP, cwd: "/benchmark/project", message: { content: "prompt #{index}" } }
               else
                 { type: "session_meta", timestamp: STAMP,
                   payload: { id: id, cwd: "/benchmark/project", cli_version: "benchmark" } }
               end
      File.write(path, JSON.generate(record) + "\n")
    end
    id
  end

  def write_prompt_session(agent, home, count)
    id = session_id(count + 50_000)
    path = session_path(agent, home, id, count + 50_000)
    FileUtils.mkdir_p(File.dirname(path))
    text = "#{count}:#{PROMPT_TEXT}".ljust(1_024, "x")
    record = if agent == :claude
               { type: "user", timestamp: STAMP, cwd: "/benchmark/project", message: { content: text } }
             else
               { type: "event_msg", timestamp: STAMP,
                 payload: { type: "item_completed",
                            item: { type: "UserMessage", content: [{ type: "text", text: text }] } } }
             end
    row = JSON.generate(record) + "\n"
    File.open(path, "w") { |file| count.times { file.write(row) } }
    id
  end

  def session_path(agent, home, id, index)
    if agent == :claude
      File.join(home, "projects", "-benchmark-project", "#{id}.jsonl")
    else
      date = Time.at(index).utc
      File.join(home, "sessions", date.strftime("%Y/%m/%d"),
                 "rollout-#{date.strftime('%Y-%m-%dT%H-%M-%S')}-#{id}.jsonl")
    end
  end

  def session_id(index)
    format("00000000-0000-4000-8000-%012x", index)
  end

  def measure_cli(agent, home, id, output_format, count)
    env = agent == :claude ? { "CLAUDE_CONFIG_DIR" => home } : { "CODEX_HOME" => home }
    args = [RbConfig.ruby, "-I#{LIB}", File.join(ROOT, "exe/agent-sessions"),
            "prompts", agent.to_s, id]
    args << "--json" if output_format == "json"
    elapsed, rss_mb, status = measure_child(args, env)
    raise "benchmark child failed (#{agent} #{count} prompts #{output_format}, exit #{status.exitstatus})" unless status.success?

    rss = rss_mb ? Kernel.format("%.1f MiB peak RSS", rss_mb) : "peak RSS unavailable"
    puts Kernel.format("  %-34s %8.3f s  %s", "#{agent} #{count} prompts #{output_format}", elapsed, rss)
  end

  def measure_child(args, env)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rss_mb = nil
    status = nil
    if File.executable?("/usr/bin/time") && RUBY_PLATFORM.include?("darwin")
      error = nil
      Tempfile.create("agent-sessions-time") do |file|
        system(env, "/usr/bin/time", "-l", *args, out: File::NULL, err: file)
        status = $?
        file.rewind
        error = file.read
      end
      rss_mb = error[/^\s*(\d+)\s+maximum resident set size/, 1].to_f / (1024 * 1024)
      rss_mb = nil if rss_mb.zero?
      if !status.success? && error.include?("sysctl")
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        system(env, *args, out: File::NULL, err: File::NULL)
        status = $?
        rss_mb = nil
      end
    else
      system(env, *args, out: File::NULL, err: File::NULL)
      status = $?
    end
    [Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, rss_mb, status]
  end

end

PromptBenchmark.run
