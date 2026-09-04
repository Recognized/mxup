#!/usr/bin/env ruby
# frozen_string_literal: true

# Integration tests that drive a real tmux server.
#
# Design principles (learned the hard way from the flaky first iteration):
#
#   1. Each test gets its own uniquely named session. Nothing is shared
#      between tests, so parallelism and order-dependence are impossible.
#
#   2. No `sleep N` as a synchronization primitive — it's always a race.
#      Use `wait_until { ... }` with a generous deadline, which returns as
#      soon as the condition becomes true.
#
#   3. Teardown is bullet-proof: it always kills the session and always
#      removes the per-session launcher directory, even on assertion failure.
#
#   4. Tests are grouped into focused Minitest classes (one per command /
#      feature) for readable output.

require_relative 'test_helper'
require 'securerandom'

# ---------------------------------------------------------------------------
# Dedicated tmux server for the test suite
# ---------------------------------------------------------------------------
# The user's personal tmux config may set `default-shell` to an interactive
# shell whose rc files take seconds to load (zsh, oh-my-zsh, etc.). That
# makes send-keys racy and tests excruciatingly slow.
#
# Running tests on a private tmux server lets us:
#   * pick a fast, rc-free default-shell (/bin/bash works on most dev boxes)
#   * kill the whole server on teardown, so no session, pane or zombie
#     process can leak past the test run
#   * stay completely out of the user's attached tmux session
#
# The private server is selected via TMUX_TMPDIR — tmux uses it as the socket
# dir — which is transparently inherited by every subprocess we shell out to.

# Speed knobs for tests. The production defaults (1s between Ctrl-C rounds,
# 1s between interrupt rounds in graceful stop) are sensible for humans but
# murder our test runtime — 5-6 restarts * 2s = 10-12s wasted waiting for
# cosmetic prompt redraws. Shorten aggressively for tests; the reduced pause
# is still longer than the send-keys -> prompt round-trip on this machine.
Mxup::Runner.interrupt_delay     = 0.05
Mxup::GracefulStop.round_interval = 0.1

unless ENV['MXUP_SHARE_TMUX_SERVER']
  # CRITICAL: unset TMUX before doing anything. When tests run from inside a
  # tmux pane, TMUX points at the user's real server socket — and commands
  # like `tmux kill-server` honour it over TMUX_TMPDIR, which would murder
  # the user's workspace.
  ENV.delete('TMUX')
  ENV.delete('TMUX_PANE')

  # Use a short path: macOS limits unix socket paths to ~104 bytes, and the
  # default tmpdir (/var/folders/...) already eats most of that.
  ENV['TMUX_TMPDIR'] = Dir.mktmpdir('mxup-', '/tmp')

  # Configure the private server via a preload file. Empty tmux servers
  # exit the moment the first command returns, so setting options with
  # `set-option -g` AFTER `start-server` is a race we lose every time.
  # `-f <config>` is loaded when the server spins up, so the options are
  # live before any session is created.
  tmux_conf = File.join(ENV['TMUX_TMPDIR'], 'tmux.conf')
  File.write(tmux_conf, <<~CONF)
    # /bin/bash on this machine has no .bashrc so login is <5ms. /bin/zsh's
    # interactive init can take 45+ seconds which makes send-keys racy.
    set -g default-shell /bin/bash

    # Without an attached client, window size defaults to whatever the
    # daemon feels like — 80x24 is fine, but subsequent split-pane calls
    # inside main-vertical layouts can end up as narrow as 1 column. Pin a
    # generous size so launcher-script paths never wrap into oblivion.
    set -g default-size 200x50

    # Keep status off; no client will see it anyway, and it steals a line.
    set -g status off
  CONF

  # Spin the server up with `-f <config>` so our options are live before
  # any test session is created. A holder session is required because an
  # empty tmux server exits the instant its last session closes.
  system("tmux -f #{tmux_conf} new-session -d -s __holder -x 200 -y 50 'sleep 86400' 2>/dev/null")

  Minitest.after_run do
    system('tmux kill-server 2>/dev/null')
    FileUtils.rm_rf(ENV['TMUX_TMPDIR']) if ENV['TMUX_TMPDIR']
  end
end

# ---------------------------------------------------------------------------
# Shared integration helpers
# ---------------------------------------------------------------------------

