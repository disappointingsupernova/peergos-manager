# peergos-manager

> **Repository:** <https://github.com/disappointingsupernova/peergos-manager>

Bash scripts and systemd units for running a self-hosted [Peergos](https://peergos.org) server on **Ubuntu**.

It will:

- check the host has what Peergos needs, and install the missing pieces with `apt`;
- walk you through the settings that matter (email, SMTP server, public domain) with an interactive wizard;
- install Peergos as a hardened systemd service running as its own user;
- optionally set up **nginx** as a TLS reverse proxy, and set it up again whenever your certificates change;
- optionally find a **spare disk** and move the Peergos data onto it, with a single command to move it back or grow it when you expand the underlying storage;
- check GitHub once a day for new releases and **email you** when one appears, without ever updating on its own;
- run a daily **health check** and email you only when something needs attention: cert expiry, firewall gaps, SMTP unreachable, service down;
- check your **iptables/ip6tables** rules and interactively fix missing rules and persist them across reboots;
- let you update or roll back by hand with one command, with checksum verification, a data backup and automatic rollback if the new version fails to start;
- let you extend any lifecycle event with **hook scripts** dropped into `/etc/peergos-manager/hooks.d/`;
- create a new **administrator account** with a single command, generating a signup token, creating the account and wiring up `-admin-usernames` without ever writing the password to disk.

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
6. [Health checks](#health-checks)
7. [Firewall checks and fixes](#firewall-checks-and-fixes)
8. [Public access with nginx and TLS](#public-access-with-nginx-and-tls)
9. [Updates and update notices](#updates-and-update-notices)
10. [Rolling back and backups](#rolling-back-and-backups)
11. [A dedicated data disk](#a-dedicated-data-disk)
12. [Hooks](#hooks)
13. [Day-to-day commands](#day-to-day-commands)
14. [Configuration reference](#configuration-reference)
15. [Safety nets](#safety-nets)
16. [Uninstalling](#uninstalling)
17. [Where everything lives](#where-everything-lives)
18. [Troubleshooting](#troubleshooting)
19. [Testing status and known limitations](#testing-status-and-known-limitations)

---

## How it fits together

```mermaid
flowchart LR
    subgraph host["Ubuntu host"]
        direction TB
        utimer["peergos-update-check.timer<br/>(daily)"] --> check["check-updates.sh<br/>read-only"]
        stimer["peergos-status-check.timer<br/>(daily)"] --> status["status.sh --email<br/>warns only"]
        svc["peergos.service"] --> run["run-peergos.sh"] --> java["java -jar Peergos.jar daemon"]
        nginx["nginx<br/>:80 / :443"] -->|"proxy to :8000 / :8888"| java
        conf[("/etc/peergos-manager/<br/>peergos-manager.conf")] -.-> check
        conf -.-> run
        conf -.-> nginx
        conf -.-> status
        you(["you, by hand"]) --> update["update.sh"] --> svc
    end

    gh["GitHub releases<br/>Peergos/web-ui"] --> check
    gh --> update
    check -->|"new version"| mail["Your inbox<br/>(SMTP or sendmail)"]
    status -->|"warnings found"| mail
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
| `curl`, `jq`, `flock`, `sha256sum`, `openssl`, `rsync` | Installed for you |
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
git clone https://github.com/disappointingsupernova/peergos-manager peergos-manager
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
    jar --> enable["enable timers and the service<br/>start it if not already running"]
    enable --> dom{"PUBLIC_DOMAIN<br/>set?"}
    dom -->|yes| ngx["setup-nginx.sh"]
    ngx --> pdcheck{"Peergos running without<br/>-public-domain?"}
    pdcheck -->|yes| restart["restart Peergos"]
    pdcheck -->|no| done(["done"])
    restart --> done
    dom -->|no| done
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

Running `install.sh` again later, for example after pulling a newer version of this repository, is safe. It never overwrites your config. If `PUBLIC_DOMAIN` is set and the running Peergos was not started with `-public-domain`, it restarts the service automatically.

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

SMTP reachability is checked at install time and in the daily health check. The check is a TCP connect to the SMTP host and port — no authentication, no risk of lockout.

You will be emailed when:

- a new release is available (once per version, with release notes and the update command);
- an update or rollback succeeds on a running service;
- an update fails its health check and is rolled back;
- the update check itself has failed three times in a row, so a broken checker cannot fail silently;
- the daily health check finds warnings (cert expiry, firewall gaps, service down, SMTP unreachable) — see [Health checks](#health-checks).

## Health checks

`status.sh` produces a sectioned health report covering everything that matters for a running Peergos server:

```bash
sudo /opt/peergos-manager/scripts/status.sh          # print the report
sudo /opt/peergos-manager/scripts/status.sh --email  # also email if warnings found
```

Sections checked:

| Section | What is checked |
|---|---|
| Service | `peergos.service` active and enabled |
| Versions | installed vs latest on GitHub; update available warning |
| Data | disk usage; data disk mounted (if attached) |
| TLS / nginx | cert expiry (warns at 14 days), wildcard coverage, nginx proxying to a live Peergos port |
| Firewall | iptables/ip6tables catch-all ACCEPT rules |
| Email | SMTP configured; TCP connect to the SMTP server |
| Timers | update-check and status-check timer state and next run |
| Custom checks | any [hook scripts](#hooks) in `hooks.d/extra-status-checks/` |

`--email` sends the warnings list only when warnings exist, and only after confirming the SMTP server is reachable first — so a network outage does not cause a silent failure.

A `peergos-status-check.timer` runs `status.sh --email` daily at `CHECK_SCHEDULE` (the same time as the update-check timer, with a separate 10-minute random delay). It is enabled automatically by `install.sh`.

## Firewall checks and fixes

`check-requirements.sh` checks both `iptables` and `ip6tables` for:

- an unconditional `ACCEPT` rule in `INPUT` with no source restriction — this overrides the `DROP` policy and makes every port open regardless of what rules follow it;
- `INPUT` policy not set to `DROP`;
- no open-to-all `ACCEPT` rule for tcp/4001 and udp/4001 (Peergos P2P);
- no open-to-all `ACCEPT` rule for tcp/80 and tcp/443 when `PUBLIC_DOMAIN` is set.

A rule that only accepts traffic from a specific source IP is reported as **source-restricted**, not as open — so a rule like `-A INPUT -s 1.2.3.4 -p tcp --dport 443 -j ACCEPT` correctly shows as a warning.

```bash
# Report only (default)
sudo check-requirements.sh

# Walk through each missing rule one at a time and optionally apply it
sudo check-requirements.sh --fix-firewall

# Report without any prompts (for scripts and CI)
sudo check-requirements.sh --skip-firewall
```

`--fix-firewall` shows each missing rule and asks before applying it:

```
  [warn] iptables: no ACCEPT rule for tcp/4001 (Peergos P2P)
         Add rule: iptables -A INPUT -p tcp --dport 4001 -j ACCEPT ? [y/N]
```

After any rules are applied it offers to install `iptables-persistent` and save the rules to `/etc/iptables/rules.v4` and `rules.v6` so they survive a reboot.

The catch-all `ACCEPT` rule is never touched automatically — removing it requires deliberate manual action because it may be the only thing letting SSH in. The message tells you exactly how to inspect and remove it.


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
```

`install.sh` detects whether the running Peergos was started with `-public-domain` and restarts it automatically if not. You can also trigger this manually:

```bash
sudo systemctl restart peergos
```

Setting `PUBLIC_DOMAIN` does two things:

- `run-peergos.sh` adds `-public-server true -public-domain peergos.example.org` to the Peergos command line, which the Peergos docs require behind a TLS proxy. Anything you put in `PEERGOS_ARGS` yourself takes precedence.
- `setup-nginx.sh` builds the site from the [example nginx config in the Peergos documentation](https://book.peergos.org/features/self.html). It proxies `/` to `127.0.0.1:8000` and `/.well-known` to `127.0.0.1:8888`, and keeps the docs' HSTS header and 2 MB body limit. It also covers `*.domain`, and uses [post-quantum TLS](#post-quantum-tls) rather than the docs' protocol list.

### Upload size

`client_max_body_size` stays at the 2 MB in the Peergos docs, and that does **not** limit file size. Peergos never sends a request body larger than 2 MiB:

- Files are split into encrypted blocks of at most 1 MiB, because the bitswap protocol caps messages at 2 MiB.
- Blocks are uploaded in groups no bigger than one block.
- A bulk commit is capped at 2 MiB. The Peergos source describes `ContentAddressedStorage.MAX_BULK_COMMIT_SIZE` as what a server in front of a proxy will accept.

A file of any size therefore uploads as many small requests. A larger limit would add nothing for Peergos, and would only let clients send bigger bodies for nginx to buffer. In testing, a 2 MiB request passed through and one byte more got `413`.

### Post-quantum TLS

The nginx site uses **hybrid post-quantum key exchange**: ML-KEM (FIPS 203) combined with classical elliptic-curve Diffie-Hellman, so the connection is safe if either one holds. This protects recorded traffic against "harvest now, decrypt later". It needs OpenSSL 3.5 or later, which Ubuntu 26.04 ships, and nginx 1.28. Choose the mode with `TLS_PQ_MODE` (or in `configure.sh`), then re-run `setup-nginx.sh`:

| | `hybrid-only` (default) | `prefer-hybrid` |
|---|---|---|
| Protocols | TLS 1.3 only | TLS 1.2 and 1.3 |
| Key exchange | `X25519MLKEM768`, `SecP256r1MLKEM768`, `SecP384r1MLKEM1024` | the same hybrids first, then `X25519`, P-256, P-384 |
| Classical fallback | **none**. Clients without hybrid support are refused | yes, for clients that cannot do hybrid |
| Pure ML-KEM (not hybrid) | refused | refused |
| A capable client that sends a classical key share first | upgraded to hybrid | upgraded to hybrid (the classical groups sit after a `/`, so OpenSSL never quietly downgrades) |
| TLS 1.3 cipher suites | AES-256-GCM, ChaCha20-Poly1305 | AES-256-GCM, ChaCha20-Poly1305 |

```mermaid
flowchart TD
    c(["client hello"]) --> v{"TLS 1.3?"}
    v -->|"no (TLS 1.2)"| m1{"mode"}
    m1 -->|hybrid-only| r1(["refused"])
    m1 -->|prefer-hybrid| cl(["classical ECDHE"])
    v -->|yes| h{"client supports a<br/>hybrid ML-KEM group?"}
    h -->|yes| hy(["hybrid key exchange<br/>X25519MLKEM768"])
    h -->|no| m2{"mode"}
    m2 -->|hybrid-only| r2(["refused"])
    m2 -->|prefer-hybrid| cl
```

The TLS 1.3 cipher suites are actually restricted with `ssl_conf_command Ciphersuites`. The Peergos docs exclude AES-128-GCM in `ssl_ciphers`, which OpenSSL only applies to TLS 1.2 and below — so that exclusion never took effect for TLS 1.3. The template fixes this.

**Who can connect in `hybrid-only` mode.** Current Chrome, Edge, Firefox and Safari support `X25519MLKEM768`, as do `curl` and `openssl` built on OpenSSL 3.5 (stock Ubuntu 26.04 `curl` negotiated it in testing). Older browsers, older command-line tools, and many uptime monitors and scanners will get a handshake failure. In Java, hybrid TLS arrived in JDK 27; older JDKs only get it through later updates. If something you rely on cannot connect, switch to `prefer-hybrid`. Peergos's own P2P traffic on port 4001 does not go through nginx, so this setting does not affect it.

**What "post-quantum" covers here.** The key exchange is post-quantum hybrid, which is what protects your traffic's confidentiality. The **certificate is still classical** (ECDSA or RSA), because publicly trusted post-quantum certificates do not exist yet. That is the accepted position for now: a forged classical signature only helps an attacker with a quantum computer at connection time, whereas weak key exchange can be exploited years later from a recording.

If nginx runs with an OpenSSL older than 3.5 (Ubuntu 24.04 has 3.0), `hybrid-only` refuses to write the config and nothing changes. `prefer-hybrid` falls back to classical-only and warns that there is no post-quantum protection.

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

## A dedicated data disk

If the host has a spare disk, you can give it to Peergos so its data lives apart from the operating system. This is optional, and it can be undone at any time.

### Finding spare disks

```bash
sudo /opt/peergos-manager/scripts/setup-data-disk.sh --list
```

This only reads. It lists every disk and either marks it **SPARE** or says why it is not:

```
  #   DEVICE              SIZE  MODEL / SERIAL / BUS                   STATUS
  1   /dev/sdb           2.0TB  WDC WD20EFRX 1234ABCD sata             SPARE
  -   /dev/sda           240GB  Samsung SSD 870 5678EFGH sata          not spare: has 3 partition(s)
  -   /dev/sdc           1.0TB  ST1000DM003 9999 usb                   not spare: removable (see --allow-removable)
```

Because attaching a disk **erases it**, a disk is only offered when it looks completely unused:

- no partitions and no partition table;
- no filesystem, RAID, LVM or other signature (checked with `wipefs`);
- not mounted and not used as swap;
- not held by another device, such as LVM or md RAID;
- not read-only and at least 1 GiB;
- not removable, unless you pass `--allow-removable`.

A disk you have used before will be refused. If you are certain it holds nothing you need, clear it yourself with `sudo wipefs -a /dev/sdX`. The script never does that for you.

### Attaching a disk

```bash
sudo setup-data-disk.sh --dry-run    # choose a disk and see the plan, without changing anything
sudo setup-data-disk.sh              # choose a disk, then type its name (for example sdb) to confirm
```

You pick a number from the list, check the summary, and confirm by **typing the disk's name**. A simple "y" is not enough for something that erases a disk. For automation, use `--device /dev/disk/by-id/... --confirm sdb`. The confirmation name must match the disk, or nothing happens.

```mermaid
flowchart TD
    a(["setup-data-disk.sh"]) --> already{"already<br/>attached?"}
    already -->|yes| noop(["nothing to do"])
    already -->|no| pick["list disks, choose a SPARE one"]
    pick --> confirm{"disk name<br/>typed exactly?"}
    confirm -->|no| none(["nothing changed"])
    confirm -->|yes| fmt["GPT + one partition<br/>ext4 labelled peergos-data"]
    fmt --> stop["stop Peergos"] --> copy["copy the data to the new disk<br/>and verify the copy"]
    copy --> keep["keep the old directory as<br/>/var/lib/peergos.pre-disk-TIMESTAMP"]
    keep --> mp["create an immutable empty mount point"]
    mp --> fstab["add an fstab entry by UUID (nofail)"]
    fstab --> mount["mount the disk"]
    mount --> guard["systemd drop-in:<br/>RequiresMountsFor=/var/lib/peergos"]
    guard --> start(["start Peergos"])
    copy -. "any failure" .-> rb["undo every step<br/>original data back in place"]
    fstab -. "any failure" .-> rb
    mount -. "any failure" .-> rb
    guard -. "any failure" .-> rb
```

The safety nets are designed so a disk problem cannot quietly cost you data:

- **Verified copy.** Peergos is stopped, the data is copied with `rsync` (permissions, ownership, ACLs, extended attributes and hard links preserved), and a second pass confirms nothing differs. Add `--checksum` to compare file contents as well, which is slower.
- **Old data kept.** The original directory stays on the system disk as `/var/lib/peergos.pre-disk-TIMESTAMP`. Delete it yourself once you are happy.
- **Boot never hangs.** The fstab entry uses the filesystem UUID with `nofail` and a 30-second timeout, so a missing or failed disk cannot stop the host booting.
- **Peergos never starts on the bare directory.** If the disk is missing, Peergos could otherwise start on the empty directory underneath and write a fresh, empty node to the system disk. Two guards stop that: a systemd drop-in with `RequiresMountsFor=`, so the service refuses to start without the mount, and the bare mount point is made immutable, so nothing can write into it.
- **Full rollback.** A failure at any step before the end undoes everything: the drop-in, the mount, the fstab entry (restored from a backup), and the original directory. Peergos is then restarted. The disk is left formatted but unused, and the message tells you how to wipe it if you want to try again.
- **The fstab entry is checked first.** It is verified with `findmnt --verify` before it is written.
- **Safe to re-run.** Running it again once attached reports "already attached". It refuses to touch a mount point or fstab entry for the data directory that it did not create.

### Growing the disk

After you expand the underlying block device in your hypervisor or storage system, one command grows the partition, the optional LUKS container, and the ext4 filesystem to fill the new space. Peergos keeps running throughout — ext4 online resize is safe on a mounted filesystem.

```bash
# If the OS has not yet seen the new disk size:
echo 1 | sudo tee /sys/class/block/sdb/device/rescan

# Preview what would happen:
sudo setup-data-disk.sh --grow --dry-run

# Do it (Peergos keeps running):
sudo setup-data-disk.sh --grow
```

The command checks that unallocated space actually exists before doing anything, and tells you clearly if the OS has not yet picked up the new size.

### Optional LUKS encryption

When it creates the disk, the script can encrypt it with LUKS2. It asks interactively; for unattended runs, use `--encrypt` or `--no-encrypt`.

```bash
sudo setup-data-disk.sh --encrypt
```

How it works:

- A random 4 KiB key file is created at `/etc/cryptsetup-keys.d/peergos-data.key` on the **OS disk**, readable only by root (mode `0400`).
- The partition becomes a LUKS2 container unlocked by that key, with the ext4 filesystem inside it.
- An `/etc/crypttab` entry (with `nofail`) unlocks it automatically at boot, before the fstab mount. On Ubuntu this needs the `systemd-cryptsetup` package, which is installed for you if it is missing.

```mermaid
flowchart TD
    q{"encrypt?"} -->|no| plain["ext4 straight on the partition"]
    q -->|yes| ks{"is the key store<br/>on an encrypted disk?"}
    ks -->|"yes (LUKS found under it)"| ok["carry on"]
    ks -->|"no, or cannot tell"| warn["explain what is and is not protected"]
    warn --> accept{"accept?<br/>(--allow-unencrypted-keystore)"}
    accept -->|no| stop(["nothing changed"])
    accept -->|yes| ok
    ok --> rec{"recovery<br/>passphrase?"}
    rec --> luks["key file + LUKS2 container<br/>+ recovery key slot, tested<br/>+ header backup"]
    luks --> tab["crypttab entry (nofail)"] --> ext4["ext4 inside the container"]
```

#### Is the OS disk encrypted?

Storing the key next to the disk it unlocks only helps if the key is protected too. So before it creates anything, the script works out which block device holds `/etc/cryptsetup-keys.d`, and walks that device's parents with `lsblk -s` looking for a LUKS layer. That detects LUKS directly under the root filesystem as well as LUKS under LVM, RAID or partitions. It reports one of three answers:

| Answer | What happens |
|---|---|
| The key store is on a LUKS-encrypted disk | It carries on. Someone with the powered-off machine cannot read the key |
| The key store is **not** encrypted | A warning explains the limits, and you must explicitly agree. Unattended runs need `--allow-unencrypted-keystore` |
| It cannot tell (for example ZFS native encryption, or a filesystem not on a block device) | Treated as not encrypted |

`--list` and `--dry-run` show this answer without changing anything.

Encryption with an unencrypted OS disk is **not** pointless, but it protects much less:

- **What it still protects:** the data disk **on its own** is unreadable. That helps if the disk is pulled out, stolen without the OS disk, returned under warranty or thrown away.
- **What it does not protect:** anyone who has the whole machine, or just its OS disk, can read the key and unlock the data.
- **What Peergos already protects:** Peergos encrypts file contents before they reach your server. LUKS mainly adds protection for what the server stores itself, such as its config, databases and keys.

For protection against theft of the whole machine, encrypt the OS disk as well (Ubuntu offers this at install time).

#### Do not lose the key

With the key only on the OS disk, a failed or reinstalled OS disk would leave the data disk locked for good. So:

- **Recovery passphrase.** You are offered one by default, and it is strongly recommended. It goes in a second LUKS key slot and is tested before the script carries on. Use `--recovery-passphrase-file FILE` for unattended runs. Keep it somewhere safe away from the machine.
- **Header backup.** The LUKS header is backed up to `/var/lib/peergos-manager/backups/luks-header-UUID.img`. A damaged header otherwise makes the disk unreadable, even with the right key.
- **Off-machine copies.** Copy the key file and the header backup off the machine as well. The script reminds you.
- **Keys are never deleted.** If an attach fails, or when you detach, the key file is moved to `/var/lib/peergos-manager/backups/keys/` rather than removed, because it may be the only way to read that disk. An existing key file is never overwritten.

### Checking on it

```bash
sudo setup-data-disk.sh --status
```

This shows the disk, its free space, whether the start guard is in place, and whether the pre-disk copy is still on the system disk. For an encrypted disk it also shows the LUKS UUID, the key file (warning if it is missing), where the key is stored and whether that is encrypted, whether a recovery passphrase exists, and where the header backup is. `status.sh` also shows a one-line summary, and says clearly if the disk is recorded but **not mounted**, which is the state where Peergos will refuse to start.

### Moving the data back

```bash
sudo setup-data-disk.sh --detach
```

```mermaid
flowchart LR
    s(["--detach"]) --> stop["stop Peergos"] --> copy["copy the data back to the<br/>system disk and verify"]
    copy --> um["unmount, remove the fstab entry<br/>and the start guard"]
    um --> swap["put the copy in place<br/>at /var/lib/peergos"]
    swap --> start(["start Peergos"])
    copy -. "any failure" .-> rb["remount the disk, restore fstab<br/>and the guard, discard the partial copy"]
    um -. "any failure" .-> rb
```

Detaching first checks the system disk has room. For an encrypted disk it also locks the container, removes the crypttab entry (removing `/etc/crypttab` entirely if the attach had created it), and moves the key to `backups/keys/`. If detaching fails part-way, the container is unlocked and mounted again. The data disk itself is **never wiped**; it keeps a copy of your data. Use it as a fresh data disk again by wiping it with `wipefs -a` and attaching it. Running `--detach` when no disk is attached does nothing.

### Things to know

- Only one data disk is supported, formatted as ext4 (optionally inside LUKS2), and mounted directly at `PEERGOS_PATH`.
- Creating the LUKS container takes up to a minute, because LUKS2 deliberately makes key derivation slow to resist guessing.
- `uninstall.sh` leaves the data disk mounted, so your data stays put. Run `--detach` first if you want the disk released.
- A separate disk is not a backup. It protects the operating system from a full data disk, and makes the data easy to move, but a failing disk still loses data. Keep proper backups.

## Hooks

Drop executable scripts into `/etc/peergos-manager/hooks.d/<hook-name>/` to extend peergos-manager without modifying its core scripts. `install.sh` creates the directories; it never removes or overwrites scripts you place there.

| Hook directory | Fires | Extra environment variables |
|---|---|---|
| `post-install/` | After `install.sh` completes | — |
| `pre-update/` | After the service is stopped, before the jar is switched | `FROM_VERSION`, `TO_VERSION` |
| `post-update/` | After the new version passes its health check | `FROM_VERSION`, `TO_VERSION` |
| `on-rollback/` | After an automatic rollback due to a failed health check | `FROM_VERSION`, `ROLLED_BACK_TO` |
| `extra-status-checks/` | During `status.sh`, after the built-in checks | — |
| `pre-uninstall/` | Before `uninstall.sh` stops the service | — |

Every hook receives the full config as environment variables (`SERVICE_NAME`, `PEERGOS_PATH`, `INSTALL_DIR`, `MANAGER_DIR`, `STATE_DIR`, `PUBLIC_DOMAIN`, `PEERGOS_MANAGER_CONF`, `HOOK_NAME`). A failing hook is logged but never aborts the caller.

### extra-status-checks

Hooks in this directory can contribute warnings to the status report and to the daily health email. Any output line starting with `[warn] ` is treated as a warning. Any other output is printed under a "Custom checks" section.

Example — check a custom backup job:

```bash
#!/usr/bin/env bash
stamp=/var/lib/my-backup/last-success
if [[ ! -f $stamp ]]; then
    echo "[warn] backup has never run"
elif (( $(date +%s) - $(date -r "$stamp" +%s) > 86400 )); then
    echo "[warn] backup last succeeded more than 24 hours ago"
else
    echo "[ ok ] backup ran $(date -r "$stamp" '+%F %T')"
fi
```

Save it to `/etc/peergos-manager/hooks.d/extra-status-checks/backup-check.sh` and `chmod +x` it. It will run during every `status.sh` call and its warnings will be included in the daily health email.

The `hooks.d/` directory in this repository contains `.gitkeep` files and a `README.md` with more detail.


## Day-to-day commands

The scripts live in `/opt/peergos-manager/scripts/`.

| Task | Command |
|---|---|
| Full health report | `sudo status.sh` |
| Health report, email if warnings | `sudo status.sh --email` |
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
| Check requirements | `sudo check-requirements.sh` |
| Install missing requirements | `sudo check-requirements.sh --install` |
| Check and interactively fix firewall rules | `sudo check-requirements.sh --fix-firewall` |
| Check firewall without prompting | `sudo check-requirements.sh --skip-firewall` |
| List disks and find spare ones | `sudo setup-data-disk.sh --list` |
| Move the data onto a spare disk | `sudo setup-data-disk.sh` |
| ...encrypted with LUKS | `sudo setup-data-disk.sh --encrypt` |
| Data disk state | `sudo setup-data-disk.sh --status` |
| Grow the data disk after expanding the underlying storage | `sudo setup-data-disk.sh --grow` |
| Move the data back to the system disk | `sudo setup-data-disk.sh --detach` |
| Restart Peergos | `sudo systemctl restart peergos` |
| Create an administrator account | `sudo create-admin.sh` |
| When is the next update check? | `systemctl list-timers peergos-update-check.timer` |
| When is the next health check? | `systemctl list-timers peergos-status-check.timer` |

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
| `TLS_PQ_MODE` | `hybrid-only` | `hybrid-only` or `prefer-hybrid`; see [Post-quantum TLS](#post-quantum-tls) |

### Releases and updates

| Setting | Default | Meaning |
|---|---|---|
| `GITHUB_REPO` | `Peergos/web-ui` | Source of releases |
| `GITHUB_TOKEN` | empty | Optional, only if you hit GitHub's anonymous rate limit |
| `KEEP_VERSIONS` | `3` | Jars and data backups kept. Minimum 2 |
| `HEALTH_WAIT` | `60` | Seconds the service must stay up after a change |
| `BACKUP_MAX_MB` | `200` | Size limit for files in the pre-update data backup |
| `CHECK_SCHEDULE` | `*-*-* 08:00:00` | systemd `OnCalendar` time for both the update-check and status-check timers |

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
| `hybrid-only` TLS on an OpenSSL without ML-KEM | Refused before writing anything; the existing site keeps working |
| Invalid value given to `configure.sh` | Previous config restored automatically |
| nginx rejects a new config | Previous site restored, nginx not reloaded |
| Someone else's nginx site at the same path | Left alone unless `--force` |
| `PUBLIC_DOMAIN` set but Peergos running without `-public-domain` | `install.sh` detects this via `/proc/<pid>/cmdline` and restarts the service |
| iptables catch-all ACCEPT rule | Detected and reported; never removed automatically (could lock out SSH) |
| Port open only to specific source IPs | Reported as source-restricted, not as open |
| SMTP server unreachable | Detected at install time and in the daily health check via TCP connect |
| Choosing a disk that is in use | Only completely blank disks are offered; attaching needs the disk name typed exactly |
| Data disk missing at boot | `nofail` lets the host boot; `RequiresMountsFor=` and an immutable mount point stop Peergos starting on the bare directory |
| Attaching or detaching fails part-way | Every step is undone and the original data is back in place |
| Encryption key would sit on an unencrypted OS disk | Warned, with what is and is not protected; needs explicit agreement |
| OS disk lost, holding the only key | Recovery passphrase (tested), LUKS header backup, and a reminder to copy both off the machine |
| A key file that may still be needed | Never deleted or overwritten; set aside in `backups/keys/` |
| apt busy with unattended-upgrades | Installs wait up to 5 minutes for the lock rather than failing |
| Placeholder `you@example.com` left in the config | Treated as "email not configured"; nothing is sent to it |
| GitHub unreachable for days | One email saying the checker is failing |
| Health warnings but SMTP unreachable | `status.sh --email` skips sending rather than failing silently |
| `install.sh` run again | Config never overwritten; files replaced only if different, with backups; a running service is not restarted |
| `update.sh`, `setup-nginx.sh`, `configure.sh`, `uninstall.sh` run again | No-op if already in the requested state |

Replaced scripts, unit files, nginx sites and configs are kept under `/var/lib/peergos-manager/backups/`. The last 5 script copies and the last 10 of each file are retained.

## Uninstalling

```bash
sudo /opt/peergos-manager/scripts/uninstall.sh --dry-run    # see what would happen
sudo /opt/peergos-manager/scripts/uninstall.sh              # remove the service, timers and scripts
```

By default this keeps your data, jars, config, state, nginx site and system user, so running `install.sh` again brings everything back as it was. A data disk stays mounted too; run `setup-data-disk.sh --detach` first if you want it released.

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
        rh["hooks.d/"]
    end
    subgraph sys["Installed on the host"]
        ic["/etc/peergos-manager/peergos-manager.conf"]
        ih["/etc/peergos-manager/hooks.d/"]
        is["/opt/peergos-manager/"]
        iu["/etc/systemd/system/peergos*.{service,timer}"]
        in["/etc/nginx/sites-available/peergos.conf<br/>+ link in sites-enabled"]
        ij["/opt/peergos/<br/>Peergos.jar → Peergos-x.y.z.jar"]
        id[("/var/lib/peergos/<br/>Peergos data")]
        ist[("/var/lib/peergos-manager/<br/>state, lock, backups")]
    end
    rc -->|"copied once, never overwritten"| ic
    rh -->|"directories created, hooks never overwritten"| ih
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
/etc/peergos-manager/
    peergos-manager.conf            the config file
    hooks.d/                        hook scripts (post-install, pre-update, post-update,
                                    on-rollback, extra-status-checks, pre-uninstall)
```

### Scripts

| Script | Purpose |
|---|---|
| `install.sh` | Idempotent installer. Runs the wizard on first use. Restarts Peergos if PUBLIC_DOMAIN was just set |
| `configure.sh` | Setup wizard, `--set KEY=VALUE` and `--show` |
| `setup-nginx.sh` | Create, refresh or remove the nginx site |
| `setup-data-disk.sh` | Find spare disks; move the data onto one, grow it, or move it back |
| `check-requirements.sh` | Report on, and optionally install, prerequisites. `--fix-firewall` to fix iptables rules interactively |
| `check-updates.sh` | Read-only release check; emails once per new version |
| `update.sh` | Update, downgrade or roll back |
| `status.sh` | Comprehensive health report. `--email` sends warnings |
| `create-admin.sh` | Create a new administrator account: generate a signup token, create the account via the Peergos shell, add `-admin-usernames` to the config and restart |
| `send-test-email.sh` | Send a test message |
| `uninstall.sh` | Reverse `install.sh`, non-destructively by default |
| `run-peergos.sh` | Service entry point, called by systemd |
| `lib/common.sh` | Shared code: config, validation, GitHub, email, SMTP reachability, hooks, locking, safe file writes |

### systemd units

| Unit | Purpose |
|---|---|
| `peergos.service` | Runs Peergos as the `peergos` user and restarts it on failure. Hardened with `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict` and `ProtectHome`; it can write only to `/var/lib/peergos` |
| `peergos-update-check.service` | One-shot job that runs `check-updates.sh` |
| `peergos-update-check.timer` | Runs the update check on `CHECK_SCHEDULE`. `Persistent=true` catches up after downtime |
| `peergos-status-check.service` | One-shot job that runs `status.sh --email` |
| `peergos-status-check.timer` | Runs the health check on `CHECK_SCHEDULE` with a separate 10-minute random delay. `Persistent=true` catches up after downtime |

## Troubleshooting

**The service will not start.** Run `journalctl -u peergos -e`. The wrapper logs a clear message if the jar or a new enough Java is missing. Run `check-requirements.sh` to confirm.

**Ubuntu has no `openjdk-25-jre-headless`.** Check with `apt-cache policy openjdk-25-jre-headless`. If your release does not have it, install [Eclipse Temurin 25](https://adoptium.net) and run `sudo configure.sh --set JAVA_BIN=/path/to/java`.

**Peergos cannot write somewhere.** The service may only write to `/var/lib/peergos` and a private `/tmp`. Add any other path to `ReadWritePaths=` in `systemd/peergos.service`, re-run `install.sh`, then restart.

**No signup link in the logs.** It is only generated on the very first run, while `/var/lib/peergos/config` does not exist. Keep `-log-to-console true` in `PEERGOS_ARGS` so it reaches the journal.

**Not reachable from outside.** Check that TCP and UDP 4001 are open on the router and in ufw, and that the host has a public address. Run `sudo check-requirements.sh --fix-firewall` to check and fix iptables rules. Some cloud hosts need the public IP added to the interface; see the [Peergos documentation](https://book.peergos.org/features/self.html).

**Firewall check shows "source-restricted".** A port is only open to specific IPs. For Peergos P2P (4001) and nginx (80/443) you need rules open to all sources. Run `sudo check-requirements.sh --fix-firewall` to add them.

**Firewall check shows "unconditional ACCEPT rule".** Your INPUT chain has a catch-all rule that makes the DROP policy irrelevant. Inspect it with `iptables -L INPUT -n --line-numbers` and remove the offending rule with `iptables -D INPUT <line-number>`. This is never done automatically because it may be the only thing letting SSH in.

**No emails.**
1. `sudo send-test-email.sh` proves delivery. Errors from the SMTP server are printed.
2. `sudo configure.sh --show` checks the settings.
3. `sudo check-requirements.sh` checks SMTP reachability with a TCP connect.
4. `systemctl list-timers peergos-update-check.timer` confirms the timer is scheduled.
5. `journalctl -u peergos-update-check.service` shows check errors.
6. Each version is announced only once. Use `--force-notify` to resend.

**SMTP "sender address rejected".** Leave `MAIL_FROM` empty, so it follows `SMTP_USER`, or set it to an address your provider lets you send from.

**SMTP reachability check fails but telnet works.** The check uses bash `/dev/tcp` for a raw TCP connect. If it fails but `telnet host port` succeeds, check that the hostname in `SMTP_URL` resolves correctly: `getent hosts smtp.example.org`.

**nginx says "not created by peergos-manager".** You already have a site at `/etc/nginx/sites-available/peergos.conf`. Move it aside, or use `--force` to replace it (it is backed up first).

**Browser shows "TLS certificate not installed yet".** That is the placeholder. Obtain the certificate, then run `setup-nginx.sh` again.

**Apps such as the PDF viewer do not load.** The certificate or DNS does not cover `*.domain`. `setup-nginx.sh` warns about the certificate. Check DNS with `getent hosts anything.peergos.example.org`.

**Peergos started without `-public-domain`.** Re-run `install.sh` — it checks the live process cmdline and restarts Peergos automatically if the flag is missing.

**`--grow` says "partition already fills the disk".** The OS has not yet seen the new disk size. Trigger a rescan: `echo 1 | sudo tee /sys/class/block/sdb/device/rescan`, then try again.

**"Another peergos-manager task is running".** Another update, check or configuration change holds the lock. Wait for it to finish. The lock is released automatically when a process exits, so a stale lock file cannot cause this.

## Testing status and known limitations

What has been verified:

- **On Ubuntu 26.04 in a sandbox:**
  - **`update.sh`:** update, downgrade, `--rollback`, `--dry-run` and repeat runs. Also health-check rollback, restart after `SIGTERM` mid-update, the data backup and config validation.
  - **`setup-nginx.sh`:** tested against **real nginx 1.28 `nginx -t`** with generated certificates. Covered: the placeholder, switching to HTTPS once a certificate appears, the no-op re-run, the wildcard warning, and rejection of a mismatched key with byte-for-byte restore. Also protection of foreign files, and remove followed by a second remove.
  - **Post-quantum TLS and upload size:** tested by running **real nginx 1.28 with OpenSSL 3.5.5**, configured by `setup-nginx.sh`, and doing real handshakes with `openssl s_client` and `curl`.
    - `hybrid-only`: accepted `X25519MLKEM768` and `SecP256r1MLKEM768`, and upgraded a client that sent a classical key share first. Refused classical-only clients, pure ML-KEM, TLS 1.2 and AES-128-GCM.
    - `prefer-hybrid`: gave hybrid to capable clients (no silent downgrade) and classical to the rest.
    - Old OpenSSL: refused or warned, as described above.
    - Upload size: a 2 MiB body passed through to the upstream, and 2 MiB plus one byte got `413`.
  - **`configure.sh`:** the wizard on a real terminal, `--set` with awkward password characters, `--show` masking, refusal of unknown keys, and restore after invalid input.
  - **`setup-data-disk.sh`:** tested with **real loop-device disks**, real `sfdisk`, `mkfs.ext4`, `mount`, `rsync` and `chattr`, against a sandbox fstab. Covered: discovery, attach, detach, rollback on injected failures, LUKS encryption end-to-end.
  - **Other scripts:** the Peergos command line built by `run-peergos.sh`, and `uninstall.sh` including its dry run and repeat runs.
- **Against live GitHub:** the release lookup, the real jar download and the checksum check.

What has **not** been run on a real host:

- `install.sh` end to end (the PUBLIC_DOMAIN restart detection is new and untested under real systemd);
- the systemd units under a real systemd;
- `apt` installs;
- an actual nginx reload;
- a data disk across a real reboot, including `RequiresMountsFor=` holding Peergos back when the disk is missing, and systemd unlocking an encrypted disk from `/etc/crypttab`;
- `--grow` on a real disk (the logic is straightforward but untested end-to-end);
- delivery of email by either method;
- Peergos itself starting behind nginx.

Known limitations:

- The pre-update data backup is heuristic. See [Rolling back and backups](#rolling-back-and-backups).
- Certificates are not obtained or renewed for you.
- Nothing emails you if the Peergos service itself goes down between health checks. A systemd `OnFailure=` unit or an `extra-status-checks` hook could add that.
- Arguments in `PEERGOS_ARGS` are split on spaces. Put values containing spaces in `/var/lib/peergos/config` instead.
- Proxy ports 8000 and 8888 are taken from the Peergos documentation's nginx example rather than read from Peergos.
- Automatic package installation needs `apt`. On other distributions, install the requirements yourself.
