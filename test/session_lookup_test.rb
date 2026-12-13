# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"

# Finding sessions by time window, id, prefix and path, and the read options
# every agent accepts. Codex rollout files keep the fixtures small: their
# filename carries the id, and mtime is the updated_at the window filters on.
class SessionLookupTest < Minitest::Test
  include FixtureHelpers

  FIRST = "aaaaaaaa-1111-4000-8000-000000000001"
  SECOND = "aaaaaaaa-2222-4000-8000-000000000002"
  OTHER = "bbbbbbbb-3333-4000-8000-000000000003"

  MONDAY = Time.utc(2026, 11, 30)
  NEXT_MONDAY = Time.utc(2026, 12, 7)

  def test_until_excludes_sessions_updated_at_or_after_the_bound
    with_codex_store(FIRST => MONDAY + 3600, SECOND => NEXT_MONDAY, OTHER => NEXT_MONDAY + 3600) do |env|
      ids = Agent::Sessions.sessions(:codex, env: env, since: MONDAY, until: NEXT_MONDAY).map(&:id).to_a
      assert_equal [FIRST], ids
    end
  end

  def test_back_to_back_windows_count_a_session_once
    with_codex_store(FIRST => NEXT_MONDAY) do |env|
      this_week = Agent::Sessions.sessions(:codex, env: env, since: MONDAY, until: NEXT_MONDAY).to_a
      next_week = Agent::Sessions.sessions(:codex, env: env, since: NEXT_MONDAY, until: NEXT_MONDAY + 7 * 86_400).to_a
      assert_equal [0, 1], [this_week.size, next_week.size]
    end
  end

  def test_until_alone_and_neither_bound_stay_lazy
    with_codex_store(FIRST => MONDAY) do |env|
      assert_kind_of Enumerator::Lazy, Agent::Sessions.sessions(:codex, env: env, until: NEXT_MONDAY)
      assert_equal 1, Agent::Sessions.sessions(:codex, env: env).to_a.size
    end
  end

  def test_find_by_exact_id
    with_codex_store(FIRST => MONDAY, SECOND => MONDAY) do |env|
      assert_equal FIRST, Agent::Sessions.find(:codex, FIRST, env: env).id
    end
  end

  def test_find_by_exact_id_builds_only_matching_codex_session
    with_codex_store(FIRST => MONDAY, SECOND => MONDAY, OTHER => MONDAY) do |env, paths|
      built_paths = record_jsonl_stats do
        assert_equal FIRST, Agent::Sessions.find(:codex, FIRST, env: env).id
      end

      assert_equal [paths.fetch(FIRST)], built_paths
    end
  end

  def test_find_by_exact_id_builds_only_matching_claude_session
    with_home do |home, env|
      paths = [FIRST, SECOND].to_h do |id|
        [id, write("", home, ".claude", "projects", "-project", "#{id}.jsonl")]
      end
      built_paths = record_jsonl_stats do
        assert_equal FIRST, Agent::Sessions.find(:claude, FIRST, env: env).id
      end

      assert_equal [paths.fetch(FIRST)], built_paths
    end
  end

  def test_find_exact_id_includes_archived_sessions_and_reports_duplicates
    with_codex_store(FIRST => MONDAY) do |env, paths, home|
      archived = write("", home, ".codex", "archived_sessions",
                        "rollout-2026-12-01T10-00-00-#{FIRST}.jsonl")

      error = assert_raises(Agent::Sessions::AmbiguousSession) do
        Agent::Sessions.find(:codex, FIRST, env: env)
      end
      assert_equal [paths.fetch(FIRST), archived].sort, error.candidates.map(&:path).sort
    end
  end

  def test_find_by_unique_prefix
    with_codex_store(FIRST => MONDAY, OTHER => MONDAY) do |env|
      assert_equal OTHER, Agent::Sessions.find(:codex, "bbbbbbbb", env: env).id
    end
  end

  def test_find_raises_with_every_candidate_when_a_prefix_is_ambiguous
    with_codex_store(FIRST => MONDAY, SECOND => MONDAY) do |env|
      error = assert_raises(Agent::Sessions::AmbiguousSession) { Agent::Sessions.find(:codex, "aaaaaaaa", env: env) }
      assert_equal [FIRST, SECOND], error.candidates.map(&:id).sort
      assert_includes error.message, "2 codex sessions match"
      assert_kind_of Agent::Sessions::Error, error
    end
  end

  def test_find_rejects_a_prefix_shorter_than_eight_characters
    with_codex_store(FIRST => MONDAY) do |env|
      assert_raises(ArgumentError) { Agent::Sessions.find(:codex, "aaaa", env: env) }
    end
  end

  def test_find_returns_nil_when_nothing_matches
    with_codex_store(FIRST => MONDAY) do |env|
      assert_nil Agent::Sessions.find(:codex, "cccccccc", env: env)
    end
  end

  def test_find_by_path
    with_codex_store(FIRST => MONDAY, SECOND => MONDAY) do |env, paths|
      assert_equal SECOND, Agent::Sessions.find(:codex, paths.fetch(SECOND), env: env).id
    end
  end

  def test_find_by_a_path_outside_the_store_is_nil
    with_codex_store(FIRST => MONDAY) do |env|
      assert_nil Agent::Sessions.find(:codex, "/nowhere/rollout.jsonl", env: env)
    end
  end

  def test_read_still_raises_for_an_option_no_reader_takes
    with_codex_store(FIRST => MONDAY) do |env|
      session = Agent::Sessions.sessions(:codex, env: env).first
      assert_raises(ArgumentError) { Agent::Sessions.read(session, resolve_spils: false) }
    end
  end

  def test_read_options_per_agent
    assert_equal %i[include_events], Agent::Sessions.read_options(:codex)
    assert_raises(Agent::Sessions::UnsupportedFormat) { Agent::Sessions.read_options(:cursor) }
  end

  private

  def with_codex_store(updated_at_by_id)
    with_home do |home, env|
      paths = updated_at_by_id.to_h do |id, mtime|
        path = write("", home, ".codex", "sessions", "2026", "11", "30", "rollout-2026-11-30T09-00-00-#{id}.jsonl")
        File.utime(mtime, mtime, path)
        [id, path]
      end
      yield env, paths, home
    end
  end

  def record_jsonl_stats
    original_stat = File.method(:stat)
    paths = []
    File.stub(:stat, lambda { |path, *args|
      paths << path if path.end_with?(".jsonl")
      original_stat.call(path, *args)
    }) do
      yield
    end
    paths
  end
end
