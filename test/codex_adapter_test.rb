# frozen_string_literal: true

require_relative "test_helper"

class CodexAdapterTest < Minitest::Test
  include AdapterConformance

  def adapter_class = Agent::Sessions::Adapters::Codex

  # Real filename shape, verified 2026-08-05:
  # rollout-2026-03-28T18-00-42-019d352d-1d88-7ed3-b0cc-dfab5f37ecd9.jsonl
  # Line 1 is session_meta with payload.cwd.
  FIXTURE_UUID = "019d352d-1d88-7ed3-b0cc-dfab5f37ecd9"

  # The meta timestamp (06:16:25) and the filename timestamp (09:12:03)
  # deliberately disagree — no real file does this, but it is what gives
  # test_started_at_comes_from_the_filename_not_a_read its teeth: if
  # started_at_for ever fell back to reading the file, this fixture would
  # catch it by returning the wrong hour. Do not "fix" them to match.
  def build_fixture(home)
    meta = { type: "session_meta", timestamp: "2026-07-21T06:16:25.064Z",
             payload: { id: FIXTURE_UUID, cwd: "/Users/you/app", cli_version: "0.0.0" } }
    write(JSON.generate(meta), home, ".codex", "sessions", "2026", "07", "21",
          "rollout-2026-07-21T09-12-03-#{FIXTURE_UUID}.jsonl")
  end

  def expected_session_id = FIXTURE_UUID
  def expected_project_path = "/Users/you/app"

  # Opts into the shared filename-parsing conformance. Codex had bespoke versions
  # of both guards; the shared ones assert the same properties and are what every
  # filename-parsing adapter now inherits, so the local copies were removed rather
  # than kept in parallel. Month 13 is chosen because Time.new rejects it through a
  # different internal check than minute 60, which the local test also covered.
  def malformed_date_filename = "rollout-2026-13-21T09-12-03-#{FIXTURE_UUID}.jsonl"
  def unmatched_filename = "rollout-weird.jsonl"

  def expected_default_path(home) = File.join(home, ".codex", "sessions")

  def override_env = { "CODEX_HOME" => "/custom/codex" }
  def expected_override_path = "/custom/codex/sessions"

  # Order is part of the claim, not incidental: primary_layer is layers.first,
  # so a store declared ahead of :sessions would silently redirect enumeration.
  def test_declares_archived_history_and_index_as_optional_layers
    with_home do |_home, env|
      store = Agent::Sessions.locate(:codex, env: env)
      assert_equal %i[sessions archived history index], store.layers.map(&:kind)
      assert_equal :sessions, store.effective.kind
    end
  end

  def test_carries_the_history_config_warning
    with_home do |_home, env|
      store = Agent::Sessions.locate(:codex, env: env)
      assert(store.warnings.any? { |w| w.include?("history.jsonl") })
    end
  end

  def test_started_at_comes_from_the_filename_not_a_read
    with_home do |home, env|
      build_fixture(home)
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal Time.new(2026, 7, 21, 9, 12, 3), session.started_at
    end
  end

  # A sync tool's or backup's "(conflicted copy)" suffix must not be read as
  # part of the id: (.+) would swallow it greedily against \.jsonl\z, so the
  # uuid capture is pinned to its real shape (8-4-4-4-12 hex) instead. This
  # filename does not match FILENAME at all, so it falls back to the
  # basename, where the suffix stays visible rather than looking canonical.
  def test_conflicted_copy_suffix_does_not_get_absorbed_into_the_id
    with_home do |home, env|
      write("{}", home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-#{FIXTURE_UUID} (conflicted copy).jsonl")
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "rollout-2026-07-21T09-12-03-#{FIXTURE_UUID} (conflicted copy)", session.id
    end
  end

  # minute 60 passes FILENAME's \d{2} group (00-99) but raises ArgumentError
  # from Time.new ("min out of range") — proving the rescue in started_at_for
  # is not tuned to a single failure path. Month 13 ("mon out of range") is
  # the other internal check Time.new can raise from; it used to be looped
  # over here too, but is now covered by the shared conformance's
  # malformed_date_filename (pi's fixture uses month 13; see
  # test/support/adapter_conformance.rb) and dropped from this loop rather
  # than duplicated — the underlying mechanism belongs to Ruby, not to any
  # one adapter's data, so proving it once is enough.
  #
  # The assertion that matters is that the LISTING SURVIVES: build_session
  # deliberately lets a raising hook propagate and take the whole enumeration
  # down, on the theory that a raising hook is an adapter bug. A filename with
  # an out-of-range date is file data, not a bug, so started_at_for must
  # absorb it locally — one bad name among two good ones must still yield all
  # three sessions, not zero.
  def test_a_filename_with_an_out_of_range_date_does_not_take_down_the_whole_listing
    bad_filename = "rollout-2026-07-21T09-60-03-#{FIXTURE_UUID}.jsonl" # minute 60
    with_home do |home, env|
      write("{}", home, ".codex", "sessions", "2026", "07", "21", bad_filename)
      write("{}", home, ".codex", "sessions", "2026", "07", "22", "rollout-2026-07-22T09-12-03-#{FIXTURE_UUID}.jsonl")
      write("{}", home, ".codex", "sessions", "2026", "07", "23", "rollout-2026-07-23T09-12-03-#{FIXTURE_UUID}.jsonl")

      sessions = Agent::Sessions::Adapters::Codex.new(env: env).sessions.force
      assert_equal 3, sessions.size, "expected the listing to survive #{bad_filename.inspect}"

      # FILENAME still matches (its \d{2} groups accept the digits); only
      # Time.new rejects them. session_id_from is unaffected — it is
      # started_at_for specifically that must fall back to stat.birthtime.
      bad_session = sessions.find { |s| s.path.end_with?(bad_filename) }
      assert_optional_equal base_started_at(bad_session), bad_session.started_at,
                            "expected started_at_for's rescue to fall back to Base's answer"
    end
  end

  def test_fidelity_is_full
    assert_equal :full, Agent::Sessions::Adapters::Codex.fidelity_value
  end

  # Pins the cap rather than leaving it free to regress. Real data (360 files,
  # verified 2026-08-05) puts session_meta on line 1 in every case, so 3 is
  # slack, not a tight fit — this proves the slack is exactly 3, not 2 or 4.
  # Filler lines omit "payload" entirely so scan_jsonl_for_key's key-presence
  # check, not the predicate, is what advances the scan.
  def test_project_path_resolves_at_the_scan_cap_boundary
    with_home do |home, env|
      filler = Array.new(2) { JSON.generate({ type: "event_msg" }) }
      target = JSON.generate({ type: "session_meta", payload: { cwd: "/Users/you/app" } })
      write("#{(filler + [target]).join("\n")}\n", home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-00000000-0000-4000-8000-000000000001.jsonl")
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "/Users/you/app", session.project_path
    end
  end

  # session_meta on line 4 — one line past the cap — must not resolve. Paired
  # with the boundary test above, this is what actually pins 3 rather than
  # merely being consistent with it.
  def test_project_path_gives_up_one_line_past_the_scan_cap
    with_home do |home, env|
      filler = Array.new(3) { JSON.generate({ type: "event_msg" }) }
      target = JSON.generate({ type: "session_meta", payload: { cwd: "/Users/you/app" } })
      write("#{(filler + [target]).join("\n")}\n", home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-00000000-0000-4000-8000-000000000002.jsonl")
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_nil session.project_path
    end
  end

  # Real sessions on this machine (verified 2026-08-05) showed a later
  # turn_context record ALSO carrying a "payload" key whose value itself
  # carries "cwd" — a presence-only scan for "payload" would stop at whichever
  # of these comes first, which is only ever right by coincidence. The
  # predicate requires type == "session_meta" specifically, per design doc
  # 8.2: that is the one documented source of truth, not any record that
  # happens to shape its payload the same way.
  def test_project_path_ignores_a_payload_bearing_record_that_is_not_session_meta
    with_home do |home, env|
      content = "#{JSON.generate({ type: "turn_context", payload: { cwd: "/Users/you/decoy" } })}\n" \
                "#{JSON.generate({ type: "session_meta", payload: { cwd: "/Users/you/app" } })}\n"
      write(content, home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-00000000-0000-4000-8000-000000000003.jsonl")
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "/Users/you/app", session.project_path
    end
  end

  # A session_meta whose payload is malformed (not a Hash, or cwd not a
  # String) must not shadow a later, usable session_meta, and must not raise.
  def test_project_path_skips_a_malformed_session_meta_and_finds_a_usable_one
    with_home do |home, env|
      content = "#{JSON.generate({ type: "session_meta", payload: "not-a-hash" })}\n" \
                "#{JSON.generate({ type: "session_meta", payload: { cwd: 42 } })}\n" \
                "#{JSON.generate({ type: "session_meta", payload: { cwd: "/Users/you/app" } })}\n"
      write(content, home, ".codex", "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-00000000-0000-4000-8000-000000000004.jsonl")
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "/Users/you/app", session.project_path
    end
  end

  # Codex keeps a second, flat store of rollout files. Sweeping a real ~/.codex
  # on 2026-08-10 found one there, outside the sessions/*/*/*/ glob: an archived
  # session is still a session, and a session the gem does not report is this
  # gem's worst failure mode.
  def test_sessions_include_the_archived_store
    with_home do |home, env|
      build_fixture(home)
      write_archived(home, "00000000-0000-4000-8000-00000000dead")

      ids = Agent::Sessions::Adapters::Codex.new(env: env).sessions.force.map(&:id)
      assert_includes ids, "00000000-0000-4000-8000-00000000dead"
      assert_includes ids, FIXTURE_UUID
    end
  end

  def test_name_is_read_lazily_from_the_index_for_live_and_archived_sessions
    with_home do |home, env|
      build_fixture(home)
      uuid = "00000000-0000-4000-8000-00000000dead"
      write_archived(home, uuid)
      write(JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Live title" }) + "\n" \
            + JSON.generate({ "id" => uuid, "thread_name" => "Archived title" }) + "\n",
            home, ".codex", "session_index.jsonl")

      sessions = Agent::Sessions::Adapters::Codex.new(env: env).sessions.force
      assert_equal "Live title", sessions.find { |session| session.id == FIXTURE_UUID }.name
      assert_equal "Archived title", sessions.find { |session| session.id == uuid }.name
    end
  end

  def test_index_is_not_read_until_name_is_requested
    with_home do |home, env|
      build_fixture(home)
      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal FIXTURE_UUID, session.id
      assert_equal :jsonl, session.format
      refute_nil session.bytes
      refute_nil session.started_at
      refute_match(/Late title/, session.inspect)
      assert_equal "/Users/you/app", session.project_path
      write(JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Late title" }) + "\n",
            home, ".codex", "session_index.jsonl")

      assert_equal "Late title", session.name
    end
  end

  def test_name_index_follows_custom_codex_home
    with_home do |home, env|
      custom = File.join(home, "custom-codex")
      env = env.merge("CODEX_HOME" => custom)
      write("{}", custom, "sessions", "2026", "07", "21",
            "rollout-2026-07-21T09-12-03-#{FIXTURE_UUID}.jsonl")
      write(JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Custom title" }) + "\n",
            custom, "session_index.jsonl")

      assert_equal "Custom title", Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  def test_missing_unreadable_and_malformed_index_rows_are_ignored
    with_home do |home, env|
      build_fixture(home)
      index = File.join(home, ".codex", "session_index.jsonl")
      rows = ["null", "[]", JSON.generate({ "id" => FIXTURE_UUID }),
              JSON.generate({ "thread_name" => "No id" }),
              JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => 1 })]
      write(rows.join("\n") + "\n", index)
      assert_nil Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name

      FileUtils.rm_f(index)
      FileUtils.mkdir(index)
      assert_nil Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  def test_missing_index_is_an_empty_name_snapshot
    with_home do |home, env|
      build_fixture(home)

      assert_nil Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  def test_index_uses_last_usable_name_and_ignores_malformed_rows
    with_home do |home, env|
      build_fixture(home)
      rows = [
        "not json",
        JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "First" }),
        JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "   " }),
        JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Last" }),
        JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => 42 }),
        JSON.generate({ "id" => "", "thread_name" => "Wrong" }),
        JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "" })
      ]
      write(rows.join("\n") + "\n", home, ".codex", "session_index.jsonl")

      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "Last", session.name
    end
  end

  def test_oversized_index_line_discards_suffix_that_looks_like_a_valid_row
    with_home do |home, env|
      build_fixture(home)
      oversized = "x" * Agent::Sessions::Adapters::Enumeration::MAX_LINE_BYTES
      suffix = JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Suffix trap" })
      write(oversized + suffix + "\n", home, ".codex", "session_index.jsonl")

      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_nil session.name
    end
  end

  def test_oversized_index_line_recovers_after_multiple_chunks
    with_home do |home, env|
      build_fixture(home)
      oversized = "x" * (Agent::Sessions::Adapters::Enumeration::MAX_LINE_BYTES * 2)
      suffix = JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Suffix trap" })
      valid = JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "After" })
      write(oversized + suffix + "\n" + valid + "\n", home, ".codex", "session_index.jsonl")

      assert_equal "After", Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  def test_complete_eof_row_is_used_but_incomplete_trailing_row_is_ignored
    with_home do |home, env|
      build_fixture(home)
      valid = JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "At EOF" })
      write(valid, home, ".codex", "session_index.jsonl")
      assert_equal "At EOF", Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name

      write(valid + "\n{" , home, ".codex", "session_index.jsonl")
      assert_equal "At EOF", Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  def test_index_is_loaded_once_per_adapter_and_refreshes_for_a_new_instance
    with_home do |home, env|
      build_fixture(home)
      index = File.join(home, ".codex", "session_index.jsonl")
      write(JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "Before" }) + "\n", index)
      adapter = Agent::Sessions::Adapters::Codex.new(env: env)
      assert_equal "Before", adapter.sessions.first.name
      write(JSON.generate({ "id" => FIXTURE_UUID, "thread_name" => "After" }) + "\n", index)
      assert_equal "Before", adapter.sessions.first.name
      assert_equal "After", Agent::Sessions::Adapters::Codex.new(env: env).sessions.first.name
    end
  end

  # The archived files are named exactly like the live ones, so every filename
  # hook applies to them unchanged. Asserting the parsed id rather than the
  # basename is what proves that, since a fallback would return the whole name.
  def test_an_archived_session_parses_its_filename_like_a_live_one
    with_home do |home, env|
      write_archived(home, "00000000-0000-4000-8000-00000000beef")

      session = Agent::Sessions::Adapters::Codex.new(env: env).sessions.first
      assert_equal "00000000-0000-4000-8000-00000000beef", session.id
      assert_equal Time.new(2026, 7, 21, 9, 12, 3), session.started_at
    end
  end

  # Enumerating two stores must not force either of them. The conformance
  # suite pins the return type; this pins that taking one session does not
  # stat the rest, which is what a non-lazy concatenation would cost.
  def test_enumerating_two_stores_stays_lazy
    with_home do |home, env|
      build_fixture(home)
      write_archived(home, "00000000-0000-4000-8000-00000000cafe")

      sessions = Agent::Sessions::Adapters::Codex.new(env: env).sessions
      assert_instance_of Enumerator::Lazy, sessions
      assert_equal 1, sessions.first(1).size
    end
  end

  # Absent is the normal state: most machines have never archived anything.
  # Drift, not failure — the same judgement the other optional stores make.
  def test_a_missing_archived_store_reports_drift_not_failure
    with_home do |home, env|
      build_fixture(home)

      check = Agent::Sessions.verify(:codex, env: env).find { |c| c.claim.include?("archived") }
      refute_nil check, "expected verify to report the archived store"
      assert_equal :drift, check.status
    end
  end

  private

  # Flat, unlike sessions/YYYY/MM/DD/ — verified against a real
  # ~/.codex/archived_sessions on 2026-08-10, which held its rollout file
  # directly in the directory.
  def write_archived(home, uuid)
    meta = { type: "session_meta", timestamp: "2026-07-21T06:16:25.064Z",
             payload: { id: uuid, cwd: "/Users/you/archived", cli_version: "0.0.0" } }
    write(JSON.generate(meta), home, ".codex", "archived_sessions",
          "rollout-2026-07-21T09-12-03-#{uuid}.jsonl")
  end
end
