#!/usr/bin/env bash
# Interactive (or scripted) editing of the peergos-manager config. Safe to re-run at any time.
#   sudo configure.sh                    wizard: email, SMTP server, public domain.
#                                        Press Enter to keep the current value, '-' to clear it.
#   sudo configure.sh --set KEY=VALUE    non-interactive, repeatable (only known settings)
#   sudo configure.sh --show             print the config with secrets masked
#
# Safety nets: the previous config is copied to $STATE_DIR/backups/files first, only the keys
# you change are touched (comments and other settings are preserved), nothing is written if a
# value is unchanged, and if the result fails validation the previous config is restored.
set -euo pipefail
SCRIPT_NAME=configure
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
require_root
load_config

EXAMPLE="$MANAGER_ROOT/config/peergos-manager.conf.example"
declare -A KNOWN=()
if [[ -r $EXAMPLE ]]; then
  while IFS= read -r line; do
    [[ $line =~ ^([A-Z][A-Z0-9_]*)= ]] && KNOWN[${BASH_REMATCH[1]}]=1
  done <"$EXAMPLE"
fi
SECRETS=" SMTP_PASSWORD GITHUB_TOKEN "
# MAIL_FROM as written in the file (load_config fills in a derived default when it is empty).
RAW_MAIL_FROM="$(MAIL_FROM=''; source "$CONFIG_FILE"; printf '%s' "${MAIL_FROM:-}")"

mode=wizard
declare -a SETS=()
while (($#)); do
  case "$1" in
    --set) SETS+=("${2:?--set needs KEY=VALUE}"); mode=set; shift 2 ;;
    --show) mode=show; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

