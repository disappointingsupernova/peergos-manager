# Safety nets

Every operation in peergos-manager is designed so that a failure leaves the system in a known, recoverable state.

## Updates

| Situation | What happens |
|---|---|
| Downloaded jar fails its checksum | Update aborts before anything changes |
| Release publishes no digest | Refused; an unverified jar is never installed |
| Cached jar altered or corrupted | Discarded, then downloaded and verified again |
| Not enough disk space | Update aborts before downloading |
| New version crashes on start | Previous jar restored, service restarted, you are emailed |
| Update interrupted (Ctrl-C, kill, error) while the service is stopped | Service started again on the previous jar if the symlink had already been switched |
| Two update tasks at once | A lock (`flock`) makes the second exit cleanly |

## Configuration

| Situation | What happens |
|---|---|
| Typo in a directory setting | Rejected before any `rm` or `mv` runs |
| Invalid value given to `configure.sh` | Previous config restored automatically |
| `install.sh` run again | Config never overwritten; files replaced only if different, with backups; a running service is not restarted |

## nginx

| Situation | What happens |
|---|---|
| `hybrid-only` TLS on an OpenSSL without ML-KEM | Refused before writing anything; the existing site keeps working |
| nginx rejects a new config | Previous site restored exactly; nginx not reloaded |
| Someone else's nginx site at the same path | Left alone unless `--force` |
| `PUBLIC_DOMAIN` set but Peergos running without `-public-domain` | `install.sh` detects this via `/proc/<pid>/cmdline` and restarts the service |

## Firewall

| Situation | What happens |
|---|---|
| iptables catch-all ACCEPT rule | Detected and reported; never removed automatically (could lock out SSH) |
| Port open only to specific source IPs | Reported as source-restricted, not as open |

## Email

| Situation | What happens |
|---|---|
| SMTP server unreachable | Detected at install time and in the daily health check via TCP connect |
| Health warnings but SMTP unreachable | `status.sh --email` skips sending rather than failing silently |
| Placeholder `you@example.com` left in the config | Treated as "email not configured"; nothing is sent to it |
| GitHub unreachable for days | One email after 3 consecutive failures saying the checker is failing |

## Data disk

| Situation | What happens |
|---|---|
| Choosing a disk that is in use | Only completely blank disks are offered; attaching needs the disk name typed exactly |
| Data disk missing at boot | `nofail` lets the host boot; `RequiresMountsFor=` and an immutable mount point stop Peergos starting on the bare directory |
| Attaching fails part-way | Every step is undone; original data is back in place; disk is left formatted but unused |
| Detaching fails part-way | Disk is remounted; fstab and start guard are restored; partial copy is discarded |
| Encryption key would sit on an unencrypted OS disk | Warned with what is and is not protected; needs explicit agreement |
| OS disk lost, holding the only LUKS key | Recovery passphrase (tested before continuing), LUKS header backup, reminder to copy both off the machine |
| A key file that may still be needed | Never deleted or overwritten; moved to `backups/keys/` |

## General

| Situation | What happens |
|---|---|
| apt busy with unattended-upgrades | Installs wait up to 5 minutes for the lock rather than failing |
| `update.sh`, `setup-nginx.sh`, `configure.sh`, `uninstall.sh` run again | No-op if already in the requested state |

## Backups kept

Replaced scripts, unit files, nginx sites and config files are kept under `/var/lib/peergos-manager/backups/`. The last 5 script copies and the last 10 of each file are retained automatically.
