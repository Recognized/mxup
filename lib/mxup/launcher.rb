# frozen_string_literal: true

require 'fileutils'
require 'shellwords'

module Mxup
  # Generates and manages per-window launcher scripts.
  #
  # Each declared window with non-trivial content (setup snippet, wait_for,
  # env vars, or a command) gets a launcher script at
  #   ~/.local/share/mxup/<session>/<window>_launcher.sh
  #
  # The keys sent to tmux are simply ". <path>", so we can rewrite the script
  # on every `mxup up` without having to re-send anything to healthy panes.
  class Launcher
    def initialize(config, runtime_root: RUNTIME_DIR)
      @config       = config
      @runtime_root = runtime_root
    end

    def session_runtime_dir
      File.join(@runtime_root, @config.session)
    end

    def script_path(window_name)
      File.join(session_runtime_dir, "#{window_name}_launcher.sh")
    end

    # Returns the shell keys to send to a fresh pane for this window. Empty
    # string for a window that has nothing to execute (bare interactive shell).
    def command_for(window)
      content?(window) ? ". #{script_path(window.name)}" : ''
    end

    # Materialise launcher scripts for every window that needs one. Safe to
    # call repeatedly; overwrites existing files.
    def write_all
      FileUtils.mkdir_p(session_runtime_dir)
      @config.windows.each do |win|
        next unless content?(win)
        path = script_path(win.name)
        File.write(path, build_script(win))
        File.chmod(0o755, path)
      end
    end

    def cleanup
      dir = session_runtime_dir
      FileUtils.rm_rf(dir) if Dir.exist?(dir)
    end

    # Build (but don't write) the shell text for a window's launcher script.
    # Exposed for inspection/tests; production callers use #write_all.
    def build_script(window)
      compose(
        ["# mxup launcher for #{window.name}"],
        cd_lines(window),
        required_env_lines,
        setup_lines,
        wait_lines(window),
        live_env_lines(window),
        env_lines(window),
        command_lines(window.command)
      )
    end

    # Build the shell text for one of a window's named `commands`. It mirrors
    # the launcher's environment (root, required_env, setup, live_env, env) but
    # runs the given one-off command instead of the window's main command, and
    # omits the wait_for readiness gate (that guards the long-running command,
    # not arbitrary tasks). Meant to be run as a subprocess, not sent to tmux.
    def build_command_script(window, command)
      compose(
        ["# mxup command for #{window.name}"],
        cd_lines(window),
        required_env_lines,
        setup_lines,
        live_env_lines(window),
        env_lines(window),
        command_lines(command)
      )
    end

    # Shell snippet (array of lines) implementing a wait_for check.
    def build_wait_block(spec)
      check = probe_for(spec)
      lines = []
      lines << "echo 'Waiting for #{spec.label}...'"
      lines << "_mxup_wait_start=$(date +%s)"
      lines << ''

      if spec.timeout
        lines << "until #{check}; do"
        lines << "  _mxup_elapsed=$(($(date +%s) - _mxup_wait_start))"
        lines << "  if [ \"$_mxup_elapsed\" -ge #{spec.timeout.to_i} ]; then"
        lines << "    echo 'Timed out waiting for #{spec.label} after #{spec.timeout.to_i}s' >&2"
        lines << '    break'
        lines << '  fi'
        lines << "  echo \"  still waiting... (${_mxup_elapsed}s of #{spec.timeout.to_i}s)\""
        lines << "  sleep #{spec.interval}"
        lines << 'done'
      else
        lines << "until #{check}; do"
        lines << "  echo \"  still waiting... ($(($(date +%s) - _mxup_wait_start))s)\""
        lines << "  sleep #{spec.interval}"
        lines << 'done'
      end

      lines << ''
      lines << "echo '#{spec.label} is ready.'"
      lines
    end

    private

    # Join the section line-arrays into one script. Each helper returns [] when
    # its section is absent, or a leading '' followed by its lines when present,
    # so blank-line separators fall out naturally.
    def compose(*sections)
      sections.flatten(1).join("\n") + "\n"
    end

    def cd_lines(window)
      ["cd #{Shellwords.escape(window.root)}"]
    end

    # Required env vars: source the (already-validated) env file so every
    # window inherits the values. Done before setup/command so they can
    # reference them. `set -a` auto-exports each assignment to children.
    def required_env_lines
      return [] unless @config.required_env.any?
      path = Shellwords.escape(@config.env_file_path)
      ['', "set -a; [ -f #{path} ] && . #{path}; set +a"]
    end

    def setup_lines
      return [] unless @config.setup && !@config.setup.empty?
      ['', *@config.setup.split("\n")]
    end

    def wait_lines(window)
      return [] unless window.wait_for
      ['', *build_wait_block(window.wait_for)]
    end

    def live_env_lines(window)
      return [] unless window.live_env.any?
      dir = Shellwords.escape(@config.live_env_dir)
      exports = window.live_env.map do |var|
        command = @config.live_env.fetch(var)
        # This launcher is sourced by the pane's interactive shell (often
        # zsh), whose quoting/word-splitting rules differ from sh's. Rather
        # than embed the raw command — and have that shell mangle its quotes —
        # ship it as an opaque base64 blob and decode+run it under a fixed
        # `sh`. Only [A-Za-z0-9+/=] ever travels through the outer shell.
        encoded = [command].pack('m0')
        %(export #{var}="$({ cd #{dir} && echo #{encoded} | base64 -d | sh; } 2>/dev/null)")
      end
      ['', *exports]
    end

    def env_lines(window)
      return [] unless window.env.any?
      ['', *window.env.map { |k, v| "export #{k}=#{Shellwords.escape(v)}" }]
    end

    def command_lines(command)
      return [] unless command && !command.empty?
      ['', command]
    end

    def content?(window)
      @config.required_env.any? ||
        (@config.setup && !@config.setup.empty?) ||
        window.wait_for ||
        window.env.any? ||
        window.live_env.any? ||
        (window.command && !window.command.empty?)
    end

    def probe_for(spec)
      case spec.type
      when :tcp
        host, port = spec.target.split(':', 2)
        "nc -z #{host} #{port} 2>/dev/null"
      when :http
        "curl -sf #{Shellwords.escape(spec.target)} >/dev/null 2>&1"
      when :path
        "[ -e #{Shellwords.escape(spec.target)} ]"
      when :script
        spec.target
      end
    end
  end
end
