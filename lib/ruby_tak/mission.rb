# frozen_string_literal: true

module RubyTAK
  # A shared set of map items and files that clients can subscribe to. Never
  # changes: Missions replaces it, so that it can be read without a lock.
  class Mission
    OWNER = "MISSION_OWNER"
    SUBSCRIBER = "MISSION_SUBSCRIBER"
    READ_ONLY = "MISSION_READ_ONLY"
    PERMISSIONS = {
      OWNER => %w[MISSION_MANAGE_FEEDS MISSION_SET_PASSWORD MISSION_WRITE MISSION_MANAGE_LAYERS
                  MISSION_UPDATE_GROUPS MISSION_DELETE MISSION_SET_ROLE MISSION_READ],
      SUBSCRIBER => %w[MISSION_READ MISSION_WRITE],
      READ_ONLY => %w[MISSION_READ]
    }.freeze
    MAX_CHANGES = 1000

    attr_reader :data

    def initialize(data)
      @data = data
    end

    def with(changes)
      Mission.new(data.merge(changes))
    end

    def name = data["name"]
    def guid = data["guid"]
    def password = data["password"]
    def items = data["items"]
    def files = data["files"]
    def subscriptions = data["subscriptions"]

    def owner?(username)
      data["creator"] == username
    end

    def visible_to?(username, groups)
      owner?(username) || data["groups"].intersect?(groups)
    end

    def member?(username)
      owner?(username) || subscriptions.any? { it["username"] == username }
    end

    def writer?(username)
      owner?(username) || subscriptions.any? { it["username"] == username && it["role"] != READ_ONLY }
    end

    def subscription(username, uid)
      subscriptions.find { it["username"] == username && it["uid"] == uid }
    end

    def subscribe(username, uid, now)
      role = owner?(username) ? OWNER : data["default_role"]
      subscription = { "username" => username, "uid" => uid, "role" => role, "created_at" => now }
      with("subscriptions" => subscriptions - [subscription(username, uid)] + [subscription])
    end

    def unsubscribe(username, uid)
      with("subscriptions" => subscriptions - [subscription(username, uid)])
    end

    def log(change)
      with("changes" => (data["changes"] + [change]).last(MAX_CHANGES))
    end

    # Names and types below are what TAK clients expect

    def self.role(type)
      { type: type, permissions: PERMISSIONS.fetch(type) }
    end

    # Without the contents, for those who still have to enter the password
    def summary
      {
        name: name, guid: guid, description: data["description"], tool: data["tool"], keywords: data["keywords"],
        creatorUid: data["creator_uid"], createTime: data["created_at"], groups: data["groups"],
        defaultRole: Mission.role(data["default_role"]), passwordProtected: !password.nil?,
        chatRoom: "", baseLayer: "", bbox: "", path: "", classification: "", inviteOnly: false, expiration: -1,
        externalData: [], feeds: [], mapLayers: [], uids: [], contents: []
      }
    end

    def describe
      summary.merge(
        uids: items.map { |uid, item| { data: uid, timestamp: item["added_at"], creatorUid: item["creator_uid"], details: item["details"] } },
        contents: files.values.map { |file| { data: describe_file(file), timestamp: file["added_at"], creatorUid: file["creator_uid"] } }
      )
    end

    def describe_subscription(subscription)
      { clientUid: subscription["uid"], username: subscription["username"], createTime: subscription["created_at"],
        role: Mission.role(subscription["role"]) }
    end

    def changes
      data["changes"].map { describe_change(it) }
    end

    def describe_change(change)
      file = change["file"]
      {
        isFederatedChange: false, type: change["type"], missionName: name, missionGuid: guid, contentUid: change["uid"],
        timestamp: change["at"], serverTime: change["at"], creatorUid: change["creator_uid"],
        contentResource: file && describe_file(file), details: change["details"]
      }.compact
    end

    private

    def describe_file(file)
      {
        name: file["name"], hash: file["hash"], uid: file["hash"], mimeType: file["mime_type"], size: file["size"],
        submitter: file["submitter"], submissionTime: file["submitted_at"], creatorUid: file["creator_uid"],
        keywords: [], expiration: -1
      }
    end
  end
end
