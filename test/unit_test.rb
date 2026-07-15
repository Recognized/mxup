#!/usr/bin/env ruby
# frozen_string_literal: true

# Unit tests for the pure / side-effect-free parts of mxup.
#
# Structure:
#   Mxup::WaitSpec      — readiness spec parsing
#   Mxup::Config        — YAML parsing, validation, derived views
#   Mxup::Launcher      — per-window launcher script generation
#   Mxup::CLI           — config resolution helpers
#   Mxup top-level      — module-level constants
#
# These tests do NOT touch tmux. Integration tests live in integration_test.rb.

require_relative 'test_helper'

# ---------------------------------------------------------------------------
# WaitSpec
# ---------------------------------------------------------------------------

class WaitSpecTest < Minitest::Test
  def parse(raw)
    Mxup::WaitSpec.parse(raw)
  end

  def test_nil_input_returns_nil
    assert_nil parse(nil)
  end

  def test_string_is_interpreted_as_tcp
    spec = parse('localhost:5432')
    assert_equal :tcp,              spec.type
    assert_equal 'localhost:5432',  spec.target
    assert_equal 'localhost:5432',  spec.label
    assert_equal 2,                 spec.interval
    assert_nil                      spec.timeout
  end

  def test_hash_forms_for_each_check_type
    {
      'tcp'    => 'db:5432',
      'http'   => 'http://localhost:8080/health',
      'path'   => '/tmp/app.sock',
      'script' => 'pg_isready -h localhost'
    }.each do |type, target|
      spec = parse(type => target)
      assert_equal type.to_sym, spec.type, "type #{type}"
      assert_equal target,      spec.target, "target for #{type}"
    end
  end

  def test_script_uses_generic_default_label
    spec = parse('script' => 'pg_isready')
    assert_equal 'readiness check', spec.label
  end

  def test_explicit_label_wins_over_default
    spec = parse('script' => 'pg_isready', 'label' => 'postgres')
    assert_equal 'postgres', spec.label
  end

  def test_timeout_and_interval_are_preserved
    spec = parse('tcp' => 'a:1', 'timeout' => 60, 'interval' => 5)
    assert_equal 60, spec.timeout
    assert_equal 5,  spec.interval
  end

  def test_missing_check_type_raises
    assert_raises(ArgumentError) { parse('timeout' => 10) }
  end

  def test_multiple_check_types_raise
    assert_raises(ArgumentError) { parse('tcp' => 'a:1', 'http' => 'http://b') }
  end

  def test_invalid_top_level_type_raises
    assert_raises(ArgumentError) { parse(42) }
  end
end

# ---------------------------------------------------------------------------
# Config (non-layout fields)
# ---------------------------------------------------------------------------

