# frozen_string_literal: true

require "test_helper"

class UsersTest < Minitest::Test
  def test_authenticate_accepts_correct_credentials
    assert RubyTAK::Users.authenticate?("rubytak", "password")
  end

  def test_authenticate_rejects_wrong_password
    refute RubyTAK::Users.authenticate?("rubytak", "wrong")
  end

  def test_authenticate_rejects_unknown_username_with_nil_password
    refute RubyTAK::Users.authenticate?("nobody", nil)
  end

  def test_authenticate_rejects_nil_username_and_nil_password
    refute RubyTAK::Users.authenticate?(nil, nil)
  end

  def with_users
    Dir.mktmpdir do |dir|
      RubyTAK.configuration.stub(:users_path, Pathname.new(dir).join("users.json")) { yield RubyTAK::Users }
    end
  end

  def test_changes_made_at_the_same_time_are_all_kept
    with_users do |users|
      names = (1..8).map { "user#{it}" }
      names.map { |name| Thread.new { users.add(name, "pw") } }.each(&:join)

      assert_equal names, users.all.keys.sort
    end
  end

  def test_login_stops_accepting_a_password_once_it_is_changed
    with_users do |users|
      users.add("alice", "old")

      assert users.login?("alice", "old", "192.0.2.1")
      users.change_password("alice", "new")

      refute users.login?("alice", "old", "192.0.2.1")
      refute users.login?("alice", nil, "192.0.2.1")
    end
  end

  def test_there_are_no_users_by_default
    with_users { |users| assert_empty users.all }
  end

  def test_add_stores_a_hash_in_a_private_file
    with_users do |users|
      users.add("alice", "s3cret")
      path = RubyTAK.configuration.users_path

      assert users.authenticate?("alice", "s3cret")
      refute_includes path.read, "s3cret"
      assert_equal 0o100600, path.stat.mode
    end
  end

  def test_add_rejects_bad_names_duplicates_and_empty_passwords
    with_users do |users|
      users.add("alice", "x")

      [["alice", "y"], ["a/b", "y"], ["bob", ""]].each do |name, password|
        assert_raises(RubyTAK::Users::InvalidUser) { users.add(name, password) }
      end
    end
  end

  def test_change_password
    with_users do |users|
      users.add("alice", "old", groups: %w[Red])
      users.change_password("alice", "new")

      refute users.authenticate?("alice", "old")
      assert users.authenticate?("alice", "new")
      assert_equal %w[Red admin], users.groups("alice")
    end
  end

  def test_change_groups_falls_back_to_the_default_group
    with_users do |users|
      users.add("alice", "x", groups: %w[Red Blue Red])

      assert_equal %w[Red Blue admin], users.groups("alice")
      users.change_groups("alice", [])

      assert_equal [RubyTAK::Users::DEFAULT_GROUP], users.groups("alice")
    end
  end

  def test_only_the_first_user_becomes_an_admin
    with_users do |users|
      users.add("alice", "x")
      users.add("bob", "x")

      assert_equal [RubyTAK::Users::DEFAULT_GROUP, "admin"], users.groups("alice")
      assert users.admin?("alice")
      refute users.admin?("bob")
      refute users.admin?("nobody")
    end
  end

  def test_remove
    with_users do |users|
      users.add("alice", "x")
      users.remove("alice")

      refute users.exist?("alice")
      assert_raises(RubyTAK::Users::InvalidUser) { users.remove("alice") }
    end
  end

  def test_unreadable_file_raises_instead_of_dropping_every_user
    with_users do
      RubyTAK.configuration.users_path.write("{")

      assert_raises(RubyTAK::Users::InvalidUser) { RubyTAK::Users.all }
    end
  end
end
