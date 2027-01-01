# frozen_string_literal: true

require "json"
require "openssl"

module RubyTAK
  # The mission part of the Marti API, which clients call Data Sync. Clients get a
  # token when they subscribe, but it grants nothing: requests are authenticated
  # like all others, and rights depend on the user.
  module MissionRoutes
    MAX_JSON_SIZE = 1024 * 1024
    HANDLERS = {
      ["PUT", nil] => :put_mission,
      ["POST", nil] => :put_mission,
      ["GET", nil] => :show_mission,
      ["DELETE", nil] => :delete_mission,
      %w[PUT subscription] => :subscribe,
      %w[GET subscription] => :show_subscription,
      %w[DELETE subscription] => :unsubscribe,
      %w[GET subscriptions] => :list_subscribers,
      %w[GET subscriptions/roles] => :list_subscriptions,
      %w[GET role] => :show_role,
      %w[PUT contents] => :add_contents,
      %w[DELETE contents] => :remove_contents,
      %w[GET changes] => :list_changes,
      %w[GET cot] => :list_events,
      %w[GET log] => :list_log,
      %w[GET layers] => :list_layers,
      %w[GET invitations] => :list_invitations,
      %w[PUT keywords] => :put_keywords,
      %w[PUT password] => :put_password,
      %w[DELETE password] => :delete_password
    }.freeze
    OPEN = %i[show_mission subscribe list_invitations].freeze # without being a member, if there is a password

    private

    def missions(req, res, username)
      # Split before decoding, because names may contain slashes
      path = req.unparsed_uri.split("?").first.to_s.delete_prefix("/Marti/api/missions").split("/").drop(1)
      segments = path.map { WEBrick::HTTPUtils.unescape(it).force_encoding(Encoding::UTF_8) }
      return list_missions(req, res, username) if segments.empty? && req.request_method == "GET"
      return list_invitations(req, res, username) if [%w[invitations], %w[all invitations]].include?(segments) && req.request_method == "GET"

      by_guid = segments.first == "guid"
      segments.shift if by_guid
      name = segments.shift.to_s
      handler = HANDLERS[[req.request_method, segments.empty? ? nil : segments.join("/")]]
      raise WEBrick::HTTPStatus::NotFound, "#{req.path} is not supported" if handler.nil? || (by_guid && handler == :put_mission)
      return put_mission(req, res, username, name) if handler == :put_mission

      mission = find_mission(by_guid ? @missions.find_by_guid(name) : @missions.find(name), username)
      raise WEBrick::HTTPStatus::Forbidden, "subscribe first" unless OPEN.include?(handler) || mission.password.nil? || mission.member?(username)

      send(handler, req, res, username, mission)
    rescue Missions::Invalid, JSON::ParserError => e
      raise WEBrick::HTTPStatus::BadRequest, e.message
    end

    def find_mission(mission, username)
      return mission if mission&.visible_to?(username, Users.groups(username))

      raise WEBrick::HTTPStatus::NotFound, "no such mission"
    end

    def reply(res, type, data, status: 200)
      res.status = status
      json(res, { version: "3", type: type, data: data, nodeId: RubyTAK.configuration.hostname })
    end

    def list_missions(req, res, username)
      params = params(req)
      visible = @missions.all.select do |mission|
        mission.visible_to?(username, Users.groups(username)) &&
          mission.data["tool"] == params.fetch("tool", "public") &&
          (mission.password.nil? || mission.member?(username) || params["passwordprotected"] == "true")
      end
      reply(res, "Mission", visible.map { view(it, username) })
    end

    def view(mission, username)
      mission.password.nil? || mission.member?(username) ? mission.describe : mission.summary
    end

    def put_mission(req, res, username, name)
      params = params(req)
      existed = !@missions.find(name).nil?
      password = params["password"].to_s
      mission = @missions.put(
        name,
        username: username, uid: client_uid(params), groups: groups_for(params["group"], username),
        description: params["description"], tool: params["tool"], default_role: params["defaultrole"],
        password: password.empty? ? nil : Users.credentials(password)
      )
      raise WEBrick::HTTPStatus::Conflict, "the name is taken" if mission.nil?

      reply(res, "Mission", [mission.describe.merge(token: mission.guid, ownerRole: Mission.role(Mission::OWNER))], status: existed ? 200 : 201)
    end

    # Those asked for that the user is in, or else all of the user's groups
    def groups_for(names, username)
      groups = Users.groups(username)
      chosen = groups & names.to_s.split(",")
      chosen.empty? ? groups : chosen
    end

    def client_uid(params)
      uid = params["creatoruid"] || params["uid"] || params["clientuid"]
      return uid unless uid.nil? || uid.empty?

      raise WEBrick::HTTPStatus::BadRequest, "no uid given"
    end

    def show_mission(req, res, username, mission)
      allowed = mission.member?(username) || password?(req, mission)
      reply(res, "Mission", [allowed ? mission.describe : mission.summary])
    end

    def delete_mission(req, res, username, mission)
      require_owner(mission, username)
      @missions.delete(mission, params(req)["creatoruid"])
      reply(res, "Mission", [mission.describe])
    end

    def subscribe(req, res, username, mission)
      raise WEBrick::HTTPStatus::Forbidden, "wrong password" unless mission.member?(username) || password?(req, mission)

      uid = client_uid(params(req))
      mission = @missions.subscribe(mission, username, uid)
      reply(res, "com.bbn.marti.sync.model.MissionSubscription",
            { **subscription(mission, username, uid), token: mission.guid, mission: mission.describe }, status: 201)
    end

    def show_subscription(req, res, username, mission)
      reply(res, "com.bbn.marti.sync.model.MissionSubscription",
            { **subscription(mission, username, client_uid(params(req))), token: mission.guid })
    end

    def subscription(mission, username, uid)
      subscription = mission.subscription(username, uid) || raise(WEBrick::HTTPStatus::NotFound, "not subscribed")
      mission.describe_subscription(subscription)
    end

    def unsubscribe(req, _res, username, mission)
      @missions.unsubscribe(mission, username, client_uid(params(req)))
    end

    def list_subscribers(_req, res, _username, mission)
      reply(res, "MissionSubscription", mission.subscriptions.map { it["uid"] })
    end

    def list_subscriptions(_req, res, _username, mission)
      reply(res, "MissionSubscription", mission.subscriptions.map { mission.describe_subscription(it) })
    end

    def show_role(_req, res, username, mission)
      role = mission.subscriptions.find { it["username"] == username }&.fetch("role") || mission.data["default_role"]
      reply(res, "com.bbn.marti.sync.model.MissionRole", Mission.role(mission.owner?(username) ? Mission::OWNER : role))
    end

    def add_contents(req, res, username, mission)
      require_writer(mission, username)
      uid = client_uid(params(req))
      body = JSON.parse(read_body(req, MAX_JSON_SIZE))
      raise WEBrick::HTTPStatus::BadRequest, "expected an object" unless body.is_a?(Hash)

      uids = Array(body["uids"]).grep(String)
      packages = Array(body["hashes"]).grep(String).map { find(it, username) }
      packages.each { mission = @missions.add_file(mission, it, uid) }
      uids.each { mission = @missions.add_item(mission, it, uid, username: username, groups: Users.groups(username)) }
      reply(res, "Mission", [mission.describe])
    end

    def remove_contents(req, res, username, mission)
      require_writer(mission, username)
      params = params(req)
      uid = params["creatoruid"]
      mission = @missions.remove_file(mission, params["hash"].downcase, uid) if params["hash"]
      mission = @missions.remove_item(mission, params["uid"], uid) if params["uid"]
      reply(res, "Mission", [mission.describe])
    end

    def list_changes(_req, res, _username, mission)
      reply(res, "MissionChange", mission.changes)
    end

    def list_events(_req, res, _username, mission)
      events = mission.items.values.filter_map { it["event"]&.sub(/\A.*?(?=<event)/m, "") }
      res.content_type = "application/xml"
      res.body = %(<?xml version="1.0" encoding="UTF-8"?>\n<events>#{events.join}</events>)
    end

    def list_log(_req, res, _username, _mission)
      reply(res, "com.bbn.marti.sync.model.LogEntry", [])
    end

    def list_layers(_req, res, _username, _mission)
      reply(res, "MissionLayer", [])
    end

    def list_invitations(_req, res, _username, _mission = nil)
      reply(res, "MissionInvitation", [])
    end

    def put_keywords(req, _res, username, mission)
      require_writer(mission, username)
      keywords = Array(JSON.parse(read_body(req, MAX_JSON_SIZE))).grep(String)
      @missions.change(mission, "keywords" => mission.data["keywords"] | keywords)
    end

    def put_password(req, _res, username, mission)
      require_owner(mission, username)
      password = params(req)["password"].to_s
      raise WEBrick::HTTPStatus::BadRequest, "no password given" if password.empty?

      @missions.change(mission, "password" => Users.credentials(password))
    end

    def delete_password(_req, _res, username, mission)
      require_owner(mission, username)
      @missions.change(mission, "password" => nil)
    end

    def require_owner(mission, username)
      raise WEBrick::HTTPStatus::Forbidden, "only the owner can do that" unless mission.owner?(username)
    end

    def require_writer(mission, username)
      raise WEBrick::HTTPStatus::Forbidden, "subscribe first" unless mission.writer?(username)
    end

    def password?(req, mission)
      stored = mission.password
      return true if stored.nil?

      given = params(req)["password"].to_s
      Users::LOGINS.check(req.peeraddr.last, "mission", mission.guid, given, stored["hash"]) do
        OpenSSL.secure_compare(Users.digest(given, stored["salt"]), stored["hash"])
      end
    end
  end
end
