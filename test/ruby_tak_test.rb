# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

class RubyTAKTest < Minitest::Test
  def setup
    RubyTAK.instance_variable_set(:@configuration, RubyTAK::Configuration.new)
  end

  def test_that_it_has_a_version_number
    refute_nil(::RubyTAK::VERSION)
  end

  def test_logger_returns_a_logger_instance
    assert_instance_of Logger, RubyTAK.logger
  end

  def test_configure_with_path_loads_file
    Dir.mktmpdir do |tmpdir|
      config_file = File.join(tmpdir, "config.rb")
      File.write(config_file, "RubyTAK.configuration.cot_ssl_port = 1234")

      RubyTAK.configure(config_file)

      assert_equal 1234, RubyTAK.configuration.cot_ssl_port
    end
  end

  def test_executable_runs_when_loaded_by_a_rubygems_binstub
    exe = File.expand_path("../exe/ruby_tak", __dir__)
    output, status = Open3.capture2e(RbConfig.ruby, "-e", "load ARGV.shift", exe, "--version")

    assert_predicate status, :success?, output
    assert_includes output, RubyTAK::VERSION
  end

  def test_library_ignores_an_unrelated_gemfile
    lib = File.expand_path("../lib", __dir__)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Gemfile"), 'gem "not-a-real-gem"')
      output, status = Bundler.with_unbundled_env do
        env = { "GEM_PATH" => Gem.path.join(File::PATH_SEPARATOR) }
        Open3.capture2e(env, RbConfig.ruby, "-I", lib, "-e", 'require "ruby_tak"; RubyTAK::CLI; RubyTAK::Client; RubyTAK::Message', chdir: dir)
      end

      assert_predicate status, :success?, output
    end
  end
end