module IntegrationHelpers
  include TestHelpers::TmpDir

  SESSION_PREFIX = 'mxup-it'

  def setup
    super
    @session = "#{SESSION_PREFIX}-#{SecureRandom.hex(4)}"
  end

  def teardown
    kill_session(@session)
    cleanup_runtime_for(@session)
    super
  end

  # ---- session / runtime ---------------------------------------------------

  attr_reader :session

  def kill_session(name)
    system("tmux kill-session -t #{name} 2>/dev/null")
  end

  def cleanup_runtime_for(name)
    dir = File.join(Mxup::RUNTIME_DIR, name)
    FileUtils.rm_rf(dir) if Dir.exist?(dir)
  end

  # ---- config + runner construction ---------------------------------------

  # Write a YAML config that always uses the per-test session name and
  # return a ready-to-use [config, runner] pair. The YAML should omit the
  # top-level `session:` line; we prepend it automatically.
  #
  # `pin_version: false` leaves out `mxup_version` so the config is read as the
  # pre-1.0 format, the way a config written for 0.3.1 still is.
  def make_runner(yaml, dry_run: false, layout: nil, profiles: nil, pin_version: true)
    body   = "session: #{@session}\n#{yaml}"
    path   = write_yaml(body, pin_version: pin_version)
    config = nil
    # Format 0 configs with profiles print a deprecation notice to stderr.
    capture_io { config = Mxup::Config.new(path, profiles: profiles) }
    [config, Mxup::Runner.new(config, dry_run: dry_run, layout: layout)]
  end

  # Convenience: returns the runner only, for tests that don't need the
  # config object directly.
  def runner_for(yaml, **opts)
    make_runner(yaml, **opts).last
  end

  # ---- tmux queries -------------------------------------------------------

  def window_names
    return [] unless Mxup::Tmux.has_session?(@session)
    Mxup::Tmux.list_windows(@session).sort_by { |w| w[:index] }.map { |w| w[:name] }
  end

  def panes_in(window_name)
    Mxup::Tmux.list_panes(@session)
      .select { |p| p[:name] == window_name }
      .sort_by { |p| p[:pane_index] }
  end

  def pane_fg(window_name, pane_index: 0)
    panes_in(window_name).find { |p| p[:pane_index] == pane_index }&.dig(:fg_cmd)
  end

  # ---- polling ------------------------------------------------------------

  # Poll a block for up to `timeout` seconds, returning the block's value as
  # soon as it becomes truthy, or raising with `message` on timeout.
  # Leave `message: nil` to return nil on timeout instead of raising.
  #
  # 0.05s interval keeps lock contention on the tmux server negligible
  # (list-panes is cheap) while making happy-path waits resolve in
  # ~1-2 polls instead of ~3-5. Timeout 5s is generous: on a healthy box
  # the expected condition lands in <500ms; longer waits almost always
  # signal a real failure, and returning sooner produces faster CI signal.
  def wait_until(timeout: 5, interval: 0.05, message: nil)
    deadline = Time.now + timeout
    loop do
      result = yield
      return result if result
      break if Time.now > deadline
      sleep interval
    end
    if message
      raise Minitest::Assertion,
            "Timed out after #{timeout}s waiting: #{message} " \
            "(panes: #{safe_pane_snapshot.inspect})"
    end
    nil
  end

  def wait_for_fg(window, expected, pane_index: 0, timeout: 5)
    wait_until(timeout: timeout,
               message: "pane #{window}.#{pane_index} fg == #{expected.inspect}") do
      pane_fg(window, pane_index: pane_index) == expected
    end
  end

  # Snapshot of panes for error diagnostics; swallow tmux errors so we can
  # always produce *some* output even if the session has vanished.
  def safe_pane_snapshot
    return [] unless Mxup::Tmux.has_session?(@session)
    Mxup::Tmux.list_panes(@session).map do |p|
      target = "#{p[:name]}.#{p[:pane_index]}"
      content = Mxup::Tmux.capture_pane(@session, target)
      { w: p[:name], i: p[:pane_index], fg: p[:fg_cmd],
        bytes: content.bytesize,
        dump: content.lines.last(8).map(&:rstrip).reject(&:empty?) }
    end
  rescue StandardError
    []
  end

  # ---- command shortcuts --------------------------------------------------

  # Run `runner.up` while swallowing the informational output. Returns the
  # captured [out, err] pair for tests that want to inspect it.
  def up!(runner)
    capture_io { runner.up }
  end

  def down!(runner)
    capture_io { runner.down }
  end

  def status!(runner, lines: 5)
    capture_io { runner.status(lines: lines) }
  end

  # exec terminates via exit(rc); wrap so callers get [out, err, status].
  def exec!(runner, *args, **kwargs)
    status = nil
    out, err = capture_io do
      begin
        runner.exec(*args, **kwargs)
      rescue SystemExit => e
        status = e.status
      end
    end
    [out, err, status]
  end
end

# ===========================================================================
# Fresh start — `mxup up` with no pre-existing session
# ===========================================================================

