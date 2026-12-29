# morok-deploy

Installers and deployment files for [morok](https://github.com/anaconduit-dev/morok): a panel for
managing Xray-core nodes. Bare metal (no Docker): systemd, nginx, PostgreSQL, Certbot. Debian 12/13
and Ubuntu 22.04/24.04, amd64 and arm64.

> **Status:** the panel installer (`install-panel.sh`) is ready. `install-node.sh` is added in the next step.

## Installing the panel

You need a fresh Debian 12/13 or Ubuntu 22.04/24.04 server (amd64 or arm64), root access, two DNS A
records pointing to it (one for the admin UI, one for the nodes' gRPC connection; no CDN proxy in front)
and ports 80 and 443 reachable from the internet.

```bash
curl -fsSL https://raw.githubusercontent.com/anaconduit-dev/morok-deploy/main/install-panel.sh | sudo bash
# or, pinned to a version of the installer itself:
curl -fsSL https://raw.githubusercontent.com/anaconduit-dev/morok-deploy/v0.1.0/install-panel.sh | sudo MOROK_DEPLOY_REF=v0.1.0 bash
```

The script asks for the two domains, a Let's Encrypt e-mail, the administrator login and password, the
PostgreSQL password (Enter = generate) and the panel release (the list comes from GitHub, pre-releases
included; the default is the latest stable one). Everything can also be given as options for unattended
runs, see `install-panel.sh --help`.

It then: checks the system and installs missing packages (nginx with the stream module, PostgreSQL,
Certbot, ufw, jq); opens only SSH, 80 and 443; downloads the release archive and verifies it against
`SHA256SUMS`; creates the database role and database; writes `/etc/morok-panel/panel.env` with fresh
secrets and a random 18-character `ADMIN_PATH`; sets up nginx, obtains the certificate, starts the panel
and checks the result. At the end it prints the admin URL (`https://<admin domain>/<random path>/`),
the credentials and the `APP_MASTER_KEY` to store safely. Everything is logged to
`/var/log/morok-install.log` (the credentials are not).

Running it again is safe: with a finished installation it only upgrades the panel (database backup first,
automatic rollback of the binary if the new version does not start); an interrupted installation is
resumed and keeps its secrets.

```bash
sudo bash install-panel.sh status                    # versions, services, certificate, last backup
sudo bash install-panel.sh --version v0.1.1          # upgrade / pick a release
sudo bash install-panel.sh uninstall [--purge]       # --purge also deletes database, secrets, certificates
```

Requires a panel release >= `v0.1.0-rc.2` (the first with `ADMIN_PATH` support). Automatic updates are
off: upgrades happen only when you run the installer.

### Tests

`bash tests/test-lib.sh` runs the unit tests of the shell helpers (template rendering, URL encoding,
version comparison, nginx version handling, ...). The nginx configuration is validated by `nginx -t`
during installation and rolled back when nginx rejects it.

## Layout

```
systemd/   morok-panel.service, morok-node.service, morok-panel-backup.{service,timer}
nginx/     templates (*.tpl): common/ (port 80), panel/ (stream + admin vhost), node/ (stream + decoy vhosts)
env/       panel.env.tpl, node.env.tpl
decoy/     three self-contained one-page sites (index.html, 404.html, robots.txt): node decoy and the panel host's front page
scripts/   morok-panel-backup.sh, certbot-deploy-hook.sh
lib/       common.sh (helpers shared by the installers), tests/ unit tests for them
install-panel.sh   the panel installer
```

Templates use `@NAME@` placeholders that the installers fill in. `@IPV6@` becomes an empty string or
`# ` (to comment out the IPv6 `listen` lines); `@HTTP2_PARAM@` / `@HTTP2_DIRECTIVE@` pick the HTTP/2
syntax matching the installed nginx version (`listen ... http2` before 1.25.1, `http2 on;` after).

## Topology

nginx owns ports 80 and 443. On 443 it only reads the TLS SNI (`stream` + `ssl_preread`) and passes
the connection on untouched, with the visitor's address in a PROXY protocol header.

**Panel server**

| SNI | Goes to |
|---|---|
| admin domain | nginx https vhost `127.0.0.1:7443` -> panel HTTP `127.0.0.1:8080`. The UI is hidden under `/<random 18 characters>/`; subscription links stay public; every other URL shows the decoy site |
| gRPC domain | panel gRPC `127.0.0.1:7444` (mTLS with the panel's own CA, so it must not be terminated; a small stream hop on `7445` strips the PROXY header) |
| anything else | refused |

**Node server**

| SNI | Goes to |
|---|---|
| Self-Steal domain | Xray Reality inbound on `127.0.0.1:<port>`; Reality `dest` is `127.0.0.1:9443`, an nginx vhost with a real certificate and the decoy site |
| host domain / anything else | nginx decoy vhost `127.0.0.1:7443` |

Xray inbound settings that match this layout: listen `127.0.0.1`, port = the Reality port chosen at
install time, *accept PROXY protocol* on, Reality `dest` `127.0.0.1:9443`, server names = the Self-Steal
domain; public host = the node's host domain, public port 443.

## Ports

Only `22` (SSH), `80` (ACME + redirect to https) and `443` are reachable from outside. Everything else
listens on `127.0.0.1`.

## Installed layout

| Path | Contents |
|---|---|
| `/opt/morok-panel/releases/<tag>/`, `/opt/morok-panel/current` | panel binary per release and the active symlink (same for `morok-node`) |
| `/etc/morok-panel/panel.env`, `/etc/morok-node/node.env` | configuration, secrets (`root:<service user>`, 0640) |
| `/var/lib/morok-node` | agent state: identity, Xray binaries, queue |
| `/var/backups/morok-panel` | daily `pg_dump`, newest 7 kept |
| `/var/www/morok-decoy`, `/var/www/morok-acme` | decoy site, ACME webroot |
| `/etc/nginx/conf.d/morok-*.conf`, `/etc/nginx/modules-enabled/99-morok-stream.conf` | generated nginx configuration |

System users: `morok-panel`, `morok-node` (no shell, no home).

## Certificates

Certbot (webroot, via nginx on port 80). Renewal runs from the distribution's `certbot.timer`; the
deploy hook `scripts/certbot-deploy-hook.sh` tests and reloads nginx after a renewal. The panel's
gRPC domain needs no public certificate (nodes pin the panel's own CA), only a DNS record.

## Backups

`morok-panel-backup.timer` runs `scripts/morok-panel-backup.sh` daily (custom-format `pg_dump`, verified
with `pg_restore --list`, newest 7 kept, directory mode 0700). Restore instructions are at the top of
the script. The dumps contain secrets encrypted with `APP_MASTER_KEY`: keep that key (in `panel.env`)
somewhere safe as well.

## License

MIT, see `LICENSE`.
