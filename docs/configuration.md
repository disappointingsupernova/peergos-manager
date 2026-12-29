# Configuration

The config lives at `/etc/peergos-manager/peergos-manager.conf`, mode `640`, owned by `root:peergos` (it can hold your SMTP password). It is sourced by Bash. The fully commented template is [`config/peergos-manager.conf.example`](../config/peergos-manager.conf.example).

Settings baked into the systemd units (`PEERGOS_USER`, `SERVICE_NAME`, `PEERGOS_PATH`, `MANAGER_DIR`, `CHECK_SCHEDULE`) take effect after re-running `install.sh`. Everything else is read each time a script runs. Peergos itself picks up changes on its next restart.

## The setup wizard

```bash
sudo /opt/peergos-manager/scripts/configure.sh
```

The wizard asks for the settings that need a human: email recipient, how to send mail, SMTP details, and an optional public domain. Each prompt shows the current value in `[brackets]` — press Enter to keep it, or type `-` to clear it.

For scripts and automation:

```bash
sudo configure.sh --set SMTP_URL=smtps://smtp.example.org:465
sudo configure.sh --set SMTP_USER=me@example.org
sudo configure.sh --show        # print the config with secrets masked
```

Safety nets:

- the previous config is backed up to `STATE_DIR/backups/files/` before the first change
- only the keys you change are touched; comments and other settings are preserved
- values are safely quoted, so passwords with `'`, `$`, `"` or backticks work
- unknown setting names are refused
- if the result fails validation, the previous config is restored automatically

## Settings reference

### Layout

| Setting | Default | Notes |
|---|---|---|
| `PEERGOS_USER` | `peergos` | System user the service runs as |
| `SERVICE_NAME` | `peergos` | systemd unit name |
| `INSTALL_DIR` | `/opt/peergos` | Jar files |
| `MANAGER_DIR` | `/opt/peergos-manager` | Installed scripts |
| `PEERGOS_PATH` | `/var/lib/peergos` | Peergos data directory |
| `STATE_DIR` | `/var/lib/peergos-manager` | Manager state, lock, backups |

All four directory settings are validated on every run: plain absolute paths, not `/`, none inside another. This stops a typo turning a `mv` or `rm` into something destructive.

### Peergos runtime

| Setting | Default | Notes |
|---|---|---|
| `JAVA_BIN` | `java` | Java executable. Set automatically if a suitable Java is found under `/usr/lib/jvm` |
| `JAVA_MIN_VERSION` | `25` | Minimum major version |
| `JAVA_OPTS` | empty | JVM flags, e.g. `-Xmx2g` |
| `PEERGOS_ARGS` | `-log-to-console true` | Extra arguments on every start |
| `PEERGOS_FIRST_RUN_ARGS` | `-generate-token true -quota-upload-limit-seconds 600` | Used only while `PEERGOS_PATH/config` does not exist |

### Public access

| Setting | Default | Notes |
|---|---|---|
| `PUBLIC_DOMAIN` | empty | Your domain. Empty = private server |
| `NGINX_TLS_CERT` | `/etc/letsencrypt/live/<domain>/fullchain.pem` | Certificate chain |
| `NGINX_TLS_KEY` | `/etc/letsencrypt/live/<domain>/privkey.pem` | Private key |
| `PEERGOS_HTTP_PORT` | `8000` | Port nginx proxies the web interface to |
| `PEERGOS_WELLKNOWN_PORT` | `8888` | Port nginx proxies `/.well-known` to |
| `TLS_PQ_MODE` | `hybrid-only` | `hybrid-only` or `prefer-hybrid` — see [nginx and TLS](nginx-tls.md) |

### Releases and updates

| Setting | Default | Notes |
|---|---|---|
| `GITHUB_REPO` | `Peergos/web-ui` | Source of releases |
| `GITHUB_TOKEN` | empty | Only needed if you hit GitHub's anonymous rate limit |
| `KEEP_VERSIONS` | `3` | Jars and data backups to keep. Minimum 2 |
| `HEALTH_WAIT` | `60` | Seconds the service must stay up after a version change |
| `BACKUP_MAX_MB` | `200` | Size limit for files in the pre-update data backup |
| `CHECK_SCHEDULE` | `*-*-* 08:00:00` | systemd `OnCalendar` for both daily timers |

### Email

| Setting | Default | Notes |
|---|---|---|
| `MAIL_TO` | empty | Recipient(s), comma-separated. Email is off while empty |
| `MAIL_FROM` | empty | Defaults to `SMTP_USER` if it is an address, otherwise `peergos-manager@<hostname>` |
| `SUBJECT_PREFIX` | `[peergos]` | Prepended to every subject line |
| `MAIL_METHOD` | `auto` | `auto`, `smtp` or `sendmail` |
| `SMTP_URL` | empty | `smtps://host:465` (implicit TLS) or `smtp://host:587` (STARTTLS) |
| `SMTP_USER` | empty | SMTP login |
| `SMTP_PASSWORD` | empty | SMTP password |

See [Email](email.md) for full setup instructions.
