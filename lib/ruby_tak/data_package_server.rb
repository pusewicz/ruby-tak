# frozen_string_literal: true

require "digest"
require "json"
require "stringio"

module RubyTAK
  # The part of TAK Server's "Marti" API that clients use to share files and missions
  class DataPackageServer < HTTPSServer
    include MissionRoutes

    # WEBrick answers DELETE with 405 unless told otherwise
    class Handler < WEBrick::HTTPServlet::ProcHandler
      alias do_DELETE do_GET # rubocop:disable Naming/MethodName
    end

    MAX_UPLOAD_SIZE = 50 * 1024 * 1024 # 50MB, held in memory while uploading

    def initialize(logger: RubyTAK.logger, packages: DataPackages.new, missions: Missions.new)
      super(logger: logger)
      @packages = packages
      @missions = missions
    end

    # Raises if there is no such file, or the user may not have it
    def find(hash, username)
      groups = Users.groups(username)
      @packages.find(hash, username, groups) || find_in_missions(hash, username, groups) || raise(WEBrick::HTTPStatus::NotFound, "no such package")
    end

    private

    def port
      RubyTAK.configuration.api_port
    end

    # Like on the CoT port, a certificate is optional because a password works too
    def options
      ca_path = RubyTAK.configuration.ca_crt_path.to_s
      {
        SSLVerifyClient: OpenSSL::SSL::VERIFY_PEER,
        SSLCACertificateFile: ca_path,
        SSLClientCA: [OpenSSL::X509::Certificate.new(File.read(ca_path))]
      }
    end

    def mount(server)
      {
        "/Marti/sync/missionupload" => :upload_package,
        "/Marti/sync/upload" => :upload_file,
        "/Marti/sync/missionquery" => :query,
        "/Marti/sync/content" => :content,
        "/Marti/sync/search" => :search,
        "/Marti/api/sync/metadata" => :metadata,
        "/Marti/api/missions" => :missions,
        "/Marti/api/version" => :version,
        "/Marti/api/version/config" => :version_config,
        "/" => :unknown
      }.each do |path, handler|
        call = lambda do |req, res|
          with_auth(req, res) { |username| send(handler, req, res, username) }
        rescue WEBrick::HTTPStatus::RequestEntityTooLarge => e
          res.status = e.code
          raise
        rescue WEBrick::HTTPStatus::ClientError => e
          # Left to itself, WEBrick closes the connection without reading the rest
          # of the request, and the client sees a reset instead of this status
          res.status = e.code
          res.body = e.message
        rescue DataPackages::Full => e
          logger.error("API: #{e.message}. Raise STORAGE_LIMIT_MB or use ruby_tak package remove.")
          res.status = 507
          res.body = e.message
        ensure
          logger.info("API: #{req.request_method} #{req.path.inspect} -> #{res.status}")
        end
        server.mount(path, Handler.new(call))
      end
    end

    def authenticate(req)
      CertificateAuthority.username(req.client_cert) || super
    end

    def upload_package(req, res, username)
      package = store(req, username)
      res.content_type = "text/plain"
      res.body = package_url(req, package)
    end

    def upload_file(req, res, username)
      json(res, describe(store(req, username), 1))
    end

    def query(req, res, username)
      package = find(params(req)["hash"], username)
      res.content_type = "text/plain"
      res.body = package_url(req, package)
    end

    def content(req, res, username)
      send_package(req, res, find(params(req)["hash"], username))
    end

    # /Marti/api/sync/metadata/<hash>/tool
    def metadata(req, res, username)
      package = find(req.path_info.split("/")[1], username)
      return send_package(req, res, package) unless req.request_method == "PUT"
      raise WEBrick::HTTPStatus::Forbidden unless package["submitter"] == username

      @packages.change_tool(package["hash"], username, read_body(req, 1024).strip == "private" ? "private" : "public")
    end

    def search(_req, res, username)
      results = @packages.search(username, Users.groups(username)).map.with_index(1) { |package, index| describe(package, index) }
      json(res, { resultCount: results.size, results: results })
    end

    def version(_req, res, _username)
      res.content_type = "text/plain"
      res.body = "RubyTAK #{VERSION}"
    end

    def version_config(req, res, _username)
      data = { version: VERSION, api: "3", hostname: req.host }
      json(res, { version: "3", type: "ServerConfig", data: data, nodeId: RubyTAK.configuration.hostname })
    end

    def unknown(req, _res, _username)
      raise WEBrick::HTTPStatus::NotFound, "#{req.path} is not supported"
    end

    # A mission can have files from users who share no group with this one
    def find_in_missions(hash, username, groups)
      mission = @missions.all.find do |mission|
        mission.files.key?(hash.to_s.downcase) && mission.visible_to?(username, groups) && (mission.password.nil? || mission.member?(username))
      end
      @packages.find(hash, mission.files[hash.to_s.downcase]["submitter"], []) if mission
    end

    def send_package(req, res, package)
      res.content_type = package["mime_type"]
      res["Content-Length"] = package["size"].to_s
      res["Content-Disposition"] = %(attachment; filename="#{package["name"]}")
      res["X-Content-Type-Options"] = "nosniff"
      # WEBrick closes the file after sending it
      res.body = File.open(@packages.path(package["hash"]), "rb") unless req.request_method == "HEAD"
    end

    def package_url(req, package)
      "https://#{req.host}:#{req.port}/Marti/api/sync/metadata/#{package["hash"]}/tool"
    end

    # Field names and types as TAK clients expect them
    def describe(package, index)
      {
        UID: package["hash"],
        Name: package["name"],
        Hash: package["hash"],
        PrimaryKey: index.to_s,
        SubmissionDateTime: package["submitted_at"],
        SubmissionUser: package["submitter"],
        CreatorUid: package["creator_uid"],
        Keywords: ["missionpackage"],
        MIMEType: package["mime_type"],
        Size: package["size"].to_s,
        EXPIRATION: "-1",
        Tool: package["tool"]
      }
    end

    def store(req, username)
      raise WEBrick::HTTPStatus::MethodNotAllowed unless %w[POST PUT].include?(req.request_method)

      params = params(req)
      content, name, mime_type = read_upload(req)
      raise WEBrick::HTTPStatus::BadRequest, "no file" if content.empty?
      raise WEBrick::HTTPStatus::BadRequest, "content does not match hash" if params["hash"] && !params["hash"].casecmp?(Digest::SHA256.hexdigest(content))

      @packages.add(content, submitter: username, groups: Users.groups(username), mime_type: mime_type,
                             name: params["filename"] || params["name"] || name, creator_uid: params["creatoruid"])
    end

    # The file is either the whole body or the first file in a form
    def read_upload(req)
      body = read_body(req, MAX_UPLOAD_SIZE)
      boundary = req.content_type.to_s[%r{\Amultipart/form-data;.*boundary="?([^";]+)}i, 1]
      return [body, nil, req.content_type] if boundary.nil?

      # WEBrick misses the last boundary without a line break, which is optional
      file = WEBrick::HTTPUtils.parse_form_data(StringIO.new(body << "\r\n"), boundary).values.find(&:filename)
      raise WEBrick::HTTPStatus::BadRequest, "no file in form" if file.nil?

      [file.to_s, file.filename, file["content-type"]]
    end
  end
end
