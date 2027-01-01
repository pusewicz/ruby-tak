# frozen_string_literal: true

require "simplecov"
SimpleCov.start do
  minimum_coverage 100 if ENV["CI"]
end

$LOAD_PATH.unshift(File.expand_path("lib", __dir__))

require "bundler/setup"
require "tmpdir"

# Keep the tests away from the real configuration
TEST_HOME = Dir.mktmpdir("ruby_tak-test")
ENV["HOME"] = TEST_HOME
ENV.delete("XDG_CONFIG_HOME")
ENV.delete("XDG_DATA_HOME")

require "ruby_tak"
require "minitest/autorun"
require "minitest/mock"
require "debug"

Minitest.after_run { FileUtils.remove_entry(TEST_HOME) }
RubyTAK::Users.add("rubytak", "password")

# Every test connects from the same address, so failed logins must not add up
Minitest::Test.prepend(Module.new do
  def before_setup
    RubyTAK::Users::LOGINS.instance_variable_get(:@failures).clear
    super
  end
end)
