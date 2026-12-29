# Email

No mail package is required. `curl` speaks SMTP directly, so there is no dependency on `mailutils`, `mailx` or Postfix.

## How mail is sent

```mermaid
flowchart TD
    send["send_mail"] --> configured{"real MAIL_TO set?<br/>(not empty, not example.com)"}
    configured -->|no| skip["log and skip"]
    configured -->|yes| method{"MAIL_METHOD"}
    method -->|smtp| curl["curl --ssl-reqd to SMTP_URL"]
    method -->|sendmail| sm["sendmail -t"]
    method -->|auto| has{"SMTP_URL set?"}
    has -->|yes| curl
    has -->|no| sm
```

| Method | How it works | When to use |
|---|---|---|
| `smtp` | `curl` connects to your SMTP server. TLS is always required | Recommended. Works with Gmail, Fastmail, Proton Bridge, your ISP |
| `sendmail` | Hands the message to a local `sendmail` command | If the host already relays mail (Postfix, `msmtp-mta`, Exim) |
| `auto` (default) | Uses `smtp` when `SMTP_URL` is set, otherwise `sendmail` | Good default |

## SMTP setup

```bash
MAIL_TO="me@example.org"
MAIL_METHOD="smtp"
SMTP_URL="smtps://smtp.example.org:465"   # implicit TLS on 465
# or: smtp://smtp.example.org:587          # STARTTLS on 587
SMTP_USER="me@example.org"
SMTP_PASSWORD="an-app-specific-password"
# MAIL_FROM left empty = SMTP_USER (most providers require this)
```

Use an app-specific password where your provider offers one. Set values with the wizard or directly:

```bash
sudo /opt/peergos-manager/scripts/configure.sh
# or:
sudo configure.sh --set SMTP_URL=smtps://smtp.example.org:465
sudo configure.sh --set SMTP_USER=me@example.org
sudo configure.sh --set SMTP_PASSWORD=my-app-password
```

Then test:

```bash
sudo /opt/peergos-manager/scripts/send-test-email.sh
```

## SMTP reachability check

At install time and in the daily health check, a TCP connect is made to the SMTP host and port. No authentication is attempted — this just confirms the network path is open. If it fails, you will see:

```
[warn] cannot reach SMTP server at smtps://smtp.example.org:465 (TCP connect failed)
```

Check the hostname resolves: `getent hosts smtp.example.org`

## When you get emailed

- A new Peergos release is available (once per version, with release notes and the update command)
- An update or rollback completes on a running service
- An update fails its health check and is rolled back automatically
- The update check has failed 3 times in a row (so a broken checker cannot fail silently)
- The daily health check finds warnings — see below

## Daily health check emails

`status.sh --email` runs daily via `peergos-status-check.timer`. It only sends when warnings are found, and only after confirming the SMTP server is reachable first — a network outage does not cause a silent failure.

```mermaid
flowchart TD
    run["status.sh --email"] --> check["run all health checks"]
    check --> warnings{"any warnings?"}
    warnings -->|no| done(["nothing sent"])
    warnings -->|yes| smtp{"SMTP reachable?"}
    smtp -->|no| skip(["log and skip"])
    smtp -->|yes| send["send warnings list"]
```

Warnings that trigger an email:

| Warning | Cause |
|---|---|
| Service not active | `peergos.service` is not running |
| Update available | A newer version exists on GitHub |
| Data disk not mounted | Attached disk is missing |
| TLS certificate expired or expiring | Less than 14 days remaining |
| Certificate does not cover wildcard | `*.domain` not in the cert |
| nginx not running | `PUBLIC_DOMAIN` is set but nginx is down |
| Peergos not responding on proxy port | nginx is up but Peergos is not |
| iptables catch-all ACCEPT rule | DROP policy is bypassed |
| SMTP unreachable | TCP connect to SMTP host failed |
| Custom hook warnings | Any `[warn]` line from `extra-status-checks/` hooks |

Run the report manually at any time:

```bash
sudo /opt/peergos-manager/scripts/status.sh
sudo /opt/peergos-manager/scripts/status.sh --email
```
