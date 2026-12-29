# Hooks

Drop executable scripts into `/etc/peergos-manager/hooks.d/<hook-name>/` to extend peergos-manager without modifying its core scripts. `install.sh` creates the directories; it never removes or overwrites scripts you place there.

## Hook points

| Directory | Fires | Extra environment variables |
|---|---|---|
| `post-install/` | After `install.sh` completes | — |
| `pre-update/` | After the service is stopped, before the jar is switched | `FROM_VERSION`, `TO_VERSION` |
| `post-update/` | After the new version passes its health check | `FROM_VERSION`, `TO_VERSION` |
| `on-rollback/` | After an automatic rollback due to a failed health check | `FROM_VERSION`, `ROLLED_BACK_TO` |
| `extra-status-checks/` | During `status.sh`, after the built-in checks | — |
| `pre-uninstall/` | Before `uninstall.sh` stops the service | — |

## Environment

Every hook receives the full config as environment variables:

```
PEERGOS_MANAGER_CONF    path to the config file
HOOK_NAME               name of the hook directory being run
SERVICE_NAME            systemd unit name
PEERGOS_PATH            Peergos data directory
INSTALL_DIR             jar directory
MANAGER_DIR             installed scripts directory
STATE_DIR               manager state directory
PUBLIC_DOMAIN           public domain, or empty
```

A failing hook is logged but **never aborts the caller**.

## Adding a hook

Write an executable script directly on the server — no `install.sh` re-run needed:

```bash
cat > /etc/peergos-manager/hooks.d/post-update/notify.sh << 'EOF'
#!/usr/bin/env bash
curl -s -X POST "$SLACK_WEBHOOK" \
  -d "{\"text\":\"Peergos updated to $TO_VERSION on $(hostname)\"}"
EOF
chmod +x /etc/peergos-manager/hooks.d/post-update/notify.sh
```

To add a hook via the repository, drop a script in `hooks.d/<hook-name>/`, commit it, then `git pull && sudo install.sh` on the server. The `hooks.d/` tree in the repo is not copied to the server by `install.sh` — only the directories are created. Hooks you write directly on the server are never overwritten.

## extra-status-checks

Hooks in this directory can contribute warnings to the status report and to the daily health email. Any output line starting with `[warn] ` is treated as a warning and included in the email. Any other output is printed under a "Custom checks" section.

```mermaid
flowchart TD
    status["status.sh"] --> builtin["built-in checks"]
    builtin --> hooks["run extra-status-checks/ hooks"]
    hooks --> parse["parse output line by line"]
    parse --> warn{"starts with<br/>'[warn] '?"}
    warn -->|yes| collect["add to warnings array<br/>(triggers email)"]
    warn -->|no| print["print under Custom checks"]
```

### Example: check a backup job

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

Save to `/etc/peergos-manager/hooks.d/extra-status-checks/backup-check.sh` and `chmod +x` it.

### Example: check disk space on a separate volume

```bash
#!/usr/bin/env bash
avail=$(df -BG --output=avail /mnt/backups | tail -n1 | tr -dG)
if (( avail < 10 )); then
    echo "[warn] backup volume has less than 10 GiB free (${avail}G)"
else
    echo "[ ok ] backup volume: ${avail}G free"
fi
```
