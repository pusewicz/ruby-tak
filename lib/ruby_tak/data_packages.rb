# frozen_string_literal: true

require "digest"
require "json"
require "time"

module RubyTAK
  # Files shared between clients, stored under their SHA-256 hash next to a JSON
  # file describing them. Names given by clients never become part of a path.
  class DataPackages
    class Full < Error; end

    HASH = /\A\h{64}\z/
    MIME_TYPE = %r{\A[\w.+-]+/[\w.+-]+\z}

    def initialize(directory: RubyTAK.configuration.data_package_dir)
      @directory = directory
      @mutex = Mutex.new
    end

    # Returns the description of the stored package. Everyone who uploads the same
    # file has a description of their own.
    def add(content, submitter:, groups:, **details)
      hash = Digest::SHA256.hexdigest(content)
      @mutex.synchronize do
        unless path(hash).exist?
          raise Full, "there is no space left for shared files" if used_space + content.bytesize > RubyTAK.configuration.storage_limit

          SecureFile.write(path(hash), content)
        end
        package = {
          "hash" => hash,
          "name" => safe_name(details[:name]),
          "mime_type" => details[:mime_type].to_s[MIME_TYPE] || "application/octet-stream",
          "size" => content.bytesize,
          "creator_uid" => utf8(details[:creator_uid]),
          "submitter" => submitter,
          "submitted_at" => Time.now.utc.iso8601(3),
          "tool" => "public",
          "groups" => groups
        }
        save(hash, read(hash).merge(submitter => package))
        package
      end
    end

    # A private package is left out of searches, but anyone in its groups who was
    # sent the hash can get it. That is how clients send a file to one contact.
    def find(hash, username, groups)
      packages = read(hash)
      packages[username] || packages.values.find { it["groups"].intersect?(groups) }
    end

    # One description for each user who uploaded each file
    def all
      hashes.flat_map { read(it).values }.sort_by { it["submitted_at"] }
    end

    # For every user who uploaded it. Returns whether there was such a file.
    def remove(hash) # rubocop:disable Naming/PredicateMethod
      return false if read(hash).empty?

      @mutex.synchronize { [path("#{hash.downcase}.json"), path(hash.downcase)].each(&:delete) }
      true
    end

    def search(username, groups)
      found = hashes.filter_map do |hash|
        packages = read(hash).select { |_, package| package["tool"] == "public" }
        packages[username] || packages.values.find { it["groups"].intersect?(groups) }
      end
      found.sort_by { it["submitted_at"] }
    end

    def change_tool(hash, username, tool)
      @mutex.synchronize do
        packages = read(hash)
        save(hash, packages.merge(username => packages.fetch(username).merge("tool" => tool)))
      end
    end

    def path(hash)
      @directory.join(hash)
    end

    private

    def hashes
      Dir.glob(@directory.join("*.json").to_s).map { File.basename(it, ".json") }
    end

    def used_space
      @directory.children.select { HASH.match?(it.basename.to_s) }.sum(&:size)
    end

    # Returns the descriptions by submitter. Empty if there is no such file.
    def read(hash)
      return {} unless HASH.match?(hash.to_s)

      hash = hash.to_s.downcase
      file = @directory.join("#{hash}.json")
      file.exist? && path(hash).exist? ? JSON.parse(file.read(encoding: Encoding::UTF_8)) : {}
    rescue JSON::ParserError => e
      RubyTAK.logger.error("#{file} is not valid: #{e.message}")
      {}
    end

    def save(hash, packages)
      SecureFile.write(@directory.join("#{hash}.json"), JSON.generate(packages))
    end

    def utf8(text)
      text.to_s.dup.force_encoding(Encoding::UTF_8).scrub("_")
    end

    def safe_name(name)
      base = File.basename(utf8(name).tr("\\", "/").delete("\0")).gsub(/[^\w .()+@-]/, "_")
      base.empty? ? "package.zip" : base
    end
  end
end
