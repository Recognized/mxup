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
      mxup_version: '1'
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
        local:
          windows: { w: {} }
        staging:
          root: ./staging
          windows: { w: {} }
    YAML
    base_dir = File.dirname(path)

    local = Mxup::Config.new(path, profiles: 'local')
    assert_equal File.expand_path('local',     base_dir), local.root
    assert_equal File.expand_path('local/api', base_dir), local.windows.first.root

    staging = Mxup::Config.new(path, profiles: 'staging')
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
# Config — mxup_version gate
# ---------------------------------------------------------------------------

class ConfigMxupVersionTest < Minitest::Test
  include TestHelpers::TmpDir

  # Writes the config verbatim — no `mxup_version` is injected, so this class
  # controls the key (including omitting it) exactly as a user's file would.
  def config_with(version_line, extra = '')
    path = write_yaml(<<~YAML, pin_version: false)
      #{version_line}
      session: s
      windows:
        w: { root: /tmp, command: base }
      #{extra}
    YAML
    Mxup::Config.new(path)
  end

  # The newest config format generation mxup can read, e.g. 1 for mxup 1.x.
  def current_format
    Mxup::Config::CURRENT_FORMAT_MAJOR
  end

  # Run a block with a stubbed newest-readable generation. Needed to exercise
  # generations mxup doesn't have yet, and to check the numeric comparison at
  # boundaries the single real generation can't reach.
  def with_format_major(fake)
    previous = [current_format, Mxup::Config::SUPPORTED_FORMAT_MAJORS]
    set_format_consts(fake, (0..fake).freeze)
    yield
  ensure
    set_format_consts(*previous)
  end

  def set_format_consts(current, supported)
    Mxup::Config.send(:remove_const, :CURRENT_FORMAT_MAJOR)
    Mxup::Config.const_set(:CURRENT_FORMAT_MAJOR, current)
    Mxup::Config.send(:remove_const, :SUPPORTED_FORMAT_MAJORS)
    Mxup::Config.const_set(:SUPPORTED_FORMAT_MAJORS, supported)
  end

  # --- the point of the mechanism: older configs keep working --------------

  def test_absent_mxup_version_is_read_as_format_0
    config = config_with('')
    assert_equal 0, config.format_major
    assert_equal 's', config.session,
                 'a config written before the key existed must still load'
  end

  def test_every_generation_up_to_the_current_one_is_readable
    (0..current_format).each do |major|
      line = major.zero? ? '' : "mxup_version: '#{major}'"
      assert_equal major, config_with(line).format_major,
                   "format #{major} should be readable by mxup #{Mxup::VERSION}"
    end
  end

  def test_an_older_generation_is_read_rather_than_refused
    with_format_major(3) do
      assert_equal 1, config_with("mxup_version: '1'").format_major,
                   'an mxup that reads 3.x must still read a 1.x config'
    end
  end

  def test_current_generation_matches_the_running_major
    assert_equal Gem::Version.new(Mxup::VERSION).segments.first, current_format,
                 'generation N ships in mxup N.0.0'
  end

  # --- refusing only what it cannot read ----------------------------------

  def test_newer_generation_aborts_with_an_update_hint
    err = assert_raises(ArgumentError) { config_with("mxup_version: '#{current_format + 1}.0.0'") }
    assert_match(/targets the mxup #{current_format + 1}\.x config format/, err.message)
    assert_match(/reads up to #{current_format}\.x/, err.message)
    assert_match(/brew upgrade mxup/, err.message)
    assert_match(/gem update mxup/,   err.message)
    refute_match(/mxup migrations/, err.message,
                 'nothing to migrate — mxup is the thing that is behind')
  end

  # Generations compare numerically, not as strings: "10" sorts *before* "9"
  # lexically, which would flip the decision in both directions.
  def test_generation_10_is_newer_than_9
    with_format_major(9) do
      err = assert_raises(ArgumentError) { config_with("mxup_version: '10.0.0'") }
      assert_match(/targets the mxup 10\.x config format/, err.message)
      assert_match(/reads up to 9\.x/, err.message)
    end
  end

  def test_generation_9_is_readable_by_an_mxup_that_reads_10
    with_format_major(10) do
      assert_equal 9, config_with("mxup_version: '9.0.0'").format_major,
                   'numerically 9 < 10, even though "9" > "10" as strings'
    end
  end

  def test_double_digit_generation_reads_itself
    with_format_major(10) do
      assert_equal 10, config_with("mxup_version: '10'").format_major
      assert_equal 10, config_with("mxup_version: '10.2.3'").format_major
    end
  end

  # --- how the value itself is read ---------------------------------------

  def test_exactly_the_running_version_is_accepted
    assert_equal current_format,
                 config_with("mxup_version: '#{Mxup::VERSION}'").format_major
  end

  def test_bare_major_is_fine
    assert_equal current_format, config_with("mxup_version: '#{current_format}'").format_major
    assert_equal current_format, config_with("mxup_version: #{current_format}").format_major
  end

  def test_minor_and_patch_are_decoration
    %W['#{current_format}.0' '#{current_format}.0.0'
       '#{current_format}.99' '#{current_format}.99.99'].each do |v|
      assert_equal current_format, config_with("mxup_version: #{v}").format_major,
                   "#{v} names the current generation and should be read as it"
    end
  end

  # '1.10' is major 1 — a multi-digit *minor* must not be read as the major.
  def test_multi_digit_minor_does_not_shift_the_major
    with_format_major(1) do
      assert_equal 1, config_with("mxup_version: '1.10.0'").format_major
    end
  end

  def test_generation_resolves_before_unknown_key_validation
    err = assert_raises(ArgumentError) do
      config_with("mxup_version: '#{current_format + 1}.0.0'", 'a_key_from_the_future: yes')
    end
    assert_match(/config format/, err.message,
                 'a config for a newer generation should say so, not "unknown key"')
    refute_match(/unknown key/, err.message)
  end

  def test_malformed_version_string_is_rejected
    err = assert_raises(ArgumentError) { config_with("mxup_version: 'not-a-version'") }
    assert_match(/is not a valid version/, err.message)
  end

  def test_blank_version_is_rejected
    err = assert_raises(ArgumentError) { config_with("mxup_version: ''") }
    assert_match(/must name a major version/, err.message)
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

  def profiled_yaml(profiles: nil, extra_profiles: '')
    make_config(<<~YAML, profiles: profiles)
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

  def make_config(yaml, profiles: nil)
    Mxup::Config.new(write_yaml(yaml), profiles: profiles)
  end

  def test_no_profiles_section_means_no_profile
    config = make_config(base_yaml)
    assert_equal [],     config.profiles
    assert_equal [],     config.profile_names
    assert_equal 'base-cmd',   config.windows.first.command
    assert_equal 'base-foo',   config.windows.first.env['FOO']
  end

  def test_passing_profile_without_profiles_block_raises
    assert_raises(ArgumentError) { make_config(base_yaml, profiles: 'local') }
  end

  def test_default_profile_is_first_declared
    config = profiled_yaml
    assert_equal %w[local],         config.profiles
    assert_equal %w[local staging], config.profile_names
    assert_equal [],                config.default_profiles
  end

  def test_explicit_default_profile_wins_over_first
    config = make_config(<<~YAML)
      session: s
      default_profile: staging
      windows:
        w: { root: /tmp, command: base }
      profiles:
        local:   { windows: { w: {} } }
        staging: { windows: { w: {} } }
    YAML
    assert_equal %w[staging], config.default_profiles
    assert_equal %w[staging], config.profiles
  end

  def test_default_profile_may_list_several_profiles
    config = make_config(<<~YAML)
      session: s
      default_profile: [api, web]
      windows:
        api: { root: /tmp }
        web: { root: /tmp }
        db:  { root: /tmp }
      profiles:
        api: { windows: { api: {} } }
        web: { windows: { web: {} } }
        db:  { windows: { db:  {} } }
    YAML
    assert_equal %w[api web], config.profiles
    assert_equal %w[api web], config.windows.map(&:name)
  end

  def test_unknown_profile_raises
    assert_raises(ArgumentError) { profiled_yaml(profiles: 'ghost') }
  end

  def test_profile_overrides_env_and_preserves_untouched_keys
    win = profiled_yaml(profiles: 'local').windows.first
    assert_equal 'local-foo', win.env['FOO'], 'overridden by profile'
    assert_equal 'base-bar',  win.env['BAR'], 'inherited from base'
    assert_equal 'base-cmd',  win.command,    'untouched by profile'
  end

  def test_profile_overrides_command_and_adds_env
    win = profiled_yaml(profiles: 'staging').windows.first
    assert_equal 'staging-cmd',   win.command
    assert_equal 'base-foo',      win.env['FOO']
    assert_equal 'staging-extra', win.env['EXTRA']
  end

  def test_profile_overriding_session_raises
    assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: 'local')
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          local:
            session: forbidden
      YAML
    end
  end

  # --- additive selection ---------------------------------------------------

  def test_base_windows_only_run_when_a_profile_includes_them
    config = make_config(<<~YAML, profiles: 'minimal')
      session: s
      windows:
        keep: { root: /tmp, command: echo keep }
        skip: { root: /tmp, command: echo skip }
      profiles:
        minimal:
          windows:
            keep: {}
    YAML

    assert_equal %w[keep], config.windows.map(&:name)
    assert_nil             config.window_by_name('skip')
  end

  def test_profile_including_no_windows_raises
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: 'empty')
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          empty: {}
      YAML
    end
    assert_match(/include no windows/, err.message)
  end

  def test_selecting_several_profiles_unions_their_windows
    config = make_config(<<~YAML, profiles: %w[api web])
      session: s
      windows:
        api: { root: /tmp }
        web: { root: /tmp }
        db:  { root: /tmp }
      profiles:
        api: { windows: { api: {} } }
        web: { windows: { web: {} } }
        db:  { windows: { db:  {} } }
    YAML

    assert_equal %w[api web], config.windows.map(&:name)
    assert_equal %w[api web], config.profiles
  end

  def test_comma_separated_selection_is_the_same_as_a_list
    yaml = <<~YAML
      session: s
      windows:
        api: { root: /tmp }
        web: { root: /tmp }
      profiles:
        api: { windows: { api: {} } }
        web: { windows: { web: {} } }
    YAML
    assert_equal %w[api web], make_config(yaml, profiles: 'api,web').profiles
    assert_equal %w[api web], make_config(yaml, profiles: ['api', 'web']).profiles
  end

  def test_selection_keeps_base_window_order_not_selection_order
    config = make_config(<<~YAML, profiles: %w[web api])
      session: s
      windows:
        api: { root: /tmp }
        web: { root: /tmp }
      profiles:
        api: { windows: { api: {} } }
        web: { windows: { web: {} } }
    YAML
    assert_equal %w[api web], config.windows.map(&:name)
  end

  def test_duplicate_selection_of_one_profile_collapses
    config = profiled_yaml(profiles: 'local,local')
    assert_equal %w[local],   config.profiles
    assert_equal 'local-foo', config.windows.first.env['FOO']
  end

  def test_two_profiles_including_the_same_window_is_not_a_collision
    config = make_config(<<~YAML, profiles: %w[a b])
      session: s
      windows:
        shared: { root: /tmp, command: base }
      profiles:
        a: { windows: { shared: {} } }
        b: { windows: { shared: {} } }
    YAML
    assert_equal %w[shared], config.windows.map(&:name)
    assert_equal 'base',     config.windows.first.command
  end

  def test_one_profile_overriding_a_shared_window_is_not_a_collision
    config = make_config(<<~YAML, profiles: %w[plain tuned])
      session: s
      windows:
        shared: { root: /tmp, command: base }
      profiles:
        plain: { windows: { shared: {} } }
        tuned: { windows: { shared: { command: tuned-cmd } } }
    YAML
    assert_equal 'tuned-cmd', config.windows.first.command
  end

  def test_profiles_overriding_different_keys_of_one_window_merge
    config = make_config(<<~YAML, profiles: %w[a b])
      session: s
      windows:
        w: { root: /tmp, command: base }
      profiles:
        a: { windows: { w: { command: from-a } } }
        b: { windows: { w: { env: { FOO: from-b } } } }
    YAML
    assert_equal 'from-a', config.windows.first.command
    assert_equal 'from-b', config.windows.first.env['FOO']
  end

  def test_profiles_setting_the_same_key_to_the_same_value_agree
    config = make_config(<<~YAML, profiles: %w[a b])
      session: s
      windows:
        w: { root: /tmp }
      profiles:
        a: { windows: { w: { command: same } } }
        b: { windows: { w: { command: same } } }
    YAML
    assert_equal 'same', config.windows.first.command
  end

  def test_profiles_may_contribute_different_env_vars_to_one_window
    config = make_config(<<~YAML, profiles: %w[a b])
      session: s
      windows:
        w: { root: /tmp, env: { BASE: base } }
      profiles:
        a: { windows: { w: { env: { FROM_A: 1 } } } }
        b: { windows: { w: { env: { FROM_B: 2 } } } }
    YAML
    env = config.windows.first.env
    assert_equal 'base', env['BASE']
    assert_equal 1,      env['FROM_A']
    assert_equal 2,      env['FROM_B']
  end

  # --- collisions -----------------------------------------------------------

  def test_conflicting_command_overrides_collide
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[a b])
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          a: { windows: { w: { command: cmd-a } } }
          b: { windows: { w: { command: cmd-b } } }
      YAML
    end
    assert_match(/Profile collision/,     err.message)
    assert_match(/window 'w' → command/,  err.message)
    assert_match(/a\s+sets "cmd-a"/,      err.message)
    assert_match(/b\s+sets "cmd-b"/,      err.message)
  end

  def test_conflicting_env_var_overrides_collide
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[a b])
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          a: { windows: { w: { env: { SHARED: from-a } } } }
          b: { windows: { w: { env: { SHARED: from-b } } } }
      YAML
    end
    assert_match(/window 'w' → env\.SHARED/, err.message)
  end

  def test_veto_versus_include_collides
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[with-db no-db])
        session: s
        windows:
          db: { root: /tmp }
        profiles:
          with-db: { windows: { db: {} } }
          no-db:   { windows: { db: ~ } }
      YAML
    end
    assert_match(/window 'db'/,                     err.message)
    assert_match(/vetoed by no-db, but included by with-db/, err.message)
  end

  def test_two_profiles_vetoing_the_same_window_is_not_a_collision
    config = make_config(<<~YAML, profiles: %w[a b])
      session: s
      windows:
        keep: { root: /tmp }
        db:   { root: /tmp }
      profiles:
        a: { windows: { keep: {}, db: ~ } }
        b: { windows: { db: ~ } }
    YAML
    assert_equal %w[keep], config.windows.map(&:name)
  end

  def test_conflicting_top_level_root_overrides_collide
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[a b])
        session: s
        windows:
          w: { root: /tmp }
        profiles:
          a: { root: /tmp/a, windows: { w: {} } }
          b: { root: /tmp/b, windows: { w: {} } }
      YAML
    end
    assert_match(/top-level 'root'/, err.message)
  end

  def test_conflicting_live_env_overrides_collide
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[a b])
        session: s
        live_env:
          TOKEN: cat ~/.token
        windows:
          w: { root: /tmp, live_env: [TOKEN] }
        profiles:
          a: { live_env: { TOKEN: cat ~/.a }, windows: { w: {} } }
          b: { live_env: { TOKEN: cat ~/.b }, windows: { w: {} } }
      YAML
    end
    assert_match(/live_env 'TOKEN'/, err.message)
  end

  def test_collision_report_lists_every_conflict_at_once
    err = assert_raises(ArgumentError) do
      make_config(<<~YAML, profiles: %w[a b])
        session: s
        windows:
          w: { root: /tmp }
          x: { root: /tmp }
        profiles:
          a: { windows: { w: { command: w-a }, x: { command: x-a } } }
          b: { windows: { w: { command: w-b }, x: { command: x-b } } }
      YAML
    end
    assert_match(/window 'w' → command/, err.message)
    assert_match(/window 'x' → command/, err.message)
  end

  # --- layouts & live_env under selection -----------------------------------

  def test_excluded_windows_are_pruned_from_layout_groups
    config = make_config(<<~YAML, profiles: 'services')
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
        services:
          windows:
            api: {}
    YAML

    assert_equal %w[api],      config.windows.map(&:name)
    assert_equal %w[services], config.groups_for('full').map(&:name),
                 'empty group should be pruned entirely'
  end

  def test_partially_included_layout_group_shrinks_but_survives
    config = make_config(<<~YAML, profiles: 'slim')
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
            a: {}
            c: {}
    YAML

    group = config.groups_for('full').first
    assert_equal 'grp',    group.name
    assert_equal %w[a c],  group.window_names
  end

  def test_profile_merges_top_level_live_env
    config = make_config(<<~YAML, profiles: 'staging')
      session: s
      live_env:
        TOKEN: cat ~/.token
        EXTRA: cat ~/.extra
      windows:
        w:
          root: /tmp
          live_env: [TOKEN]
      profiles:
        staging:
          live_env:
            TOKEN: cat ~/.staging-token
          windows:
            w: {}
    YAML
    assert_equal 'cat ~/.staging-token',
                 config.live_env['TOKEN'],   'profile overrides per key'
    assert_equal 'cat ~/.extra',
                 config.live_env['EXTRA'],   'untouched keys inherited'
  end

  def test_profile_can_replace_window_live_env_list
    config = make_config(<<~YAML, profiles: 'staging')
      session: s
      live_env:
        A: cat ~/.a
        B: cat ~/.b
      windows:
        w:
          root: /tmp
          live_env: [A, B]
      profiles:
        staging:
          windows:
            w:
              live_env: [A]
    YAML
    assert_equal %w[A], config.windows.first.live_env
  end

  def test_profile_can_replace_layouts_entirely
    config = make_config(<<~YAML, profiles: 'flat')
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
          windows:
            a: {}
    YAML
    assert_equal %w[solo],                config.layout_names
    assert_equal 'solo',                  config.default_layout
    assert_equal %w[a],                   config.groups_for('solo').first.window_names
  end

  def test_profile_merges_window_named_commands
    config = make_config(<<~YAML, profiles: 'staging')
      session: s
      windows:
        w:
          root: /tmp
          commands:
            rebuild: ./build
            test: ./test
      profiles:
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

  def test_profile_may_declare_a_window_absent_from_the_base_catalog
    config = make_config(<<~YAML, profiles: 'extra')
      session: s
      windows:
        base: { root: /tmp }
      profiles:
        extra:
          windows:
            base: {}
            only-here: { root: /tmp, command: echo hi }
    YAML
    assert_equal %w[base only-here], config.windows.map(&:name)
    assert_equal 'echo hi',          config.window_by_name('only-here').command
  end
