# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'shellwords'

module Mxup
  # Re-evaluates the commands declared in `config.live_env` and restarts
  # dependent windows when a command's output changes.
  #
  # Typically launched as a detached child process from `Runner#up` via
  # `mxup watch <session>`; can also be invoked directly in the foreground
  # for debugging.
  class Watcher
    POLL_INTERVAL = 2

    def initialize(config, session: config.session, launcher: nil,
                   out: $stdout, err: $stderr, interval: POLL_INTERVAL)
      @config   = config
      @session  = session
      @launcher = launcher || Launcher.new(config)
      @out      = out
      @err      = err
      @interval = interval
      @stop     = false
      @cmd_to_windows = build_index
      @outputs  = @cmd_to_windows.keys.each_with_object({}) { |c, h| h[c] = evaluate(c) }
      @state    = { pid: Process.pid, started_at: Time.now.to_i, last_restart: {} }
    end

    # Path of the watcher state file inside the session's runtime dir.
    def self.state_path(session, runtime_root: RUNTIME_DIR)
      File.join(runtime_root, session, 'watcher.state')
    end

    def self.pid_path(session, runtime_root: RUNTIME_DIR)
      File.join(runtime_root, session, 'watcher.pid')
    end

    def self.log_path(session, runtime_root: RUNTIME_DIR)
      File.join(runtime_root, session, 'watcher.log')
    end

    def run
      install_signal_handlers
      write_state
      log "watching #{@cmd_to_windows.size} command(s) for session #{@session}"

      until @stop
        unless Tmux.has_session?(@session)
          log "session #{@session} is gone; exiting"
          break
        end

        @cmd_to_windows.each_key { |cmd| check(cmd) }
        sleep @interval
      end

      cleanup_state
      0
    end

    # Exposed for tests.
    def tick
      @cmd_to_windows.each_key { |cmd| check(cmd) }
    end

    def commands
      @cmd_to_windows.keys
    end

    private

    def build_index
      idx = Hash.new { |h, k| h[k] = [] }
      @config.windows.each do |win|
        win.live_env.each do |var|
          cmd = @config.live_env[var]
          idx[cmd] << win.name unless idx[cmd].include?(win.name)
        end
      end
      idx
    end

    # Run a live_env command in the config base dir and return its stdout,
    # or nil if it exits non-zero (so a transiently failing command reads as
    # "no value" rather than an empty string change).
    def evaluate(command)
      out = `{ cd #{Shellwords.escape(@config.live_env_dir)} && #{command}; } 2>/dev/null`
      $?.success? ? out : nil
    rescue StandardError
      nil
    end

    def check(command)
      current = evaluate(command)
      previous = @outputs[command]
      return if current == previous

      @outputs[command] = current
      return if current.nil? # command now failing; don't trigger on value->none

      windows = @cmd_to_windows[command]
      log "live_env output changed; restarting: #{windows.join(', ')}"
      windows.each { |wn| restart_window(wn) }
    end

    def restart_window(window_name)
      win = @config.window_by_name(window_name)
      return unless win

      target = pane_target(window_name)
      unless target
        log "  #{window_name}: not in session, skipping"
        return
      end

      Restarter.restart(@session, target, @launcher.command_for(win))
      @state[:last_restart][window_name] = Time.now.to_i
      write_state
    end

    def pane_target(window_name)
      PaneResolver.new(@config, session: @session).pane_target(window_name)
    end

    def install_signal_handlers
      %w[TERM INT].each do |sig|
        Signal.trap(sig) { @stop = true }
      end
    end

    def write_state
      path = self.class.state_path(@session)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(@state.merge(commands: commands)))
    rescue StandardError => e
      log "warn: could not write state: #{e.message}"
    end

    def cleanup_state
      path = self.class.state_path(@session)
      File.delete(path) if File.exist?(path)
    rescue StandardError
      # best-effort
    end

    def log(msg)
      @out.puts "[mxup watch #{@session}] #{Time.now.strftime('%H:%M:%S')} #{msg}"
      @out.flush if @out.respond_to?(:flush)
    end
  end

  # Shared "restart this window in-place" helper. Used by Runner#restart_existing
  # and by the Watcher daemon. Sends two Ctrl-Cs and re-sources the launcher.
  module Restarter
    module_function

    def restart(session, target, command_keys, interrupt_delay: nil)
      delay = interrupt_delay || (defined?(Runner) ? Runner.interrupt_delay : 1.0)
      Tmux.send_interrupt(session, target)
      sleep delay
      Tmux.send_interrupt(session, target)
      sleep delay
      Tmux.send_keys(session, target, command_keys)
    end
  end
end