class FreshStartTest < Minitest::Test
  include IntegrationHelpers

  def test_creates_session_with_windows_and_starts_commands
    _, runner = make_runner(<<~YAML)
      windows:
        alpha: { root: /tmp, command: sleep 600 }
        beta:  { root: /tmp, command: sleep 600 }
    YAML

    out, = up!(runner)

    assert Mxup::Tmux.has_session?(session), 'session should exist'
    assert_equal %w[alpha beta], window_names
    assert_includes out, 'alpha: created'
    assert_includes out, 'beta: created'

    wait_for_fg('alpha', 'sleep')
    assert_equal 'sleep', pane_fg('alpha')
  end

  def test_windows_are_reordered_to_match_config
    runner = runner_for(<<~YAML)
      windows:
        first:  { root: /tmp, command: sleep 600 }
        second: { root: /tmp, command: sleep 600 }
        third:  { root: /tmp, command: sleep 600 }
    YAML

    # Create in *reverse* order out-of-band to simulate a drifted session.
    Mxup::Tmux.new_session(session, 'third', '/tmp')
    Mxup::Tmux.send_keys(session, 'third', 'sleep 600')
    Mxup::Tmux.new_window(session, 'second', '/tmp')
    Mxup::Tmux.send_keys(session, 'second', 'sleep 600')
    Mxup::Tmux.new_window(session, 'first', '/tmp')
    Mxup::Tmux.send_keys(session, 'first', 'sleep 600')

    up!(runner)
    assert_equal %w[first second third], window_names
  end
end

# ===========================================================================
# Reconciliation — `mxup up` against an existing session
# ===========================================================================

class ReconcileTest < Minitest::Test
  include IntegrationHelpers

  CONFIG = <<~YAML
    windows:
      w: { root: /tmp, command: sleep 600 }
  YAML

  def test_healthy_window_is_reported_as_running
    runner = runner_for(CONFIG)
    up!(runner)
    wait_for_fg('w', 'sleep')

    out, = up!(runner)
    assert_includes out, 'w: running (sleep) — ok'
  end

  def test_idle_window_is_restarted
    runner = runner_for(CONFIG)
    up!(runner)
    wait_for_fg('w', 'sleep')

    Mxup::Tmux.send_interrupt(session, 'w')
    wait_until(message: 'sleep pid to exit') { pane_fg('w') != 'sleep' }

    out, = up!(runner)
    assert_includes out, 'w: restarted (was idle)'
  end

  def test_missing_window_is_created
    runner = runner_for(<<~YAML)
      windows:
        keep:    { root: /tmp, command: sleep 600 }
        new_one: { root: /tmp, command: sleep 600 }
    YAML

    Mxup::Tmux.new_session(session, 'keep', '/tmp')
    Mxup::Tmux.send_keys(session, 'keep', 'sleep 600')

    out, = up!(runner)
    assert_includes out,  'new_one: created (was missing)'
    assert_includes window_names, 'new_one'
  end

  def test_extra_window_is_removed
    runner = runner_for(<<~YAML)
      windows:
        keep: { root: /tmp, command: sleep 600 }
    YAML

    Mxup::Tmux.new_session(session, 'keep', '/tmp')
    Mxup::Tmux.send_keys(session, 'keep', 'sleep 600')
    Mxup::Tmux.new_window(session, 'rogue', '/tmp')

    _, err = up!(runner)
    assert_includes err,  'rogue: not in config — removing'
    refute_includes window_names, 'rogue'
  end

  def test_idle_pane_in_group_is_restarted_without_touching_siblings
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML

    up!(runner)
    wait_for_fg('main', 'sleep', pane_index: 0)
    wait_for_fg('main', 'sleep', pane_index: 1)

    Mxup::Tmux.send_interrupt(session, Mxup::Tmux.pane_target('main', 0))
    wait_until(message: 'pane a to become idle') { pane_fg('main', pane_index: 0) != 'sleep' }

    out, = up!(runner)
    assert_includes out, 'a: restarted (was idle)'
    assert_includes out, 'b: running (sleep)'
  end
end

# ===========================================================================
# Down — session teardown
# ===========================================================================

class DownTest < Minitest::Test
  include IntegrationHelpers

  CONFIG = <<~YAML
    windows:
      w: { root: /tmp, command: sleep 600 }
  YAML

  def test_kills_session
    runner = runner_for(CONFIG)
    up!(runner)
    assert Mxup::Tmux.has_session?(session)

    down!(runner)
    refute Mxup::Tmux.has_session?(session)
  end

  def test_announces_graceful_stop
    runner = runner_for(CONFIG)
    up!(runner)
    wait_for_fg('w', 'sleep')

    out, = down!(runner)
    assert_includes out, 'Stopping session'
    refute Mxup::Tmux.has_session?(session)
  end

  # test_noop_when_no_session_running: migrated to unit_test.rb (RunnerDownTest)
