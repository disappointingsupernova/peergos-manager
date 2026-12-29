# Troubleshooting

## Service problems

**The service will not start.**
Run `journalctl -u peergos -e`. The wrapper logs a clear message if the jar or a suitable Java is missing. Run `check-requirements.sh` to confirm.

**Ubuntu has no `openjdk-25-jre-headless`.**
Check with `apt-cache policy openjdk-25-jre-headless`. If your release does not have it, install [Eclipse Temurin 25](https://adoptium.net) and set the path:
```bash
sudo configure.sh --set JAVA_BIN=/path/to/java
```

**Peergos cannot write somewhere.**
The service may only write to `/var/lib/peergos` and a private `/tmp`. Add any other path to `ReadWritePaths=` in `systemd/peergos.service`, re-run `install.sh`, then restart.

**No signup link in the logs.**
The token is only generated on the very first run, while `/var/lib/peergos/config` does not exist. Keep `-log-to-console true` in `PEERGOS_ARGS` so it reaches the journal.

**Peergos started without `-public-domain`.**
Re-run `install.sh` — it checks the live process cmdline and restarts Peergos automatically if the flag is missing.

## Network and firewall

**Not reachable from outside.**
Check that TCP and UDP 4001 are open on the router and in ufw. Run `sudo check-requirements.sh --fix-firewall` to check and fix iptables rules. Some cloud hosts need the public IP added to the interface; see the [Peergos documentation](https://book.peergos.org/features/self.html).

**Firewall check shows "source-restricted".**
A port is only open to specific IPs. For Peergos P2P (4001) and nginx (80/443) you need rules open to all sources. Run `sudo check-requirements.sh --fix-firewall` to add them.

**Firewall check shows "unconditional ACCEPT rule".**
Your INPUT chain has a catch-all rule that makes the DROP policy irrelevant. Inspect and remove it manually:
```bash
iptables -L INPUT -n --line-numbers
iptables -D INPUT <line-number>
```
This is never done automatically because it may be the only thing letting SSH in.

## Email

**No emails arriving.**
1. `sudo send-test-email.sh` — errors from the SMTP server are printed directly
2. `sudo configure.sh --show` — check the settings
3. `sudo check-requirements.sh` — checks SMTP reachability with a TCP connect
4. `systemctl list-timers peergos-update-check.timer` — confirm the timer is scheduled
5. `journalctl -u peergos-update-check.service` — check for errors
6. Each version is announced only once — use `--force-notify` to resend

**SMTP "sender address rejected".**
Leave `MAIL_FROM` empty so it follows `SMTP_USER`, or set it to an address your provider allows.

**SMTP reachability check fails but telnet works.**
The check uses bash `/dev/tcp`. If it fails but `telnet host port` succeeds, check the hostname resolves:
```bash
getent hosts smtp.example.org
```

## nginx

**nginx says "not created by peergos-manager".**
You already have a site at `/etc/nginx/sites-available/peergos.conf`. Move it aside, or use `--force` to replace it (it is backed up first).

**Browser shows "TLS certificate not installed yet".**
That is the HTTP placeholder. Obtain the certificate, then re-run `setup-nginx.sh`.

**Apps such as the PDF viewer do not load.**
The certificate or DNS does not cover `*.domain`. `setup-nginx.sh` warns about this. Check DNS:
```bash
getent hosts anything.peergos.example.org
```

## Data disk

**`--grow` says "partition already fills the disk".**
The OS has not yet seen the new disk size. Trigger a rescan:
```bash
echo 1 | sudo tee /sys/class/block/sdb/device/rescan
```
Then try again.

## General

**"Another peergos-manager task is running".**
Another update, check or configuration change holds the lock. Wait for it to finish. The lock is released automatically when the process exits — a stale lock file cannot cause this.

---

## Testing status and known limitations

### What has been verified

- **On Ubuntu 26.04 in a sandbox:**
  - `update.sh`: update, downgrade, `--rollback`, `--dry-run`, repeat runs, health-check rollback, restart after `SIGTERM` mid-update, data backup, config validation
  - `setup-nginx.sh`: against real nginx 1.28 with generated certificates — placeholder, HTTPS switch, no-op re-run, wildcard warning, mismatched key rejection with byte-for-byte restore, foreign file protection, remove and second remove
  - Post-quantum TLS: real nginx 1.28 with OpenSSL 3.5.5 — `hybrid-only` accepted hybrids and upgraded classical-first clients, refused classical-only, pure ML-KEM, TLS 1.2 and AES-128-GCM; `prefer-hybrid` gave hybrid to capable clients without silent downgrade
  - Upload size: 2 MiB body passed through; 2 MiB + 1 byte got `413`
  - `configure.sh`: wizard on a real terminal, `--set` with awkward password characters, `--show` masking, unknown key refusal, restore after invalid input
  - `setup-data-disk.sh`: real loop-device disks with `sfdisk`, `mkfs.ext4`, `mount`, `rsync`, `chattr` — discovery, attach, detach, rollback on injected failures, LUKS encryption end-to-end
  - `uninstall.sh`: dry run and repeat runs
- **Against live GitHub:** release lookup, real jar download, checksum verification

### What has not been run on a real host

- `install.sh` end to end (the PUBLIC_DOMAIN restart detection is untested under real systemd)
- The systemd units under a real systemd
- `apt` installs
- An actual nginx reload
- A data disk across a real reboot, including `RequiresMountsFor=` holding Peergos back and systemd unlocking an encrypted disk from `/etc/crypttab`
- `--grow` on a real disk
- Email delivery by either method
- Peergos itself starting behind nginx
- `create-admin.sh` end to end

### Known limitations

- The pre-update data backup is heuristic — see [Updates and rollback](updates.md)
- Certificates are not obtained or renewed automatically
- Nothing emails you if the Peergos service goes down between health checks — a systemd `OnFailure=` unit or an `extra-status-checks` hook could add that
- Arguments in `PEERGOS_ARGS` are split on spaces — put values containing spaces in `/var/lib/peergos/config` instead
- Proxy ports 8000 and 8888 are taken from the Peergos documentation's nginx example rather than read from Peergos
- Automatic package installation requires `apt` — on other distributions, install requirements yourself
