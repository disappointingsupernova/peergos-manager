# peergos-manager

Bash scripts and systemd units for running a self-hosted [Peergos](https://peergos.org) server on **Ubuntu**.

It will:

- check the host has what Peergos needs, and install the missing pieces with `apt`;
- walk you through the settings that matter (email, SMTP server, public domain) with an interactive wizard;
- install Peergos as a hardened systemd service running as its own user;
- optionally set up **nginx** as a TLS reverse proxy, and set it up again whenever your certificates change;
- check GitHub once a day for new releases and **email you** when one appears, without ever updating on its own;
- let you update or roll back by hand with one command, with checksum verification, a data backup and automatic rollback if the new version fails to start.

Two principles run through everything:

- **Idempotent.** Running any script twice is the same as running it once. Re-run whatever you like, whenever you like.
- **Two-way doors.** Every change has a documented way back: rollback, restore from backup, or a rename you can reverse.

The Peergos self-hosting guide is at <https://book.peergos.org/features/self.html>. This project automates it; it does not replace it.

---

## Contents

1. [How it fits together](#how-it-fits-together)
2. [Requirements](#requirements)
3. [Quick start](#quick-start)
4. [The setup wizard](#the-setup-wizard)
5. [Email](#email)
6. [Public access with nginx and TLS](#public-access-with-nginx-and-tls)
7. [Updates and update notices](#updates-and-update-notices)
8. [Rolling back and backups](#rolling-back-and-backups)
9. [Day-to-day commands](#day-to-day-commands)
10. [Configuration reference](#configuration-reference)
11. [Safety nets](#safety-nets)
12. [Uninstalling](#uninstalling)
13. [Where everything lives](#where-everything-lives)
14. [Troubleshooting](#troubleshooting)
15. [Testing status and known limitations](#testing-status-and-known-limitations)

---

## How it fits together

```mermaid
flowchart LR
    subgraph host["Ubuntu host"]
        direction TB
        timer["peergos-update-check.timer<br/>(daily)"] --> check["check-updates.sh<br/>read-only"]
        svc["peergos.service"] --> run["run-peergos.sh"] --> java["java -jar Peergos.jar daemon"]
        nginx["nginx<br/>:80 / :443"] -->|"proxy to :8000 / :8888"| java
        conf[("/etc/peergos-manager/<br/>peergos-manager.conf")] -.-> check
        conf -.-> run
        conf -.-> nginx
        you(["you, by hand"]) --> update["update.sh"] --> svc
    end

    gh["GitHub releases<br/>Peergos/web-ui"] --> check
    gh --> update
    check -->|"new version"| mail["Your inbox<br/>(SMTP or sendmail)"]
    update -->|"result"| mail
    internet(("Internet")) -->|"https"| nginx
    internet <-->|"tcp + udp 4001"| java
```

Releases come from GitHub at [`Peergos/web-ui`](https://github.com/Peergos/web-ui/releases). Each one includes a `Peergos.jar` asset with a SHA-256 digest published by GitHub, which is checked before any jar is used.

Peergos runs from a symlink, `/opt/peergos/Peergos.jar`, that points at a versioned file such as `Peergos-1.45.0.jar`. Changing version is an atomic swap of that symlink, which is what makes rollback quick and safe.

## Requirements

| Requirement | Notes |
|---|---|
| Ubuntu with systemd | Written for and tested on Ubuntu 26.04. Earlier releases work if they can supply Java 25 |
| `sudo` | For installing, configuring and updating |
| Java 25 or newer | Installed for you as `openjdk-25-jre-headless`. If an older Java is the default, a Java 25 under `/usr/lib/jvm` is found and used |
| `curl`, `jq`, `flock`, `sha256sum`, `openssl` | Installed for you |
| 2 CPU cores, 2 GiB RAM | Peergos's recommendation. Less produces a warning, not a failure |
| Inbound **TCP and UDP 4001** | Open this on your router. If `ufw` is active, `sudo ufw allow 4001` |
| A way to send email | An SMTP account (no extra software needed) or a local mail program |
| For public access | A domain, A records for `domain` **and** `*.domain`, a certificate covering both, and ports 80 and 443 open |

Check everything at any time, without changing anything:

```bash
./scripts/check-requirements.sh
```

## Quick start

```bash
git clone <this repository> peergos-manager
cd peergos-manager
sudo ./scripts/install.sh
```

On first run, `install.sh` creates the config file, runs the [setup wizard](#the-setup-wizard), and then carries straight on with the install.

```mermaid
flowchart TD
    start(["sudo ./scripts/install.sh"]) --> hasconf{"config file<br/>exists?"}
    hasconf -->|no| create["create it from the example"] --> tty{"on a terminal?"}
    tty -->|yes| wizard["configure.sh wizard<br/>email, SMTP, domain"]
    tty -->|"no, or --no-prompt"| stop(["stop: edit the config,<br/>then run again"])
    hasconf -->|yes| reqs
    wizard --> reqs["check-requirements.sh --install<br/>apt installs what is missing"]
    reqs -->|"cannot be met"| abort(["abort before changing anything"])
    reqs --> user["create peergos user and directories"]
    user --> scripts["install scripts to /opt/peergos-manager<br/>(only if changed, old copy backed up)"]
    scripts --> units["write systemd units<br/>(only if changed, old copy backed up)"]
    units --> jar["update.sh: download and verify the jar<br/>(no-op if already current)"]
    jar --> enable["enable the timer and the service<br/>start it if not already running"]
    enable --> dom{"PUBLIC_DOMAIN<br/>set?"}
    dom -->|yes| ngx["setup-nginx.sh"]
    dom -->|no| done(["done"])
    ngx --> done
```

After it finishes:

1. Open **TCP and UDP 4001** on your router (and `sudo ufw allow 4001` if you use ufw).
2. The very first start syncs the Peergos PKI and can take several minutes.
3. Get your single-use signup link from the logs and create your account:

   ```bash
   journalctl -u peergos | grep -i token
   ```

4. Check the overall state:

   ```bash
   sudo /opt/peergos-manager/scripts/status.sh
   ```

Running `install.sh` again later, for example after pulling a newer version of this repository, is safe. It never overwrites your config and never restarts a running service. If a restart is needed to pick up a change, it tells you.

## The setup wizard

```bash
sudo /opt/peergos-manager/scripts/configure.sh
```

The wizard asks for the handful of settings that need a human:

- where to send notices;
- how to send them (an SMTP server, a local mail program, or not at all);
- the SMTP server, username, password and sender address;
- an optional public domain.

Each prompt shows the current value in `[brackets]`. Press **Enter** to keep it, or type **`-`** to clear it. Run it as often as you like; it only writes what you change. At the end it offers to send a test email.

For scripts and automation, set values directly:

```bash
sudo configure.sh --set SMTP_URL=smtps://smtp.example.org:465 --set SMTP_USER=me@example.org
sudo configure.sh --show        # print the config with secrets masked
```

Safety nets in `configure.sh`:

- the previous config is copied to `/var/lib/peergos-manager/backups/files/` before the first change;
- only the settings you change are touched, and comments and other settings are preserved;
- values are stored safely quoted, so passwords containing `'`, `$`, `"` or backticks work;
- unknown setting names are refused;
- if the result fails validation (an invalid domain, say), the previous config is restored automatically.

Anything else can be edited directly in `/etc/peergos-manager/peergos-manager.conf`. See the [configuration reference](#configuration-reference).

## Email

**No mail package is needed.** There is no dependency on `mailutils`, `mailx` or Postfix. Mail is sent in one of two ways:

| Method | How it works | When to use it |
|---|---|---|
| `smtp` | `curl` connects to your SMTP server and sends the message itself. TLS is required | Recommended. Works with Gmail, Fastmail, Proton Bridge, your ISP or a transactional service |
| `sendmail` | The message is handed to a local `sendmail` command | If the host already relays mail (Postfix, `msmtp-mta`, Exim) |

The default, `MAIL_METHOD="auto"`, uses SMTP when `SMTP_URL` is set and falls back to a local `sendmail` otherwise.

```mermaid
flowchart TD
    send["send_mail"] --> configured{"real MAIL_TO set?<br/>(not empty, not example.com)"}
    configured -->|no| skip["log 'email not configured'<br/>and skip"]
    configured -->|yes| method{"MAIL_METHOD"}
    method -->|smtp| curl["curl --ssl-reqd<br/>to SMTP_URL"]
    method -->|sendmail| sm["sendmail -t"]
    method -->|auto| has{"SMTP_URL set?"}
    has -->|yes| curl
    has -->|no| sm
```

A typical SMTP setup:

```bash
MAIL_TO="me@example.org"
MAIL_METHOD="smtp"
SMTP_URL="smtps://smtp.example.org:465"   # implicit TLS; or smtp://host:587 for STARTTLS
SMTP_USER="me@example.org"
SMTP_PASSWORD="an-app-specific-password"
# MAIL_FROM left empty = SMTP_USER, which most providers insist on
```

Use an app-specific password where your provider offers one. Then test:

```bash
sudo /opt/peergos-manager/scripts/send-test-email.sh
```

You will be emailed when:

- a new release is available (once per version, with release notes and the update command);
- an update or rollback succeeds on a running service;
- an update fails its health check and is rolled back;
- the update check itself has failed three times in a row, so a broken checker cannot fail silently.

## Public access with nginx and TLS

You only need this if you want to reach the web interface from the internet. You can always log in to your server from another Peergos instance without it, over Peergos's own encrypted P2P connections.

### What you need first

1. A domain, say `peergos.example.org`.
2. DNS **A records for both `peergos.example.org` and `*.peergos.example.org`** pointing at your public IP. Peergos apps (PDF viewer, editor, calendar and so on) run on subdomains.
3. Ports **80 and 443** forwarded to the host (`sudo ufw allow 80,443/tcp` if you use ufw).
4. A TLS certificate covering **both** the domain and the wildcard.

### Setting it up

```bash
sudo configure.sh --set PUBLIC_DOMAIN=peergos.example.org
sudo /opt/peergos-manager/scripts/setup-nginx.sh
sudo systemctl restart peergos        # so Peergos picks up -public-domain
```

Setting `PUBLIC_DOMAIN` does two things:

- `run-peergos.sh` adds `-public-server true -public-domain peergos.example.org` to the Peergos command line, which the Peergos docs require behind a TLS proxy. Anything you put in `PEERGOS_ARGS` yourself takes precedence.
- `setup-nginx.sh` builds the site from the [example nginx config in the Peergos documentation](https://book.peergos.org/features/self.html). It proxies `/` to `127.0.0.1:8000` and `/.well-known` to `127.0.0.1:8888`, uses the same TLS protocols, cipher list, HSTS header and 2 MB body limit, and covers `*.domain` as well.

### Re-run it whenever certificates change

`setup-nginx.sh` looks at what is on disk each time it runs, so the normal workflow is simply to run it again:

```mermaid
stateDiagram-v2
    [*] --> NoSite
    NoSite --> Placeholder: setup-nginx.sh<br/>no certificate yet
    NoSite --> HTTPS: setup-nginx.sh<br/>certificate present
    Placeholder --> HTTPS: certificate added<br/>re-run setup-nginx.sh
    HTTPS --> HTTPS: certificate renewed or moved<br/>re-run setup-nginx.sh
    Placeholder --> NoSite: setup-nginx.sh --remove
    HTTPS --> NoSite: setup-nginx.sh --remove
```

- **No certificate yet:** an HTTP-only placeholder is installed. It answers `/.well-known` (useful for certificate challenges) and returns a plain "certificate not installed yet" page for everything else.
- **Certificate present:** the full configuration is installed, with an HTTP-to-HTTPS redirect, TLS and the proxy.
- **Nothing changed:** "Site already up to date. Nothing to do."

Certificates are expected at `/etc/letsencrypt/live/<domain>/fullchain.pem` and `privkey.pem`. If yours live elsewhere:

```bash
sudo configure.sh --set NGINX_TLS_CERT=/path/to/fullchain.pem --set NGINX_TLS_KEY=/path/to/privkey.pem
sudo setup-nginx.sh
```

When a certificate is present, the script also warns you if it has expired, expires within 14 days, or does not cover the wildcard subdomain.

### Getting a wildcard certificate

Let's Encrypt only issues wildcard certificates through a **DNS-01** challenge, so you need certbot plus the DNS plugin for your DNS provider. This project does not obtain certificates for you. With Cloudflare, for example:

```bash
sudo apt install certbot python3-certbot-dns-cloudflare
sudo certbot certonly --dns-cloudflare --dns-cloudflare-credentials /root/.cloudflare.ini \
  -d peergos.example.org -d '*.peergos.example.org'
sudo /opt/peergos-manager/scripts/setup-nginx.sh
```

Certbot renews automatically. Renewal keeps the same file paths, so after a renewal nginx only needs a reload, not a re-run of this script. Adding a deploy hook does that for you:

```bash
echo 'systemctl reload nginx' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
```

### nginx safety nets

```mermaid
flowchart TD
    a(["setup-nginx.sh"]) --> own{"existing site file<br/>made by us?"}
    own -->|"no (and no --force)"| refuse(["refuse, change nothing"])
    own -->|yes, or none| render["render the config<br/>https or placeholder"]
    render --> same{"identical to<br/>what is installed?"}
    same -->|yes| noop(["nothing to do"])
    same -->|no| save["remember the current file and link<br/>back up the old file"]
    save --> write["write the site and enable it"]
    write --> test{"nginx -t"}
    test -->|fails| restore(["restore previous file and link<br/>nginx not reloaded"])
    test -->|passes| reload(["reload nginx"])
```

- The new config is tested with `nginx -t` **before** nginx is reloaded. If the test fails, the previous site is restored exactly and nginx keeps running its old config.
- Only a site file carrying this project's marker comment is ever overwritten or removed. If you have hand-written `/etc/nginx/sites-available/peergos.conf`, it is left alone unless you pass `--force`.
- Every replaced file is backed up first.
- `--dry-run` prints the rendered config without touching anything.
- `--remove` takes the site out again and reloads nginx. The nginx package and your certificates are left in place.

Do not hand-edit the generated site file; your changes are overwritten (with a backup) on the next run. Put local tweaks in the templates in `nginx/` and re-run `install.sh`, then `setup-nginx.sh`.

The ports `8000` and `8888` come from the Peergos documentation's nginx example. If your Peergos listens elsewhere, set `PEERGOS_HTTP_PORT` and `PEERGOS_WELLKNOWN_PORT`.

## Updates and update notices

### Notices: automatic and read-only

The timer runs `check-updates.sh` every day at 08:00, plus a random delay of up to 30 minutes. If the host was off at that time, the check runs when it next boots.

```mermaid
sequenceDiagram
    autonumber
    participant T as systemd timer
    participant C as check-updates.sh
    participant G as GitHub API
    participant M as Your inbox
    T->>C: daily
    C->>G: latest release of Peergos/web-ui
    alt GitHub unreachable
        C->>C: count consecutive failures
        C-->>M: after 3 failures: "update check is failing"
    else newer than installed, not yet announced
        C->>M: "Update available: x.y.z" with release notes
        C->>C: remember x.y.z (only if the email was sent)
    else up to date, or already announced
        C->>C: nothing to do
    end
```

Nothing is ever installed by the timer. If sending fails, the version is not marked as announced, so the next day's run tries again.

### Updating: by hand

```bash
sudo /opt/peergos-manager/scripts/update.sh --dry-run   # see what would happen
sudo /opt/peergos-manager/scripts/update.sh             # do it
```

```mermaid
flowchart TD
    s(["update.sh"]) --> cur{"target already<br/>installed?"}
    cur -->|yes| noop(["nothing to do"])
    cur -->|no| cache{"verified copy<br/>in the cache?"}
    cache -->|yes| stop
    cache -->|no| dl["download Peergos.jar"] --> sum{"sha256 matches<br/>GitHub's digest?"}
    sum -->|no| abort(["abort, nothing changed"])
    sum -->|yes| stop["stop service (if running)"]
    stop --> backup["back up small data files"]
    backup --> switch["switch the Peergos.jar symlink"]
    switch --> startsvc["start service and watch it<br/>for HEALTH_WAIT seconds"]
    startsvc --> healthy{"still running?"}
    healthy -->|yes| ok(["done: email 'now running x.y.z'"])
    healthy -->|no| rb["restore previous jar and restart"] --> fail(["email 'FAILED, rolled back'"])
```

If the service was stopped before the update, it is left stopped afterwards.

## Rolling back and backups

```bash
sudo update.sh --rollback          # newest cached version older than the current one
sudo update.sh --version 1.44.0    # any specific version: cached, or downloaded and verified
```

The last `KEEP_VERSIONS` jars (default 3, minimum 2) are cached together with the checksum verified when they were downloaded, so rolling back needs no network access. A cached jar that no longer matches its checksum is discarded and fetched again.

Before every version change, with the service stopped, small regular files at the top level of `PEERGOS_PATH` (below `BACKUP_MAX_MB`, default 200 MB) are copied to `/var/lib/peergos-manager/backups/data-<timestamp>-before-<version>/`. The last `KEEP_VERSIONS` of these are kept.

That data backup is a **best-effort safety net**, not a backup strategy:

- It does not copy subdirectories or large files, so a file-backed blockstore is not included.
- Peergos's exact on-disk layout has not been verified against this heuristic. Look inside `/var/lib/peergos` and confirm the files you care about (its `config` file and any databases) are at the top level.
- Rolling the jar back does not undo any data migration a newer Peergos may have applied. Restoring from this backup is how you would do that.

For anything you cannot afford to lose, back up `/var/lib/peergos` properly yourself, or use S3-compatible storage or Postgres with their own backups.

## Day-to-day commands

The scripts live in `/opt/peergos-manager/scripts/`.

| Task | Command |
|---|---|
| Overview: service, versions, cached jars, timer | `sudo status.sh` |
| Follow the logs | `journalctl -u peergos -f` |
| Change email or domain settings | `sudo configure.sh` |
| Show the config with secrets masked | `sudo configure.sh --show` |
| Test email | `sudo send-test-email.sh` |
| Check for an update now, without emailing | `sudo check-updates.sh --no-email` |
| Re-send the notice for the latest version | `sudo check-updates.sh --force-notify` |
| Preview an update | `sudo update.sh --dry-run` |
| Update | `sudo update.sh` |
| Roll back | `sudo update.sh --rollback` |
| Set up or refresh nginx (for example after new certificates) | `sudo setup-nginx.sh` |
| Preview nginx changes | `sudo setup-nginx.sh --dry-run` |
| Check requirements | `check-requirements.sh` |
| Install missing requirements | `sudo check-requirements.sh --install` |
| Restart Peergos | `sudo systemctl restart peergos` |
| When is the next check? | `systemctl list-timers peergos-update-check.timer` |

`check-updates.sh` exits with `0` when you are up to date or a notice was sent, and `10` when an update is available with `--no-email`, so it is easy to use from your own scripts.

## Configuration reference

The config lives at `/etc/peergos-manager/peergos-manager.conf`, mode `640`, owned by `root:peergos`, because it can hold your SMTP password. It is sourced by Bash. The fully commented template is [`config/peergos-manager.conf.example`](config/peergos-manager.conf.example).

Settings baked into the systemd units (`PEERGOS_USER`, `SERVICE_NAME`, `PEERGOS_PATH`, `MANAGER_DIR`, `CHECK_SCHEDULE`) take effect after you re-run `install.sh`. Everything else is read each time a script runs. Peergos itself picks up changes on its next restart.

### Layout

| Setting | Default | Meaning |
|---|---|---|
| `PEERGOS_USER` | `peergos` | System user the service runs as |
| `SERVICE_NAME` | `peergos` | systemd unit name, also used for the timer and nginx site |
| `INSTALL_DIR` | `/opt/peergos` | Jars |
| `MANAGER_DIR` | `/opt/peergos-manager` | These scripts |
| `PEERGOS_PATH` | `/var/lib/peergos` | Peergos data |
| `STATE_DIR` | `/var/lib/peergos-manager` | Manager state, lock and backups |

The four directories are validated on every run. They must be plain absolute paths, must not be `/`, and none may sit inside another. That stops a typo turning a `mv` or `rm` into something destructive.

### Peergos runtime

| Setting | Default | Meaning |
|---|---|---|
| `JAVA_BIN` | `java` | Java executable. Set automatically if a suitable Java is found under `/usr/lib/jvm` |
| `JAVA_MIN_VERSION` | `25` | Minimum major version |
| `JAVA_OPTS` | empty | JVM options, such as `-Xmx2g` |
| `PEERGOS_ARGS` | `-log-to-console true` | Extra arguments on every start |
| `PEERGOS_FIRST_RUN_ARGS` | `-generate-token true -quota-upload-limit-seconds 600` | Used only while `$PEERGOS_PATH/config` does not exist yet |

### Public access

| Setting | Default | Meaning |
|---|---|---|
| `PUBLIC_DOMAIN` | empty | Your domain. Empty means a private server |
| `NGINX_TLS_CERT` | `/etc/letsencrypt/live/<domain>/fullchain.pem` | Certificate chain |
| `NGINX_TLS_KEY` | `/etc/letsencrypt/live/<domain>/privkey.pem` | Private key |
| `PEERGOS_HTTP_PORT` | `8000` | Where nginx proxies the web interface |
| `PEERGOS_WELLKNOWN_PORT` | `8888` | Where nginx proxies `/.well-known` |

### Releases and updates

| Setting | Default | Meaning |
|---|---|---|
| `GITHUB_REPO` | `Peergos/web-ui` | Source of releases |
| `GITHUB_TOKEN` | empty | Optional, only if you hit GitHub's anonymous rate limit |
| `KEEP_VERSIONS` | `3` | Jars and data backups kept. Minimum 2 |
| `HEALTH_WAIT` | `60` | Seconds the service must stay up after a change |
| `BACKUP_MAX_MB` | `200` | Size limit for files in the pre-update data backup |
| `CHECK_SCHEDULE` | `*-*-* 08:00:00` | systemd `OnCalendar` time for the daily check |

### Email

| Setting | Default | Meaning |
|---|---|---|
| `MAIL_TO` | empty | Recipient or comma-separated recipients. Email is off while this is empty |
| `MAIL_FROM` | empty, meaning `SMTP_USER` if that is an address, otherwise `peergos-manager@<hostname>` | Sender |
| `SUBJECT_PREFIX` | `[peergos]` | Prepended to every subject |
| `MAIL_METHOD` | `auto` | `auto`, `smtp` or `sendmail` |
| `SMTP_URL` | empty | `smtps://host:465` or `smtp://host:587` |
| `SMTP_USER` | empty | SMTP login |
| `SMTP_PASSWORD` | empty | SMTP password |

## Safety nets

| Situation | What happens |
|---|---|
| Downloaded jar fails its checksum | Update aborts before anything changes |
| Release publishes no digest | Refused; an unverified jar is never installed |
| Cached jar altered or corrupted | Discarded, then downloaded and verified again |
| Not enough disk space | Update aborts before downloading |
| New version crashes on start | Previous jar restored, service restarted, you are emailed |
| Update interrupted (Ctrl-C, `kill`, error) while the service is stopped | Service started again, on the previous jar if it had already been switched |
| Two tasks at once | A lock makes the second exit cleanly |
| Typo in a directory setting | Rejected before any `rm` or `mv` |
| Invalid value given to `configure.sh` | Previous config restored automatically |
| nginx rejects a new config | Previous site restored, nginx not reloaded |
| Someone else's nginx site at the same path | Left alone unless `--force` |
| Placeholder `you@example.com` left in the config | Treated as "email not configured"; nothing is sent to it |
| GitHub unreachable for days | One email saying the checker is failing |
| `install.sh` run again | Config never overwritten; files replaced only if different, with backups; a running service is not restarted |
| `update.sh`, `setup-nginx.sh`, `configure.sh`, `uninstall.sh` run again | No-op if already in the requested state |

Replaced scripts, unit files, nginx sites and configs are kept under `/var/lib/peergos-manager/backups/`. The last 5 script copies and the last 10 of each file are retained.

## Uninstalling

```bash
sudo /opt/peergos-manager/scripts/uninstall.sh --dry-run    # see what would happen
sudo /opt/peergos-manager/scripts/uninstall.sh              # remove the service, timer and scripts
```

By default this keeps your data, jars, config, state, nginx site and system user, so running `install.sh` again brings everything back as it was.

| Flag | Effect |
|---|---|
| `--remove-nginx` | Remove the nginx site (backed up) and reload nginx. nginx itself stays installed |
| `--purge-jars` | Rename `/opt/peergos` out of the way |
| `--purge-config` | Rename `/etc/peergos-manager` out of the way |
| `--purge-data` | Rename `/var/lib/peergos` out of the way |
| `--remove-user` | Remove the system user. Its files are never touched |

The purge flags **never delete**. They rename the directory to `<name>.removed-<timestamp>` and print the `mv` command that reverses it. Delete those directories yourself, with `rm -rf`, once you are certain. Packages installed by apt (Java, nginx and so on) are never removed.

## Where everything lives

```mermaid
flowchart LR
    subgraph repo["This repository"]
        rc["config/peergos-manager.conf.example"]
        rs["scripts/*.sh, lib/common.sh"]
        rn["nginx/*.template"]
        ru["systemd/*.service, *.timer"]
    end
    subgraph sys["Installed on the host"]
        ic["/etc/peergos-manager/peergos-manager.conf"]
        is["/opt/peergos-manager/"]
        iu["/etc/systemd/system/peergos*.{service,timer}"]
        in["/etc/nginx/sites-available/peergos.conf<br/>+ link in sites-enabled"]
        ij["/opt/peergos/<br/>Peergos.jar → Peergos-x.y.z.jar"]
        id[("/var/lib/peergos/<br/>Peergos data")]
        ist[("/var/lib/peergos-manager/<br/>state, lock, backups")]
    end
    rc -->|"copied once, never overwritten"| ic
    rs -->|"copied if changed"| is
    rn -->|"rendered by setup-nginx.sh"| in
    ru -->|"rendered by install.sh"| iu
```

```
/opt/peergos/
    Peergos.jar                     symlink to the active version
    Peergos-<version>.jar           cached jars...
    Peergos-<version>.jar.sha256    ...each with its verified checksum
    VERSION                         the installed version
/var/lib/peergos-manager/
    last_notified_version           prevents duplicate "update available" emails
    consecutive_failures            counter for the checker alarm
    lock                            prevents concurrent runs
    backups/                        data, scripts, units, nginx site and config backups
```

### Scripts

| Script | Purpose |
|---|---|
| `install.sh` | Idempotent installer. Runs the wizard on first use |
| `configure.sh` | Setup wizard, `--set KEY=VALUE` and `--show` |
| `setup-nginx.sh` | Create, refresh or remove the nginx site |
| `check-requirements.sh` | Report on, and optionally install, prerequisites |
| `check-updates.sh` | Read-only release check; emails once per new version |
| `update.sh` | Update, downgrade or roll back |
| `status.sh` | One-screen report |
| `send-test-email.sh` | Send a test message |
| `uninstall.sh` | Reverse `install.sh`, non-destructively by default |
| `run-peergos.sh` | Service entry point, called by systemd |
| `lib/common.sh` | Shared code: config, validation, GitHub, email, locking, safe file writes |

### systemd units

| Unit | Purpose |
|---|---|
| `peergos.service` | Runs Peergos as the `peergos` user and restarts it on failure. Hardened with `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict` and `ProtectHome`; it can write only to `/var/lib/peergos` |
| `peergos-update-check.service` | One-shot job that runs `check-updates.sh` |
| `peergos-update-check.timer` | Runs the check on `CHECK_SCHEDULE`. `Persistent=true` catches up after downtime |

## Troubleshooting

**The service will not start.** Run `journalctl -u peergos -e`. The wrapper logs a clear message if the jar or a new enough Java is missing. Run `check-requirements.sh` to confirm.

**Ubuntu has no `openjdk-25-jre-headless`.** Check with `apt-cache policy openjdk-25-jre-headless`. If your release does not have it, install [Eclipse Temurin 25](https://adoptium.net) and run `sudo configure.sh --set JAVA_BIN=/path/to/java`.

**Peergos cannot write somewhere.** The service may only write to `/var/lib/peergos` and a private `/tmp`. Add any other path to `ReadWritePaths=` in `systemd/peergos.service`, re-run `install.sh`, then restart.

**No signup link in the logs.** It is only generated on the very first run, while `/var/lib/peergos/config` does not exist. Keep `-log-to-console true` in `PEERGOS_ARGS` so it reaches the journal.

**Not reachable from outside.** Check that TCP and UDP 4001 are open on the router and in ufw, and that the host has a public address. Some cloud hosts need the public IP added to the interface; see the [Peergos documentation](https://book.peergos.org/features/self.html).

**No emails.**
1. `sudo send-test-email.sh` proves delivery. Errors from the SMTP server are printed.
2. `sudo configure.sh --show` checks the settings.
3. `systemctl list-timers peergos-update-check.timer` confirms the timer is scheduled.
4. `journalctl -u peergos-update-check.service` shows check errors.
5. Each version is announced only once. Use `--force-notify` to resend.

**SMTP "sender address rejected".** Leave `MAIL_FROM` empty, so it follows `SMTP_USER`, or set it to an address your provider lets you send from.

**nginx says "not created by peergos-manager".** You already have a site at `/etc/nginx/sites-available/peergos.conf`. Move it aside, or use `--force` to replace it (it is backed up first).

**Browser shows "TLS certificate not installed yet".** That is the placeholder. Obtain the certificate, then run `setup-nginx.sh` again.

**Apps such as the PDF viewer do not load.** The certificate or DNS does not cover `*.domain`. `setup-nginx.sh` warns about the certificate. Check DNS with `getent hosts anything.peergos.example.org`.

**"Another peergos-manager task is running".** Another update, check or configuration change holds the lock. Wait for it to finish. The lock is released automatically when a process exits, so a stale lock file cannot cause this.

## Testing status and known limitations

What has been verified:

- **On Ubuntu 26.04 in a sandbox:**
  - **`update.sh`:** update, downgrade, `--rollback`, `--dry-run` and repeat runs. Also health-check rollback, restart after `SIGTERM` mid-update, the data backup and config validation.
  - **`setup-nginx.sh`:** tested against **real nginx 1.28 `nginx -t`** with generated certificates. Covered: the placeholder, switching to HTTPS once a certificate appears, the no-op re-run, the wildcard warning, and rejection of a mismatched key with byte-for-byte restore. Also protection of foreign files, and remove followed by a second remove.
  - **`configure.sh`:** the wizard on a real terminal, `--set` with awkward password characters, `--show` masking, refusal of unknown keys, and restore after invalid input.
  - **Other scripts:** the Peergos command line built by `run-peergos.sh`, and `uninstall.sh` including its dry run and repeat runs.
- **Against live GitHub:** the release lookup, the real jar download and the checksum check.

What has **not** been run on a real host:

- `install.sh` end to end;
- the systemd units under a real systemd;
- `apt` installs;
- an actual nginx reload;
- delivery of email by either method;
- Peergos itself starting behind nginx.

Known limitations:

- The pre-update data backup is heuristic. See [Rolling back and backups](#rolling-back-and-backups).
- Certificates are not obtained or renewed for you.
- Nothing emails you if the Peergos service itself goes down. A systemd `OnFailure=` unit could add that.
- Arguments in `PEERGOS_ARGS` are split on spaces. Put values containing spaces in `/var/lib/peergos/config` instead.
- Proxy ports 8000 and 8888 are taken from the Peergos documentation's nginx example rather than read from Peergos.
- Automatic package installation needs `apt`. On other distributions, install the requirements yourself.
