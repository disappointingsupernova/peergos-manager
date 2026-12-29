# nginx and TLS

You only need this if you want to reach the web interface from the internet. You can always connect from another Peergos instance over its own encrypted P2P connections without it.

## What you need first

1. A domain, e.g. `peergos.example.org`
2. DNS **A records for both `peergos.example.org` and `*.peergos.example.org`** — Peergos apps (PDF viewer, editor, calendar) run on subdomains
3. Ports **80 and 443** forwarded to the host (`sudo ufw allow 80,443/tcp`)
4. A TLS certificate covering **both** the domain and the wildcard

## Setting it up

```bash
sudo configure.sh --set PUBLIC_DOMAIN=peergos.example.org
sudo /opt/peergos-manager/scripts/setup-nginx.sh
```

`install.sh` checks the live Peergos process cmdline and restarts it automatically if `-public-domain` is missing. You can also trigger this manually:

```bash
sudo systemctl restart peergos
```

Setting `PUBLIC_DOMAIN` does two things:

- `run-peergos.sh` adds `-public-server true -public-domain peergos.example.org` to the Peergos command line
- `setup-nginx.sh` builds the nginx site, proxying `/` to `127.0.0.1:8000` and `/.well-known` to `127.0.0.1:8888`

## Certificate lifecycle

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

- **No certificate yet:** an HTTP-only placeholder is installed. It serves `/.well-known` (for ACME challenges) and returns a "certificate not installed yet" page for everything else.
- **Certificate present:** full HTTPS site with HTTP→HTTPS redirect, post-quantum TLS and the proxy.
- **Nothing changed:** "Site already up to date. Nothing to do."

Re-run `setup-nginx.sh` whenever certificates change — it reads what is on disk each time.

Certificates are expected at `/etc/letsencrypt/live/<domain>/fullchain.pem` and `privkey.pem`. If yours live elsewhere:

```bash
sudo configure.sh --set NGINX_TLS_CERT=/path/to/fullchain.pem
sudo configure.sh --set NGINX_TLS_KEY=/path/to/privkey.pem
sudo setup-nginx.sh
```

## Getting a wildcard certificate

Let's Encrypt only issues wildcard certificates via a DNS-01 challenge. With Cloudflare:

```bash
sudo apt install certbot python3-certbot-dns-cloudflare
sudo certbot certonly --dns-cloudflare \
  --dns-cloudflare-credentials /root/.cloudflare.ini \
  -d peergos.example.org -d '*.peergos.example.org'
sudo /opt/peergos-manager/scripts/setup-nginx.sh
```

Certbot renews automatically and keeps the same file paths, so nginx only needs a reload after renewal:

```bash
echo 'systemctl reload nginx' | \
  sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
```

## Post-quantum TLS

The nginx site uses **hybrid post-quantum key exchange**: ML-KEM (FIPS 203) combined with classical ECDH. The connection is safe if either algorithm holds. This protects recorded traffic against "harvest now, decrypt later" attacks.

Requires nginx with OpenSSL 3.5+ (Ubuntu 26.04 ships this). Set `TLS_PQ_MODE` in the config or via `configure.sh`, then re-run `setup-nginx.sh`.

```mermaid
flowchart TD
    c(["client hello"]) --> v{"TLS 1.3?"}
    v -->|"no (TLS 1.2)"| m1{"mode"}
    m1 -->|hybrid-only| r1(["refused"])
    m1 -->|prefer-hybrid| cl(["classical ECDHE"])
    v -->|yes| h{"client supports<br/>hybrid ML-KEM?"}
    h -->|yes| hy(["hybrid key exchange<br/>X25519MLKEM768"])
    h -->|no| m2{"mode"}
    m2 -->|hybrid-only| r2(["refused"])
    m2 -->|prefer-hybrid| cl
```

| | `hybrid-only` (default) | `prefer-hybrid` |
|---|---|---|
| Protocols | TLS 1.3 only | TLS 1.2 and 1.3 |
| Key exchange | `X25519MLKEM768`, `SecP256r1MLKEM768`, `SecP384r1MLKEM1024` | same hybrids first, then classical |
| Classical fallback | none — older clients are refused | yes |
| TLS 1.3 ciphers | AES-256-GCM, ChaCha20-Poly1305 | AES-256-GCM, ChaCha20-Poly1305 |

**Who can connect in `hybrid-only` mode:** current Chrome, Edge, Firefox, Safari, and `curl`/`openssl` built on OpenSSL 3.5. Older browsers and many uptime monitors will get a handshake failure — switch to `prefer-hybrid` if that matters.

**What "post-quantum" covers:** the key exchange protects confidentiality. The certificate is still classical (ECDSA/RSA) — publicly trusted post-quantum certificates do not exist yet. A forged classical signature only helps an attacker with a quantum computer at connection time; weak key exchange can be exploited years later from a recording.

If nginx runs with OpenSSL older than 3.5, `hybrid-only` refuses to write the config and nothing changes. `prefer-hybrid` falls back to classical-only with a warning.

## Upload size

`client_max_body_size 2M` does **not** limit file size. Peergos splits files into encrypted blocks of at most 1 MiB and caps bulk commits at 2 MiB (`ContentAddressedStorage.MAX_BULK_COMMIT_SIZE`). Any file size uploads as many small requests. A larger limit would only let clients send bigger bodies for nginx to buffer.

## Safety nets

```mermaid
flowchart TD
    a(["setup-nginx.sh"]) --> own{"existing site file<br/>made by us?"}
    own -->|"no (and no --force)"| refuse(["refuse, change nothing"])
    own -->|yes, or none| render["render the config"]
    render --> same{"identical to<br/>what is installed?"}
    same -->|yes| noop(["nothing to do"])
    same -->|no| save["back up the old file"]
    save --> write["write the site and enable it"]
    write --> test{"nginx -t"}
    test -->|fails| restore(["restore previous file<br/>nginx not reloaded"])
    test -->|passes| reload(["reload nginx"])
```

- New config tested with `nginx -t` before nginx is reloaded; previous site restored if the test fails
- Only a site file carrying this project's marker is ever overwritten or removed (unless `--force`)
- Every replaced file is backed up first
- `--dry-run` prints the rendered config without touching anything
- `--remove` takes the site out and reloads nginx; the nginx package and certificates are left in place

Do not hand-edit the generated site file — changes are overwritten (with a backup) on the next run. Put local tweaks in the templates in `nginx/` and re-run `install.sh`, then `setup-nginx.sh`.
