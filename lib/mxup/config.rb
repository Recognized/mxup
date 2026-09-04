# frozen_string_literal: true

require 'yaml'
require 'set'
require_relative 'env_file'

module Mxup
  # Parsed mxup YAML config. Pure data; no tmux or filesystem side effects.
  #
  # Config format generations: `mxup_version` names the generation a config was
  # written for, and mxup reads every generation up to its own — so upgrading
  # mxup never forces a config rewrite. The declared major selects how
  # `profiles:` is read; nothing else in the format differs between them.
  #
  # Profiles (optional): a config may declare a `profiles:` map. What selecting
  # one means depends on the generation:
  #
  # * Format 1 (`mxup_version: '1'`) — *additive*, and any number of profiles
  #   may be selected at once. The base `windows:` block is a catalog, and a
  #   window only runs when at least one selected profile opts in to it.
  #   Several profiles opting in to the same window is fine; two of them
  #   overriding the same setting differently is a collision and aborts with an
  #   explanation.
  # * Format 0 (no `mxup_version` — every config written for 0.3.1 or earlier)
  #   — *subtractive*, one profile at a time. Every window in `windows:` runs;
  #   the active profile overrides some of them and drops others with `~`.
  #
  # Either way the merged result is applied before the rest of the Config is
  # built — so the rest of the system (Launcher, Reconciler, StatusView…) never
  # has to know about profiles or generations.
  class Config
    # Config format generations this mxup can read. Generation N ships in mxup
    # N.0.0 and every older one keeps working, so this range only ever grows.
    CURRENT_FORMAT_MAJOR    = 1
    SUPPORTED_FORMAT_MAJORS = (0..CURRENT_FORMAT_MAJOR).freeze

    KNOWN_TOP_LEVEL_KEYS    = %w[mxup_version session setup root live_env required_env windows layouts profiles default_profile].freeze
    KNOWN_WINDOW_KEYS       = %w[root command env wait_for live_env commands].freeze
    KNOWN_LAYOUT_GROUP_KEYS = %w[panes split].freeze
    KNOWN_PROFILE_KEYS      = %w[setup root layouts live_env windows].freeze

    # Profile keys that replace their base value wholesale, so two profiles
    # declaring them differently cannot be reconciled.
    PROFILE_SCALAR_KEYS = %w[setup root layouts].freeze

    # Window keys that are themselves maps, compared entry-by-entry so two
    # profiles can each contribute a different env var to the same window.
    NESTED_WINDOW_KEYS = %w[env commands].freeze

    attr_reader :session, :setup, :root, :windows, :layouts, :layout_names,
                :profiles, :profile_names, :default_profiles, :live_env,
                :live_env_dir, :required_env, :env_file_path, :format_major

    # `profiles` accepts nil, a single name, or a list; `-p a,b` and
    # `-p a -p b` both arrive here as the same selection.
    def initialize(path, profiles: nil)
      raw = YAML.safe_load(File.read(path), permitted_classes: [Symbol])
      @format_major = resolve_format_major!(raw)
      validate_keys!(raw, KNOWN_TOP_LEVEL_KEYS, 'top level')
      resolve_profiles!(raw, profiles)
      @session      = raw.fetch('session')
      @setup        = raw['setup']&.strip
      @live_env_dir = config_base_dir(path)
      @live_env     = parse_live_env(raw['live_env'])
      @required_env = parse_required_env(raw['required_env'])
      @env_file_path = env_file_path_for(path)
      load_env_file_into_env!
      @root         = resolve_root(raw['root'], path)
      @windows      = parse_windows(raw.fetch('windows'))
      validate_windows_present!
      validate_window_live_env!
      @layouts, @layout_names = parse_layouts(raw['layouts'])
    end

    # The selection as stored in the session's tmux environment (MXUP_PROFILE),
    # so `status` can display it and `up` can detect a switch.
    def profiles_label
      @profiles.join(',')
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

    # A config declares the format generation it was written for, and mxup
    # reads every generation up to its own. The declared major therefore
    # *selects* the profile semantics rather than gating the config out, so an
    # mxup upgrade never forces a config rewrite; only a config aimed at a
    # newer mxup is refused. Resolved before any other validation, so such a
    # config explains itself instead of tripping over a key it doesn't know.
    def resolve_format_major!(raw)
      @format_pinned = false
      return CURRENT_FORMAT_MAJOR unless raw.is_a?(Hash)

      declared = raw['mxup_version']
      # No `mxup_version` means the config predates the key, which only existed
      # from major 1 on — so it is read as the original format, major 0.
      @format_pinned = !declared.nil?
      wanted   = declared.nil? ? 0 : parse_mxup_major(declared)
      return wanted if SUPPORTED_FORMAT_MAJORS.include?(wanted)

      raise ArgumentError, format_from_the_future(wanted)
    end

    def legacy_format?
      @format_major.zero?
    end

    def parse_mxup_major(declared)
      # Guarded explicitly: Gem::Version reads a blank string as 0, which would
      # quietly pass as "major 0" instead of flagging the empty value.
      if declared.to_s.strip.empty?
        raise ArgumentError, "mxup_version must name a major version, e.g. '1'"
      end
      unless Gem::Version.correct?(declared.to_s)
        raise ArgumentError, "mxup_version '#{declared}' is not a valid version"
      end

      # Only the major is compared, so anything after it is decoration: '2',
      # '2.0' and '2.7.3' all pin the same format generation.
      Gem::Version.new(declared.to_s).segments.first
    end

    # Only reachable for a generation newer than this mxup knows: older ones
    # are read, not refused.
    def format_from_the_future(wanted)
      <<~MSG.chomp
        This config targets the mxup #{wanted}.x config format, but mxup #{VERSION}
        reads up to #{CURRENT_FORMAT_MAJOR}.x. Update mxup, then try again:
          brew upgrade mxup   # if installed via Homebrew
          gem update mxup     # if installed via RubyGems
      MSG
    end

    # Resolve the selected profiles and merge them into `raw`.
    # Sets @profiles / @profile_names / @default_profiles.
    def resolve_profiles!(raw, requested)
      declared          = raw['profiles'] || {}
      @profile_names    = declared.keys
      @default_profiles = Array(raw['default_profile']).map(&:to_s)
      selected          = normalize_profile_selection(requested)

      if declared.empty?
        unless selected.empty?
          raise ArgumentError,
                "--profile '#{selected.join(', ')}' was given, but this config " \
                'declares no profiles'
        end
        @profiles = []
        return
      end

      validate_legacy_selection!(selected) if legacy_format?
      @profiles = selected.empty? ? default_profile_selection : selected

      unknown = @profiles - @profile_names
      unless unknown.empty?
        raise ArgumentError,
              "Unknown profile(s) #{unknown.map { |n| "'#{n}'" }.join(', ')} " \
              "(available: #{@profile_names.join(', ')})"
      end

      overrides = @profiles.map do |n|
        override = declared.fetch(n)
        [n, override.is_a?(Hash) ? override : {}]
      end

      if legacy_format?
        warn_legacy_profiles unless @format_pinned
        apply_legacy_profile!(raw, *overrides.first)
      else
        apply_profiles!(raw, overrides)
      end
    end

    # Selecting several profiles at once, and pointing `default_profile` at
    # several, both arrived with format 1. Under format 0 exactly one profile is
    # active, so say what to change instead of quietly using just the first.
    def validate_legacy_selection!(selected)
      if selected.size > 1
        raise ArgumentError,
              legacy_single_profile_message(
                "--profile '#{selected.join(', ')}' selects #{selected.size} profiles"
              )
      end
      return unless @default_profiles.size > 1

      raise ArgumentError,
            legacy_single_profile_message(
              "default_profile lists #{@default_profiles.size} profiles"
            )
    end

    def legacy_single_profile_message(subject)
      <<~MSG.chomp
        #{subject}, which the mxup 1.x config format added.
        This config is read as the 0.x format, where one profile is active at a
        time. Run `mxup migrations` to see what 1.x changed, then set
        `mxup_version: '1'` to select several at once.
      MSG
    end

    # Format 0 and format 1 read the same `profiles:` text differently, and this
    # is the only place they diverge — so a config that hasn't opted in is told
    # which meaning it is getting. Two cases stay quiet: a config without
    # `profiles:` (the generations are identical for it, so there is nothing to
    # do) and one that pins `mxup_version: '0'`, which is an informed choice
    # rather than a config that never heard about the key.
    def warn_legacy_profiles
      warn <<~MSG.chomp
        mxup: reading `profiles:` with the 0.x meaning (every window in `windows:` runs;
        the profile overrides some and drops others with `~`). Run `mxup migrations`,
        then set `mxup_version: '1'` to switch to additive profiles.
      MSG
    end

    # Format 0 profile semantics, kept so configs written for mxup 0.3.1 and
    # earlier keep running unchanged: the profile is a partial override on the
    # base config, and every window it does not mention still runs.
    def apply_legacy_profile!(raw, name, override)
      validate_profile!(name, override)

      PROFILE_SCALAR_KEYS.each { |key| raw[key] = override[key] if override.key?(key) }

      if override.key?('live_env')
        raw['live_env'] = (raw['live_env'] || {}).merge(override['live_env'] || {})
      end

      apply_legacy_windows!(raw, override['windows'] || {})
    end

    # `~` drops a window for this profile; any other value is merged onto the
    # base entry, adding the window when the base declares none.
    def apply_legacy_windows!(raw, windows)
      return if windows.empty?

      raw['windows'] ||= {}
      removed = []

      windows.each do |wname, woverride|
        if woverride.nil?
          raw['windows'].delete(wname)
          removed << wname
        else
          raw['windows'][wname] = merge_legacy_window(raw['windows'][wname] || {}, woverride)
        end
      end

      prune_removed_from_layouts!(raw, removed)
    end

    # Shallow merge, except that `env` and `commands` are themselves maps and
    # merge entry by entry — so a profile can tweak one of their keys without
    # redeclaring the rest.
    def merge_legacy_window(base, override)
      base.merge(override) do |key, base_val, prof_val|
        if NESTED_WINDOW_KEYS.include?(key) && base_val.is_a?(Hash) && prof_val.is_a?(Hash)
          base_val.merge(prof_val)
        else
          prof_val
        end
      end
    end

    # Strip only the windows this profile dropped from layout groups, so
    # parse_layouts still reports a pane naming a window that was never in
    # `windows:` as the typo it is — as 0.3.1 did. (The format 1 path prunes by
    # what was *kept*, because there a window is absent until a profile opts in.)
    def prune_removed_from_layouts!(raw, removed)
      return if removed.empty?
      return unless raw['layouts'].is_a?(Hash)
      dropped = removed.to_set

      raw['layouts'].each_value do |layout_def|
        next unless layout_def.is_a?(Hash)
        layout_def.reject! do |_group_name, group_def|
          next false unless group_def.is_a?(Hash) && group_def['panes'].is_a?(Array)
          group_def['panes'].reject! { |pn| dropped.include?(pn) }
          group_def['panes'].empty?
        end
      end
    end

    # Duplicates collapse — naming the same profile twice is not a collision
    # with itself.
    def normalize_profile_selection(requested)
      Array(requested)
        .flat_map { |p| p.to_s.split(',') }
        .map(&:strip).reject(&:empty?).uniq
    end

    def default_profile_selection
      @default_profiles.empty? ? [@profile_names.first] : @default_profiles
    end

    # Merge every selected profile into `raw`, collecting disagreements as we
    # go so a config with several conflicts reports all of them at once rather
    # than one per run.
    def apply_profiles!(raw, selected)
      selected.each { |name, override| validate_profile!(name, override) }

      collisions = []
      claims     = {}

      apply_profile_scalars!(raw, selected, claims, collisions)
      apply_profile_live_env!(raw, selected, claims, collisions)
      windows = resolve_profile_windows(raw, selected, claims, collisions)

      raise ArgumentError, collision_report(collisions) if collisions.any?

      raw['windows'] = windows
      prune_layouts!(raw, windows.keys)
    end

    def validate_profile!(name, override)
      validate_keys!(override, KNOWN_PROFILE_KEYS, "profile '#{name}'")

      return unless override.key?('session')
      raise ArgumentError,
            "Profile '#{name}' cannot override 'session'; profiles of the " \
            'same group must share one tmux session name'
    end

    def apply_profile_scalars!(raw, selected, claims, collisions)
      PROFILE_SCALAR_KEYS.each do |key|
        selected.each do |name, override|
          next unless override.key?(key)
          claim!(claims, collisions, "top-level '#{key}'", name, override[key])
          raw[key] = override[key]
        end
      end
    end

    # Profile live_env entries override the base per variable, so two profiles
    # collide only when they declare the *same* variable differently.
    def apply_profile_live_env!(raw, selected, claims, collisions)
      merged = (raw['live_env'] || {}).dup

      selected.each do |name, override|
        (override['live_env'] || {}).each do |var, command|
          claim!(claims, collisions, "live_env '#{var}'", name, command)
          merged[var] = command
        end
      end

      raw['live_env'] = merged unless merged.empty?
    end

    # Build the effective `windows:` map from the selected profiles. A window
    # is included when at least one profile lists it with a (possibly empty)
    # override; mapping it to null ("db: ~") is an explicit veto, which
    # collides with any profile that includes the same window.
    def resolve_profile_windows(raw, selected, claims, collisions)
      catalog  = raw['windows'] || {}
      vetoes   = {}
      includes = {}

      selected.each do |name, override|
        (override['windows'] || {}).each do |wname, woverride|
          if woverride.nil?
            (vetoes[wname]   ||= []) << name
          else
            (includes[wname] ||= []) << [name, woverride]
          end
        end
      end

      flag_veto_collisions(vetoes, includes, collisions)

      order_included_windows(catalog, includes).each_with_object({}) do |wname, acc|
        acc[wname] = merge_profile_window(
          wname, catalog[wname] || {}, includes[wname], claims, collisions
        )
      end
    end

    def flag_veto_collisions(vetoes, includes, collisions)
      includes.each_key do |wname|
        vetoed_by = vetoes[wname]
        next unless vetoed_by

        collisions << {
          label: "window '#{wname}'",
          text:  "vetoed by #{vetoed_by.join(', ')}, but included by " \
                 "#{includes[wname].map(&:first).join(', ')}"
        }
      end
    end

    # Catalog order first, so window and pane ordering stays stable no matter
    # which profile happened to mention a window first. Windows a profile
    # declares from scratch follow, in the order they were encountered.
    def order_included_windows(catalog, includes)
      catalog.keys.select { |n| includes.key?(n) } + (includes.keys - catalog.keys)
    end

    # Layer every including profile's override onto the catalog entry. Keys are
    # claimed one at a time (and `env`/`commands` entry by entry) so profiles
    # touching different settings of the same window merge cleanly.
    def merge_profile_window(wname, base, entries, claims, collisions)
      entries.each_with_object(base.dup) do |(pname, override), merged|
        override.each do |key, value|
          if NESTED_WINDOW_KEYS.include?(key) && value.is_a?(Hash)
            nested = (merged[key] || {}).dup
            value.each do |nkey, nvalue|
              claim!(claims, collisions, "window '#{wname}' → #{key}.#{nkey}", pname, nvalue)
              nested[nkey] = nvalue
            end
            merged[key] = nested
          else
            claim!(claims, collisions, "window '#{wname}' → #{key}", pname, value)
            merged[key] = value
          end
        end
      end
    end

    # Record "profile P set LABEL to VALUE". A later profile setting the same
    # label to a *different* value is the collision we report; setting it to
    # the same value silently agrees.
    def claim!(claims, collisions, label, profile, value)
      previous = claims[label]
      if previous && previous.last != value
        collisions << { label: label, first: previous, second: [profile, value] }
      end
      claims[label] = [profile, value]
    end

    def collision_report(collisions)
      lines = ["Profile collision: the selected profiles " \
               "(#{@profiles.join(', ')}) disagree.", '']

      collisions.each do |c|
        lines.concat(c[:text] ? ["  #{c[:label]}: #{c[:text]}"] : disagreement_lines(c))
        lines << ''
      end

      lines << 'Select fewer profiles, or make the conflicting values agree.'
      lines.join("\n")
    end

    def disagreement_lines(collision)
      first, second = collision.values_at(:first, :second)
      width         = [first.first.length, second.first.length].max

      ["  #{collision[:label]}"] + [first, second].map do |profile, value|
        "    #{profile.ljust(width)}  sets #{format_collision_value(value)}"
      end
    end

    def format_collision_value(value)
      text = value.inspect
      text.length > 70 ? "#{text[0, 67]}..." : text
    end

    # Strip window names that no selected profile included from layout groups
    # so parse_layouts doesn't raise "window not found". A group whose panes
    # list becomes empty is dropped from the layout entirely.
    def prune_layouts!(raw, kept_names)
      return unless raw['layouts'].is_a?(Hash)
      kept = kept_names.to_set

      raw['layouts'].each_value do |layout_def|
        next unless layout_def.is_a?(Hash)
        layout_def.reject! do |_group_name, group_def|
          next false unless group_def.is_a?(Hash) && group_def['panes'].is_a?(Array)
          group_def['panes'].select! { |pn| kept.include?(pn) }
          group_def['panes'].empty?
        end
      end
    end

    # Under additive profiles an empty selection is a realistic mistake (a
    # profile that declares no `windows:` runs nothing), so say so plainly
    # instead of letting the reconciler fail on a session with zero windows.
    def validate_windows_present!
      return unless @windows.empty?

      if @profiles.any? && !legacy_format?
        raise ArgumentError,
              "Profile(s) #{@profiles.join(', ')} include no windows — nothing " \
              'would run. Each profile lists the windows it runs under `windows:`.'
      end

      raise ArgumentError, 'Config declares no windows'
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
