#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'test_helper'
require 'rubygems/package'
require 'open3'

class PackagingTest < Minitest::Test
  include TestHelpers::TmpDir

  PROJECT_ROOT = File.expand_path('..', __dir__)
  GEMSPEC = File.join(PROJECT_ROOT, 'mxup.gemspec')
  FORMULA = File.join(PROJECT_ROOT, 'packaging/homebrew/mxup.rb')
  README = File.join(PROJECT_ROOT, 'README.md')

  def test_gemspec_file_list_does_not_depend_on_working_directory
    spec = Dir.chdir(@dir) { Gem::Specification.load(GEMSPEC) }

    assert_includes spec.files, 'bin/mxup'
    assert_includes spec.files, 'lib/mxup.rb'
    assert_includes spec.files, 'lib/mxup/cli.rb'
    assert_operator spec.files.size, :>, 10
  end

  def test_built_gem_contains_and_runs_the_cli
    spec = Gem::Specification.load(GEMSPEC)
    gem_path = File.join(@dir, spec.file_name)

    Dir.chdir(PROJECT_ROOT) { Gem::Package.build(spec, false, false, gem_path) }
    package = Gem::Package.new(gem_path)
    package.extract_files(@dir)

    cli = File.join(@dir, 'bin/mxup')
    refute_empty File.binread(cli)
    stdout, stderr, status = Open3.capture3(Gem.ruby, cli, '--version')

    assert status.success?, stderr
    assert_equal "mxup #{Mxup::VERSION}\n", stdout
  end

  def test_homebrew_formula_has_a_usable_ruby_and_release_archive
    formula = File.read(FORMULA)

    assert_includes formula, 'depends_on "ruby"'
    assert_includes formula, "refs/tags/v#{Mxup::VERSION}.tar.gz"
    refute_includes formula, 'REPLACE_WITH_SHA256'
    assert_match(/sha256 "[0-9a-f]{64}"/, formula)
  end

  def test_readme_uses_current_homebrew_trust_flow
    readme = File.read(README)

    assert_includes readme, 'brew tap Recognized/mxup'
    assert_includes readme, 'brew trust Recognized/mxup'
    assert_includes readme, 'brew install mxup'
    refute_includes readme, 'brew install Recognized/mxup/mxup'
  end
end