end

# ---------------------------------------------------------------------------
# Config — profiles under the 0.x format (no `mxup_version`)
# ---------------------------------------------------------------------------

# A config written for mxup 0.3.1 or earlier declares no `mxup_version`, and
# must keep the profile semantics it was written against: they are
# *subtractive*, so every window in `windows:` runs and the one active profile
# overrides some of them and drops others with `~`. These tests pin that
# contract; the additive format 1 behaviour is covered by ConfigProfilesTest
# above.
class ConfigLegacyProfilesTest < Minitest::Test
  include TestHelpers::TmpDir

  BASE = <<~YAML
    session: legacy
    setup: echo base
    windows:
      api: { root: /tmp, command: run-api }
      web: { root: /tmp, command: run-web, env: { A: '1', B: '2' } }
      kit: { root: /tmp, command: run-kit }
    layouts:
      main:
        pair: { panes: [api, web] }
        solo: { panes: [kit] }
    profiles:
      local: {}
      staging:
        setup: echo staging
        windows:
          web: { command: run-web-staging, env: { B: override } }
          kit: ~
    default_profile: local
  YAML

  # `pin_version: false` is the whole point of this class: no `mxup_version` is
  # injected, so the file is read as format 0 exactly as a user's old one is.
  # The deprecation notice goes to stderr, so swallow it here — the tests that
  # care about it below assert on it directly.
  def legacy_config(yaml = BASE, profiles: nil)
    path   = write_yaml(yaml, pin_version: false)
    config = nil
    capture_io { config = Mxup::Config.new(path, profiles: profiles) }
    config
  end

  def window_names(config)
    config.windows.map(&:name)
  end

  def test_a_config_without_the_key_is_read_as_format_0
    assert_equal 0, legacy_config.format_major
  end

  # The heart of the compatibility promise, and the one place where reading a
  # 0.x config as format 1 would silently run a different session.
  def test_a_profile_that_lists_nothing_runs_every_window
    config = legacy_config(profiles: ['local'])
    assert_equal %w[api web kit], window_names(config)
    assert_equal 'run-web', config.window_by_name('web').command,
                 'an empty profile overrides nothing'
  end

  def test_a_window_no_profile_mentions_still_runs
    config = legacy_config(profiles: ['staging'])
    assert_includes window_names(config), 'api',
                    'format 0 windows run unless the profile drops them'
  end

  def test_profile_overrides_merge_onto_the_base_window
    web = legacy_config(profiles: ['staging']).window_by_name('web')
    assert_equal 'run-web-staging', web.command
    assert_equal({ 'A' => '1', 'B' => 'override' }, web.env,
                 'env merges entry by entry rather than replacing')
  end

  def test_null_drops_the_window_for_that_profile
    refute_includes window_names(legacy_config(profiles: ['staging'])), 'kit'
  end

  def test_dropping_a_window_prunes_it_from_layout_groups
    groups = legacy_config(profiles: ['staging']).groups_for('main')
    assert_equal %w[pair], groups.map(&:name),
                 "the 'solo' group held only the dropped window, so it goes"
    assert_equal %w[api web], groups.first.window_names
  end

  def test_scalar_keys_replace_their_base_value
    assert_equal 'echo staging', legacy_config(profiles: ['staging']).setup
    assert_equal 'echo base',    legacy_config(profiles: ['local']).setup
  end

  def test_default_profile_is_used_when_none_is_requested
    assert_equal %w[local], legacy_config.profiles
  end

  def test_the_first_profile_wins_when_no_default_is_declared
    config = legacy_config(<<~YAML)
      session: legacy
      windows:
        a: { root: /tmp, command: ca }
      profiles:
        alpha: {}
        beta: { setup: echo beta }
    YAML
    assert_equal %w[alpha], config.profiles
  end

  def test_a_profile_may_declare_a_window_absent_from_the_base
    config = legacy_config(<<~YAML, profiles: ['extra'])
      session: legacy
      windows:
        a: { root: /tmp, command: ca }
      profiles:
        extra:
          windows:
            z: { root: /tmp, command: cz }
    YAML
    assert_equal %w[a z], window_names(config)
  end

  def test_profile_live_env_merges_over_the_base_per_variable
    config = legacy_config(<<~YAML, profiles: ['p1'])
      session: legacy
      live_env: { TOK: 'echo t1', OTHER: 'echo o' }
      windows:
        a: { root: /tmp, command: ca, live_env: [TOK] }
      profiles:
        p1: { live_env: { TOK: 'echo p1tok' } }
    YAML
    assert_equal({ 'TOK' => 'echo p1tok', 'OTHER' => 'echo o' }, config.live_env)
  end

  # `session` is not a profile key, so the key check rejects it before the
  # dedicated "profiles share one session" message can fire. 0.3.1 ordered the
  # two checks the same way and produced the same wording.
  def test_a_profile_may_not_override_session
    err = assert_raises(ArgumentError) do
      legacy_config(<<~YAML, profiles: ['p'])
        session: legacy
        windows:
          a: { root: /tmp, command: ca }
        profiles:
          p: { session: other }
      YAML
    end
    assert_match(/profile 'p': unknown key\(s\) "session"/, err.message)
  end

  def test_an_unknown_profile_name_is_rejected
    err = assert_raises(ArgumentError) { legacy_config(profiles: ['nope']) }
    assert_match(/Unknown profile\(s\) 'nope'/, err.message)
    assert_match(/local, staging/, err.message)
  end

  # A layout pane naming a window that was never declared stayed an error in
  # 0.3.1 — only the windows a profile *drops* are pruned, so a typo is still
  # a typo rather than being silently swallowed.
  def test_a_layout_pane_naming_an_undeclared_window_is_still_an_error
    err = assert_raises(ArgumentError) do
      legacy_config(<<~YAML, profiles: ['p'])
        session: legacy
        windows:
          a: { root: /tmp, command: ca }
        layouts:
          main: { g: { panes: [a, typo] } }
        profiles:
          p: { windows: { a: {} } }
      YAML
    end
    assert_match(/window 'typo' not found in windows/, err.message)
  end

  # The one deliberate difference from 0.3.1, which built a Config with no
  # windows and left `mxup up` to make an empty session out of it.
  def test_a_profile_that_drops_every_window_is_an_error
    err = assert_raises(ArgumentError) do
      legacy_config(<<~YAML, profiles: ['empty'])
        session: legacy
        windows:
          a: { root: /tmp, command: ca }
        profiles:
          empty: { windows: { a: ~ } }
      YAML
    end
    assert_equal 'Config declares no windows', err.message,
                 'the format 1 wording is about profiles opting in; not this'
  end

  # --- format 1 features refused rather than half-applied -----------------

  def test_selecting_several_profiles_is_rejected_with_a_migration_hint
    err = assert_raises(ArgumentError) { legacy_config(profiles: ['local,staging']) }
    assert_match(/selects 2 profiles/,      err.message)
    assert_match(/read as the 0\.x format/,  err.message)
    assert_match(/mxup migrations/,          err.message)
    assert_match(/mxup_version: '1'/,        err.message)
  end

  def test_a_default_profile_list_is_rejected_with_a_migration_hint
    err = assert_raises(ArgumentError) do
      legacy_config(<<~YAML)
        session: legacy
        windows:
          a: { root: /tmp, command: ca }
        profiles:
          p: {}
          q: {}
        default_profile: [p, q]
      YAML
    end
    assert_match(/default_profile lists 2 profiles/, err.message)
    assert_match(/mxup_version: '1'/,                err.message)
  end

  # --- the deprecation notice ---------------------------------------------

  def test_a_profile_using_config_is_told_which_meaning_it_gets
    path = write_yaml(BASE, pin_version: false)
    _, err = capture_io { Mxup::Config.new(path) }
    assert_match(/0\.x meaning/,      err)
    assert_match(/mxup migrations/,   err)
    assert_match(/mxup_version: '1'/, err)
  end

  # Without `profiles:` the two generations are identical, so there is nothing
  # to warn about and nothing the user would change.
  def test_a_config_without_profiles_is_not_warned
    path = write_yaml(<<~YAML, pin_version: false)
      session: legacy
      windows:
        a: { root: /tmp, command: ca }
    YAML
    _, err = capture_io { Mxup::Config.new(path) }
    assert_empty err
  end

  def test_pinning_format_0_explicitly_is_not_warned
    path = write_yaml(<<~YAML, pin_version: false)
      mxup_version: '0'
      session: legacy
      windows:
        a: { root: /tmp, command: ca }
      profiles:
        p: {}
    YAML
    config = nil
    _, err = capture_io { config = Mxup::Config.new(path) }
    assert_equal 0, config.format_major
    assert_empty err, 'an explicit 0 is a deliberate choice, not an oversight'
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
      x:
        root: /tmp
        command: base
    profiles:
      local:   { windows: { w: {} } }
      staging: { windows: { w: {} } }
      extra:   { windows: { x: {} } }
  YAML

  def config_for(profiles)
    Mxup::Config.new(write_yaml(PROFILED_YAML), profiles: profiles)
  end

  def stub_live_profile(stored)
    stub_tmux(
      has_session?: true,
      show_environment: ->(_s, key) { key == 'MXUP_PROFILE' ? stored : nil },
      list_panes: [], list_windows: [], session_created: Time.now.to_i.to_s
    )
  end

  def test_announces_profile_switch_when_different_profile_is_live
    stub_live_profile('staging')

    runner = Mxup::Runner.new(config_for('local'), dry_run: true)
    out, = capture_io { runner.up }

    assert_includes out,
                    "[dry-run] Would tear down profile(s) 'staging' before " \
                    "bringing up 'local'"
  end

  def test_no_switch_message_when_same_profile_is_live
    stub_live_profile('local')

    runner = Mxup::Runner.new(config_for('local'), dry_run: true)
    out, = capture_io { runner.up }

    refute_includes out, 'Switching profile'
  end

  def test_no_switch_when_the_same_set_is_live_in_a_different_order
    stub_live_profile('extra,local')

    runner = Mxup::Runner.new(config_for(%w[local extra]), dry_run: true)
    out, = capture_io { runner.up }

    refute_includes out, 'Switching profile'
  end

  def test_switch_when_the_live_selection_is_a_subset
    stub_live_profile('local')

    runner = Mxup::Runner.new(config_for(%w[local extra]), dry_run: true)
    out, = capture_io { runner.up }

    assert_includes out,
                    "[dry-run] Would tear down profile(s) 'local' before " \
                    "bringing up 'local,extra'"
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

