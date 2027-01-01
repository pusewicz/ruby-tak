# frozen_string_literal: true

require "digest"
require "json"
require "time"

module RubyTAK
  # Files shared between clients, stored under their SHA-256 hash next to a JSON
  # file describing them. Names given by clients never become part of a path.
  class DataPackages
    HASH = /\A\h{64}\z/
    MIME_TYPE = %r{\A[\w.+-]+/[\w.+-]+\z}

    def initialize(directory: RubyTAK.configuration.data_package_dir)
      @directory = directory
      @mutex = Mutex.new
    end

    # Returns the description of the stored package
    def add(content, submitter:, groups:, **details)
      hash = Digest::SHA256.hexdigest(content)

      @mutex.synchronize do
        existing = read(hash)
        next save(existing.merge("groups" => existing["groups"] | groups)) if existing

        SecureFile.write(path(hash), content)
        save({
               "hash" => hash,
               "name" => safe_name(details[:name]),
               "mime_type" => details[:mime_type].to_s[MIME_TYPE] || "application/octet-stream",
               "size" => content.bytesize,
               "creator_uid" => details[:creator_uid],
               "submitter" => submitter,
               "submitted_at" => Time.now.utc.iso8601(3),
               "tool" => "public",
               "groups" => groups
             })
      end
    end

    # A private package is left out of searches, but anyone in its groups who was
    # sent the hash can get it. That is how clients send a file to one contact.
    def find(hash, groups:)
      package = read(hash)
      package if package && package["groups"].intersect?(groups)
    end

    def search(groups:)
      packages = Dir.glob(@directory.join("*.json").to_s).filter_map { find(File.basename(it, ".json"), groups: groups) }
      packages.select { it["tool"] == "public" }.sort_by { it["submitted_at"] }
    end

    def change_tool(hash, tool)
      @mutex.synchronize { save(read(hash).to_h.merge("tool" => tool)) }
    end

    def path(hash)
      @directory.join(hash)
    end

    private

    def read(hash)
      return unless HASH.match?(hash.to_s)

      file = @directory.join("#{hash.to_s.downcase}.json")
      JSON.parse(file.read) if file.exist?
    end

    def save(package)
      SecureFile.write(@directory.join("#{package["hash"]}.json"), JSON.generate(package))
      package
    end

    def safe_name(name)
      base = File.basename(name.to_s.dup.force_encoding(Encoding::UTF_8).scrub("_").tr("\\", "/"))
      base = base.gsub(/[^\w .()+@-]/, "_")
      base.empty? ? "package.zip" : base
    end
  end
end
