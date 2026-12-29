# peergos-manager

> **Repository:** <https://github.com/disappointingsupernova/peergos-manager>

Bash scripts and systemd units for running a self-hosted [Peergos](https://peergos.org) server on **Ubuntu**.

- Installs Peergos as a hardened systemd service and keeps it up to date
- Daily health checks and update notices by email
- nginx reverse proxy with post-quantum TLS
- Interactive firewall checks and fixes
- Dedicated data disk with optional LUKS encryption, online grow
- Administrator account creation
- Extensible via hook scripts

Two principles run through everything: **idempotent** (re-run anything, any time) and **two-way doors** (every change has a documented way back).

The Peergos self-hosting guide is at <https://book.peergos.org/features/self.html>. This project automates it; it does not replace it.

---

## Quick start

```bash
git clone https://github.com/disappointingsupernova/peergos-manager peergos-manager
cd peergos-manager
sudo ./scripts/install.sh
```

On first run the wizard asks for email, SMTP and an optional public domain, then installs everything. After it finishes:

1. Open **TCP and UDP 4001** on your router (`sudo ufw allow 4001` if you use ufw).
2. The first start syncs the Peergos PKI — this can take several minutes.
3. Grab your signup link: `journalctl -u peergos | grep -i token`
4. Check the overall state: `sudo /opt/peergos-manager/scripts/status.sh`

Re-running `install.sh` later (e.g. after `git pull`) is safe — it never overwrites your config.

---

## Requirements

| Requirement | Notes |
|---|---|
| Ubuntu with systemd | Tested on Ubuntu 26.04. Earlier releases work if they can supply Java 25 |
| `sudo` | For installing, configuring and updating |
| Java 25 or newer | Installed automatically as `openjdk-25-jre-headless` |
| `curl`, `jq`, `flock`, `sha256sum`, `openssl`, `rsync` | Installed automatically |
| 2 CPU cores, 2 GiB RAM | Peergos recommendation. Less warns, does not fail |
| Inbound TCP and UDP 4001 | Open on your router |
| SMTP account or local MTA | For email notices. No mail package required |
| For public access | Domain, A + wildcard DNS, TLS certificate, ports 80/443 |

```bash
sudo ./scripts/check-requirements.sh        # report only
sudo ./scripts/check-requirements.sh --install  # install missing pieces
```

---

## Day-to-day commands

Scripts live in `/opt/peergos-manager/scripts/`.

| Task | Command |
|---|---|
| Full health report | `sudo status.sh` |
| Health report, email if warnings | `sudo status.sh --email` |
| Follow the logs | `journalctl -u peergos -f` |
| Change settings | `sudo configure.sh` |
| Show config (secrets masked) | `sudo configure.sh --show` |
| Test email | `sudo send-test-email.sh` |
| Preview an update | `sudo update.sh --dry-run` |
| Update | `sudo update.sh` |
| Roll back | `sudo update.sh --rollback` |
| Check and fix firewall rules | `sudo check-requirements.sh --fix-firewall` |
| Set up or refresh nginx | `sudo setup-nginx.sh` |
| Attach a data disk | `sudo setup-data-disk.sh` |
| Grow the data disk | `sudo setup-data-disk.sh --grow` |
| Create an administrator account | `sudo create-admin.sh` |
| Uninstall | `sudo uninstall.sh` |

Every script accepts `--help`.

---

## Documentation

| Topic | |
|---|---|
| [Architecture](docs/architecture.md) | How the pieces fit together, file layout, systemd units |
| [Configuration](docs/configuration.md) | All settings, the setup wizard, editing the config |
| [Email](docs/email.md) | SMTP setup, health check emails, update notices |
| [Firewall](docs/firewall.md) | iptables/ip6tables checks, `--fix-firewall`, persistence |
| [nginx and TLS](docs/nginx-tls.md) | Reverse proxy setup, post-quantum TLS, certificates |
| [Updates and rollback](docs/updates.md) | Update notices, updating by hand, rollback, backups |
| [Data disk](docs/data-disk.md) | Dedicated disk, LUKS encryption, growing, detaching |
| [Administrator accounts](docs/admin.md) | `create-admin.sh` walkthrough |
| [Hooks](docs/hooks.md) | Extending peergos-manager with hook scripts |
| [Safety nets](docs/safety-nets.md) | Full table of what goes wrong and what happens |
| [Troubleshooting](docs/troubleshooting.md) | Common problems, testing status, known limitations |
