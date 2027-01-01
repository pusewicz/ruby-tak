# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

module RubyTAK
  # Keeps missions in memory and in one JSON file each, and tells clients about
  # changes. Whether someone may change a mission is up to the caller.
  class Missions
    class Invalid < Error; end

    NAME = /\A[^[:cntrl:]]{1,255}\z/
    MAX_EVENT_SIZE = 64 * 1024
    MAX_RECENT = 1000
    MAX_CONTENTS = 1000 # map items and files per mission

    def initialize(directory: RubyTAK.configuration.mission_dir)
      @directory = directory
      @mutex = Mutex.new
      @recent = {} #: Hash[[String?, String], recent]
      @listener = nil #: (^(Message, Mission, bool, String?) -> void)?
      @missions = Dir.glob(directory.join("*.json").to_s).filter_map { load(it) }.to_h { [it.guid, it] }
    end

    # The block gets each notice, the mission, whether it is for subscribers only,
    # and the uid of the client that caused it.
    def on_notice(&block)
      @listener = block
    end

    def all
      @mutex.synchronize { @missions.values }.sort_by(&:name)
    end

    def find(name)
      all.find { it.name == name }
    end

    def find_by_guid(guid)
      @mutex.synchronize { @missions[guid] }
    end

    # Creates a mission, or changes the description etc. of one that the user owns.
    # Returns nil if the name is taken by someone else.
    def put(name, username:, uid:, groups:, **details)
      raise Invalid, "invalid mission name" unless name.valid_encoding? && NAME.match?(name)

      details = details.compact.transform_keys(&:to_s)
      raise Invalid, "invalid role" unless Mission::PERMISSIONS.key?(details.fetch("default_role", Mission::SUBSCRIBER))

      created = false
      mission = @mutex.synchronize do
        existing = @missions.values.find { it.name == name }
        created = existing.nil?
        save((existing || build(name, username, uid, groups)).with(details)) if created || existing&.owner?(username)
      end
      notify("t-x-m-n", "CREATE", mission, uid) if mission && created
      mission
    end

    def delete(mission, uid)
      @mutex.synchronize { file(mission).delete if @missions.delete(mission.guid) }
      notify("t-x-m-d", "DELETE", mission, uid)
    end

    def subscribe(mission, username, uid)
      update(mission) { it.subscribe(username, uid, now) }
    end

    def unsubscribe(mission, username, uid)
      update(mission) { it.unsubscribe(username, uid) }
    end

    # Changes attributes that need no notice
    def change(mission, attributes)
      update(mission) { it.with(attributes) }
    end

    def add_file(mission, package, uid)
      file = package.slice("name", "hash", "mime_type", "size", "submitter", "submitted_at").merge("creator_uid" => uid, "added_at" => now)
      change_contents(mission, "ADD_CONTENT", uid, "file" => file) do |current|
        current.with("files" => current.files.merge(file["hash"] => file))
      end
    end

    def remove_file(mission, hash, uid)
      file = mission.files[hash]
      return mission if file.nil?

      change_contents(mission, "REMOVE_CONTENT", uid, "file" => file) { it.with("files" => it.files.except(hash)) }
    end

    # Clients name the item here and send its event on the CoT port, in either order
    def add_item(mission, item_uid, uid, username:, groups:)
      event = recent(item_uid, username, groups)
      item = { "creator_uid" => uid, "added_at" => now, "details" => event&.fetch("details"), "event" => event&.fetch("event") }
      change_contents(mission, "ADD_CONTENT", uid, "uid" => item_uid, "details" => item["details"]) do |current|
        current.with("items" => current.items.merge(item_uid => item))
      end
    end

    def remove_item(mission, item_uid, uid)
      item = mission.items[item_uid]
      return mission if item.nil?

      change_contents(mission, "REMOVE_CONTENT", uid, "uid" => item_uid, "details" => item["details"]) do |current|
        current.with("items" => current.items.except(item_uid))
      end
    end

    # Keeps missions up to date with an event from a client. The groups are those
    # that may see it.
    def record(event, username:, uid:, groups:)
      item_uid = event.attributes[:uid]
      return if item_uid.nil? || event.bytesize > MAX_EVENT_SIZE

      update = { "event" => event.to_s, "details" => event.item_details }
      waiting = @mutex.synchronize do
        remember([username, item_uid], update.merge("groups" => groups))
        @missions.values.filter_map do |mission|
          item = mission.items[item_uid]
          next if item.nil? || !mission.writer?(username)

          changed = save(mission.with("items" => mission.items.merge(item_uid => item.merge(update))))
          changed if item["event"].nil?
        end
      end
      waiting.each { notify_change(it, { "type" => "ADD_CONTENT", "uid" => item_uid, "creator_uid" => uid, "at" => now, "details" => update["details"] }) }
    end

    private

    def now
      Time.now.utc.iso8601(3)
    end

    def build(name, username, uid, groups)
      Mission.new({
                    "guid" => SecureRandom.uuid, "name" => name, "description" => "", "tool" => "public",
                    "creator" => username, "creator_uid" => uid, "created_at" => now, "groups" => groups,
                    "default_role" => Mission::SUBSCRIBER, "keywords" => [], "password" => nil,
                    "subscriptions" => [], "items" => {}, "files" => {},
                    "changes" => [{ "type" => "CREATE_MISSION", "creator_uid" => uid, "at" => now }]
                  }).subscribe(username, uid, now)
    end

    def change_contents(mission, type, uid, subject)
      change = { "type" => type, "creator_uid" => uid, "at" => now, **subject }
      changed = update(mission) do |current|
        updated = yield(current)
        raise Invalid, "the mission is full" if updated.items.size + updated.files.size > MAX_CONTENTS

        updated.log(change)
      end
      notify_change(changed, change)
      changed
    end

    # Returns the mission unchanged if it was deleted in the meantime
    def update(mission)
      @mutex.synchronize do
        current = @missions[mission.guid]
        current ? save(yield(current)) : mission
      end
    end

    def save(mission)
      SecureFile.write(file(mission), JSON.generate(mission.data))
      @missions[mission.guid] = mission
    end

    def load(path)
      Mission.new(JSON.parse(File.read(path, encoding: Encoding::UTF_8)))
    rescue JSON::ParserError => e
      RubyTAK.logger.error("#{path} is not valid: #{e.message}")
      nil
    end

    def file(mission)
      @directory.join("#{mission.guid}.json")
    end

    def remember(key, event)
      @recent.delete(key)
      @recent[key] = event
      @recent.shift if @recent.size > MAX_RECENT
    end

    # The user's own event, or else one that the user was allowed to see
    def recent(uid, username, groups)
      @mutex.synchronize do
        @recent[[username, uid]] || @recent.find { |(_, other), event| other == uid && event["groups"].intersect?(groups) }&.last
      end
    end

    def notify_change(mission, change)
      notify("t-x-m-c", change["type"], mission, change["creator_uid"], mission.describe_change(change))
    end

    def notify(type, action, mission, uid, change = nil)
      notice = Message.new(MessageBuilder.mission(type, action, mission, uid, change))
      @listener&.call(notice, mission, !change.nil?, uid)
    rescue Ox::Error => e
      RubyTAK.logger.warn("Can't tell others about mission #{mission.name.inspect}: #{e.message}")
    end
  end
end
