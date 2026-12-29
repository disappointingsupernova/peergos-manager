# Updates and rollback

## Automatic update notices

A `peergos-update-check.timer` runs `check-updates.sh` daily at `CHECK_SCHEDULE` (default 08:00) plus a random delay of up to 30 minutes. If the host was off at that time, the check runs when it next boots (`Persistent=true`).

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
        C->>C: increment consecutive_failures counter
        C-->>M: after 3 failures: "update check is failing"
    else newer than installed, not yet announced
        C->>M: "Update available: x.y.z" with release notes
        C->>C: record x.y.z in last_notified_version
    else up to date or already announced
        C->>C: nothing to do
    end
```

Nothing is ever installed automatically. If sending the email fails, the version is not marked as announced, so the next day's run tries again.

Run the check manually:

```bash
sudo /opt/peergos-manager/scripts/check-updates.sh --no-email    # print result, no email
sudo /opt/peergos-manager/scripts/check-updates.sh --force-notify # re-send the latest notice
```

`check-updates.sh` exits `0` when up to date or notified, and `10` when an update is available with `--no-email`.

## Updating by hand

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
    switch --> startsvc["start service, watch for HEALTH_WAIT seconds"]
    startsvc --> healthy{"still running?"}
    healthy -->|yes| ok(["done — email 'now running x.y.z'"])
    healthy -->|no| rb["restore previous jar and restart"] --> fail(["email 'FAILED, rolled back'"])
```

If the service was stopped before the update, it is left stopped afterwards.

## Rolling back

```bash
sudo update.sh --rollback              # newest cached version older than current
sudo update.sh --version 1.44.0        # any specific version
```

The last `KEEP_VERSIONS` jars (default 3, minimum 2) are cached with their verified checksums, so rolling back needs no network access. A cached jar that no longer matches its checksum is discarded and re-downloaded.

## Data backups

Before every version change, with the service stopped, small regular files at the top level of `PEERGOS_PATH` (below `BACKUP_MAX_MB`, default 200 MB) are copied to:

```
/var/lib/peergos-manager/backups/data-<timestamp>-before-<version>/
```

The last `KEEP_VERSIONS` of these are kept.

This is a **best-effort safety net**, not a backup strategy:

- It does not copy subdirectories or large files — a file-backed blockstore is not included
- Rolling the jar back does not undo data migrations a newer Peergos may have applied; restoring from this backup is how you would do that
- Peergos's exact on-disk layout has not been verified against this heuristic — confirm the files you care about (its `config` file and any databases) are at the top level of `PEERGOS_PATH`

For anything you cannot afford to lose, back up `/var/lib/peergos` properly, or use S3-compatible storage or Postgres with their own backups.

## Hooks

`pre-update`, `post-update` and `on-rollback` hook scripts in `/etc/peergos-manager/hooks.d/` run at the appropriate points. See [Hooks](hooks.md).
