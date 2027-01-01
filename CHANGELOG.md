# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- A web UI on port `8447` (`ADMIN_PORT`) to manage users, connected
  clients and shared files.
  Only members of the group `admin` can sign in. If you already use a group with
  that name, its members become admins.
- `ruby_tak server` creates the certificates if there are none, and shows a link
  to a setup page while there is no admin.
- The first user always joins the group `admin`.
- Missions (Data Sync): clients can create missions, subscribe to them, and share
  map items and files in them, optionally behind a password. Only users who share
  a group with the creator can see a mission. Invitations and log entries are not
  supported.
- `ruby_tak server --protobuf` (or `TAK_PROTOBUF=1`) offers clients version 1 of
  the TAK Protocol, which takes about half the bandwidth of XML. It is off by
  default because it has not been tested with a real device yet.
- Clients can share data packages and other files through a new HTTPS API on
  port `8443` (`API_PORT`). Files are visible to users who share a group with
  the uploader.
- Clients see where everyone is as soon as they connect, and are told when
  someone disconnects.
- Users can be assigned to groups (`ruby_tak user groups USERNAME [GROUP...]`)
  and only exchange events with users they share a group with. Everyone is in
  the same group by default.
- `ruby_tak user revoke USERNAME` invalidates the certificates of a lost device.
- `ruby_tak certificate server --force` replaces the server certificate, and
  `--host` adds names or addresses to it. The server warns at startup when the
  certificate needs replacing.
- `ruby_tak package list` and `ruby_tak package remove HASH`. Shared files can take
  up 5 GB in total (`STORAGE_LIMIT_MB`).
- RBS type signatures for `lib/` (`sig/`), checked with Steep and verified
  against the test suite at runtime with `rbs/test`. `./bin/rake` now fails on
  an undeclared method, a signature mismatch, or a signature that disagrees
  with what the code actually does at runtime.
- A certificate-enrollment API (`/Marti/api/tls/config`,
  `/Marti/api/tls/signClient/v2`, `/Marti/api/tls/profile/enrollment`) on a
  new port (`8446` by default, `ENROLLMENT_PORT` env override). TAK clients
  added as a "TAK Server" entry with a username and password — like iTAK —
  call this to trade credentials for a client certificate before streaming;
  without it, they failed with a generic authentication error and nothing in
  the server log.

### Security

- **Breaking:** the built-in `rubytak` / `password` account is gone. Add your
  own with `ruby_tak user add USERNAME` before upgrading a running server.
  Passwords are stored hashed.
- Enrolled certificates carry the name of the user who logged in, whatever the
  client asked for, and stop working when that user is removed. **Breaking:**
  devices enrolled with an earlier version must enroll again. If strangers could
  reach port `8446` while the built-in account existed, also regenerate the CA.
- Failed logins are limited to 10 per address and minute, and clients get 15
  seconds to authenticate.
- The enrollment port no longer reads request bodies of any size into memory, or
  writes passwords and request bodies to the log.
- Private keys are created readable only by their owner.
- The CoT port now requires authentication. Clients need a certificate signed by
  the RubyTAK CA (issued by enrollment) or a successful `<auth>` message before
  they can send or receive events. Previously any TLS client could do both.

### Changed

- A running server applies changes made with `ruby_tak user` within a few seconds,
  instead of when a client reconnects. Changing a password disconnects clients
  that logged in with the old one.

### Fixed

- Regenerated CA certificates get a new serial number. The macOS keychain can
  refuse a second CA with the same name and serial.
- The `ruby_tak` command from an installed gem now runs; it used to exit
  silently. The library no longer loads Bundler, so an unrelated Gemfile in the
  current directory can't break it.
- A slow client no longer delays delivery to the others. One that falls 32 MB
  behind is disconnected.
- `SIGTERM` shuts the server down cleanly, and invalid options, missing
  certificates and ports in use print a message instead of a backtrace.
- Direct messages addressed by callsign are delivered instead of dropped, keep
  their exact text, and go to a reconnected client's newest connection.
- Text or comments inside `<detail>` no longer disconnect the sender, and a TLS
  write failure disconnects the recipient rather than the sender.
- Pressing Ctrl-C now shuts the server down cleanly (disconnecting clients and
  closing the socket) instead of crashing with an unhandled `Interrupt`
  backtrace.

## [1.1.0] - 2026-09-15

### Changed

- Now requires Ruby >= 4.0.

### Fixed

- Runtime dependencies (`logger`, `ox`, `xdg`, `zeitwerk`) are now declared on
  the gem itself, so installing it pulls them in automatically.
- The server no longer crashes or drops a client's connection on malformed or
  unrecognized input: bad XML is logged and ignored, unknown message types are
  logged instead of killing the connection, and an auth message without a
  `<cot>` element disconnects the client cleanly instead of raising. A client's
  input buffer is now capped so it can't grow unbounded.

### Removed

- Docker, docker-compose, and Fly.io deployment files (unused for now).

## [1.0.0] - 2025-11-18

### Added

- Validate the command and display help.

[Unreleased]: https://github.com/pusewicz/ruby-tak/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/pusewicz/ruby-tak/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/pusewicz/ruby-tak/releases/tag/v1.0.0
