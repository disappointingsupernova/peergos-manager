# Administrator accounts

`create-admin.sh` creates a new Peergos administrator account on a running installation. It generates a signup token, creates the account, wires up `-admin-usernames` in the config, and restarts the service — without ever writing the password to disk.

## Usage

```bash
sudo /opt/peergos-manager/scripts/create-admin.sh
sudo /opt/peergos-manager/scripts/create-admin.sh --username alice
sudo /opt/peergos-manager/scripts/create-admin.sh --dry-run
```

## What it does

```mermaid
flowchart TD
    start(["create-admin.sh"]) --> pre["preflight: JAR present,<br/>service running,<br/>CLI help checked"]
    pre --> input["prompt for username<br/>and password (not echoed)"]
    input --> token["quota token create<br/>(run as PEERGOS_USER)"]
    token --> pipe["write username / password / token<br/>to a named pipe (mkfifo)"]
    pipe --> shell["java -jar Peergos.jar shell useradd<br/>reads from the pipe"]
    shell --> ok{"account created?"}
    ok -->|no| fail(["abort — nothing else changed"])
    ok -->|yes| conf["back up config,<br/>add username to -admin-usernames<br/>in PEERGOS_ARGS"]
    conf --> restart["restart the service"]
    restart --> verify["wait HEALTH_WAIT seconds,<br/>check -admin-usernames in<br/>/proc/pid/cmdline"]
    verify --> done(["done"])
```

1. **Preflight** — verifies the JAR exists, the service is running, and checks the installed version's CLI help for `quota token` and `shell useradd` before attempting anything.

2. **Token** — generates a single-use signup token via `quota token create`, run as `PEERGOS_USER` with `PEERGOS_PATH` set.

3. **Account creation** — drives `java -jar Peergos.jar shell useradd` via a named pipe (`mkfifo`). The username, password and token are fed through stdin only. They never appear in:
   - process arguments (`/proc/<pid>/cmdline`)
   - the systemd journal
   - any file on disk
   - shell history

   The password variable is cleared from memory as soon as the pipe write completes.

4. **Config update** — backs up `peergos-manager.conf` via `set_conf()`, then rewrites `PEERGOS_ARGS` to add `-admin-usernames <username>` (or appends to an existing comma-separated list), preserving all other flags.

5. **Restart and verify** — restarts the service, waits up to `HEALTH_WAIT` seconds, then reads `/proc/<pid>/cmdline` to confirm `-admin-usernames` is live in the running process.

## Multiple administrators

If `-admin-usernames` already exists in `PEERGOS_ARGS`, the new username is appended to the comma-separated list:

```
-admin-usernames alice,bob
```

Running `create-admin.sh` for a username that is already in the list skips the config change.

## Dry run

`--dry-run` shows what would happen without creating the account or changing the config:

```bash
sudo create-admin.sh --username alice --dry-run
```

## Notes

- The Peergos `shell useradd` input format (username / password / password-confirm / token) may vary between versions. Check with `java -jar Peergos.jar shell useradd --help` if the script fails at the account creation step.
- Existing users, storage quotas, encryption keys and stored data are never touched.
- The script requires the service to be running — it cannot create accounts on a stopped server.
