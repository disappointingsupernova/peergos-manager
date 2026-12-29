# Architecture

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

Releases come from [`Peergos/web-ui`](https://github.com/Peergos/web-ui/releases) on GitHub. Each release includes a `Peergos.jar` asset with a SHA-256 digest, which is verified before the jar is used.

Peergos runs from a symlink `/opt/peergos/Peergos.jar` pointing at a versioned file such as `Peergos-1.45.0.jar`. Changing version is an atomic symlink swap — that is what makes rollback instant and safe.

## Install flow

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
        in["/etc/nginx/sites-available/peergos.conf"]
        ij["/opt/peergos/Peergos.jar → Peergos-x.y.z.jar"]
        id[("/var/lib/peergos/")]
        ist[("/var/lib/peergos-manager/")]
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
    Peergos-<version>.jar           cached jars
    Peergos-<version>.jar.sha256    verified checksum for each jar
    VERSION                         the installed version string

/var/lib/peergos/                   Peergos data directory

/var/lib/peergos-manager/
    last_notified_version           prevents duplicate update emails
    consecutive_failures            counter for the checker alarm
    lock                            prevents concurrent manager tasks
    backups/                        timestamped backups of data, scripts,
                                    units, nginx site and config files

/etc/peergos-manager/
    peergos-manager.conf            the config file (mode 640, root:peergos)
    hooks.d/                        hook scripts
        post-install/
        pre-update/
        post-update/
        on-rollback/
        extra-status-checks/
        pre-uninstall/
```

## Scripts

| Script | Purpose |
|---|---|
| `install.sh` | Idempotent installer. Runs the wizard on first use |
| `configure.sh` | Setup wizard, `--set KEY=VALUE`, `--show` |
| `setup-nginx.sh` | Create, refresh or remove the nginx site |
| `setup-data-disk.sh` | Spare disk management: attach, grow, detach |
| `check-requirements.sh` | Verify prerequisites; `--fix-firewall` for iptables |
| `check-updates.sh` | Read-only release check; emails once per new version |
| `update.sh` | Update, downgrade or roll back |
| `status.sh` | Comprehensive health report; `--email` sends warnings |
| `create-admin.sh` | Create a Peergos administrator account |
| `send-test-email.sh` | Send a test message |
| `uninstall.sh` | Reverse `install.sh`, non-destructively by default |
| `run-peergos.sh` | Service entry point, called by systemd |
| `lib/common.sh` | Shared helpers: config, email, GitHub, hooks, locking |

## systemd units

| Unit | Purpose |
|---|---|
| `peergos.service` | Runs Peergos as the `peergos` user. Hardened: `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict`, `ProtectHome`. Writes only to `/var/lib/peergos` |
| `peergos-update-check.service` | One-shot: runs `check-updates.sh` |
| `peergos-update-check.timer` | Daily at `CHECK_SCHEDULE`. `Persistent=true` catches up after downtime |
| `peergos-status-check.service` | One-shot: runs `status.sh --email` |
| `peergos-status-check.timer` | Daily at `CHECK_SCHEDULE` + 10 min random delay. `Persistent=true` |