class ConfigTest < Minitest::Test
  include TestHelpers::TmpDir

  def test_session_name_is_parsed
    assert_equal 'my-session', make_config(<<~YAML).session
      session: my-session
      windows:
        w:
          root: /tmp
    YAML
  end

  def test_setup_is_parsed_and_stripped
    config = make_config(<<~YAML)
      session: s
      setup: |
        echo hello
        echo world
      windows:
        w:
          root: /tmp
    YAML
    assert_equal "echo hello\necho world", config.setup
  end

  def test_setup_defaults_to_nil
    config = make_config(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
    YAML
    assert_nil config.setup
  end

  def test_windows_preserve_yaml_declaration_order
    config = make_config(<<~YAML)
      session: s
      windows:
        alpha:
          root: /tmp
        beta:
          root: /tmp
        gamma:
          root: /tmp
    YAML
    assert_equal %w[alpha beta gamma], config.windows.map(&:name)
  end

  def test_window_fields_are_captured
    win = make_config(<<~YAML).windows.first
      session: s
      windows:
        web:
          root: /tmp
          command: npm start
          wait_for: localhost:5432
          env:
            NODE_ENV: production
            PORT: "3000"
    YAML

    assert_equal 'web',                                       win.name
    assert_equal '/tmp',                                      win.root
    assert_equal 'npm start',                                 win.command
    assert_instance_of Mxup::WaitSpec,                        win.wait_for
    assert_equal 'localhost:5432',                            win.wait_for.target
    assert_equal({ 'NODE_ENV' => 'production', 'PORT' => '3000' }, win.env)
  end

  def test_window_without_command_has_nil_command
    config = make_config(<<~YAML)
      session: s
      windows:
        shell:
          root: /tmp
    YAML
    assert_nil config.windows.first.command
  end

  def test_env_defaults_to_empty_hash
    config = make_config(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          command: echo hi
    YAML
    assert_equal({}, config.windows.first.env)
  end

  def test_tilde_in_root_is_expanded
    config = make_config(<<~YAML)
      session: s
      windows:
        w:
          root: ~/some/path
    YAML
    assert_equal File.expand_path('~/some/path'), config.windows.first.root
  end

  def test_top_level_root_defaults_to_nil
    config = make_config(<<~YAML)
      session: s
      windows:
        w: { root: /tmp }
    YAML
    assert_nil config.root
  end

  def test_top_level_root_relative_is_resolved_against_config_dir
    path = write_yaml(<<~YAML)
      session: s
      root: ./srv
      windows:
        w: { root: . }
    YAML
    config = Mxup::Config.new(path)
    expected = File.expand_path('srv', File.dirname(path))
    assert_equal expected, config.root
    assert_equal expected, config.windows.first.root
  end

  def test_relative_root_for_config_in_dot_mxup_resolves_to_project_root
    # Mirror the `.mxup/dev.yml` layout a project would check in.
    dot_mxup = File.join(@dir, '.mxup')
    FileUtils.mkdir_p(dot_mxup)
    path = File.join(dot_mxup, 'dev.yml')
    File.write(path, <<~YAML)
      session: s
      root: .
      windows:
        api: { root: api }
    YAML

    config = Mxup::Config.new(path)
    project_root = File.expand_path(@dir)
    assert_equal project_root, config.root
    assert_equal File.join(project_root, 'api'),
                 config.window_by_name('api').root
  end

  def test_top_level_root_absolute_is_used_as_is
    config = make_config(<<~YAML)
      session: s
      root: /var/lib/app
      windows:
        w: { root: . }
    YAML
    assert_equal '/var/lib/app', config.root
    assert_equal '/var/lib/app', config.windows.first.root
  end

  def test_top_level_root_with_tilde_expands_home
    config = make_config(<<~YAML)
      session: s
      root: ~/projects/app
      windows:
        w: { root: . }
    YAML
    assert_equal File.expand_path('~/projects/app'), config.root
    assert_equal File.expand_path('~/projects/app'), config.windows.first.root
  end

  def test_window_root_is_resolved_relative_to_top_level_root
    path = write_yaml(<<~YAML)
      session: s
      root: ./srv
      windows:
        api:      { root: api }
        frontend: { root: web/app }
    YAML
    config = Mxup::Config.new(path)
    base = File.expand_path('srv', File.dirname(path))
    assert_equal File.join(base, 'api'),     config.window_by_name('api').root
    assert_equal File.join(base, 'web/app'), config.window_by_name('frontend').root
  end

  def test_absolute_window_root_ignores_top_level_root
    config = make_config(<<~YAML)
      session: s
      root: /srv
      windows:
        w: { root: /opt/elsewhere }
    YAML
    assert_equal '/opt/elsewhere', config.windows.first.root
  end

  def test_tilde_window_root_ignores_top_level_root
    config = make_config(<<~YAML)
      session: s
      root: /srv
      windows:
        w: { root: ~/elsewhere }
    YAML
    assert_equal File.expand_path('~/elsewhere'), config.windows.first.root
  end

  def test_env_var_in_top_level_root_is_expanded
    ENV['MXUP_TEST_REPO'] = '/srv/ultimate'
    config = make_config(<<~YAML)
      session: s
      root: $MXUP_TEST_REPO
      windows:
        w: { root: . }
    YAML
    assert_equal '/srv/ultimate', config.root
    assert_equal '/srv/ultimate', config.windows.first.root
  ensure
    ENV.delete('MXUP_TEST_REPO')
  end

  def test_env_var_braces_and_suffix_in_root
    ENV['MXUP_TEST_REPO'] = '/srv/ultimate'
    config = make_config(<<~YAML)
      session: s
      root: ${MXUP_TEST_REPO}/sub
      windows:
        w: { root: api }
    YAML
    assert_equal '/srv/ultimate/sub',     config.root
    assert_equal '/srv/ultimate/sub/api', config.windows.first.root
  ensure
    ENV.delete('MXUP_TEST_REPO')
  end

  def test_env_var_in_window_root_is_expanded
    ENV['MXUP_TEST_DIR'] = '/opt/here'
    config = make_config(<<~YAML)
      session: s
      windows:
        w: { root: $MXUP_TEST_DIR }
    YAML
    assert_equal '/opt/here', config.windows.first.root
  ensure
    ENV.delete('MXUP_TEST_DIR')
  end

  def test_unset_env_var_in_root_raises
    ENV.delete('MXUP_TEST_MISSING')
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        root: $MXUP_TEST_MISSING
        windows:
          w: { root: . }
      YAML
    end
    assert_match(/MXUP_TEST_MISSING/, err.message)
  end

  def test_env_file_value_supplies_root_expansion
    ENV.delete('MXUP_TEST_REPO')
    path = write_yaml(<<~YAML, name: 'app.yml')
      session: s
      required_env: [MXUP_TEST_REPO]
      windows:
        w: { root: $MXUP_TEST_REPO/sub }
    YAML
    File.write(File.join(@dir, 'app.env'), "MXUP_TEST_REPO=/srv/ultimate\n")

    config = Mxup::Config.new(path)
    assert_equal '/srv/ultimate/sub', config.windows.first.root
  ensure
    ENV.delete('MXUP_TEST_REPO')
  end

  def test_shell_env_wins_over_env_file_for_root_expansion
    ENV['MXUP_TEST_REPO'] = '/from/shell'
    path = write_yaml(<<~YAML, name: 'app.yml')
      session: s
      required_env: [MXUP_TEST_REPO]
      windows:
        w: { root: $MXUP_TEST_REPO }
    YAML
    File.write(File.join(@dir, 'app.env'), "MXUP_TEST_REPO=/from/file\n")

    config = Mxup::Config.new(path)
    assert_equal '/from/shell', config.windows.first.root
  ensure
    ENV.delete('MXUP_TEST_REPO')
  end

  def test_blank_env_file_value_still_raises_unset_for_root
    ENV.delete('MXUP_TEST_REPO')
    path = write_yaml(<<~YAML, name: 'app.yml')
      session: s
      required_env: [MXUP_TEST_REPO]
      windows:
        w: { root: $MXUP_TEST_REPO }
    YAML
    File.write(File.join(@dir, 'app.env'), "MXUP_TEST_REPO=\n")

    err = assert_raises(ArgumentError) { Mxup::Config.new(path) }
    assert_match(/MXUP_TEST_REPO/, err.message)
  ensure
    ENV.delete('MXUP_TEST_REPO')
  end

  def test_profile_can_override_top_level_root
    path = write_yaml(<<~YAML)
      session: s
      root: ./local
      windows:
        w: { root: api }
      profiles:
        local:   {}
        staging:
          root: ./staging
    YAML
    base_dir = File.dirname(path)

    local = Mxup::Config.new(path, profile: 'local')
    assert_equal File.expand_path('local',     base_dir), local.root
    assert_equal File.expand_path('local/api', base_dir), local.windows.first.root

    staging = Mxup::Config.new(path, profile: 'staging')
    assert_equal File.expand_path('staging',     base_dir), staging.root
    assert_equal File.expand_path('staging/api', base_dir), staging.windows.first.root
  end

  def test_window_by_name_finds_declared_windows
    config = make_config(<<~YAML)
      session: s
      windows:
        alpha:
          root: /tmp
          command: echo hi
        beta:
          root: /tmp
    YAML

    assert_equal 'echo hi', config.window_by_name('alpha').command
    assert_nil              config.window_by_name('ghost')
  end

  def test_missing_required_keys_raise
    [
      "windows:\n  w:\n    root: /tmp\n",                    # no session
      "session: s\n",                                         # no windows
      "session: s\nwindows:\n  w:\n    command: echo hi\n"    # no root
    ].each do |yaml|
      assert_raises(KeyError) { make_config(yaml) }
    end
  end

  # --- unknown-key validation -------------------------------------------

  def test_unknown_top_level_key_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        live-env:
          TOKEN: /tmp/t
        windows:
          w: { root: /tmp }
      YAML
    end
    assert_match(/top level/,  err.message)
    assert_match(/live-env/,   err.message)
  end

  def test_unknown_window_key_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w:
            root: /tmp
            live-env: [TOKEN]
      YAML
    end
    assert_match(/window 'w'/, err.message)
    assert_match(/live-env/,   err.message)
  end

  def test_unknown_layout_group_key_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w: { root: /tmp }
        layouts:
          full:
            g: { panes: [w], splits: tiled }
      YAML
    end
    assert_match(/layout 'full' group 'g'/, err.message)
    assert_match(/splits/,                  err.message)
  end

  def test_unknown_profile_override_key_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          staging:
            window: { w: ~ }
      YAML
    end
    assert_match(/profile 'staging'/, err.message)
    assert_match(/window/,            err.message)
  end

  def test_unknown_wait_for_key_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w:
            root: /tmp
            wait_for: { tcp: "a:1", time_out: 60 }
      YAML
    end
    assert_match(/wait_for/,  err.message)
    assert_match(/time_out/,  err.message)
  end

  # --- live_env ---------------------------------------------------------

  def test_live_env_defaults_to_empty
    config = make_config(<<~YAML)
      session: s
      windows:
        w: { root: /tmp }
    YAML
    assert_equal({}, config.live_env)
    assert_equal([], config.windows.first.live_env)
  end

  def test_top_level_live_env_stores_command_verbatim
    config = make_config(<<~YAML)
      session: s
      live_env:
        GRAZIE_TOKEN: cat ~/.grazie-token
      windows:
        w: { root: /tmp }
    YAML
    assert_equal 'cat ~/.grazie-token', config.live_env['GRAZIE_TOKEN']
  end

  def test_live_env_dir_is_config_base_dir
    path = write_yaml(<<~YAML)
      session: s
      live_env:
        TOKEN: cat ./tokens/auth
      windows:
        w: { root: /tmp }
    YAML
    config = Mxup::Config.new(path)
    assert_equal File.dirname(path), config.live_env_dir
  end

  def test_window_live_env_list_is_captured
    config = make_config(<<~YAML)
      session: s
      live_env:
        FOO: cat /tmp/foo
        BAR: cat /tmp/bar
      windows:
        w:
          root: /tmp
          live_env: [FOO, BAR]
    YAML
    assert_equal %w[FOO BAR], config.windows.first.live_env
  end

  def test_window_live_env_referencing_unknown_var_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        live_env:
          KNOWN: cat /tmp/known
        windows:
          w:
            root: /tmp
            live_env: [UNKNOWN]
      YAML
    end
    assert_match(/UNKNOWN/, err.message)
  end

  def test_live_env_requires_a_command_value
    assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        live_env:
          TOKEN:
        windows:
          w: { root: /tmp }
      YAML
    end
  end

  # --- required_env -----------------------------------------------------

  def test_required_env_defaults_to_empty
    config = make_config(<<~YAML)
      session: s
      windows:
        w: { root: /tmp }
    YAML
    assert_equal [], config.required_env
  end

  def test_required_env_list_form_has_no_descriptions
    config = make_config(<<~YAML)
      session: s
      required_env: [DATABASE_URL, API_KEY]
      windows:
        w: { root: /tmp }
    YAML
    assert_equal %w[DATABASE_URL API_KEY], config.required_env.map(&:name)
    assert_equal [nil, nil],               config.required_env.map(&:description)
  end

  def test_required_env_map_form_captures_descriptions
    config = make_config(<<~YAML)
      session: s
      required_env:
        API_KEY: Key from the dashboard
        DEBUG:
      windows:
        w: { root: /tmp }
    YAML
    api = config.required_env.find { |rv| rv.name == 'API_KEY' }
    dbg = config.required_env.find { |rv| rv.name == 'DEBUG' }
    assert_equal 'Key from the dashboard', api.description
    assert_nil                             dbg.description
  end

  def test_required_env_rejects_unsupported_shape
    assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        required_env: "API_KEY"
        windows:
          w: { root: /tmp }
      YAML
    end
  end

  def test_env_file_path_sits_next_to_config_named_after_it
    path = write_yaml("session: s\nwindows:\n  w: { root: /tmp }\n", name: 'myapp-dev.yml')
    config = Mxup::Config.new(path)
    assert_equal File.join(File.dirname(path), 'myapp-dev.env'), config.env_file_path
  end

  # --- named commands ---------------------------------------------------

  def test_commands_default_to_empty_hash
    config = make_config(<<~YAML)
      session: s
      windows:
        w: { root: /tmp }
    YAML
    assert_equal({}, config.windows.first.commands)
  end

  def test_named_commands_are_parsed_and_stripped
    win = make_config(<<~YAML).windows.first
      session: s
      windows:
        backend:
          root: /tmp
          command: ./server
          commands:
            rebuild: "  ./gradlew build  "
            test: ./gradlew test
    YAML
    assert_equal './gradlew build', win.commands['rebuild']
    assert_equal './gradlew test',  win.commands['test']
  end

  def test_named_command_without_a_value_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w:
            root: /tmp
            commands:
              rebuild:
      YAML
    end
    assert_match(/window 'w'/, err.message)
    assert_match(/rebuild/,    err.message)
  end

  def test_commands_must_be_a_map
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML)
        session: s
        windows:
          w:
            root: /tmp
            commands: [rebuild]
      YAML
    end
    assert_match(/commands must be a map/, err.message)
  end
end

# ---------------------------------------------------------------------------
# Config — profiles
# ---------------------------------------------------------------------------

class ConfigProfilesTest < Minitest::Test
  include TestHelpers::TmpDir

  def base_yaml(extra = '')
    <<~YAML
      session: s
      windows:
        w:
          root: /tmp
          command: base-cmd
          env:
            FOO: base-foo
            BAR: base-bar
      #{extra}
    YAML
  end

  def profiled_yaml(profile: nil, extra_profiles: '')
    make_config(<<~YAML, profile: profile)
      session: s
      windows:
        w:
          root: /tmp
          command: base-cmd
          env:
            FOO: base-foo
            BAR: base-bar
      profiles:
        local:
          windows:
            w:
              env:
                FOO: local-foo
        staging:
          windows:
            w:
              command: staging-cmd
              env:
                EXTRA: staging-extra
      #{extra_profiles}
    YAML
  end

  def make_config(yaml, profile: nil)
    Mxup::Config.new(write_yaml(yaml), profile: profile)
  end

  def test_no_profiles_section_means_no_profile
    config = make_config(base_yaml)
    assert_nil           config.profile
    assert_equal [],     config.profile_names
    assert_equal 'base-cmd',   config.windows.first.command
    assert_equal 'base-foo',   config.windows.first.env['FOO']
  end

  def test_passing_profile_without_profiles_block_raises
    assert_raises(ArgumentError) { make_config(base_yaml, profile: 'local') }
  end

  def test_default_profile_is_first_declared
    config = profiled_yaml
    assert_equal 'local', config.profile
    assert_equal %w[local staging], config.profile_names
    assert_equal 'local', config.default_profile
  end

  def test_explicit_default_profile_wins_over_first
    config = make_config(<<~YAML)
      session: s
      default_profile: staging
      windows:
        w: { root: /tmp, command: base }
      profiles:
        local:  {}
        staging: {}
    YAML
    assert_equal 'staging', config.default_profile
    assert_equal 'staging', config.profile
  end

  def test_unknown_profile_raises
    assert_raises(ArgumentError) { profiled_yaml(profile: 'ghost') }
  end

  def test_profile_overrides_env_and_preserves_untouched_keys
    win = profiled_yaml(profile: 'local').windows.first
    assert_equal 'local-foo', win.env['FOO'], 'overridden by profile'
    assert_equal 'base-bar',  win.env['BAR'], 'inherited from base'
    assert_equal 'base-cmd',  win.command,    'untouched by profile'
  end

  def test_profile_overrides_command_and_adds_env
    win = profiled_yaml(profile: 'staging').windows.first
    assert_equal 'staging-cmd',   win.command
    assert_equal 'base-foo',      win.env['FOO']
    assert_equal 'staging-extra', win.env['EXTRA']
  end

  def test_profile_overriding_session_raises
    assert_raises(ArgumentError) do
      make_config(<<~YAML, profile: 'local')
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          local:
            session: forbidden
      YAML
    end
  end

  def test_profile_can_drop_a_base_window_with_null
    config = make_config(<<~YAML, profile: 'minimal')
      session: s
      windows:
        keep: { root: /tmp, command: echo keep }
        drop: { root: /tmp, command: echo drop }
      profiles:
        minimal:
          windows:
            drop: ~
    YAML

    assert_equal %w[keep], config.windows.map(&:name)
    assert_nil             config.window_by_name('drop')
  end

  def test_profile_drop_also_prunes_layout_groups
    config = make_config(<<~YAML, profile: 'no-frontend')
      session: s
      windows:
        api:      { root: /tmp, command: sleep 1 }
        web:      { root: /tmp, command: sleep 1 }
        dev-kit:  { root: /tmp, command: sleep 1 }
      layouts:
        full:
          services: { panes: [api] }
          frontend: { panes: [web, dev-kit] }
      profiles:
        no-frontend:
          windows:
            web:     ~
            dev-kit: ~
    YAML

    assert_equal %w[api],      config.windows.map(&:name)
    group_names = config.groups_for('full').map(&:name)
    assert_equal %w[services], group_names,
                 'empty group should be pruned entirely'
  end

  def test_profile_drop_shrinks_but_keeps_partially_surviving_group
    config = make_config(<<~YAML, profile: 'slim')
      session: s
      windows:
        a: { root: /tmp }
        b: { root: /tmp }
        c: { root: /tmp }
      layouts:
        full:
          grp: { panes: [a, b, c] }
      profiles:
        slim:
          windows:
            b: ~
    YAML

    group = config.groups_for('full').first
    assert_equal 'grp',    group.name
    assert_equal %w[a c],  group.window_names
  end

  def test_profile_merges_top_level_live_env
    config = make_config(<<~YAML, profile: 'staging')
      session: s
      live_env:
        TOKEN: cat ~/.token
        EXTRA: cat ~/.extra
      windows:
        w:
          root: /tmp
          live_env: [TOKEN]
      profiles:
        local:   {}
        staging:
          live_env:
            TOKEN: cat ~/.staging-token
    YAML
    assert_equal 'cat ~/.staging-token',
                 config.live_env['TOKEN'],   'profile overrides per key'
    assert_equal 'cat ~/.extra',
                 config.live_env['EXTRA'],   'untouched keys inherited'
  end

  def test_profile_can_replace_window_live_env_list
    config = make_config(<<~YAML, profile: 'staging')
      session: s
      live_env:
        A: cat ~/.a
        B: cat ~/.b
      windows:
        w:
          root: /tmp
          live_env: [A, B]
      profiles:
        local:   {}
        staging:
          windows:
            w:
              live_env: [A]
    YAML
    assert_equal %w[A], config.windows.first.live_env
  end

  def test_profile_can_replace_layouts_entirely
    config = make_config(<<~YAML, profile: 'flat')
      session: s
      windows:
        a: { root: /tmp }
        b: { root: /tmp }
      layouts:
        full:
          pair: { panes: [a, b] }
      profiles:
        flat:
          layouts:
            solo:
              one: { panes: [a] }
    YAML
    assert_equal %w[solo],                config.layout_names
    assert_equal 'solo',                  config.default_layout
    assert_equal %w[a],                   config.groups_for('solo').first.window_names
  end

  def test_profile_merges_window_named_commands
    config = make_config(<<~YAML, profile: 'staging')
      session: s
      windows:
        w:
          root: /tmp
          commands:
            rebuild: ./build
            test: ./test
      profiles:
        local: {}
        staging:
          windows:
            w:
              commands:
                rebuild: ./build --staging
    YAML
    win = config.windows.first
    assert_equal './build --staging', win.commands['rebuild'], 'overridden per key'
    assert_equal './test',            win.commands['test'],    'untouched key inherited'
  end
end

# ---------------------------------------------------------------------------
# Config — layouts & derived views
# ---------------------------------------------------------------------------

class ConfigLayoutsTest < Minitest::Test
  include TestHelpers::TmpDir

  def three_window_config(extra = '')
    make_config(<<~YAML)
      session: s
      windows:
        a: { root: /tmp }
        b: { root: /tmp }
        c: { root: /tmp }
      #{extra}
    YAML
  end

  def test_config_without_layouts_has_empty_view
    config = three_window_config
    assert_equal({}, config.layouts)
    assert_equal([], config.layout_names)
    assert_nil      config.default_layout
  end

  def test_first_declared_layout_is_the_default
    config = three_window_config(<<~YAML)
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
        compact:
          all: { panes: [a, b, c], split: tiled }
        flat: {}
    YAML
    assert_equal %w[full compact flat], config.layout_names
    assert_equal 'full',                config.default_layout
  end

  def test_pane_group_defaults_split_to_tiled
    config = three_window_config(<<~YAML)
      layouts:
        default:
          main: { panes: [a, b] }
    YAML
    assert_equal 'tiled', config.groups_for('default').first.split
  end

  def test_groups_for_nil_returns_empty
    config = three_window_config(<<~YAML)
      layouts:
        full:
          main: { panes: [a] }
    YAML
    assert_equal [], config.groups_for(nil)
  end

  def test_unknown_window_in_group_raises
    assert_raises(ArgumentError) do
      three_window_config(<<~YAML)
        layouts:
          full:
            main: { panes: [a, nonexistent] }
      YAML
    end
  end

  def test_window_appearing_in_multiple_groups_raises
    assert_raises(ArgumentError) do
      three_window_config(<<~YAML)
        layouts:
          full:
            g1: { panes: [a] }
            g2: { panes: [a, b] }
      YAML
    end
  end

  def test_effective_window_order_mixes_groups_and_standalones
    config = make_config(<<~YAML)
      session: s
      windows:
        a: { root: /tmp }
        b: { root: /tmp }
        c: { root: /tmp }
        d: { root: /tmp }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
          side: { panes: [c] }
    YAML

    order = config.effective_window_order('full')
    assert_equal 3,           order.size
    assert_equal :group,      order[0][:type]
    assert_equal 'main',      order[0][:name]
    assert_equal :group,      order[1][:type]
    assert_equal 'side',      order[1][:name]
    assert_equal :standalone, order[2][:type]
    assert_equal 'd',         order[2][:name]
  end

  def test_effective_window_order_without_layout_is_all_standalone
    config = three_window_config
    order = config.effective_window_order(nil)
    assert_equal 3, order.size
    assert(order.all? { |e| e[:type] == :standalone })
  end

  def test_effective_window_order_with_empty_layout_is_all_standalone
    config = three_window_config("layouts:\n  flat: {}\n")
    order = config.effective_window_order('flat')
    assert_equal 3, order.size
    assert(order.all? { |e| e[:type] == :standalone })
  end

  def test_find_group_for_window_returns_group_and_index
    config = three_window_config(<<~YAML)
      layouts:
        full:
          main: { panes: [a, b] }
    YAML

    group, idx = config.find_group_for_window('full', 'b')
    assert_equal 'main', group.name
    assert_equal 1,      idx
  end

  def test_find_group_for_window_returns_nil_for_standalone
    config = three_window_config(<<~YAML)
      layouts:
        full:
          main: { panes: [a, b] }
    YAML
    assert_nil config.find_group_for_window('full', 'c')
  end
end

# ---------------------------------------------------------------------------
# Launcher — script generation (pure; writes to tmp dirs only)
# ---------------------------------------------------------------------------

class LauncherTest < Minitest::Test
  include TestHelpers::TmpDir

  # Fresh Launcher scoped to our tmp dir so we never touch the real
  # ~/.local/share/mxup while the test suite runs.
  def launcher_for(yaml)
    config = make_config(yaml)
    [config, Mxup::Launcher.new(config, runtime_root: File.join(@dir, 'runtime'))]
  end

  # --- command_for --------------------------------------------------------

  def test_command_for_sources_the_launcher_script
    config, launcher = launcher_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          command: ./run.sh
    YAML
    result = launcher.command_for(config.windows.first)
    assert_match(/\A\. .+\/w_launcher\.sh\z/, result)
  end

  def test_command_for_empty_window_returns_empty_string
    config, launcher = launcher_for(<<~YAML)
      session: s
      windows:
        shell:
          root: /tmp
    YAML
    assert_equal '', launcher.command_for(config.windows.first)
  end

  # --- build_script content ----------------------------------------------

  def script_for(yaml, window_name = nil)
    config, launcher = launcher_for(yaml)
    win = window_name ? config.window_by_name(window_name) : config.windows.first
    launcher.build_script(win)
  end

  def test_script_changes_into_the_window_root
    assert_includes script_for(<<~YAML), 'cd /tmp'
      session: s
      windows:
        w:
          root: /tmp
          command: ./run.sh
    YAML
  end

  def test_script_embeds_global_setup_before_command
    script = script_for(<<~YAML)
      session: s
      setup: |
        echo setup
      windows:
        w:
          root: /tmp
          command: ./run.sh
    YAML
    assert_includes script, 'echo setup'
    assert_includes script, './run.sh'
    assert script.index('echo setup') < script.index('./run.sh'),
           'setup should run before command'
  end

  def test_script_inlines_wait_for_before_command
    script = script_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for: localhost:5432
          command: ./run.sh
    YAML
    assert_includes script, 'nc -z localhost 5432'
    assert script.index('nc -z') < script.index('./run.sh'),
           'wait_for should run before command'
  end

  def test_script_exports_env_vars_with_shell_escaping
    script = script_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          env:
            FOO: bar
            BAZ: "hello world"
          command: ./run.sh
    YAML
    assert_includes script, 'export FOO=bar'
    assert_includes script, 'export BAZ=hello\\ world'
  end

  def test_script_with_no_command_still_runs_setup
    script = script_for(<<~YAML)
      session: s
      setup: |
        echo hi
      windows:
        shell:
          root: /tmp
    YAML
    assert_includes script, 'echo hi'
    refute_includes script, 'nil'
  end

  def test_script_section_order_is_setup_wait_env_command
    script = script_for(<<~YAML)
      session: s
      setup: |
        direnv allow
      windows:
        w:
          root: /tmp
          wait_for: db:5432
          env:
            KEY: val
          command: ./start
    YAML

    positions = {
      setup:   script.index('direnv'),
      wait:    script.index('Waiting for'),
      export:  script.index('export'),
      command: script.index('./start')
    }

    refute_includes positions.values, nil, 'all sections should be present'
    ordered = positions.values
    assert_equal ordered.sort, ordered,
                 "expected setup < wait < env < command, got #{positions.inspect}"
  end

  # --- live_env ---------------------------------------------------------

  def test_script_emits_live_env_export_before_regular_env
    script = script_for(<<~YAML)
      session: s
      live_env:
        GRAZIE_TOKEN: cat ~/.grazie-token
      windows:
        w:
          root: /tmp
          live_env: [GRAZIE_TOKEN]
          env:
            APP_ENV: dev
          command: ./run
    YAML
    assert_includes script, 'export GRAZIE_TOKEN="$({ cd '
    encoded = ['cat ~/.grazie-token'].pack('m0')
    assert_includes script, "&& echo #{encoded} | base64 -d | sh; } 2>/dev/null)\""
    assert_includes script, 'export APP_ENV=dev'
    assert script.index('GRAZIE_TOKEN=') < script.index('APP_ENV='),
           'live_env should be exported before regular env so env can reference it'
  end

  def test_script_runs_live_env_command_in_config_base_dir
    path = write_yaml(<<~YAML)
      session: s
      live_env:
        TOKEN: cat token
      windows:
        w:
          root: /tmp
          live_env: [TOKEN]
          command: ./run
    YAML
    config   = Mxup::Config.new(path)
    launcher = Mxup::Launcher.new(config, runtime_root: File.join(@dir, 'runtime'))
    script   = launcher.build_script(config.windows.first)
    encoded  = ['cat token'].pack('m0')
    assert_includes script,
                    %(cd #{Shellwords.escape(File.dirname(path))} && echo #{encoded} | base64 -d | sh)
  end

  def test_launcher_script_is_written_for_window_with_only_live_env
    config, launcher = launcher_for(<<~YAML)
      session: s
      live_env:
        TOKEN: cat /tmp/token
      windows:
        w:
          root: /tmp
          live_env: [TOKEN]
    YAML
    launcher.write_all
    assert File.exist?(launcher.script_path('w')),
           'live_env alone should still produce a launcher script'
    refute_equal '', launcher.command_for(config.windows.first)
  end

  # --- required_env -----------------------------------------------------

  def test_script_sources_env_file_when_required_env_declared
    path = write_yaml(<<~YAML)
      session: s
      required_env: [API_KEY]
      windows:
        w:
          root: /tmp
          command: ./run
    YAML
    config   = Mxup::Config.new(path)
    launcher = Mxup::Launcher.new(config, runtime_root: File.join(@dir, 'runtime'))
    script   = launcher.build_script(config.windows.first)

    assert_includes script, ". #{Shellwords.escape(config.env_file_path)}"
    assert script.index('set -a') < script.index('./run'),
           'env file should be sourced before the command'
  end

  def test_window_with_only_required_env_still_gets_a_launcher
    config, launcher = launcher_for(<<~YAML)
      session: s
      required_env: [API_KEY]
      windows:
        shell:
          root: /tmp
    YAML
    refute_equal '', launcher.command_for(config.windows.first),
                 'required_env alone should produce a launcher script'
  end

  # --- build_command_script (named commands) ----------------------------

  def command_script_for(yaml, command_name, window_name = nil)
    config, launcher = launcher_for(yaml)
    win = window_name ? config.window_by_name(window_name) : config.windows.first
    launcher.build_command_script(win, win.commands.fetch(command_name))
  end

  def test_command_script_reproduces_env_but_runs_the_named_command
    script = command_script_for(<<~YAML, 'rebuild')
      session: s
      setup: |
        direnv allow
      windows:
        w:
          root: /tmp
          env:
            KEY: val
          command: ./server
          commands:
            rebuild: ./gradlew build
    YAML
    assert_includes script, 'cd /tmp'
    assert_includes script, 'direnv allow'
    assert_includes script, 'export KEY=val'
    assert_includes script, './gradlew build'
    refute_includes script, './server', 'main command must not run'
    assert script.index('export KEY=val') < script.index('./gradlew build'),
           'env should be exported before the command'
  end

  def test_command_script_omits_wait_for
    script = command_script_for(<<~YAML, 'rebuild')
      session: s
      windows:
        w:
          root: /tmp
          wait_for: localhost:5432
          command: ./server
          commands:
            rebuild: ./gradlew build
    YAML
    refute_includes script, 'nc -z', 'wait_for gate should be skipped for named commands'
    assert_includes script, './gradlew build'
  end

  def test_command_script_includes_live_env
    script = command_script_for(<<~YAML, 'rebuild')
      session: s
      live_env:
        TOKEN: cat /tmp/token
      windows:
        w:
          root: /tmp
          live_env: [TOKEN]
          commands:
            rebuild: ./gradlew build
    YAML
    assert_includes script, 'export TOKEN="$({ cd '
    assert_includes script, './gradlew build'
  end

  # --- build_wait_block by check type -----------------------------------

  def build_wait_block_for(yaml)
    _, launcher = launcher_for(yaml)
    spec = launcher.instance_variable_get(:@config).windows.first.wait_for
    launcher.build_wait_block(spec).join("\n")
  end

  def test_wait_block_tcp_uses_nc
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for: localhost:5432
    YAML
    assert_includes block, 'nc -z localhost 5432'
    assert_includes block, 'Waiting for localhost:5432'
    assert_includes block, 'localhost:5432 is ready'
    assert_includes block, 'still waiting'
    assert_includes block, 'sleep 2'
  end

  def test_wait_block_http_uses_curl
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for: { http: 'http://localhost:8080/health' }
    YAML
    assert_includes block, 'curl -sf'
    assert_includes block, 'http://localhost:8080/health'
  end

  def test_wait_block_path_uses_test_e
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for: { path: /tmp/app.sock }
    YAML
    assert_includes block, '[ -e'
    assert_includes block, '/tmp/app.sock'
  end

  def test_wait_block_script_runs_command_verbatim_with_optional_label
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for:
            script: pg_isready -h localhost
            label: postgres
    YAML
    assert_includes block, 'pg_isready -h localhost'
    assert_includes block, 'Waiting for postgres'
    assert_includes block, 'postgres is ready'
  end

  def test_wait_block_with_timeout_includes_elapsed_tracking
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for:
            tcp: localhost:5432
            timeout: 60
    YAML
    assert_includes block, '_mxup_wait_start=$(date +%s)'
    assert_includes block, 'Timed out waiting for localhost:5432 after 60s'
    assert_includes block, 'of 60s'
  end

  def test_wait_block_honours_custom_interval
    block = build_wait_block_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for:
            tcp: localhost:5432
            interval: 5
    YAML
    assert_includes block, 'sleep 5'
    refute_includes block, 'sleep 2'
  end

  # --- write_all / cleanup on disk --------------------------------------

  def test_write_all_creates_executable_scripts_only_for_nonempty_windows
    config, launcher = launcher_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          wait_for: localhost:5432
          command: ./run.sh
        with_cmd:
          root: /tmp
          command: echo hi
        shell:
          root: /tmp
    YAML

    launcher.write_all

    w_path = launcher.script_path('w')
    assert File.exist?(w_path),       'launcher script for w should exist'
    assert File.executable?(w_path),  'launcher script should be executable'
    contents = File.read(w_path)
    assert_includes contents, 'nc -z localhost 5432'
    assert_includes contents, './run.sh'

    assert File.exist?(launcher.script_path('with_cmd')),
           'launcher script for with_cmd should exist'
    refute File.exist?(launcher.script_path('shell')),
           'no launcher script for pure-shell windows'
  end

  def test_cleanup_removes_runtime_dir
    _, launcher = launcher_for(<<~YAML)
      session: s
      windows:
        w:
          root: /tmp
          command: ./run.sh
    YAML

    launcher.write_all
    assert Dir.exist?(launcher.session_runtime_dir)
    launcher.cleanup
    refute Dir.exist?(launcher.session_runtime_dir)
  end
end

# ---------------------------------------------------------------------------
# EnvFile — required_env validation + .env scaffolding (pure; tmp dirs only)
# ---------------------------------------------------------------------------

class EnvFileTest < Minitest::Test
  include TestHelpers::TmpDir

  def config_with(required, name: 'app.yml')
    write_yaml(<<~YAML, name: name)
      session: s
      required_env: #{required}
      windows:
        w: { root: /tmp }
    YAML
    Mxup::Config.new(File.join(@dir, name))
  end

  def env_path(config)
    config.env_file_path
  end

  def test_missing_lists_vars_absent_from_the_file
    config = config_with('[A, B]')
    File.write(env_path(config), "A=set\n")
    assert_equal %w[B], Mxup::EnvFile.new(config).missing.map(&:name)
  end

  def test_blank_value_counts_as_missing
    config = config_with('[A]')
    File.write(env_path(config), "A=\n")
    assert_equal %w[A], Mxup::EnvFile.new(config).missing.map(&:name)
  end

  def test_nothing_missing_when_all_present
    config = config_with('[A, B]')
    File.write(env_path(config), "A=1\nB=2\n")
    assert_empty Mxup::EnvFile.new(config).missing
  end

  def test_parse_strips_comments_blanks_and_quotes
    config = config_with('[A]')
    File.write(env_path(config), <<~ENV)
      # a comment
      A="quoted value"

      B='single'
    ENV
    parsed = Mxup::EnvFile.new(config).parse
    assert_equal 'quoted value', parsed['A']
    assert_equal 'single',       parsed['B']
  end

  def test_scaffold_creates_file_with_descriptions_as_comments
    write_yaml(<<~YAML, name: 'app.yml')
      session: s
      required_env:
        API_KEY: Key from the dashboard
        DEBUG:
      windows:
        w: { root: /tmp }
    YAML
    config = Mxup::Config.new(File.join(@dir, 'app.yml'))

    Mxup::EnvFile.new(config).scaffold!
    body = File.read(config.env_file_path)

    assert_includes body, '# Key from the dashboard'
    assert_includes body, 'API_KEY='
    assert_includes body, 'DEBUG='
    refute_match(/# DEBUG\b/, body) # no description -> no comment line
  end

  def test_scaffold_preserves_existing_values_and_only_appends_new_keys
    config = config_with('[KEPT, NEW]')
    File.write(env_path(config), "KEPT=already-here\n")

    Mxup::EnvFile.new(config).scaffold!
    body = File.read(env_path(config))

    assert_includes body, 'KEPT=already-here', 'existing value untouched'
    assert_includes body, 'NEW='
    assert_equal 1, body.scan(/^KEPT=/).size, 'should not duplicate existing keys'
  end
end

# ---------------------------------------------------------------------------
# Runner#up — required_env gate (dry-run + abort paths, no real tmux)
# ---------------------------------------------------------------------------

class RunnerRequiredEnvTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  def config_for(name: 'app.yml')
    write_yaml(<<~YAML, name: name)
      session: s
      required_env:
        API_KEY: from the dashboard
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML
    Mxup::Config.new(File.join(@dir, name))
  end

  def test_aborts_and_scaffolds_when_required_env_missing
    stub_tmux(has_session?: false)
    config = config_for
    runner = Mxup::Runner.new(config)

    assert_raises(SystemExit) { capture_io { runner.up } }
    assert File.exist?(config.env_file_path), 'should scaffold a template'
    assert_includes File.read(config.env_file_path), 'API_KEY='
  end

  def test_proceeds_when_required_env_is_filled_in
    config = config_for
    File.write(config.env_file_path, "API_KEY=secret\n")
    stub_tmux(
      has_session?: false,
      new_session: true, new_window: true, send_keys: true,
      set_pane_title: true, set_environment: true, select_layout: true
    )

    runner = Mxup::Runner.new(config, dry_run: true)
    out, = capture_io { runner.up }
    refute_includes out, 'Required env not set'
  end

  def test_dry_run_reports_missing_without_writing_or_aborting
    stub_tmux(has_session?: false)
    config = config_for
    runner = Mxup::Runner.new(config, dry_run: true)

    out, = capture_io { runner.up }
    assert_includes out, 'Required env not set: API_KEY'
    refute File.exist?(config.env_file_path), 'dry-run must not write the env file'
  end
end

# ---------------------------------------------------------------------------
# Watcher — command-output polling fans out restarts to dependent windows
# ---------------------------------------------------------------------------

class WatcherTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  def setup
    super
    @sent = []
    @interrupts = []
    stub_tmux(
      has_session?: true,
      list_windows: ->(_s) { [window(name: 'api'), window(name: 'worker')] },
      list_panes:   ->(_s) {
        [pane(name: 'api', fg_cmd: 'java'), pane(name: 'worker', fg_cmd: 'java')]
      },
      send_interrupt: ->(s, t) { @interrupts << [s, t]; true },
      send_keys:      ->(s, t, k) { @sent << [s, t, k]; true }
    )
  end

  def make_watcher(config)
    launcher = Mxup::Launcher.new(config, runtime_root: File.join(@dir, 'rt'))
    Mxup::Watcher.new(config, launcher: launcher, interval: 0,
                              out: StringIO.new, err: StringIO.new)
  end

  def write_token(name, content)
    path = File.join(@dir, name)
    File.write(path, content)
    path
  end

  def config_with_two_windows(token_path)
    yaml = <<~YAML
      session: s
      live_env:
        TOKEN: cat #{token_path}
      windows:
        api:
          root: /tmp
          live_env: [TOKEN]
          command: ./api
        worker:
          root: /tmp
          live_env: [TOKEN]
          command: ./worker
    YAML
    Mxup::Config.new(write_yaml(yaml))
  end

  def test_output_change_restarts_all_dependent_windows
    token = write_token('token', 'initial')
    Mxup::Runner.interrupt_delay = 0   # don't sleep in test
    watcher = make_watcher(config_with_two_windows(token))

    File.write(token, 'rotated')   # same file, new contents -> new command output
    watcher.tick

    restarted = @sent.map { |_s, t, _k| t }
    assert_includes restarted, 'api'
    assert_includes restarted, 'worker'
  ensure
    Mxup::Runner.interrupt_delay = Mxup::Runner::DEFAULT_INTERRUPT_DELAY
  end

  def test_unchanged_output_does_nothing
    token = write_token('token', 'initial')
    Mxup::Runner.interrupt_delay = 0
    watcher = make_watcher(config_with_two_windows(token))

    # Rewrite identical contents (bumps mtime, but output is unchanged).
    File.write(token, 'initial')
    watcher.tick
    assert_empty @sent
  ensure
    Mxup::Runner.interrupt_delay = Mxup::Runner::DEFAULT_INTERRUPT_DELAY
  end

  def test_failing_command_does_not_trigger_restart
    Mxup::Runner.interrupt_delay = 0
    # File never created, so `cat` exits non-zero on every tick.
    cfg = config_with_two_windows(File.join(@dir, 'never-exists'))
    watcher = make_watcher(cfg)

    watcher.tick
    assert_empty @sent
  ensure
    Mxup::Runner.interrupt_delay = Mxup::Runner::DEFAULT_INTERRUPT_DELAY
  end

  def test_command_succeeding_after_failure_triggers_restart
    Mxup::Runner.interrupt_delay = 0
    path = File.join(@dir, 'token')   # absent at construction -> command fails
    cfg  = config_with_two_windows(path)
    watcher = make_watcher(cfg)

    File.write(path, 'now-here')      # now the command succeeds with output
    watcher.tick

    assert_equal 2, @sent.size, 'both dependents should restart once output appears'
  ensure
    Mxup::Runner.interrupt_delay = Mxup::Runner::DEFAULT_INTERRUPT_DELAY
  end
end

# ---------------------------------------------------------------------------
# CLI — config resolution
# ---------------------------------------------------------------------------

class CLIConfigResolutionTest < Minitest::Test
  include TestHelpers::TmpDir

  def resolve(file:, name:, config_dir: nil)
    original = Mxup::CONFIG_DIR
    if config_dir
      Mxup.send(:remove_const, :CONFIG_DIR)
      Mxup.const_set(:CONFIG_DIR, config_dir)
    end
    Mxup::CLI.new.send(:resolve_config, file, name)
  ensure
    if config_dir
      Mxup.send(:remove_const, :CONFIG_DIR)
      Mxup.const_set(:CONFIG_DIR, original)
    end
  end

  def test_explicit_existing_file_is_returned_unchanged
    path = write_yaml("session: s\nwindows:\n  w:\n    root: /tmp")
    assert_equal path, resolve(file: path, name: nil)
  end

  def test_explicit_missing_file_returns_nil
    resolved = resolve(
      file: '/nonexistent/path.yml',
      name: 'nonexistent-config',
      config_dir: File.join(@dir, 'empty')
    )
    assert_nil resolved
  end

  def test_mxup_yml_in_cwd_is_picked_up
    path = write_yaml("session: s\nwindows:\n  w:\n    root: /tmp", name: 'mxup.yml')
    Dir.chdir(@dir) do
      assert_equal File.realpath(path),
                   File.realpath(resolve(file: nil, name: nil))
    end
  end

  def test_local_dot_mxup_named_config_is_picked_up
    local = File.join(@dir, '.mxup')
    FileUtils.mkdir_p(local)
    path = File.join(local, 'myproj.yml')
    File.write(path, "session: s\nwindows:\n  w:\n    root: /tmp\n")

    Dir.chdir(@dir) do
      assert_equal File.realpath(path),
                   File.realpath(resolve(
                     file: nil,
                     name: 'myproj',
                     config_dir: File.join(@dir, 'empty-global')
                   ))
    end
  end

  def test_local_dot_mxup_takes_precedence_over_global
    global = File.join(@dir, 'global')
    FileUtils.mkdir_p(global)
    File.write(File.join(global, 'myproj.yml'),
               "session: g\nwindows:\n  w:\n    root: /tmp\n")

    local_dir = File.join(@dir, '.mxup')
    FileUtils.mkdir_p(local_dir)
    local_path = File.join(local_dir, 'myproj.yml')
    File.write(local_path, "session: l\nwindows:\n  w:\n    root: /tmp\n")

    Dir.chdir(@dir) do
      assert_equal File.realpath(local_path),
                   File.realpath(resolve(file: nil, name: 'myproj', config_dir: global))
    end
  end

  def test_sole_config_in_local_dot_mxup_is_picked_up
    local = File.join(@dir, '.mxup')
    FileUtils.mkdir_p(local)
    path = File.join(local, 'only.yml')
    File.write(path, "session: s\nwindows:\n  w:\n    root: /tmp\n")

    Dir.chdir(@dir) do
      assert_equal File.realpath(path),
                   File.realpath(resolve(
                     file: nil,
                     name: nil,
                     config_dir: File.join(@dir, 'empty-global')
                   ))
    end
  end

  def test_mxup_yml_in_cwd_wins_over_sole_local_dot_mxup
    bare = write_yaml("session: bare\nwindows:\n  w:\n    root: /tmp\n", name: 'mxup.yml')

    local = File.join(@dir, '.mxup')
    FileUtils.mkdir_p(local)
    File.write(File.join(local, 'only.yml'),
               "session: only\nwindows:\n  w:\n    root: /tmp\n")

    Dir.chdir(@dir) do
      assert_equal File.realpath(bare),
                   File.realpath(resolve(
                     file: nil,
                     name: nil,
                     config_dir: File.join(@dir, 'empty-global')
                   ))
    end
  end
end

# ---------------------------------------------------------------------------
# Module-level constants — just a sanity check, not a regression trap
# ---------------------------------------------------------------------------

class ConstantsTest < Minitest::Test
  def test_shells_contains_common_interactive_shells
    %w[zsh bash sh fish dash].each { |s| assert_includes Mxup::SHELLS, s }
  end

  def test_shells_excludes_typical_foreground_processes
    %w[node java sleep gradle ruby python].each do |cmd|
      refute_includes Mxup::SHELLS, cmd
    end
  end
end

# ---------------------------------------------------------------------------
# Tmux.run! — strict command runner; surfaces tmux's stderr on failure
# ---------------------------------------------------------------------------

class TmuxRunTest < Minitest::Test
  def test_returns_true_when_the_command_succeeds
    assert_equal true, Mxup::Tmux.run!('noop', 'true')
  end

  def test_raises_with_action_and_stderr_when_the_command_fails
    err = assert_raises(Mxup::Tmux::Error) do
      Mxup::Tmux.run!('split-window', %(sh -c 'echo "pane too small" >&2; exit 1'))
    end
    assert_match(/split-window failed/, err.message)
    assert_match(/pane too small/,      err.message)
  end

  def test_raises_without_a_trailing_separator_when_there_is_no_output
    err = assert_raises(Mxup::Tmux::Error) do
      Mxup::Tmux.run!('select-pane', 'false')
    end
    assert_equal 'tmux select-pane failed', err.message
  end
end

# ---------------------------------------------------------------------------
# Runner#target — pure pane-address formatting; tested by stubbing Tmux state
# ---------------------------------------------------------------------------

class RunnerTargetTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  SESSION = 's'

  def runner_for(yaml)
    config = make_config("session: #{SESSION}\n#{yaml}")
    Mxup::Runner.new(config)
  end

  def test_prints_bare_window_for_standalone
    stub_tmux(
      has_session?: true,
      list_panes: [pane(name: 'solo')],
      list_windows: [window(name: 'solo')]
    )

    runner = runner_for(<<~YAML)
      windows:
        solo: { root: /tmp, command: sleep 600 }
    YAML

    out, = capture_io { runner.target(['solo']) }
    assert_equal "#{SESSION}:solo", out.strip
  end

  def test_prints_pane_address_inside_group
    stub_tmux(
      has_session?: true,
      list_windows: [window(name: 'svc')],
      list_panes: [
        pane(name: 'svc', pane_index: 0, title: 'alpha'),
        pane(name: 'svc', pane_index: 1, title: 'beta'),
        pane(name: 'svc', pane_index: 2, title: 'gamma')
      ]
    )

    runner = runner_for(<<~YAML)
      windows:
        alpha: { root: /tmp, command: sleep 600 }
        beta:  { root: /tmp, command: sleep 600 }
        gamma: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          svc: { panes: [alpha, beta, gamma], split: tiled }
    YAML

    {
      'alpha' => "#{SESSION}:svc.0",
      'beta'  => "#{SESSION}:svc.1",
      'gamma' => "#{SESSION}:svc.2"
    }.each do |name, expected|
      out, = capture_io { runner.target([name]) }
      assert_equal expected, out.strip
    end
  end

  def test_listing_all_windows_prints_tab_separated_table
    stub_tmux(
      has_session?: true,
      list_windows: [window(name: 'grp'), window(name: 'solo', index: 1)],
      list_panes: [
        pane(name: 'grp',  pane_index: 0, title: 'alpha'),
        pane(name: 'grp',  pane_index: 1, title: 'beta'),
        pane(name: 'solo', pane_index: 0, window_index: 1)
      ]
    )

    runner = runner_for(<<~YAML)
      windows:
        alpha: { root: /tmp, command: sleep 600 }
        beta:  { root: /tmp, command: sleep 600 }
        solo:  { root: /tmp, command: sleep 600 }
      layouts:
        full:
          grp: { panes: [alpha, beta], split: even-horizontal }
    YAML

    out, = capture_io { runner.target([]) }
    lines = out.strip.split("\n")
    assert_equal 3, lines.size
    assert_equal ['alpha', "#{SESSION}:grp.0"], lines[0].split("\t", 2)
    assert_equal ['beta',  "#{SESSION}:grp.1"], lines[1].split("\t", 2)
    assert_equal ['solo',  "#{SESSION}:solo"],  lines[2].split("\t", 2)
  end

  def test_unknown_window_aborts
    stub_tmux(has_session?: true, list_windows: [window(name: 'w')],
              list_panes: [pane(name: 'w')])

    runner = runner_for(<<~YAML)
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML

    assert_raises(SystemExit) { capture_io { runner.target(['does-not-exist']) } }
  end

  def test_aborts_when_session_not_running
    stub_tmux(has_session?: false)

    runner = runner_for(<<~YAML)
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML

    assert_raises(SystemExit) { capture_io { runner.target([]) } }
  end
end

# ---------------------------------------------------------------------------
# StatusView — rendering, driven by stubbed tmux state
# ---------------------------------------------------------------------------

class StatusViewTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  SESSION = 's'

  def runner_for(yaml, layout: nil)
    config = make_config("session: #{SESSION}\n#{yaml}")
    Mxup::Runner.new(config, layout: layout)
  end

  def stub_running(panes:, windows: nil, layout: nil, profile: nil, capture: '')
    wins = windows || panes.map { |p| window(name: p[:name], index: p[:window_index]) }.uniq
    env = { 'MXUP_LAYOUT' => layout, 'MXUP_PROFILE' => profile }
    stub_tmux(
      has_session?: true,
      session_created: Time.now.to_i.to_s,
      list_panes: panes,
      list_windows: wins,
      show_environment: ->(_session, key) { env[key] },
      capture_pane: capture
    )
  end

  def test_reports_when_session_not_running
    stub_tmux(has_session?: false)
    runner = runner_for("windows:\n  w: { root: /tmp }\n")

    out, = capture_io { runner.status(lines: 5) }
    assert_includes out, 'NOT RUNNING'
  end

  def test_flags_missing_window
    stub_running(panes: [pane(name: 'exists', fg_cmd: 'sleep')])

    runner = runner_for(<<~YAML)
      windows:
        exists: { root: /tmp, command: sleep 600 }
        gone:   { root: /tmp, command: sleep 600 }
    YAML

    out, = capture_io { runner.status(lines: 5) }
    assert_includes out, 'gone'
    assert_includes out, 'MISSING'
  end

  def test_flags_extra_window
    stub_running(panes: [
      pane(name: 'declared',   fg_cmd: 'sleep'),
      pane(name: 'undeclared', window_index: 1, fg_cmd: 'bash')
    ])

    runner = runner_for(<<~YAML)
      windows:
        declared: { root: /tmp, command: sleep 600 }
    YAML

    out, = capture_io { runner.status(lines: 5) }
    assert_includes out, 'undeclared'
    assert_includes out, '[NOT IN CONFIG]'
  end

  def test_shows_active_layout_and_group_membership
    stub_running(
      layout: 'full',
      panes: [
        pane(name: 'main', pane_index: 0, title: 'a', fg_cmd: 'sleep'),
        pane(name: 'main', pane_index: 1, title: 'b', fg_cmd: 'sleep')
      ],
      windows: [window(name: 'main')]
    )

    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
        b: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
    YAML

    out, = capture_io { runner.status(lines: 5) }
    assert_includes out, 'layout: full'
    assert_includes out, 'main'
    assert_includes out, 'a, b'
  end

  def test_prints_target_address_for_standalone_window
    stub_running(panes: [pane(name: 'w', fg_cmd: 'sleep')])
    runner = runner_for(<<~YAML)
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML

    out, = capture_io { runner.status(lines: 2) }
    assert_includes out, "target: #{SESSION}:w"
  end

  def test_prints_target_address_for_each_grouped_pane
    stub_running(
      layout: 'full',
      panes: [
        pane(name: 'svc', pane_index: 0, title: 'alpha', fg_cmd: 'sleep'),
        pane(name: 'svc', pane_index: 1, title: 'beta',  fg_cmd: 'sleep')
      ],
      windows: [window(name: 'svc')]
    )

    runner = runner_for(<<~YAML)
      windows:
        alpha: { root: /tmp, command: sleep 600 }
        beta:  { root: /tmp, command: sleep 600 }
      layouts:
        full:
          svc: { panes: [alpha, beta], split: even-horizontal }
    YAML

    out, = capture_io { runner.status(lines: 2) }
    assert_includes out, "target: #{SESSION}:svc.0"
    assert_includes out, "target: #{SESSION}:svc.1"
    assert_match(/^\s*alpha:\s*$/, out)
    assert_match(/^\s*beta:\s*$/,  out)
  end

  def test_shows_active_profile_in_header
    stub_running(
      layout: 'full', profile: 'local',
      panes: [pane(name: 'w', fg_cmd: 'sleep')]
    )

    runner = runner_for(<<~YAML)
      windows:
        w: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [w] }
    YAML

    out, = capture_io { runner.status(lines: 2) }
    assert_includes out, 'profile: local'
    assert_includes out, 'layout: full'
  end

  def test_header_omits_profile_when_none_stored
    stub_running(panes: [pane(name: 'w', fg_cmd: 'sleep')])
    runner = runner_for("windows:\n  w: { root: /tmp }\n")

    out, = capture_io { runner.status(lines: 2) }
    refute_includes out, 'profile:'
  end

  def test_truncates_long_running_command_to_status_max
    long_cmd = 'x' * 300
    Mxup::ProcessProbe.stub(:leaf_pid, 9999) do
      Mxup::ProcessProbe.stub(:ps_field, lambda { |_pid, field|
        case field
        when 'args' then long_cmd
        when 'etime' then '00:01'
        when 'lstart' then 'Jan 1 00:00:00 2000'
        else nil
        end
      }) do
        stub_running(panes: [pane(name: 'w', fg_cmd: 'java', pid: 9999)])
        runner = runner_for(<<~YAML)
          windows:
            w: { root: /tmp, command: sleep 600 }
        YAML

        out, = capture_io { runner.status(lines: 2) }
        m = out.match(/^(\s*)command: (.+)$/)
        assert m, 'expected command: line'
        shown = m[2]
        assert_equal Mxup::StatusView::STATUS_COMMAND_MAX, shown.length
        assert_operator long_cmd.length, :>, shown.length
        assert shown.end_with?('...'), 'expected ellipsis when truncated'
        refute_includes shown, long_cmd
      end
    end
  end

  def test_surfaces_content_that_scrolled_past_the_lines_window
    # capture_pane returns a big scroll with the marker buried; StatusView
    # filters blanks then tails, so as long as the marker lives in a
    # non-blank line it should still show up.
    scroll = "UNIQUE_MARKER_XYZ\n" + ("\n" * 200) + "bash$\n"
    stub_running(
      panes: [pane(name: 'w', fg_cmd: 'bash')],
      capture: scroll
    )

    runner = runner_for("windows:\n  w: { root: /tmp }\n")

    out, = capture_io { runner.status(lines: 10) }
    assert_includes out, 'UNIQUE_MARKER_XYZ'
  end
end

# ---------------------------------------------------------------------------
# LayoutManager.show / no-op switch — pure rendering, stubbed tmux
# ---------------------------------------------------------------------------

class LayoutManagerShowTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  def runner_for(yaml)
    Mxup::Runner.new(make_config("session: s\n#{yaml}"))
  end

  def test_show_layouts_prints_all_layouts_with_groups
    stub_tmux(has_session?: false)

    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp }
        b: { root: /tmp }
      layouts:
        full:
          main: { panes: [a, b], split: even-horizontal }
        flat: {}
    YAML

    out, = capture_io { runner.show_layouts }
    assert_includes out, 'full'
    assert_includes out, 'flat'
    assert_includes out, 'main=[a,b]'
    assert_includes out, 'all standalone'
  end

  def test_switching_to_active_layout_is_a_noop
    stub_tmux(
      has_session?: true,
      show_environment: 'full',
      list_panes: [pane(name: 'main', pane_index: 0, title: 'a', fg_cmd: 'sleep')],
      list_windows: [window(name: 'main')]
    )

    runner = runner_for(<<~YAML)
      windows:
        a: { root: /tmp, command: sleep 600 }
      layouts:
        full:
          main: { panes: [a] }
    YAML

    out, = capture_io { runner.switch_layout('full') }
    assert_includes out, "Already using layout 'full'"
  end
end

# ---------------------------------------------------------------------------
# Runner#down — fast branches that don't need a real session
# ---------------------------------------------------------------------------

class RunnerDownTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  def test_noop_when_no_session_running
    stub_tmux(has_session?: false)

    runner = Mxup::Runner.new(make_config(<<~YAML))
      session: s
      windows:
        w: { root: /tmp, command: sleep 600 }
    YAML

    out, = capture_io { runner.down }
    assert_includes out, 'not running'
  end
end

# ---------------------------------------------------------------------------
# Runner#up — profile switch detection (dry-run path, no real tmux)
# ---------------------------------------------------------------------------

class RunnerProfileSwitchTest < Minitest::Test
  include TestHelpers::TmpDir
  include TestHelpers::TmuxStubs

  PROFILED_YAML = <<~YAML.freeze
    session: s
    windows:
      w:
        root: /tmp
        command: base
    profiles:
      local:   {}
      staging: {}
  YAML

  def config_for(profile)
    Mxup::Config.new(write_yaml(PROFILED_YAML), profile: profile)
  end

  def test_announces_profile_switch_when_different_profile_is_live
    stub_tmux(
      has_session?: true,
      show_environment: ->(_s, key) { key == 'MXUP_PROFILE' ? 'staging' : nil },
      list_panes: [], list_windows: [], session_created: Time.now.to_i.to_s
    )

    runner = Mxup::Runner.new(config_for('local'), dry_run: true)
    out, = capture_io { runner.up }

    assert_includes out,
                    "[dry-run] Would tear down profile 'staging' before " \
                    "bringing up 'local'"
  end

  def test_no_switch_message_when_same_profile_is_live
    stub_tmux(
      has_session?: true,
      show_environment: ->(_s, key) { key == 'MXUP_PROFILE' ? 'local' : nil },
      list_panes: [], list_windows: [], session_created: Time.now.to_i.to_s
    )

    runner = Mxup::Runner.new(config_for('local'), dry_run: true)
    out, = capture_io { runner.up }

    refute_includes out, 'Switching profile'
  end

  def test_no_switch_when_session_not_running
    stub_tmux(has_session?: false)

    runner = Mxup::Runner.new(config_for('local'), dry_run: true)
    out, = capture_io { runner.up }

    refute_includes out, 'Switching profile'
  end
end

# ---------------------------------------------------------------------------
# Runner#run_command — window named commands (`mxup <cfg> <window>:<name>`)
# ---------------------------------------------------------------------------

class RunnerRunCommandTest < Minitest::Test
  include TestHelpers::TmpDir

  def config_for
    make_config(<<~YAML)
      session: s
      windows:
        backend:
          root: /tmp
          command: ./server
          commands:
            ok: "exit 0"
            fail: "exit 7"
    YAML
  end

  def test_dry_run_reports_without_executing
    runner = Mxup::Runner.new(config_for, dry_run: true)
    out, = capture_io { runner.run_command('backend', 'ok') }
    assert_includes out, '[dry-run] Would run backend:ok'
    assert_includes out, 'exit 0'
  end

  def test_executes_and_propagates_exit_code
    runner = Mxup::Runner.new(config_for)
    ok = assert_raises(SystemExit) { runner.run_command('backend', 'ok') }
    assert_equal 0, ok.status

    bad = assert_raises(SystemExit) { runner.run_command('backend', 'fail') }
    assert_equal 7, bad.status
  end

  def test_unknown_window_aborts
    runner = Mxup::Runner.new(config_for)
    err = assert_raises(SystemExit) { capture_io { runner.run_command('ghost', 'ok') } }
    refute_equal 0, err.status
  end

  def test_unknown_command_aborts_and_lists_available
    runner = Mxup::Runner.new(config_for)
    _, errs = capture_io do
      assert_raises(SystemExit) { runner.run_command('backend', 'nope') }
    end
    assert_match(/no command 'nope'/, errs)
    assert_match(/Available: ok, fail/, errs)
  end
end

# ---------------------------------------------------------------------------
# CLI — window:command spec parsing
# ---------------------------------------------------------------------------

class CLIWindowCommandTest < Minitest::Test
  def spec(args)
    Mxup::CLI.new.send(:window_command_spec, args)
  end

  def test_parses_config_and_window_command
    assert_equal ['air-dev', 'air-backend', 'rebuild'],
                 spec(['air-dev', 'air-backend:rebuild'])
  end

  def test_parses_window_command_without_config
    assert_equal [nil, 'api', 'test'], spec(['api:test'])
  end

  def test_command_name_may_contain_further_colons
    assert_equal [nil, 'api', 'db:migrate'], spec(['api:db:migrate'])
  end

  def test_returns_nil_without_a_colon_positional
    assert_nil spec(['air-dev'])
    assert_nil spec([])
  end

  def test_returns_nil_when_command_name_is_empty
    assert_nil spec(['api:'])
  end
end