end

# ===========================================================================
# Restart — selective / bulk window restart
# ===========================================================================

class RestartTest < Minitest::Test
  include IntegrationHelpers

  MULTI = <<~YAML
    windows:
      a: { root: /tmp, command: sleep 600 }
      b: { root: /tmp, command: sleep 600 }
      c: { root: /tmp, command: sleep 600 }
  YAML

  def test_restart_single_window_touches_only_that_window
    runner = runner_for(MULTI)
    up!(runner)
    wait_for_fg('a', 'sleep')
    wait_for_fg('b', 'sleep')

    out, = capture_io { runner.restart(['a']) }
    assert_includes out, 'a: restarted'
    refute_includes out, 'b:'
    refute_includes out, 'c:'
  end

  def test_restart_multiple_windows_via_comma_list
    runner = runner_for(MULTI)
    up!(runner)
    wait_for_fg('a', 'sleep')

    out, = capture_io { runner.restart(['a,c']) }
    assert_includes out, 'a: restarted'
    assert_includes out, 'c: restarted'
    refute_includes out, 'b:'
  end

  def test_restart_with_empty_arg_list_restarts_all
    runner = runner_for(MULTI)
    up!(runner)
    wait_for_fg('a', 'sleep')

    out, = capture_io { runner.restart([]) }
    assert_includes out, 'a: restarted'
    assert_includes out, 'b: restarted'
    assert_includes out, 'c: restarted'
  end

  def test_restart_targets_pane_in_group
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML

    up!(runner)
    wait_for_fg('main', 'sleep', pane_index: 0)
    wait_for_fg('main', 'sleep', pane_index: 1)

    out, = capture_io { runner.restart(['a']) }
    assert_includes out, 'a: restarted'
    refute_includes out, 'b:'
  end
end

# ===========================================================================
# Dry run — no tmux mutations
# ===========================================================================

class DryRunTest < Minitest::Test
  include IntegrationHelpers

  def test_up_does_not_create_session
    runner = runner_for(<<~YAML, dry_run: true)
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML

    out, = up!(runner)
    refute Mxup::Tmux.has_session?(session)
    assert_includes out, '[dry-run]'
  end

  def test_up_on_drifted_session_does_not_modify
    runner = runner_for(<<~YAML, dry_run: true)
      windows:
        keep: { root: /tmp, command: sleep 600 }
    YAML

    Mxup::Tmux.new_session(session, 'keep', '/tmp')
    Mxup::Tmux.send_keys(session, 'keep', 'sleep 600')
    Mxup::Tmux.new_window(session, 'extra', '/tmp')

    up!(runner)
    assert_includes window_names, 'extra',
                    'extra window should survive a dry-run reconcile'
  end

  def test_exec_does_not_block_on_wait_marker
    # Need a real session so exec passes the "is running" gate; the dry-run
    # is on a *second* runner against the same session. If exec weren't
    # dry-run-aware, it would block forever waiting for the marker.
    real  = runner_for(<<~YAML)
      windows:
        scratch: { root: /tmp }
    YAML
    up!(real)

    dry = runner_for(<<~YAML, dry_run: true)
      windows:
        scratch: { root: /tmp }
    YAML
    out, = capture_io { dry.exec('scratch', 'sleep 30') }
    assert_includes out, '[dry-run]'
  end
end

# ===========================================================================
# Status — rendering
# ===========================================================================

# Only one status test needs a live tmux session: it verifies that status
# correctly threads through end-to-end on a real server. All other status
# assertions (MISSING/EXTRA/group layout/target lines/scrollback filtering)
# are pure rendering and live in StatusViewTest under unit_test.rb.
class StatusTest < Minitest::Test
  include IntegrationHelpers

  def test_renders_live_session_with_running_command
    runner = runner_for(<<~YAML)
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML
    up!(runner)
    wait_for_fg('w', 'sleep')

    out, = status!(runner)
    assert_includes out, "SESSION: #{session}"
    assert_includes out, '[0] w'
    assert_includes out, 'sleep'
  end
end

# ===========================================================================
# Layouts — up/reconcile with pane groups
# ===========================================================================

