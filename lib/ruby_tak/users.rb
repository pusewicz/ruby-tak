# frozen_string_literal: true

require "json"
require "openssl"
require "securerandom"

module RubyTAK
  # Accounts for both the CoT port and the HTTPS APIs. The file is read on every
  # call, so changes made with `ruby_tak user` apply without a restart.
  module Users
    class InvalidUser < RubyTAK::Error; end

    DEFAULT_GROUP = "__ANON__" # the name TAK Server uses for its default group
    USERNAME = /\A[\w.@-]{1,64}\z/ # also a certificate CN, which allows 64 characters
    PBKDF2_ITERATIONS = 210_000 # recommended by OWASP for SHA-512
    # Compared for unknown usernames, so that they take as long as known ones
    NO_USER = { "salt" => "00" * 16, "hash" => "00" * 32 }.freeze

    def authenticate?(username, password)
      return false if username.nil? || password.nil?

      user = all[username]
      credentials = user || NO_USER
      matches = OpenSSL.fixed_length_secure_compare(digest(password, credentials["salt"]), credentials["hash"])
      matches && !user.nil?
    end

    def exist?(username)
      all.key?(username)
    end

    def groups(username)
      all.dig(username, "groups") || [DEFAULT_GROUP]
    end

    def add(username, password, groups: [])
      raise InvalidUser, "Username must be 1 to 64 letters, digits or _ . @ -" unless USERNAME.match?(username.to_s)
      raise InvalidUser, "User '#{username}' already exists" if exist?(username)

      save(all.merge(username.to_s => { **credentials(password), "groups" => normalize(groups) }))
    end

    def change_password(username, password)
      update(username, credentials(password))
    end

    def change_groups(username, groups)
      update(username, { "groups" => normalize(groups) })
    end

    def remove(username)
      fetch(username)
      save(all.except(username))
    end

    def all
      path = RubyTAK.configuration.users_path
      path.exist? ? JSON.parse(path.read(encoding: Encoding::UTF_8)) : {}
    rescue JSON::ParserError => e
      raise InvalidUser, "#{path} is not valid: #{e.message}"
    end

    def fetch(username)
      all.fetch(username) { raise InvalidUser, "User '#{username}' does not exist" }
    end

    def update(username, changes)
      save(all.merge(username.to_s => fetch(username).merge(changes)))
    end

    def credentials(password)
      raise InvalidUser, "Password must not be empty" if password.nil? || password.empty?

      salt = SecureRandom.hex(16)
      { "salt" => salt, "hash" => digest(password, salt) }
    end

    # Not scrypt: it needs 16 MB per login, which malloc keeps for each client thread
    def digest(password, salt)
      OpenSSL::KDF.pbkdf2_hmac(password, salt: [salt].pack("H*"), iterations: PBKDF2_ITERATIONS, length: 32, hash: "SHA512")
                  .unpack1("H*").to_s
    end

    def normalize(groups)
      groups.empty? ? [DEFAULT_GROUP] : groups.uniq
    end

    def save(users)
      SecureFile.write(RubyTAK.configuration.users_path, JSON.pretty_generate(users))
    end

    module_function :authenticate?, :exist?, :groups, :add, :change_password, :change_groups, :remove, :all,
                    :fetch, :update, :credentials, :digest, :normalize, :save
  end
end