# ---------------------------------------------------------------------------
# Migrations — config format history (`mxup migrations`)
# ---------------------------------------------------------------------------

class MigrationsTest < Minitest::Test
  def render
    out = StringIO.new
    Mxup::Migrations.render(out: out)
    out.string
  end

  # Every generation mxup can read, apart from the original, needs an entry
  # saying what it changed — that list is what `mxup migrations` prints and
  # what the profile deprecation notice points a 0.x config at.
  def test_covers_every_readable_generation_above_the_first
    assert_equal (1..Mxup::Config::CURRENT_FORMAT_MAJOR).to_a,
                 Mxup::Migrations::ENTRIES.map { |e| e[:to] },
                 'every generation above 0 needs an entry explaining what it changed'
  end

  def test_entries_form_an_unbroken_chain
    Mxup::Migrations::ENTRIES.each do |entry|
      assert_equal entry[:from] + 1, entry[:to],
                   "entry #{entry[:from]} -> #{entry[:to]} skips a major"
    end
  end

  def test_every_change_explains_before_now_and_the_fix
    Mxup::Migrations::ENTRIES.flat_map { |e| e[:changes] }.each do |change|
      %i[title before now fix].each do |key|
        refute_nil   change[key],          "change is missing #{key}"
        refute_empty change[key].to_s.strip, "change has a blank #{key}"
      end
    end
  end

  def test_render_describes_each_major_transition_and_its_fixes
    out = render
    assert_match(/0\.x -> 1\.x/, out)
    assert_match(/Profiles select windows additively/, out)
    assert_match(/Before:/, out)
    assert_match(/Now:/,    out)
    assert_match(/Fix:/,    out)
    assert_match(/mxup #{Regexp.escape(Mxup::VERSION)}/, out)
  end

  def test_render_wraps_prose_to_a_readable_width
    render.each_line do |line|
      assert_operator line.chomp.length, :<=, 88,
                      "line is too long for a terminal: #{line.inspect}"
    end
  end

  def test_cli_renders_migrations_without_needing_a_config
    out, = capture_io { Mxup::CLI.new.run(['migrations']) }
    assert_match(/0\.x -> 1\.x/, out)
  end
end
