#!/usr/bin/env bash
# Verify (and optionally fix) everything Peergos needs on this host.
#
# Usage: sudo check-requirements.sh [--install] [--fix-firewall | --skip-firewall]
#
# Options:
#   (none)           report only — checks everything and prints [ ok ] / [warn] / [FAIL] lines.
#                    Changes nothing. Safe to run as any user (firewall checks need root).
#   --install        apt-install any missing tools and Java. Idempotent.
#   --fix-firewall   after reporting, walk through each missing iptables/ip6tables rule one at
#                    a time and ask before applying it. After any rules are added, offers to
#                    install iptables-persistent and save the rules so they survive a reboot.
#   --skip-firewall  report firewall state without ever prompting to fix (useful in scripts/CI).
#
# --fix-firewall and --skip-firewall are mutually exclusive.
#
# Sections checked:
#   Operating system   Ubuntu version; warns on other distros
#   Base tools         curl, jq, flock, sha256sum, openssl, rsync
#   Java               >= JAVA_MIN_VERSION; searches /usr/lib/jvm if the default is too old
#   Resources          CPU cores, RAM, free disk space
#   Email              MAIL_TO set; SMTP_URL reachable via TCP connect (no auth)
#   Network/firewall   port 4001 listening; ufw rules; iptables/ip6tables:
#                        - unconditional ACCEPT rule (overrides DROP policy)
#                        - INPUT policy not DROP
#                        - tcp/4001 and udp/4001 open to all sources
#                        - tcp/80 and tcp/443 open to all sources (when PUBLIC_DOMAIN is set)
#                        - source-restricted rules reported separately from missing rules
#   nginx              installed (when PUBLIC_DOMAIN is set)
#
# Exit code: 0 if all hard requirements are met, 1 if any FAIL.
set -euo pipefail
SCRIPT_NAME=check-requirements
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

DO_INSTALL=0 FIX_FIREWALL=0 SKIP_FIREWALL=0
while (($#)); do
  case "$1" in
    --install)       DO_INSTALL=1 ;;
    --fix-firewall)  FIX_FIREWALL=1 ;;
    --skip-firewall) SKIP_FIREWALL=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
  shift
done
[[ $FIX_FIREWALL -eq 1 && $SKIP_FIREWALL -eq 1 ]] && die "--fix-firewall and --skip-firewall are mutually exclusive"

load_config --optional   # works before the config exists (first install)

