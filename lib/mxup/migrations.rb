# frozen_string_literal: true

module Mxup
  # The config format's history, one entry per major version, plus the renderer
  # behind `mxup migrations`.
  #
  # mxup bumps its major version only when the config format changes in a
  # breaking way (see Config#require_mxup_version!), so every major above the
  # first has exactly one entry here describing what changed and how to update
  # a config written for the previous one. When cutting a new major, add an
  # entry — the version gate points users straight at this list.
  module Migrations
    # `from`/`to` are majors. `changes` each have a title and, for readability
    # at the terminal, pre-wrapped `before` / `now` / `fix` prose.
    ENTRIES = [
      {
        from: 0,
        to: 1,
        changes: [
          {
            title: 'Profiles select windows additively instead of subtracting them',
            before: 'Every window in `windows:` ran. A profile overrode some of ' \
                    'them and dropped others with `~`, so `staging: {}` meant ' \
                    '"run everything, unchanged".',
            now:    '`windows:` is a catalog and nothing in it runs on its own. ' \
                    'Each profile lists the windows it runs, and several profiles ' \
                    'can be selected at once (`-p a,b`) — the live set is their ' \
                    'union. A window no selected profile lists stays down.',
            fix:    'In every profile, list the windows it should run: `name: {}` ' \
                    'to include one as declared in the catalog, or a non-empty ' \
                    'block to include it with overrides. A profile that listed ' \
                    'nothing (`staging: {}`) must now name every window it wants, ' \
                    'and a profile that dropped windows with `name: ~` should ' \
                    'instead list the ones it keeps. `~` still parses, but it now ' \
                    'means "veto": it collides if another selected profile ' \
                    'includes that window.'
          },
          {
            title: '`default_profile` may name several profiles',
            before: 'A single profile name.',
            now:    'A name or a list of names, selected together when ' \
                    '`--profile` is omitted.',
            fix:    'Nothing to change — a single name still works.'
          },
          {
            title: '`mxup_version` is required',
            before: 'The key did not exist.',
            now:    'A config with no `mxup_version` is read as the 0.x format, ' \
                    'so mxup 1.x refuses it. This is what makes the profile ' \
                    'change above impossible to hit silently.',
            fix:    "Add `mxup_version: '1'` once the config is migrated."
          }
        ]
      }
    ].freeze

    class << self
      def render(out: $stdout)
        out.puts "mxup #{VERSION} — config format changes by major version."
        out.puts

        ENTRIES.each { |entry| render_entry(entry, out) }

        out.puts 'A config runs when its `mxup_version` major matches the running'
        out.puts 'mxup. Set it to the major you have migrated to.'
      end

      private

      def render_entry(entry, out)
        out.puts "#{entry[:from]}.x -> #{entry[:to]}.x"
        out.puts

        entry[:changes].each_with_index do |change, i|
          out.puts "  #{i + 1}. #{change[:title]}"
          %i[before now fix].each do |key|
            out.puts wrap(change[key], label: "#{key.to_s.capitalize}:")
          end
          out.puts
        end
      end

      # Hanging-indent wrap so each paragraph's continuation lines line up under
      # its text rather than under the label.
      def wrap(text, label:, width: 76, indent: 5)
        prefix   = "#{' ' * indent}#{label.ljust(8)}"
        continue = ' ' * prefix.length
        lines    = []

        text.split(' ').each do |word|
          if lines.empty?
            lines << prefix + word
          elsif (lines.last.length + 1 + word.length) > width
            lines << continue + word
          else
            lines[-1] = "#{lines.last} #{word}"
          end
        end

        lines.join("\n")
      end
    end
  end
end