if [[ $mode == show ]]; then
  while IFS= read -r line; do
    if [[ $line =~ ^([A-Z][A-Z0-9_]*)= && $SECRETS == *" ${BASH_REMATCH[1]} "* && ${line#*=} != "''" && ${line#*=} != '""' ]]; then
      printf '%s=<hidden>\n' "${BASH_REMATCH[1]}"
    else
      printf '%s\n' "$line"
    fi
  done <"$CONFIG_FILE"
  exit 0
fi

apply() { # <key> <value>   update memory and file
  [[ -z ${KNOWN[$1]:-} ]] && ((${#KNOWN[@]})) && die "Unknown setting: $1"
  printf -v "$1" '%s' "$2"
  set_conf "$1" "$2"
}

finish() { # validate the result; restore the backup if it is broken
  if ! ( load_config ) ; then
    if [[ -n $CONF_BACKUP ]]; then
      cp -a -- "$CONF_BACKUP" "$CONFIG_FILE"
      die "The new settings failed validation, so the previous config was restored from $CONF_BACKUP"
    fi
    die "The new settings failed validation"
  fi
  if [[ -n $CONF_BACKUP ]]; then log "Saved. Previous config kept at $CONF_BACKUP"; else log "No changes."; fi
}

if [[ $mode == set ]]; then
  for kv in "${SETS[@]}"; do
    [[ $kv == *=* ]] || die "Expected KEY=VALUE, got '$kv'"
    apply "${kv%%=*}" "${kv#*=}"
  done
  finish
  exit 0
fi

# ---------------------------------------------------------------- wizard
[[ -t 0 ]] || die "The wizard needs a terminal. Use: configure.sh --set KEY=VALUE (see --help)"

ask() { # <var> <prompt> [validator-regex] [hint] [secret]
  local var=$1 prompt=$2 re=${3:-} hint=${4:-} secret=${5:-} cur="${!1}" shown ans
  shown=$cur
  [[ -n $secret && -n $cur ]] && shown="(set, hidden)"
  while true; do
    if [[ -n $secret ]]; then read -rsp "$prompt [$shown]: " ans; echo; else read -rp "$prompt [$shown]: " ans; fi
    if [[ -z $ans ]]; then return 0; fi          # keep current
    if [[ $ans == - ]]; then apply "$var" ""; return 0; fi   # clear
    if [[ -n $re && ! $ans =~ $re ]]; then echo "  Not valid. ${hint}"; continue; fi
    apply "$var" "$ans"; return 0
  done
}
yesno() { local a; read -rp "$1 [${2:-Y}/n]: " a; a=${a:-${2:-Y}}; [[ $a =~ ^[Yy] ]]; }

EMAIL_RE='^[^@ ,]+@[^@ ,]+\.[^@ ,]+(,[ ]*[^@ ,]+@[^@ ,]+\.[^@ ,]+)*$'

cat <<'EOF'

peergos-manager setup. Press Enter to keep the value shown in [brackets]; type - to clear it.
You can re-run this at any time: sudo configure.sh

-- Email notifications --------------------------------------------------------
EOF
[[ $MAIL_TO == *@example.com* ]] && MAIL_TO=""
ask MAIL_TO "Send update notices to (comma separate for several)" "$EMAIL_RE" "Expected an address like me@example.org"

if [[ -n $MAIL_TO ]]; then
  cat <<'EOF'

How should mail be sent?
  1) Through an SMTP server (recommended: nothing else to install, works with Gmail, Fastmail, your ISP, ...)
  2) Through a local mail program already on this host (sendmail / postfix / msmtp)
  3) Leave email off for now
EOF
  default_choice=1
  [[ -z $SMTP_URL && $MAIL_METHOD == sendmail ]] && default_choice=2
  read -rp "Choice [$default_choice]: " choice; choice=${choice:-$default_choice}
  case "$choice" in
    1)
      apply MAIL_METHOD smtp
      echo "  Use smtps://host:465 for implicit TLS, or smtp://host:587 for STARTTLS. TLS is always required."
      ask SMTP_URL "SMTP server URL" '^smtps?://[A-Za-z0-9.-]+(:[0-9]+)?$' "Expected e.g. smtps://smtp.example.com:465"
      ask SMTP_USER "SMTP username (blank if the server needs none)"
      ask SMTP_PASSWORD "SMTP password (use an app password where offered)" "" "" secret
      # Offer the SMTP login as the sender unless a sender was explicitly configured.
      if [[ -z $RAW_MAIL_FROM && $SMTP_USER == *@* ]]; then MAIL_FROM=$SMTP_USER; fi
      ask MAIL_FROM "Send from address" "$EMAIL_RE" "Expected an address like peergos@example.org"
      ;;
    2)
      apply MAIL_METHOD sendmail
      command -v sendmail >/dev/null || echo "  Warning: no 'sendmail' found on this host yet. Install an MTA (for example: sudo apt install msmtp-mta) or choose SMTP."
      ask MAIL_FROM "Send from address" "$EMAIL_RE" "Expected an address like peergos@example.org"
      ;;
    *) echo "  Email left off. Update notices will only appear in the logs." ;;
  esac
fi

cat <<'EOF'

-- Public access (optional) ---------------------------------------------------
Set a domain if you want to reach Peergos from the internet through nginx and TLS.
Leave blank for a private server (you can still log in from another Peergos instance).
Peergos needs A records for both the domain and *.domain, and a certificate covering both.
EOF
ask PUBLIC_DOMAIN "Public domain (e.g. peergos.example.org)" '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$' "Use a lowercase hostname"

if [[ -n $PUBLIC_DOMAIN ]]; then
  cat <<'EOF'

Post-quantum TLS for the web interface:
  hybrid-only    TLS 1.3 with hybrid ML-KEM key exchange only. Strongest, but browsers and tools
                 without hybrid support cannot connect (no classical fallback).
  prefer-hybrid  Hybrid for every client that supports it, classical for the rest.
EOF
  ask TLS_PQ_MODE "TLS mode (hybrid-only or prefer-hybrid)" '^(hybrid-only|prefer-hybrid)$' "Type hybrid-only or prefer-hybrid"
fi

finish

echo
if mail_configured && yesno "Send a test email to $MAIL_TO now?"; then
  # shellcheck disable=SC2015
  send_mail "Test email" "This is a test from peergos-manager on $(hostname) at $(date -R)." &&
    echo "Sent. Check your inbox (and spam folder)." ||
    echo "Sending failed. Fix the settings with: sudo configure.sh"
fi
if [[ -n $PUBLIC_DOMAIN ]]; then
  echo
  echo "Next: sudo $MANAGER_ROOT/scripts/setup-nginx.sh   (re-run it whenever certificates change)"
fi
