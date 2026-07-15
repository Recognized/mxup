# frozen_string_literal: true

require 'yaml'
require 'set'
require_relative 'env_file'

module Mxup
  # Parsed mxup YAML config. Pure data; no tmux or filesystem side effects.
  #
  # Profiles (optional): a config may declare a `profiles:` map where each
  # entry is a partial override on top of the base `setup`, `windows`, and
  # `layouts`. A single active profile is resolved at parse time and its
  # overrides are merged in before the rest of the Config is built — so the
  # rest of the system (Launcher, Reconciler, StatusView…) never has to know
  # about profiles.
  class Config
    KNOWN_TOP_LEVEL_KEYS    = %w[session setup root live_env required_env windows layouts profiles default_profile].freeze
    KNOWN_WINDOW_KEYS       = %w[root command env wait_for live_env commands].freeze
    KNOWN_LAYOUT_GROUP_KEYS = %w[panes split].freeze
    KNOWN_PROFILE_KEYS      = %w[setup root layouts live_env windows].freeze

    attr_reader :session, :setup, :root, :windows, :layouts, :layout_names,
                :profile, :profile_names, :default_profile, :live_env,
                :live_env_dir, :required_env, :env_file_path

    def initialize(path, profile: nil)
      raw = YAML.safe_load(File.read(path), permitted_classes: [Symbol])
      validate_keys!(raw, KNOWN_TOP_LEVEL_KEYS, 'top level')
      resolve_profile!(raw, profile)
      @session      = raw.fetch('session')
      @setup        = raw['setup']&.strip
      @live_env_dir = config_base_dir(path)
      @live_env     = parse_live_env(raw['live_env'])
      @required_env = parse_required_env(raw['required_env'])
      @env_file_path = env_file_path_for(path)
      load_env_file_into_env!
      @root         = resolve_root(raw['root'], path)
      @windows      = parse_windows(raw.fetch('windows'))
      validate_window_live_env!
      @layouts, @layout_names = parse_layouts(raw['layouts'])
    end

    def default_layout
      @layout_names.first
    end

    def groups_for(layout_name)
      return [] if layout_name.nil?
      @layouts.fetch(layout_name)
    end

    # Returns an ordered list of entries describing how windows should appear
    # in tmux under the given layout. Each entry is one of:
    #   { type: :group,      name: <group name>, group: PaneGroup }
    #   { type: :standalone, name: <window name> }
    def effective_window_order(layout_name)
      groups  = groups_for(layout_name)
      grouped = groups.flat_map(&:window_names).to_set
      entries = groups.map { |g| { type: :group, name: g.name, group: g } }
      @windows.each do |w|
        entries << { type: :standalone, name: w.name } unless grouped.include?(w.name)
      end
      entries
    end

    def window_by_name(name)
      @windows.find { |w| w.name == name }
    end

    # Returns [group, index_within_group] or nil.
    def find_group_for_window(layout_name, window_name)
      groups_for(layout_name).each do |g|
        idx = g.window_names.index(window_name)
        return [g, idx] if idx
      end
      nil
    end

    private

    # Pick the active profile (if any) and merge its overrides into `raw`.
    # Sets @profile / @profile_names / @default_profile.
    def resolve_profile!(raw, requested)
      profiles = raw['profiles'] || {}
      @profile_names    = profiles.keys
      @default_profile  = raw['default_profile'] || @profile_names.first

      if profiles.empty?
        if requested
          raise ArgumentError,
                "--profile '#{requested}' was given, but this config declares no profiles"
        end
        @profile = nil
        return
      end

      @profile = requested || @default_profile
      unless profiles.key?(@profile)
        raise ArgumentError,
              "Unknown profile '#{@profile}' (available: #{@profile_names.join(', ')})"
      end

      apply_profile_overrides!(raw, profiles.fetch(@profile))
    end

    def apply_profile_overrides!(raw, override)
      return unless override.is_a?(Hash)

      validate_keys!(override, KNOWN_PROFILE_KEYS, "profile '#{@profile}'")

      if override.key?('session')
        raise ArgumentError,
              "Profile '#{@profile}' cannot override 'session'; profiles of the " \
              'same group must share one tmux session name'
      end

      raw['setup']   = override['setup']   if override.key?('setup')
      raw['root']    = override['root']    if override.key?('root')
      raw['layouts'] = override['layouts'] if override.key?('layouts')

      if override.key?('live_env')
        base_le = raw['live_env'] || {}
        prof_le = override['live_env'] || {}
        raw['live_env'] = base_le.merge(prof_le)
      end

      removed = []
      (override['windows'] || {}).each do |wname, woverride|
        raw['windows'] ||= {}
        if woverride.nil?
          # Explicit null ("dev-kit: ~") drops this window for this profile.
          # `parse_windows` skips absent keys; `prune_layouts!` keeps layouts
          # from referencing the now-missing name.
          raw['windows'].delete(wname)
          removed << wname
        else
          base = raw['windows'][wname] || {}
          raw['windows'][wname] = merge_window(base, woverride)
        end
      end

      prune_layouts!(raw, removed) if removed.any?
    end

    # Strip any removed window names from layout groups so parse_layouts
    # doesn't raise "window not found". A group whose panes list becomes
    # empty is dropped from the layout entirely.
    def prune_layouts!(raw, removed)
      return unless raw['layouts'].is_a?(Hash)
      removed_set = removed.to_set

      raw['layouts'].each_value do |layout_def|
        next unless layout_def.is_a?(Hash)
        layout_def.reject! do |_group_name, group_def|
          next false unless group_def.is_a?(Hash) && group_def['panes'].is_a?(Array)
          group_def['panes'] -= removed_set.to_a
          group_def['panes'].empty?
        end
      end
    end

    # Shallow merge with a special case: `env` and `commands` are themselves
    # hashes that should be merged (so a profile can tweak one key without
    # redeclaring the rest).
    def merge_window(base, override)
      base.merge(override) do |key, base_val, prof_val|
        if %w[env commands].include?(key) && base_val.is_a?(Hash) && prof_val.is_a?(Hash)
          base_val.merge(prof_val)
        else
          prof_val
        end
      end
    end

    def parse_windows(hash)
      hash.map do |name, opts|
        opts ||= {}
        validate_keys!(opts, KNOWN_WINDOW_KEYS, "window '#{name}'")
        Window.new(
          name:     name,
          root:     resolve_window_root(opts.fetch('root')),
          command:  opts['command']&.strip,
          env:      opts['env'] || {},
          wait_for: WaitSpec.parse(opts['wait_for']),
          live_env: Array(opts['live_env']).map(&:to_s),
          commands: parse_window_commands(opts['commands'], name)
        )
      end
    end

    # Per-window named commands: { name => shell command }. Each is a one-off
    # task runnable via `mxup <config> <window>:<name>`. It executes in a copy
    # of the window's environment (root, setup, live_env, env) with its output
    # streamed to the calling shell — it does not touch the live tmux pane.
    def parse_window_commands(raw, window_name)
      return {} if raw.nil?
      unless raw.is_a?(Hash)
        raise ArgumentError,
              "window '#{window_name}': commands must be a map of NAME => command, " \
              "got #{raw.class}"
      end

      raw.each_with_object({}) do |(name, command), acc|
        if command.nil? || command.to_s.strip.empty?
          raise ArgumentError,
                "window '#{window_name}': command '#{name}' must specify a shell command"
        end
        acc[name.to_s] = command.to_s.strip
      end
    end

    # Top-level live_env: { VAR_NAME => shell command }. The command's stdout
    # becomes the variable's value; it is re-evaluated on every (re)start and
    # polled by the watcher, so rotating whatever it reads restarts dependents.
    # Commands run in the config's base dir (see #live_env_dir), so relative
    # paths inside them resolve there regardless of a window's own root.
    def parse_live_env(raw)
      return {} if raw.nil?
      unless raw.is_a?(Hash)
        raise ArgumentError, "live_env must be a map of VAR => command, got #{raw.class}"
      end

      raw.each_with_object({}) do |(name, command), acc|
        if command.nil? || command.to_s.strip.empty?
          raise ArgumentError, "live_env '#{name}' must specify a command"
        end
        acc[name.to_s] = command.to_s.strip
      end
    end

    # Env vars that must hold a value before `mxup up` will start anything.
    # Two forms:
    #   required_env: [DATABASE_URL, API_KEY]          # names only
    #   required_env: { API_KEY: "from the dashboard" } # name => description
    # Descriptions (optional) are written as comments into the scaffolded
    # env file so the user knows what each value is for.
    def parse_required_env(raw)
      case raw
      when nil
        []
      when Array
        raw.map { |name| RequiredVar.new(name: name.to_s, description: nil) }
      when Hash
        raw.map do |name, desc|
          RequiredVar.new(name: name.to_s, description: desc&.to_s&.strip)
        end
      else
        raise ArgumentError,
              'required_env must be a list of names or a map of NAME => description, ' \
              "got #{raw.class}"
      end
    end

    # The `<config-name>.env` file sits next to the config file itself, so
    # several configs sharing a directory (e.g. ~/.config/mxup) don't collide.
    def env_file_path_for(config_path)
      expanded = File.expand_path(config_path)
      File.join(File.dirname(expanded), "#{File.basename(expanded, '.*')}.env")
    end

    def validate_window_live_env!
      pool = @live_env.keys.to_set
      @windows.each do |win|
        win.live_env.each do |var|
          next if pool.include?(var)
          raise ArgumentError,
                "Window '#{win.name}': live_env '#{var}' not declared in top-level live_env"
        end
      end
    end

    # Top-level `root` is resolved relative to the config file's "project
    # directory" — that's the directory containing the config, except when
    # the config lives in a project-local `.mxup/` directory, in which case
    # we use its parent. That way a checked-in `.mxup/dev.yml` can write
    # `root: .` and mean "the repo root", not "the .mxup/ folder".
    def resolve_root(raw_root, config_path)
      return nil unless raw_root
      expanded = expand_env_vars(raw_root.to_s, 'root')
      File.expand_path(expanded, config_base_dir(config_path))
    end

    # Merge the config's `.env` file into the process environment so that
    # `$VAR` references in `root:` fields resolve from the same place the
    # `required_env` gate validates — otherwise a value the user filled into
    # the scaffolded `.env` file would be invisible here (it is only sourced
    # inside each tmux pane) and root expansion would fail with "not set".
    #
    # The live shell environment wins: a var already exported (e.g. via
    # direnv) is never overwritten. Blank file values are skipped so the
    # required_env gate can still report them as missing rather than letting
    # an empty path silently resolve against the wrong base.
    def load_env_file_into_env!
      return if @required_env.empty?
      return unless File.exist?(@env_file_path)

      EnvFile.new(self).parse.each do |key, value|
        next if value.nil? || value.strip.empty?
        ENV[key] ||= value
      end
    end

    # Substitute $VAR and ${VAR} references from the process environment.
    # An unset variable is a hard error: silently expanding to "" would
    # resolve the path against the wrong base, so we fail loudly instead.
    def expand_env_vars(value, context)
      value.gsub(/\$\{(\w+)\}|\$(\w+)/) do
        name = Regexp.last_match(1) || Regexp.last_match(2)
        ENV[name] || raise(ArgumentError,
                           "#{context}: environment variable '#{name}' is not set")
      end
    end

    def validate_keys!(hash, allowed, context)
      return unless hash.is_a?(Hash)
      extra = hash.keys.map(&:to_s) - allowed
      return if extra.empty?
      raise ArgumentError,
            "#{context}: unknown key(s) #{extra.map(&:inspect).join(', ')} " \
            "(allowed: #{allowed.join(', ')})"
    end

    def config_base_dir(config_path)
      dir = File.dirname(File.expand_path(config_path))
      File.basename(dir) == LOCAL_CONFIG_DIR ? File.dirname(dir) : dir
    end

    # When the config declares a top-level `root`, relative window roots are
    # resolved against it. Absolute paths and `~/...` are unaffected because
    # File.expand_path ignores the base in those cases.
    def resolve_window_root(window_root)
      base = @root || Dir.pwd
      expanded = expand_env_vars(window_root.to_s, 'window root')
      File.expand_path(expanded, base)
    end

    def parse_layouts(raw)
      return [{}, []] if raw.nil?

      valid_windows = @windows.map(&:name).to_set
      layouts = {}
      order   = []

      raw.each do |layout_name, groups_hash|
        order << layout_name
        groups_hash ||= {}
        seen   = Set.new
        groups = []

        groups_hash.each do |group_name, group_opts|
          group_opts ||= {}
          validate_keys!(group_opts, KNOWN_LAYOUT_GROUP_KEYS,
                         "layout '#{layout_name}' group '#{group_name}'")
          pane_names = Array(group_opts['panes'])

          pane_names.each do |pn|
            unless valid_windows.include?(pn)
              raise ArgumentError,
                    "Layout '#{layout_name}': window '#{pn}' not found in windows"
            end
            if seen.include?(pn)
              raise ArgumentError,
                    "Layout '#{layout_name}': window '#{pn}' appears in multiple groups"
            end
            seen << pn
          end

          groups << PaneGroup.new(
            name:         group_name,
            window_names: pane_names,
            split:        group_opts['split'] || 'tiled'
          )
        end

        layouts[layout_name] = groups
      end

      [layouts, order]
    end
  end

  Window      = Struct.new(:name, :root, :command, :env, :wait_for, :live_env, :commands, keyword_init: true)
  PaneGroup   = Struct.new(:name, :window_names, :split,           keyword_init: true)
  RequiredVar = Struct.new(:name, :description,                    keyword_init: true)

  # A readiness check attached to a window.
  WaitSpec = Struct.new(:type, :target, :timeout, :interval, :label, keyword_init: true) do
    CHECK_TYPES = %w[tcp http path script].freeze
    OPTION_KEYS = %w[timeout interval label].freeze
    ALLOWED_KEYS = (CHECK_TYPES + OPTION_KEYS).freeze

    def self.parse(raw)
      case raw
      when nil
        nil
      when String
        new(type: :tcp, target: raw, timeout: nil, interval: 2, label: raw)
      when Hash
        extra = raw.keys.map(&:to_s) - ALLOWED_KEYS
        unless extra.empty?
          raise ArgumentError,
                "wait_for: unknown key(s) #{extra.map(&:inspect).join(', ')} " \
                "(allowed: #{ALLOWED_KEYS.join(', ')})"
        end
        found = CHECK_TYPES & raw.keys
        unless found.size == 1
          raise ArgumentError,
                "wait_for must specify exactly one of: #{CHECK_TYPES.join(', ')}"
        end
        type          = found.first
        target        = raw[type]
        default_label = type == 'script' ? 'readiness check' : target
        new(
          type:     type.to_sym,
          target:   target,
          timeout:  raw['timeout'],
          interval: raw['interval'] || 2,
          label:    raw['label'] || default_label
        )
      else
        raise ArgumentError, "wait_for must be a string or hash, got #{raw.class}"
      end
    end
  end
end
