# Firewall checks and fixes

`check-requirements.sh` inspects both `iptables` and `ip6tables` and reports problems clearly. With `--fix-firewall` it walks through each missing rule one at a time and asks before applying anything.

## What is checked

- An unconditional `ACCEPT` rule in `INPUT` with no source restriction — this overrides the `DROP` policy and makes every port open regardless of what rules follow it
- `INPUT` policy not set to `DROP`
- No open-to-all `ACCEPT` rule for tcp/4001 and udp/4001 (Peergos P2P)
- No open-to-all `ACCEPT` rule for tcp/80 and tcp/443 when `PUBLIC_DOMAIN` is set

A rule that only accepts traffic from a specific source IP is reported as **source-restricted**, not as open. So `-A INPUT -s 1.2.3.4 -p tcp --dport 443 -j ACCEPT` correctly shows as a warning — port 443 is not open to the world.

## The catch-all ACCEPT problem

```mermaid
flowchart TD
    pkt(["incoming packet"]) --> r1["-A INPUT -j ACCEPT<br/>(no conditions)"]
    r1 -->|matches everything| accept(["ACCEPT"])
    r1 -.->|"never reached"| r2["... other rules ..."]
    r2 -.-> policy["DROP policy"]
```

If your INPUT chain has `-A INPUT -j ACCEPT` with no `-i`, `-s` or `-d` qualifier, the DROP policy and every rule below it are irrelevant. Every port is open. This is detected and reported, but **never removed automatically** — it may be the only thing letting SSH in.

To inspect and remove it manually:

```bash
iptables -L INPUT -n --line-numbers
iptables -D INPUT <line-number>
```

## Usage

```bash
# Report only — changes nothing
sudo check-requirements.sh

# Walk through each missing rule and ask before applying
sudo check-requirements.sh --fix-firewall

# Report without any prompts (for scripts and CI)
sudo check-requirements.sh --skip-firewall
```

`--fix-firewall` and `--skip-firewall` are mutually exclusive.

## Interactive fix example

```
  [warn] iptables: INPUT policy is not DROP
         Add rule: iptables -P INPUT DROP ? [y/N] y
  [ ok ] iptables: added: iptables -P INPUT DROP

  [warn] iptables: no ACCEPT rule for tcp/4001 (Peergos P2P)
         Add rule: iptables -A INPUT -p tcp --dport 4001 -j ACCEPT ? [y/N] y
  [ ok ] iptables: added: iptables -A INPUT -p tcp --dport 4001 -j ACCEPT

  Install iptables-persistent to save rules across reboots? [y/N] y
  [ ok ] iptables: rules persisted via netfilter-persistent
```

## Persistence

After any rules are applied, the script offers to install `iptables-persistent` (if not already present) and save the rules to `/etc/iptables/rules.v4` and `rules.v6`. Without this, rules are lost on reboot.

The install uses `debconf-set-selections` to pre-answer the interactive prompts so `iptables-persistent` installs without asking questions.

## What the correct ruleset looks like

```bash
# Loopback
-A INPUT -i lo -j ACCEPT
# Established connections
-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
# SSH (source-restricted is fine for SSH)
-A INPUT -s 1.2.3.4 -p tcp --dport 22 -j ACCEPT
# Peergos P2P — must be open to all
-A INPUT -p tcp --dport 4001 -j ACCEPT
-A INPUT -p udp --dport 4001 -j ACCEPT
# nginx — must be open to all
-A INPUT -p tcp --dport 80 -j ACCEPT
-A INPUT -p tcp --dport 443 -j ACCEPT
# Everything else dropped by policy
-P INPUT DROP
```
