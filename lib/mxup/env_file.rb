# frozen_string_literal: true

module Mxup
  # Reads, validates, and scaffolds the `<config-name>.env` file that supplies
  # values for the config's `required_env` vars.
  #
  # The file is a plain dotenv-style `KEY=value` list. `mxup up` checks every
  # declared required var has a non-empty value here before starting anything;
  # the values themselves reach each window because the launcher script sources
  # this file (see Launcher#build_script).
  class EnvFile
    def initialize(config)
      @config = config
      @path   = config.env_file_path
    end

    # Required vars that are still missing a value (key absent, or value blank).
    def missing
      values = parse
      @config.required_env.reject { |rv| present?(values[rv.name]) }
    end

    # Create the file, or append entries for any required vars not yet present
    # as keys. Existing content and values are preserved. Returns the path.
    def scaffold!
      existing = File.exist?(@path) ? File.read(@path) : nil
      existing = nil if existing && existing.strip.empty?

      present_keys = parse(existing || '').keys
      additions    = @config.required_env.reject { |rv| present_keys.include?(rv.name) }
      return @path if additions.empty? && existing

      parts = []
      parts << if existing
                 existing.rstrip
               else
                 "# Required environment variables for mxup.\n" \
                 '# Fill in the values below, then re-run `mxup up`.'
               end
      additions.each do |rv|
        block = []
        block << "# #{rv.description}" if rv.description && !rv.description.empty?
        block << "#{rv.name}="
        parts << block.join("\n")
      end

      File.write(@path, parts.join("\n\n") + "\n")
      @path
    end

    # Parse the file (or a given string) into a { KEY => value } hash. Blank
    # lines and `#` comments are skipped; surrounding quotes are stripped.
    def parse(contents = nil)
      contents ||= File.exist?(@path) ? File.read(@path) : ''
      contents.each_line.each_with_object({}) do |line, acc|
        line = line.strip
        next if line.empty? || line.start_with?('#')

        key, sep, value = line.partition('=')
        next if sep.empty? || key.strip.empty?

        acc[key.strip] = unquote(value.strip)
      end
    end

    private

    def present?(value)
      !value.nil? && !value.strip.empty?
    end

    def unquote(value)
      if value.length >= 2 &&
         ((value.start_with?('"') && value.end_with?('"')) ||
          (value.start_with?("'") && value.end_with?("'")))
        value[1..-2]
      else
        value
      end
    end
  end
end
