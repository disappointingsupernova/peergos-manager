# peergos-manager hooks

Drop executable scripts into the subdirectories here to extend
peergos-manager without modifying its core scripts.

## How it works

`install.sh` copies this `hooks.d/` tree to `/etc/peergos-manager/hooks.d/`
alongside the config file. Scripts in each subdirectory are run in sorted
order when the named event fires. A failing hook is logged but never aborts
the caller — hooks cannot break the manager.

Each hook receives the full config as environment variables, plus any
event-specific variables listed below.

## Hook points

| Directory | Fires | Extra variables |
|---|---|---|
| `post-install/` | After `install.sh` completes successfully | — |
| `pre-update/` | After the service is stopped, before the jar is switched | `FROM_VERSION`, `TO_VERSION` |
| `post-update/` | After the new version passes its health check | `FROM_VERSION`, `TO_VERSION` |
| `on-rollback/` | After an automatic rollback due to a failed health check | `FROM_VERSION` (the version that failed), `ROLLED_BACK_TO` |
| `extra-status-checks/` | During `status.sh`, after the built-in checks | — |
| `pre-uninstall/` | Before `uninstall.sh` stops the service | — |

## extra-status-checks

Hooks in this directory can contribute warnings to the status report and
to the daily health email. Any output line starting with `[warn] ` is
treated as a warning. Any other output is printed as-is under a
"Custom checks" section.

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

## Variables available to all hooks

```
PEERGOS_MANAGER_CONF   path to the config file
HOOK_NAME              name of the hook directory being run
SERVICE_NAME           systemd unit name (default: peergos)
PEERGOS_PATH           Peergos data directory
INSTALL_DIR            jar directory
MANAGER_DIR            installed scripts directory
STATE_DIR              manager state directory
PUBLIC_DOMAIN          public domain, or empty
```

## Notes

- Scripts must be executable (`chmod +x`).
- Scripts are run as root (the same user as the manager scripts).
- The `hooks.d/` directories in this repository are placeholders and are
  not copied to the server — only the scripts you place inside them are.
- To add a hook on the server directly, write it to
  `/etc/peergos-manager/hooks.d/<hook-name>/your-script.sh` and make it
  executable. It will survive `install.sh` re-runs because `install.sh`
  never overwrites the config directory.