FAILED=0
ok()   { printf '  [ ok ] %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*"; FAILED=1; }

apt_install() {
  [[ $EUID -eq 0 ]] || die "Installing packages requires root"
  command -v apt-get >/dev/null || return 1
  # Wait for unattended-upgrades rather than failing straight away on the dpkg lock.
  apt-get -o DPkg::Lock::Timeout=300 update -qq &&
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y "$@"
}

echo "Operating system"
. /etc/os-release 2>/dev/null || true
if [[ ${ID:-} == ubuntu ]]; then ok "Ubuntu ${VERSION_ID:-?}"
else warn "${PRETTY_NAME:-unknown OS}: written for Ubuntu; apt is needed for automatic installs"; fi

echo "Base tools"
declare -a missing=()
declare -A pkg_for=([curl]=curl [jq]=jq [flock]=util-linux [sha256sum]=coreutils [openssl]=openssl [rsync]=rsync)
for tool in curl jq flock sha256sum openssl rsync; do
  if command -v "$tool" >/dev/null; then ok "$tool"; else missing+=("$tool"); fi
done
if ((${#missing[@]})); then
  if ((DO_INSTALL)); then
    pkgs=(); for m in "${missing[@]}"; do pkgs+=("${pkg_for[$m]}"); done
    apt_install "${pkgs[@]}" && ok "installed: ${pkgs[*]}" || fail "could not install: ${pkgs[*]}"
  else
    fail "missing: ${missing[*]} (re-run with --install)"
  fi
fi
if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; then ok "systemd"; else fail "systemd is not running on this host"; fi

echo "Java (>= ${JAVA_MIN_VERSION})"
java_ok() { command -v "$JAVA_BIN" >/dev/null && (( $(java_major || echo 0) >= JAVA_MIN_VERSION )); }
if ! java_ok && ((DO_INSTALL)); then
  apt_install "openjdk-${JAVA_MIN_VERSION}-jre-headless" || log "apt could not install openjdk-${JAVA_MIN_VERSION}-jre-headless"
fi
if ! java_ok; then
  # An older default Java can sit first on PATH; look for a suitable one under /usr/lib/jvm.
  for cand in /usr/lib/jvm/*/bin/java; do
    [[ -x $cand ]] || continue
    if (( $(JAVA_BIN=$cand java_major || echo 0) >= JAVA_MIN_VERSION )); then
      JAVA_BIN=$cand
      ok "found a suitable Java at $cand"
      if ((DO_INSTALL)) && [[ -w $CONFIG_FILE ]]; then
        set_conf JAVA_BIN "$cand"
        ok "set JAVA_BIN in $CONFIG_FILE"
      else
        warn "set JAVA_BIN=\"$cand\" in the config"
      fi
      break
    fi
  done
fi
if java_ok; then
  ok "java $(java_major) ($(command -v "$JAVA_BIN"))"
else
  fail "Java >= ${JAVA_MIN_VERSION} not found. On Ubuntu: apt install openjdk-${JAVA_MIN_VERSION}-jre-headless (check: apt-cache policy openjdk-${JAVA_MIN_VERSION}-jre-headless). If your release lacks it, install Eclipse Temurin (https://adoptium.net) and set JAVA_BIN."
fi

echo "Resources (recommended: 2 cores, 2 GiB RAM)"
cores="$(nproc 2>/dev/null || echo 1)"
mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
if ((cores >= 2)); then ok "${cores} CPU cores"; else warn "only ${cores} CPU core"; fi
if ((mem_kb >= 1900000)); then ok "$((mem_kb / 1024)) MiB RAM"; else warn "only $((mem_kb / 1024)) MiB RAM"; fi
check_dir="$PEERGOS_PATH"
while [[ ! -d $check_dir && $check_dir != / ]]; do check_dir="$(dirname "$check_dir")"; done
ok "$(df -h --output=avail "$check_dir" | tail -n1 | tr -d ' ') free for $PEERGOS_PATH"

echo "Email notifications (no mail package needed: SMTP is spoken directly by curl)"
if mail_configured; then
  ok "configured: method=$MAIL_METHOD to=$MAIL_TO"
  if [[ $MAIL_METHOD == smtp || ( $MAIL_METHOD == auto && -n $SMTP_URL ) ]]; then
    if smtp_reachable; then ok "SMTP server reachable ($SMTP_URL)"
    else warn "cannot reach SMTP server at $SMTP_URL (TCP connect failed). Check the URL, port and any firewall rules."; fi
  fi
elif [[ -z $MAIL_TO || $MAIL_TO == *@example.com* ]]; then
  warn "no real MAIL_TO set. Run: sudo scripts/configure.sh"
else
  warn "MAIL_TO is set but there is no SMTP_URL and no local sendmail. Run: sudo scripts/configure.sh"
fi

echo "Network and firewall"
if [[ -n "$(ss -H -ltn 'sport = :4001' 2>/dev/null || true)" ]]; then
  ok "port 4001/tcp is listening"
else
  warn "nothing listening on 4001/tcp yet (normal before first start)"
fi
if command -v ufw >/dev/null && [[ "$(ufw status 2>/dev/null || true)" == "Status: active"* ]]; then
  ufw_out="$(ufw status 2>/dev/null)"
  if [[ $ufw_out == *4001* ]]; then ok "ufw has a rule for 4001"
  else warn "ufw is active with no rule for 4001. Run: sudo ufw allow 4001   (opens tcp and udp)"; fi
else
  warn "ufw inactive or not installed. Make sure tcp AND udp 4001 are reachable from outside"
fi

# Check iptables/ip6tables for common misconfigurations.
# With --fix-firewall: prompt to apply each missing rule individually, then persist.
check_iptables() {
  local cmd=$1
  command -v "$cmd" >/dev/null || return 0
  local rules; rules="$($cmd -S INPUT 2>/dev/null)" || return 0
  [[ -n $rules ]] || return 0
  local any_fixed=0

  # Helper: prompt and optionally apply one rule.
  # ask_rule <description> <cmd> <args...>
  ask_rule() {
    local desc=$1; shift
    local icmd=$1; shift
    if ((SKIP_FIREWALL)); then
      warn "$icmd: $desc"
      return
    fi
    if ((FIX_FIREWALL)); then
      [[ $EUID -eq 0 ]] || { warn "$icmd: $desc (re-run as root to fix)"; return; }
      printf '  [warn] %s: %s\n' "$icmd" "$desc"
      printf '         Add rule: %s %s ? [y/N] ' "$icmd" "$*"
      local ans; read -r ans </dev/tty
      if [[ $ans == [yY] ]]; then
        "$icmd" "$@"
        ok "$icmd: added: $*"
        any_fixed=1
      else
        warn "$icmd: skipped — $desc"
      fi
    else
      warn "$icmd: $desc"
    fi
  }

  # port_open_to_all <port> <proto>  -> 0 if there is an ACCEPT rule for this port with no source restriction
  port_open_to_all() {
    local port=$1 proto=$2
    # -S output for an unrestricted rule looks like:
    #   -A INPUT -p tcp --dport 4001 -j ACCEPT
    # A source-restricted rule has -s <ip> between -A INPUT and -j ACCEPT.
    # We require: ACCEPT, correct proto, correct dport, and NO -s anywhere on the line.
    grep -qE -- "-A INPUT -p $proto --dport $port -j ACCEPT$" <<<"$rules" ||
    grep -qE -- "-A INPUT -p $proto -m $proto --dport $port -j ACCEPT$" <<<"$rules"
  }

  # source_restricted_accept <port> <proto>  -> 0 if only source-restricted ACCEPT rules exist
  source_restricted_accept() {
    local port=$1 proto=$2
    grep -qE -- "-A INPUT .* -p $proto .* --dport $port .* -j ACCEPT" <<<"$rules"
  }

  if grep -qE '^-A INPUT -j ACCEPT$' <<<"$rules"; then
    warn "$cmd: INPUT has an unconditional ACCEPT rule — DROP policy and all rules below it are bypassed. Every port is open."
    warn "      Review and remove it manually: $cmd -L INPUT -n --line-numbers  then  $cmd -D INPUT -j ACCEPT"
  fi

  if ! grep -q '^-P INPUT DROP' <<<"$rules"; then
    ask_rule "INPUT policy is not DROP" "$cmd" -P INPUT DROP
  else
    ok "$cmd: INPUT policy is DROP"
  fi

  if ! port_open_to_all 4001 tcp; then
    if source_restricted_accept 4001 tcp; then
      warn "$cmd: tcp/4001 is only ACCEPT for specific source IPs — Peergos P2P needs it open to all"
    else
      ask_rule "no ACCEPT rule for tcp/4001 (Peergos P2P)" "$cmd" -A INPUT -p tcp --dport 4001 -j ACCEPT
    fi
  else
    ok "$cmd: tcp/4001 accepted (all sources)"
  fi
  if ! port_open_to_all 4001 udp; then
    if source_restricted_accept 4001 udp; then
      warn "$cmd: udp/4001 is only ACCEPT for specific source IPs — Peergos P2P needs it open to all"
    else
      ask_rule "no ACCEPT rule for udp/4001 (Peergos P2P)" "$cmd" -A INPUT -p udp --dport 4001 -j ACCEPT
    fi
  else
    ok "$cmd: udp/4001 accepted (all sources)"
  fi

  if [[ -n $PUBLIC_DOMAIN ]]; then
    for port in 80 443; do
      if ! port_open_to_all "$port" tcp; then
        if source_restricted_accept "$port" tcp; then
          warn "$cmd: tcp/$port is only ACCEPT for specific source IPs — nginx needs it open to all (needed for PUBLIC_DOMAIN=$PUBLIC_DOMAIN)"
        else
          ask_rule "no ACCEPT rule for tcp/$port (needed for PUBLIC_DOMAIN=$PUBLIC_DOMAIN)" "$cmd" -A INPUT -p tcp --dport "$port" -j ACCEPT
        fi
      else
        ok "$cmd: tcp/$port accepted (all sources)"
      fi
    done
  fi

  # Persist if we changed anything
  if ((any_fixed)); then
    persist_iptables "$cmd"
  fi
}

# Save rules so they survive a reboot.
# Installs iptables-persistent / netfilter-persistent if missing (with a prompt).
persist_iptables() {
  local cmd=$1
  if ! command -v netfilter-persistent >/dev/null && ! command -v iptables-save >/dev/null; then
    warn "Cannot persist rules: neither netfilter-persistent nor iptables-save found"
    return
  fi
  if ! dpkg -l iptables-persistent &>/dev/null 2>&1; then
    printf '  Install iptables-persistent to save rules across reboots? [y/N] '
    local ans; read -r ans </dev/tty
    if [[ $ans == [yY] ]]; then
      # Pre-answer debconf so it does not ask to save current rules interactively
      echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
      echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
      apt_install iptables-persistent && ok "iptables-persistent installed"
    else
      warn "Rules applied to running kernel but NOT persisted — they will be lost on reboot"
      return
    fi
  fi
  if command -v netfilter-persistent >/dev/null; then
    netfilter-persistent save
    ok "$cmd: rules persisted via netfilter-persistent"
  else
    local savefile
    if [[ $cmd == ip6tables ]]; then savefile=/etc/iptables/rules.v6
    else savefile=/etc/iptables/rules.v4; fi
    install -d -m 755 /etc/iptables
    "${cmd}-save" >"$savefile"
    ok "$cmd: rules saved to $savefile"
  fi
}

check_iptables iptables
check_iptables ip6tables

# In default (report-only) mode, tell the user how to fix what was found.
if ((!FIX_FIREWALL && !SKIP_FIREWALL)); then
  echo "  (to fix firewall rules interactively: sudo $0 --fix-firewall)"
fi

if [[ -n $PUBLIC_DOMAIN ]]; then
  if command -v nginx >/dev/null; then ok "nginx installed (for $PUBLIC_DOMAIN)"
  else warn "PUBLIC_DOMAIN is set but nginx is not installed. scripts/setup-nginx.sh installs it"; fi
fi

echo
if ((FAILED)); then echo "Requirements NOT met."; exit 1; fi
echo "All hard requirements met."
