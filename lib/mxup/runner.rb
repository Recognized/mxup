# frozen_string_literal: true

require 'fileutils'
require 'rbconfig'

module Mxup
  # Public programmatic API. Composes the focused helpers — nothing here
  # should contain real business logic, only wiring and delegation.
  class Runner
    # Delay (seconds) between the two Ctrl-C presses during a restart, and
    # between Ctrl-C and sending the new command. In production 1s is enough
    # to let the pane's shell redraw its prompt; tests shorten this to avoid
    # paying multi-second waits for a purely cosmetic settle.
    DEFAULT_INTERRUPT_DELAY = 1.0

    class << self
      attr_writer :interrupt_delay

      def interrupt_delay
        @interrupt_delay || DEFAULT_INTERRUPT_DELAY
      end
    end

    def initialize(config, dry_run: false, layout: nil)
      @config  = config
      @session = config.session
      @dry_run = dry_run
      @layout  = layout
    end

    # --- primary commands --------------------------------------------------

    def up
      handle_profile_switch
      require_env!
      reconciler.up
      ensure_watcher unless @dry_run
      $stdout.puts "Attach with: tmux attach -t #{@session}" unless @dry_run
    end

    def status(lines:)
      status_view.render(lines: lines)
    end

    def down
      unless Tmux.has_session?(@session)
        $stdout.puts "Session #{@session} is not running."
        return
      end

      if @dry_run
        $stdout.puts "[dry-run] Would gracefully stop session #{@session}"
        return
      end

      stop_watcher
      graceful_stop.call
      Tmux.kill_session(@session)
      launcher.cleanup
      $stdout.puts "Session #{@session} killed."
    end

    def restart(window_names)
      abort "Session #{@session} is not running." unless Tmux.has_session?(@session)
      launcher.write_all unless @dry_run

      targets = resolve_restart_targets(window_names)

      targets.each do |win|
        target_ref = resolver.pane_target(win.name)
        if target_ref
          restart_existing(win, target_ref)
        else
          create_missing(win)
        end
      end
    end

    def switch_layout(target_layout)
      layout_manager.switch(target_layout)
    end

    def show_layouts
      layout_manager.show(
        active: Tmux.has_session?(@session) ? resolver.stored_layout : nil
      )
    end

    def target(window_names)
      abort "Session #{@session} is not running." unless Tmux.has_session?(@session)

      requested = Array(window_names).flat_map { |n| n.split(',') }.reject(&:empty?)

      if requested.empty?
        print_all_targets
      else
        print_requested_targets(requested)
      end
    end

    def exec(target_spec, command, lines: 50, timeout: nil, force: false, quiet: false)
      exec_runner.run(target_spec, command,
                      lines: lines, timeout: timeout,
                      force: force, quiet: quiet)
    end

    # Run a window's named command (`mxup <config> <window>:<name>`) in a copy
    # of that window's environment, streaming its output to the calling shell
    # and exiting with its return code. Does not touch the live tmux pane, so
    # it works whether or not the session is up.
    def run_command(window_name, command_name)
      win = @config.window_by_name(window_name) ||
            abort("Window '#{window_name}' not found in config.")

      command = win.commands[command_name] || abort(unknown_command_message(win, command_name))

      script = launcher.build_command_script(win, command)

      if @dry_run
        $stdout.puts "[dry-run] Would run #{window_name}:#{command_name} in #{win.root}:"
        $stdout.puts command
        return
      end

      exit(run_script(script))
    end

    private

    def unknown_command_message(win, command_name)
      available = win.commands.keys
      list = available.empty? ? '(none defined)' : available.join(', ')
      "Window '#{win.name}' has no command '#{command_name}'. Available: #{list}"
    end

    # Execute a generated script through the user's shell, inheriting stdio so
    # output streams live to the caller. Returns the child's exit status.
    def run_script(script)
      shell = ENV['SHELL'] || '/bin/sh'
      system(shell, '-c', script)
      $?.exitstatus || 1
    end

    # --- required env gate -------------------------------------------------

    # Before `up` does anything, every var declared in `required_env` must have
    # a non-empty value in the config's `.env` file. If some are missing, write
    # (or extend) a template so the user has something to fill in, then abort
    # with instructions. Under --dry-run we only report — no file is written.
    def require_env!
      return if @config.required_env.empty?

      env_file = EnvFile.new(@config)
      missing  = env_file.missing
      return if missing.empty?

      if @dry_run
        names = missing.map(&:name).join(', ')
        $stdout.puts "[dry-run] Required env not set: #{names} (#{@config.env_file_path})"
        return
      end

      env_file.scaffold!
      details = missing.map do |rv|
        rv.description ? "  #{rv.name} — #{rv.description}" : "  #{rv.name}"
      end
      abort <<~MSG.chomp
        Missing required environment variable(s):
        #{details.join("\n")}
        Fill in the values in #{@config.env_file_path}, then re-run `mxup up`.
      MSG
    end

    # --- profile switching -------------------------------------------------

    # Before `up` runs, make sure we aren't stepping on a different profile
    # selection of the same group. If the live session was brought up under a
    # different set of profiles, tear it down first so the new selection starts
    # from a clean slate. Selection order doesn't matter — `-p a,b` and
    # `-p b,a` are the same live stack.
    def handle_profile_switch
      return if @config.profiles.empty?
      return unless Tmux.has_session?(@session)

      stored = Tmux.show_environment(@session, 'MXUP_PROFILE')
      return if stored.nil? || stored.split(',').to_set == @config.profiles.to_set

      if @dry_run
        $stdout.puts "[dry-run] Would tear down profile(s) '#{stored}' before " \
                     "bringing up '#{@config.profiles_label}'"
        return
      end

      $stdout.puts "Switching profile: '#{stored}' -> '#{@config.profiles_label}' " \
                   '(tearing down current profile first)...'
      down
    end

    # --- restart helpers ---------------------------------------------------

    def resolve_restart_targets(names)
      return @config.windows if names.nil? || names.empty?

      names.flat_map { |n| n.split(',') }.map do |n|
        @config.windows.find { |w| w.name == n } ||
          abort("Window '#{n}' not found in config.")
      end
    end

    def restart_existing(win, target_ref)
      if @dry_run
        $stdout.puts "[dry-run] Would restart #{win.name}"
        return
      end
      # Two C-c's handle both "foreground is command" and "foreground is a
      # sub-prompt waiting on input"; the sleep gives the shell time to redraw.
      Restarter.restart(@session, target_ref, launcher.command_for(win),
                        interrupt_delay: Runner.interrupt_delay)
      $stdout.puts "  #{win.name}: restarted"
    end

    def create_missing(win)
      if @dry_run
        $stdout.puts "[dry-run] Would create #{win.name}"
      else
        Tmux.new_window(@session, win.name, win.root)
        Tmux.set_pane_title(@session, win.name, 0, win.name)
        Tmux.send_keys(@session, win.name, launcher.command_for(win))
        $stdout.puts "  #{win.name}: created"
      end
    end

    # --- target helpers ----------------------------------------------------

    def print_all_targets
      @config.windows.each do |win|
        t = resolver.pane_target(win.name)
        $stdout.puts(t ? "#{win.name}\t#{@session}:#{t}" : "#{win.name}\t(not running)")
      end
    end

    def print_requested_targets(requested)
      requested.each do |wn|
        @config.windows.find { |w| w.name == wn } ||
          abort("Window '#{wn}' not found in config.")

        t = resolver.pane_target(wn)
        abort("Window '#{wn}' is not currently in the session.") unless t

        if requested.size == 1
          $stdout.puts "#{@session}:#{t}"
        else
          $stdout.puts "#{wn}\t#{@session}:#{t}"
        end
      end
    end

    # --- watcher supervisor -----------------------------------------------

    # Start a background `mxup watch` if the config declares any live_env
    # vars. Always tear down any prior watcher first — its in-memory config
    # may be stale (e.g. the user edited the YAML before re-running `up`).
    def ensure_watcher
      return if @config.live_env.empty?

      stop_watcher
      log_path = Watcher.log_path(@session)
      pid_path = Watcher.pid_path(@session)
      FileUtils.mkdir_p(File.dirname(log_path))

      pid = Process.spawn(*watcher_command,
                          [:out, :err] => [log_path, 'a'],
                          pgroup: true)
      Process.detach(pid)
      File.write(pid_path, "#{pid}\n")
      $stdout.puts "Watcher started (pid #{pid}, watching #{@config.live_env.size} command(s))."
    end

    def stop_watcher
      pid_path = Watcher.pid_path(@session)
      return unless File.exist?(pid_path)

      pid = File.read(pid_path).strip.to_i
      if pid > 0 && watcher_alive?(pid)
        begin
          Process.kill(:TERM, pid)
        rescue Errno::ESRCH, Errno::EPERM
          # already gone
        end
      end
      File.delete(pid_path) if File.exist?(pid_path)
      state = Watcher.state_path(@session)
      File.delete(state) if File.exist?(state)
    end

    def watcher_alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    def watcher_command
      cmd = mxup_executable + ['watch', @session]
      cmd.concat(['-p', @config.profiles_label]) if @config.profiles.any?
      cmd
    end

    def mxup_executable
      # Re-invoke this same Ruby + same gem entry point so a child watcher
      # runs the exact code that started it (important when the user runs
      # mxup from a checkout rather than the installed gem).
      bin = File.expand_path('../../bin/mxup', __dir__)
      File.exist?(bin) ? [RbConfig.ruby, bin] : ['mxup']
    end

    # --- lazily-built collaborators ---------------------------------------

    def resolver
      @resolver ||= PaneResolver.new(@config, session: @session, layout_override: @layout)
    end

    def launcher
      @launcher ||= Launcher.new(@config)
    end

    def layout_manager
      @layout_manager ||= LayoutManager.new(
        @config, session: @session, dry_run: @dry_run, resolver: resolver
      )
    end

    def reconciler
      @reconciler ||= Reconciler.new(
        @config,
        launcher: launcher, resolver: resolver,
        layout_manager: layout_manager, dry_run: @dry_run
      )
    end

    def status_view
      @status_view ||= StatusView.new(@config, resolver: resolver)
    end

    def exec_runner
      @exec_runner ||= ExecRunner.new(@config, resolver: resolver, dry_run: @dry_run)
    end

    def graceful_stop
      @graceful_stop ||= GracefulStop.new(@session)
    end

    # --- backward-compat shims (referenced by the unit tests) -------------

    # These delegate to the launcher / layout manager so tests that poke at
    # Runner's internals via .send(:...) keep working unchanged.
    def assemble_command(win)
      launcher.command_for(win)
    end

    def write_launcher_scripts
      launcher.write_all
    end

    def launcher_script_path(name)
      launcher.script_path(name)
    end

    def session_runtime_dir
      launcher.session_runtime_dir
    end

    def cleanup_runtime_dir
      launcher.cleanup
    end

    def generate_wait_block(_name, spec)
      launcher.build_wait_block(spec)
    end
  end
end
