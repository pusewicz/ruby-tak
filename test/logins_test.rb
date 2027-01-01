# frozen_string_literal: true

require "test_helper"

class LoginsTest < Minitest::Test
  def setup
    @logins = RubyTAK::Logins.new
    @checks = 0
  end

  def check(address, *fingerprint, result)
    @logins.check(address, *fingerprint) do
      @checks += 1
      result
    end
  end

  def test_correct_credentials_are_checked_only_once
    2.times { assert check("a", "user", "pw", true) }

    assert_equal 1, @checks
  end

  def test_an_address_with_too_many_failures_is_refused_for_a_while
    (RubyTAK::Logins::MAX_FAILURES + 5).times { check("a", "user", "wrong", false) }

    assert_equal RubyTAK::Logins::MAX_FAILURES, @checks
    refute check("a", "user", "pw", true)
    Time.stub(:now, Time.now + RubyTAK::Logins::WINDOW + 1) { assert check("a", "user", "pw", true) }
  end

  def test_other_addresses_and_known_credentials_still_work
    check("a", "user", "pw", true)
    RubyTAK::Logins::MAX_FAILURES.times { check("a", "user", "wrong", false) }

    assert check("a", "user", "pw", false)
    assert check("b", "other", "pw", true)
  end

  def test_remembers_a_limited_number_of_credentials
    (RubyTAK::Logins::MAX_REMEMBERED + 1).times { check("a", "user", it.to_s, true) }

    assert_equal 1, @logins.instance_variable_get(:@remembered).size
  end
end
