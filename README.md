# ruby-tak ![Main](https://github.com/pusewicz/ruby-tak/actions/workflows/ruby.yml/badge.svg) ![GitHub version](https://badge.fury.io/gh/pusewicz%2Fruby-tak.svg) ![Gem Version](https://badge.fury.io/rb/ruby-tak.svg)

RubyTAK—TAK server written in Ruby

## Quick start

    git clone https://github.com/pusewicz/ruby-tak.git
    cd ruby-tak
    ./bin/setup
    ./exe/ruby_tak server

The first start creates the certificates and shows a link. Open it in a browser
to create your admin account and see how to connect a device. Your browser will
warn you about the certificate, because RubyTAK signs its own.

## Web UI

Admins can manage the server at `https://HOST:8447/`: see and disconnect
clients, add and edit users, revoke their certificates, remove shared files, and
download the certificate that devices need.

Whoever is in the group `admin` can sign in. The first user always joins it,
whether you add them in the browser or with `ruby_tak user add`. It is otherwise
a normal group, so admins also see each other in their TAK apps. While the
server has no admin, it shows a new setup link every time it starts. To make an
existing account the admin, enter its username and password there.

The web UI is reachable from the network. If you don't want that, block port
`8447` in your firewall.

## Users

You can also manage users in the terminal. `ruby_tak user add USERNAME` asks for
a password and stores a hash of it in `~/.config/ruby_tak/users.json`. The other commands
are `user password`, `user groups`, `user revoke`, `user remove` and `user list`.
A running server applies changes within a few seconds.

Removing a user also stops their client certificates from working, even if you
add the same name again. Changing a password does not. If a device is lost, run
`ruby_tak user revoke USERNAME` to stop all certificates of its user, and change
the password too, since the device may have stored it. After 10 failed logins within a minute, an
address has to wait before it can log in.

Users only see and message people they share a group with. Everyone starts in
the same one. To separate them, run for example `ruby_tak user groups alice Red`,
or name the groups when adding: `ruby_tak user add alice Red`. This is unrelated
to the team color users pick in their app.

## Ports

| Port   | Environment variable | Used for                        |
| ------ | -------------------- | ------------------------------- |
| `8089` | `PORT`               | Streaming events                |
| `8446` | `ENROLLMENT_PORT`    | Getting a client certificate    |
| `8443` | `API_PORT`           | Data packages, files, missions  |
| `8447` | `ADMIN_PORT`         | Web UI                          |

Shared files can be up to 50 MB. They are kept in
`~/.local/share/ruby_tak/data_packages/` until you delete them
(list them with `ruby_tak package list`, and use `ruby_tak package remove HASH`).
Together they can take up 5 GB, or `STORAGE_LIMIT_MB` megabytes.
Missions are kept in `~/.local/share/ruby_tak/missions/`.

## Trusting the certificate

RubyTAK signs its own certificates — there's no public CA — so each client
needs to be told to trust `ruby_tak-ca.crt` (from
`~/.config/ruby_tak/certs/`, or `https://HOST:8447/ruby_tak-ca.crt`) before it will connect:

- **macOS** (including a "Designed for iPad/iPhone" TAK app running
  natively on Apple Silicon): open the `.crt` file in Keychain Access to
  import it, then double-click the imported certificate and set "When
  using this certificate" to **Always Trust**.
- **iOS/iPadOS**: AirDrop or email `ruby_tak-ca.crt` to the device, open
  it to install it as a configuration profile (Settings → General → VPN
  & Device Management), then enable full trust for it under Settings →
  General → About → Certificate Trust Settings.

The server warns at startup if its certificate is about to expire or doesn't
cover the host's current addresses, for example after a new DHCP lease. Replace
it with `./exe/ruby_tak certificate server --force` and restart the server. Add
`--host NAME` for each name or address that clients use but the host doesn't know
about, such as a public DNS name. Clients don't have to enroll again.

## Connecting from iTAK

Add RubyTAK in iTAK as a **TAK Server**:

- **Server address**: the host's IP or hostname
- **Port**: `8089`
- **Username** / **Password**: an account you added with `ruby_tak user add`

iTAK uses these to get a client certificate from port `8446`, so that port must
be reachable too. Sharing files uses port `8443`. The server only exchanges events with clients that present
that certificate or send a valid username and password.

## Saving bandwidth

`./exe/ruby_tak server --protobuf` lets clients switch from XML to the more
compact TAK Protocol version 1. Clients that don't support it keep using XML.
This is experimental: it hasn't been tested with a real device yet.

## Development

    ./bin/setup
    ./bin/rake

`./bin/rake` runs the test suite, RuboCop, and RBS type checking (`rbs
validate`, `steep check`, and a run of the test suite under `rbs/test` that
verifies the signatures against real runtime behavior). The gem ships its own
`sig/` directory, but it isn't self-contained: `ox` and `xdg` have no
upstream RBS signatures, so `sig/ruby_tak/message.rbs` and
`sig/ruby_tak/configuration.rbs` reference types a consumer's `rbs collection`
won't resolve on its own. Signatures for those two gems live in `vendor/sig/`
for local type checking but aren't shipped.