class LayoutUpTest < Minitest::Test
  include IntegrationHelpers

  def test_up_creates_pane_group_and_hides_source_windows
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
        c: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML
    up!(runner)

    names = window_names
    assert_includes names, 'main'
    assert_includes names, 'c'
    refute_includes names, 'a'
    refute_includes names, 'b'
    assert_equal 2, Mxup::Tmux.pane_count(session, 'main')
  end

  def test_up_sets_pane_titles_inside_group
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML
    up!(runner)

    panes = panes_in('main')
    assert_equal 'a', panes[0][:title]
    assert_equal 'b', panes[1][:title]
  end

  def test_three_pane_group_has_correct_titles_roots_and_commands
    # Each window has a distinct root so we can verify pane cwds match.
    dirs = 3.times.map { Dir.mktmpdir('mxup-pane-') }
    a, b, c = dirs

    runner = runner_for(<<~YAML)
      windows:
        a: { root: #{a}, command: sleep 600 }
        b: { root: #{b}, command: sleep 600 }
        c: { root: #{c}, command: sleep 600 }
      layouts:
        full:
          grp: { panes: [a, b, c], split: main-vertical }
    YAML
    up!(runner)

    # Wait for all three sleep commands to become the foreground process —
    # this is the very thing the old test flaked on.
    3.times { |i| wait_for_fg('grp', 'sleep', pane_index: i) }

    panes = panes_in('grp')
    assert_equal 3, panes.size

    %w[a b c].each_with_index do |title, i|
      assert_equal title, panes[i][:title]
      assert_equal File.realpath(dirs[i]), File.realpath(panes[i][:cwd])
      assert_equal 'sleep', panes[i][:fg_cmd]
    end
  ensure
    FileUtils.rm_rf(dirs) if dirs
  end

  def test_active_layout_is_stored_in_tmux_environment
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a] }
    YAML
    up!(runner)

    assert_equal 'full', Mxup::Tmux.show_environment(session, 'MXUP_LAYOUT')
  end

  def test_layout_override_picks_alternate_layout
    runner = runner_for(<<~YAML, layout: 'flat')
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
      layouts:
        grouped:
          main: { panes: [a, b] }
        flat: {}
    YAML
    up!(runner)

    names = window_names
    assert_includes names, 'a'
    assert_includes names, 'b'
    refute_includes names, 'main'
  end
end

# ===========================================================================
# Layout switching — preserve PIDs across regroupings
# ===========================================================================

class LayoutSwitchTest < Minitest::Test
  include IntegrationHelpers

  def test_switching_preserves_pane_pids
    config, grouped = make_runner(<<~YAML, layout: 'grouped')
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
        c: { root: /tmp, command: sleep 600 }
      layouts:
        grouped:
          main: { panes: [a, b], split: even-horizontal }
        flat: {}
    YAML
    up!(grouped)
    wait_for_fg('main', 'sleep', pane_index: 0)
    wait_for_fg('main', 'sleep', pane_index: 1)
    wait_for_fg('c',    'sleep')

    pids_before = Mxup::Tmux.list_panes(session).map { |p| p[:pid] }.sort

    flat = Mxup::Runner.new(config, layout: 'flat')
    capture_io { flat.switch_layout('flat') }

    pids_after = Mxup::Tmux.list_panes(session).map { |p| p[:pid] }.sort
    assert_equal pids_before, pids_after, 'PIDs should survive layout switch'
    assert_equal %w[a b c].sort, window_names.sort
  end

  def test_switching_from_flat_to_grouped_regroups_panes
    config, flat = make_runner(<<~YAML, layout: 'flat')
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
        c: { root: /tmp, command: sleep 600 }
      layouts:
        flat: {}
        compact:
          all: { panes: [a, b, c], split: tiled }
    YAML
    up!(flat)
    3.times { |i| wait_for_fg(%w[a b c][i], 'sleep') }

    compact = Mxup::Runner.new(config, layout: 'compact')
    capture_io { compact.switch_layout('compact') }

    assert_includes window_names, 'all'
    assert_equal 3, Mxup::Tmux.pane_count(session, 'all')
  end

  # test_switching_to_active_layout_is_a_noop:     moved to LayoutManagerShowTest (unit)
  # test_show_layouts_prints_all_layouts_with_groups: moved to LayoutManagerShowTest (unit)

  def test_windows_follow_layout_declaration_order
    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
        c: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML
    up!(runner)

    assert_equal %w[main c], window_names
  end
end

# Target resolution (`mxup target`) is pure string-formatting over tmux
# state; all five tests now live in unit_test.rb (RunnerTargetTest) with
# stubbed Tmux methods.

# ===========================================================================
# Exec — run command in target pane with capture
# ===========================================================================

class ExecTest < Minitest::Test
  include IntegrationHelpers

  def with_scratch_session
    runner = runner_for(<<~YAML)
      windows:
        scratch: { root: /tmp }
    YAML
    up!(runner)
    # Scratch window has no command; ensure the shell is ready to accept input.
    wait_until(message: 'scratch shell to be idle') do
      fg = pane_fg('scratch')
      Mxup::SHELLS.include?(fg)
    end
    runner
  end

  def test_runs_command_and_captures_stdout
    runner = with_scratch_session

    out, _err, status = exec!(runner, 'scratch', 'echo mxup-exec-marker-xyz')
    assert_equal 0, status
    assert_includes out, 'mxup-exec-marker-xyz'
  end

  def test_propagates_non_zero_exit_code
    runner = with_scratch_session

    _out, _err, status = exec!(runner, 'scratch', 'exit 7')
    assert_equal 7, status
  end

  def test_accepts_session_prefixed_target
    runner = with_scratch_session

    out, _err, status = exec!(runner, "#{session}:scratch", 'echo via-prefixed-target')
    assert_equal 0, status
    assert_includes out, 'via-prefixed-target'
  end

  def test_rejects_mismatched_session_prefix
    runner = with_scratch_session

    assert_raises(SystemExit) do
      capture_io { runner.exec('other-session:scratch', 'echo nope') }
    end
  end

  def test_resolves_logical_name_inside_pane_group
    runner = runner_for(<<~YAML)
      windows:
        alpha: { root: /tmp }
        beta:  { root: /tmp }
      layouts:
        full:
          grp: { panes: [alpha, beta], split: even-horizontal }
    YAML
    up!(runner)
    wait_until(message: 'beta shell to be idle') do
      Mxup::SHELLS.include?(pane_fg('grp', pane_index: 1))
    end

    out, _err, status = exec!(runner, 'beta', 'echo output-from-beta-pane')
    assert_equal 0, status
    assert_includes out, 'output-from-beta-pane'
  end

  def test_rejects_busy_pane_without_force
    runner = runner_for(<<~YAML)
      windows:
        busy: { root: /tmp, command: sleep 600 }
    YAML
    up!(runner)
    wait_for_fg('busy', 'sleep')

    assert_raises(SystemExit) do
      capture_io { runner.exec('busy', 'echo should-not-run') }
    end
  end

  def test_times_out_long_running_commands
    runner = with_scratch_session

    _out, _err, status = exec!(runner, 'scratch', 'sleep 30', timeout: 1)
    assert_equal 124, status
  end
end

# ===========================================================================
# Profiles — additively selected stack slices under one session name
# ===========================================================================

class ProfilesTest < Minitest::Test
  include IntegrationHelpers

  PROFILED_YAML = <<~YAML.freeze
    windows:
      w:
        root: /tmp
        command: sleep 600
    profiles:
      local:
        windows:
          w: { env: { MODE: local } }
      staging:
        windows:
          w: { env: { MODE: staging } }
  YAML

  # Three independent slices of one stack, the case multi-select exists for.
  SLICED_YAML = <<~YAML.freeze
    windows:
      api:    { root: /tmp, command: sleep 600 }
      web:    { root: /tmp, command: sleep 600 }
      db:     { root: /tmp, command: sleep 600 }
    profiles:
      backend:  { windows: { api: {} } }
      frontend: { windows: { web: {} } }
      data:     { windows: { db:  {} } }
  YAML

  def test_active_profile_is_stored_in_tmux_environment
    _, runner = make_runner(PROFILED_YAML, profiles: 'local')
    up!(runner)

    assert_equal 'local', Mxup::Tmux.show_environment(session, 'MXUP_PROFILE')
  end

  def test_selection_of_several_profiles_is_stored_in_tmux_environment
    _, runner = make_runner(SLICED_YAML, profiles: %w[backend frontend])
    up!(runner)

    assert_equal 'backend,frontend',
                 Mxup::Tmux.show_environment(session, 'MXUP_PROFILE')
  end

  def test_status_header_surfaces_the_active_profile
    _, runner = make_runner(PROFILED_YAML, profiles: 'staging')
    up!(runner)
    wait_for_fg('w', 'sleep')

    out, = status!(runner)
    assert_includes out, 'profile: staging'
  end

  def test_status_header_pluralises_a_multi_profile_selection
    _, runner = make_runner(SLICED_YAML, profiles: %w[backend data])
    up!(runner)
    wait_for_fg('api', 'sleep')
    wait_for_fg('db',  'sleep')

    out, = status!(runner)
    assert_includes out, 'profiles: backend,data'
  end

  def test_selecting_several_profiles_starts_the_union_of_their_windows
    _, runner = make_runner(SLICED_YAML, profiles: %w[backend frontend])
    up!(runner)
    wait_for_fg('api', 'sleep')
    wait_for_fg('web', 'sleep')

    assert_equal %w[api web].sort, window_names.sort,
                 "'db' belongs to no selected profile and must not start"
  end

  def test_switching_profile_tears_down_previous_and_brings_up_new
    _, local = make_runner(PROFILED_YAML, profiles: 'local')
    up!(local)
    wait_for_fg('w', 'sleep')
    pid_local = Mxup::Tmux.list_panes(session).first[:pid]

    _, staging = make_runner(PROFILED_YAML, profiles: 'staging')
    out, = up!(staging)

    assert_includes out, "Switching profile: 'local' -> 'staging'"
    assert_equal 'staging', Mxup::Tmux.show_environment(session, 'MXUP_PROFILE')

    wait_for_fg('w', 'sleep')
    pid_staging = Mxup::Tmux.list_panes(session).first[:pid]
    refute_equal pid_local, pid_staging,
                 'profile switch should have created a new pane process'
  end

  def test_adding_a_profile_to_the_live_selection_tears_down_and_rebuilds
    _, backend = make_runner(SLICED_YAML, profiles: 'backend')
    up!(backend)
    wait_for_fg('api', 'sleep')

    _, both = make_runner(SLICED_YAML, profiles: %w[backend frontend])
    out, = up!(both)

    assert_includes out, "Switching profile: 'backend' -> 'backend,frontend'"
    wait_for_fg('api', 'sleep')
    wait_for_fg('web', 'sleep')
    assert_equal %w[api web].sort, window_names.sort
  end

  def test_re_upping_the_same_selection_in_a_different_order_does_not_tear_down
    _, first = make_runner(SLICED_YAML, profiles: %w[backend frontend])
    up!(first)
    wait_for_fg('api', 'sleep')
    pid_before = Mxup::Tmux.list_panes(session).first[:pid]

    _, reordered = make_runner(SLICED_YAML, profiles: %w[frontend backend])
    out, = up!(reordered)

    refute_includes out, 'Switching profile'
    assert_equal pid_before, Mxup::Tmux.list_panes(session).first[:pid],
                 'the same set of profiles is the same live stack'
  end

  def test_switching_profile_drops_windows_that_are_not_in_new_profile
    yaml = <<~YAML
      windows:
        shared: { root: /tmp, command: sleep 600 }
        only-local:   { root: /tmp, command: sleep 600 }
        only-staging: { root: /tmp, command: sleep 600 }
      profiles:
        local:
          windows:
            shared:     {}
            only-local: {}
        staging:
          windows:
            shared:       {}
            only-staging: {}
    YAML

    _, local = make_runner(yaml, profiles: 'local')
    up!(local)
    wait_for_fg('shared',      'sleep')
    wait_for_fg('only-local',  'sleep')

    assert_equal %w[shared only-local].sort, window_names.sort,
                 'local profile should not have started only-staging'

    _, staging = make_runner(yaml, profiles: 'staging')
    up!(staging)
    wait_for_fg('shared',        'sleep')
    wait_for_fg('only-staging',  'sleep')

    assert_equal %w[shared only-staging].sort, window_names.sort,
                 "only-local should be gone after switching to 'staging'"
  end

  def test_switching_profile_drops_empty_pane_groups
    yaml = <<~YAML
      windows:
        shared:   { root: /tmp, command: sleep 600 }
        back-a:   { root: /tmp, command: sleep 600 }
        back-b:   { root: /tmp, command: sleep 600 }
      layouts:
        full:
          services: { panes: [back-a, back-b], split: even-horizontal }
          misc:     { panes: [shared] }
      profiles:
        full:
          windows:
            shared: {}
            back-a: {}
            back-b: {}
        no-backend:
          windows:
            shared: {}
    YAML

    _, full = make_runner(yaml, profiles: 'full')
    up!(full)
    wait_for_fg('services', 'sleep', pane_index: 0)
    wait_for_fg('services', 'sleep', pane_index: 1)
    wait_for_fg('misc',     'sleep')

    assert_equal %w[misc services].sort, window_names.sort

    _, no_backend = make_runner(yaml, profiles: 'no-backend')
    up!(no_backend)
    wait_for_fg('misc', 'sleep')

    assert_equal %w[misc], window_names,
                 "'services' tmux window should be gone after dropping all its declared panes"
  end

  def test_switching_profile_shrinks_pane_group_when_some_panes_dropped
    yaml = <<~YAML
      windows:
        api:     { root: /tmp, command: sleep 600 }
        worker:  { root: /tmp, command: sleep 600 }
        admin:   { root: /tmp, command: sleep 600 }
      layouts:
        full:
          services: { panes: [api, worker, admin], split: tiled }
      profiles:
        full:
          windows:
            api:    {}
            worker: {}
            admin:  {}
        api-only:
          windows:
            api: {}
    YAML

    _, full = make_runner(yaml, profiles: 'full')
    up!(full)
    3.times { |i| wait_for_fg('services', 'sleep', pane_index: i) }

    assert_equal 3, Mxup::Tmux.pane_count(session, 'services')

    _, slim = make_runner(yaml, profiles: 'api-only')
    up!(slim)
    wait_for_fg('services', 'sleep', pane_index: 0)

    assert_equal 1, Mxup::Tmux.pane_count(session, 'services'),
                 "'services' should have shrunk to only 'api' after dropping two panes"
  end

  def test_re_upping_same_profile_does_not_tear_down
    _, runner = make_runner(PROFILED_YAML, profiles: 'local')
    up!(runner)
    wait_for_fg('w', 'sleep')
    pid_before = Mxup::Tmux.list_panes(session).first[:pid]

    out, = up!(runner)
    refute_includes out, 'Switching profile'

    pid_after = Mxup::Tmux.list_panes(session).first[:pid]
    assert_equal pid_before, pid_after,
                 're-up of the same profile should not restart panes'
  end
end

# ---------------------------------------------------------------------------
# A config written for mxup 0.3.1 — no `mxup_version` — brought up for real
# ---------------------------------------------------------------------------

# The compatibility promise, end to end in tmux: an old config runs the
# session it always ran. Under format 1 the same text would start only `w`,
# because `api` and `kit` are in no profile's window list.
class LegacyFormatProfilesTest < Minitest::Test
  include IntegrationHelpers

  LEGACY_YAML = <<~YAML.freeze
    windows:
      api: { root: /tmp, command: sleep 600 }
      w:   { root: /tmp, command: sleep 600 }
      kit: { root: /tmp, command: sleep 600 }
    profiles:
      local: {}
      staging:
        windows:
          w:   { env: { MODE: staging } }
          kit: ~
    default_profile: local
  YAML

  def legacy_runner(profiles: nil)
    make_runner(LEGACY_YAML, profiles: profiles, pin_version: false)
  end

  def test_an_empty_profile_still_brings_up_every_window
    config, runner = legacy_runner(profiles: 'local')
    assert_equal 0, config.format_major
    up!(runner)
    %w[api w kit].each { |n| wait_for_fg(n, 'sleep') }

    assert_equal %w[api kit w], window_names.sort,
                 'format 0 runs the whole `windows:` block'
  end

  def test_a_profile_drops_only_what_it_nulls_out
    _, runner = legacy_runner(profiles: 'staging')
    up!(runner)
    %w[api w].each { |n| wait_for_fg(n, 'sleep') }

    assert_equal %w[api w], window_names.sort,
                 "'kit' is nulled out; 'api' is unmentioned and must still run"
  end

  def test_the_active_profile_is_stored_as_it_was_before
    _, runner = legacy_runner(profiles: 'staging')
    up!(runner)

    assert_equal 'staging', Mxup::Tmux.show_environment(session, 'MXUP_PROFILE')
  end

  def test_switching_profile_still_tears_down_the_previous_one
    _, local = legacy_runner(profiles: 'local')
    up!(local)
    wait_for_fg('kit', 'sleep')

    _, staging = legacy_runner(profiles: 'staging')
    out, = up!(staging)

    assert_includes out, "Switching profile: 'local' -> 'staging'"
    wait_for_fg('w', 'sleep')
    refute_includes window_names, 'kit'
  end
end

# ---------------------------------------------------------------------------
# bin/mxup — the installed entry point actually dispatches
# ---------------------------------------------------------------------------

# Regression guard for a packaging bug that shipped silently in 0.3.x and
# 1.0.0: `bin/mxup` ended in `... if __FILE__ == $PROGRAM_NAME`, which is false
# under RubyGems' generated wrapper (it `load`s this file while $PROGRAM_NAME
# points at the wrapper). Every `gem install mxup` therefore produced a CLI
# that exited 0 and did nothing. Homebrew's wrapper execs the file directly, so
# the formula worked and hid it — hence a test for *both* invocation paths.
class ExecutableEntryPointTest < Minitest::Test
  BIN = File.expand_path('../bin/mxup', __dir__)

  def run_bin(*argv)
    IO.popen([RbConfig.ruby, *argv], err: [:child, :out], &:read)
  end

  # How RubyGems' wrapper invokes it: loaded, with $PROGRAM_NAME elsewhere.
  def test_dispatches_when_loaded_under_a_different_program_name
    out = run_bin('-e', "load #{BIN.inspect}", '--', '--version')
    assert_match(/mxup #{Regexp.escape(Mxup::VERSION)}/, out,
                 'the gem-installed CLI must actually run')
  end

  # How Homebrew's wrapper invokes it: as the program itself.
  def test_dispatches_when_run_directly
    assert_match(/mxup #{Regexp.escape(Mxup::VERSION)}/, run_bin(BIN, '--version'))
  end

  def test_a_real_command_reaches_the_cli_when_loaded
    out = run_bin('-e', "load #{BIN.inspect}", '--', 'migrations')
    assert_match(/0\.x -> 1\.x/, out,
                 'not just --version: subcommands dispatch too'    )
  end
end
