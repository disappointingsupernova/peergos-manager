#!/usr/bin/env bash
# Verify (and optionally install) everything Peergos needs on this host. Targets Ubuntu (apt).
#   check-requirements.sh            report only, changes nothing
#   check-requirements.sh --install  apt-install whatever is missing (needs root; idempotent)
set -euo pipefail
SCRIPT_NAME=check-requirements
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

DO_INSTALL=0
[[ ${1:-} == --install ]] && DO_INSTALL=1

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
# An unconditional ACCEPT rule (no -i/-s/-d) in INPUT makes the DROP policy and all
# rules below it irrelevant: every port is effectively open.
check_iptables() {
  local cmd=$1
  command -v "$cmd" >/dev/null || return 0
  local rules; rules="$($cmd -S INPUT 2>/dev/null)" || return 0
  [[ -n $rules ]] || return 0

  if grep -qE '^-A INPUT -j ACCEPT$' <<<"$rules"; then
    warn "$cmd: INPUT has an unconditional ACCEPT rule — the DROP policy and all rules below it are bypassed. Every port is open. Review: $cmd -L INPUT -n --line-numbers"
  fi

  if ! grep -q '^-P INPUT DROP' <<<"$rules"; then
    warn "$cmd: INPUT policy is not DROP"
  fi

  if ! grep -qE -- '-A INPUT .* -p tcp .* --dport 4001 .* -j ACCEPT' <<<"$rules"; then
    warn "$cmd: no explicit ACCEPT rule for tcp/4001 (Peergos P2P)"
  fi
  if ! grep -qE -- '-A INPUT .* -p udp .* --dport 4001 .* -j ACCEPT' <<<"$rules"; then
    warn "$cmd: no explicit ACCEPT rule for udp/4001 (Peergos P2P)"
  fi

  if [[ -n $PUBLIC_DOMAIN ]]; then
    for port in 80 443; do
      if ! grep -qE -- "-A INPUT .* -p tcp .* --dport $port .* -j ACCEPT" <<<"$rules"; then
        warn "$cmd: no explicit ACCEPT rule for tcp/$port (needed for PUBLIC_DOMAIN=$PUBLIC_DOMAIN)"
      fi
    done
  fi
}
check_iptables iptables
check_iptables ip6tables

if [[ -n $PUBLIC_DOMAIN ]]; then
  if command -v nginx >/dev/null; then ok "nginx installed (for $PUBLIC_DOMAIN)"
  else warn "PUBLIC_DOMAIN is set but nginx is not installed. scripts/setup-nginx.sh installs it"; fi
fi

echo
if ((FAILED)); then echo "Requirements NOT met."; exit 1; fi
echo "All hard requirements met."
