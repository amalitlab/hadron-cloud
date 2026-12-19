#!/usr/bin/env bash
# Host-level disk-headroom alert for alpha (hadron-server#1973; Holger QIT = A, QLC = A, 2026-12-15).
# Installed at /usr/local/sbin/disk-alert.sh, run every 5 minutes by disk-alert.timer as root.
#
# Why: on 2026-10-15 the root filesystem reached 100% with no alert and Postgres crash-looped for 32 minutes.
# This check depends on NOTHING of Hadron: no hadron-server container, no Docker, no Postgres, no API.
# It uses df, curl and a root-only key file, and sends the mail straight to Resend.
#
# - Checks the root filesystem and the filesystem holding the Postgres data (DISK_ALERT_PATHS, default
#   "/ /var/lib/postgresql"); a path on the same mount as an earlier one is checked once; a path that
#   does not exist is skipped with a note.
# - ONE email at 80% used (warning) and ONE at 90% (urgent) per filesystem, to the recipient in the key file.
#   The mail carries the host name "alpha", the mount point and percentages only: no content, no paths below the mount.
# - State (/run/disk-alert/state, one file per mount) lives on tmpfs, NOT on a watched disk: on a 100% full root
#   filesystem a state write would fail and every run would mail again. It is written only when the level changes.
#   Cost: after a reboot with the disk still over a threshold, one repeat mail. It remembers the level already mailed, so a disk that stays
#   at 85% mails once, not every 5 minutes. A level is re-armed when use falls 3 points under its threshold.
#   A run that finds a jump (below 80% straight to 91%) mails BOTH levels, warning first.
# - A mail that fails to send exits non-zero (the unit fails; see `journalctl -u disk-alert.service`) and leaves
#   the state unchanged, so the next run tries again.
# - The key is read from DISK_ALERT_ENV_FILE (default /etc/disk-alert/resend.env, root-owned, mode 600 or 400):
#     RESEND_API_KEY=re_...      (a send-only key, kept only on alpha, never in this repo)
#     MAIL_FROM="alpha <alerts@...>"   MAIL_TO=recipient@...
#   It is passed to curl on stdin, never on a command line, and never printed or logged.
#
# Overriding the thresholds for ONE run (the granted test): `disk-alert.sh --warn 5 --urgent 10`
# (or DISK_ALERT_WARN / DISK_ALERT_URGENT). An override run neither reads nor writes the state, so it mails both
# alerts for every checked filesystem at or over both thresholds and leaves production state untouched.
# `--dry-run` prints what would be sent and needs no key.
set -euo pipefail

WARN=${DISK_ALERT_WARN:-80}
URGENT=${DISK_ALERT_URGENT:-90}
PATHS=${DISK_ALERT_PATHS:-"/ /var/lib/postgresql"}
STATE_DIR=${DISK_ALERT_STATE_DIR:-/run/disk-alert/state}
ENV_FILE=${DISK_ALERT_ENV_FILE:-/etc/disk-alert/resend.env}
HOST=alpha
REARM_MARGIN=3
DRY=${DISK_ALERT_DRY:-0}
OVERRIDE=0
[ -n "${DISK_ALERT_WARN:-}${DISK_ALERT_URGENT:-}" ] && OVERRIDE=1

while [ $# -gt 0 ]; do
  case $1 in
    --warn) WARN=${2:?--warn needs a number}; OVERRIDE=1; shift 2 ;;
    --urgent) URGENT=${2:?--urgent needs a number}; OVERRIDE=1; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "usage: disk-alert.sh [--warn PCT] [--urgent PCT] [--dry-run]" >&2; exit 2 ;;
  esac
done
for v in "$WARN" "$URGENT"; do
  [[ $v =~ ^[0-9]{1,3}$ ]] || { echo "threshold must be a whole number, got a different value" >&2; exit 2; }
done
WARN=$((10#$WARN)); URGENT=$((10#$URGENT))   # "090" is ninety, not an octal error
[ "$WARN" -lt "$URGENT" ] || { echo "warning threshold must be below the urgent one" >&2; exit 2; }

if [ "$DRY" != 1 ]; then
  [ -f "$ENV_FILE" ] || { echo "no key file at $ENV_FILE" >&2; exit 3; }
  if [ "$(stat -c %u "$ENV_FILE")" != 0 ] || [[ ! $(stat -c %a "$ENV_FILE") =~ ^[46]00$ ]]; then
    echo "$ENV_FILE must be owned by root with mode 600 or 400" >&2; exit 3
  fi
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  : "${RESEND_API_KEY:?RESEND_API_KEY missing in the key file}" "${MAIL_FROM:?MAIL_FROM missing}" "${MAIL_TO:?MAIL_TO missing}"
fi
[ "$OVERRIDE" = 1 ] || mkdir -p "$STATE_DIR"

# json_escape: the JSON string body for a value (backslash, quote and control characters), so no field can break the payload.
json_escape() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

# send LEVEL MOUNT PCT THRESHOLD: one Resend email. Only the HTTP status is ever logged.
send() {
  local level=$1 mount=$2 pct=$3 limit=$4 subject text code idem
  subject="[alpha] disk ${pct}% used on ${mount} (${level})"
  text="alpha: ${mount} is ${pct}% used; ${level} threshold ${limit}%."
  if [ "$DRY" = 1 ]; then echo "would-send: $subject"; return 0; fi
  # One Idempotency-Key per send, reused by curl's retries: Resend drops a repeat whose first answer was lost.
  idem="disk-alert-${HOST}-${mount//[^A-Za-z0-9]/_}-${level}-${pct}-$(date -u +%s)"
  # The config file's own quoting needs the JSON's backslashes and quotes escaped once more.
  local j_from j_to j_subject j_text
  j_from=$(json_escape "$(json_escape "$MAIL_FROM")"); j_to=$(json_escape "$(json_escape "$MAIL_TO")")
  j_subject=$(json_escape "$(json_escape "$subject")"); j_text=$(json_escape "$(json_escape "$text")")
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 --retry 2 --retry-delay 3 -K - \
    https://api.resend.com/emails <<CURL
header = "Authorization: Bearer ${RESEND_API_KEY}"
header = "Content-Type: application/json"
header = "Idempotency-Key: ${idem}"
data = "{\"from\":\"${j_from}\",\"to\":[\"${j_to}\"],\"subject\":\"${j_subject}\",\"text\":\"${j_text}\"}"
CURL
  ) || { echo "send failed (curl error) for $level on $mount" >&2; return 1; }
  case $code in 2??) echo "sent: $level $mount ${pct}%" ;; *) echo "send failed (HTTP $code) for $level on $mount" >&2; return 1 ;; esac
}

rc=0
declare -A seen=()
for p in $PATHS; do
  # A path that is not there means a filesystem nobody watches: say so loudly (the unit fails), keep checking the others.
  if [ ! -e "$p" ]; then echo "missing: $p does not exist, so its filesystem is NOT watched" >&2; rc=1; continue; fi
  read -r pct mount < <(df -P "$p" | awk 'NR==2 {gsub("%","",$5); m=$6; for (i=7;i<=NF;i++) m=m " " $i; print $5, m}') || true
  [[ ${pct:-} =~ ^[0-9]+$ ]] || { echo "could not read the use of $p" >&2; rc=1; continue; }
  [ -z "${seen[$mount]:-}" ] || continue
  seen[$mount]=1
  key=$(printf '%s' "$mount" | tr '/' '_'); state="$STATE_DIR/${key:-_root}"
  last=0
  if [ "$OVERRIDE" != 1 ] && [ -f "$state" ]; then last=$(cat "$state"); [[ $last =~ ^[0-3]$ ]] || last=0; fi
  # level: 0 ok, 1 warning (>= WARN), 2 urgent (>= URGENT)
  level=0; [ "$pct" -ge "$WARN" ] && level=1; [ "$pct" -ge "$URGENT" ] && level=2
  # re-arm: a level stays "already mailed" until use falls REARM_MARGIN under its threshold
  if [ "$last" = 2 ] && [ "$pct" -lt $((URGENT - REARM_MARGIN)) ]; then last=1; fi
  if [ "$last" = 1 ] && [ "$pct" -lt $((WARN - REARM_MARGIN)) ]; then last=0; fi
  new=$last
  # Progress is saved after EACH successful send, so a run cut short (the unit deadline, a kill) never re-mails a level
  # it already mailed. The state changes only when the level does.
  save() {
    [ "$OVERRIDE" != 1 ] && [ "$DRY" != 1 ] && [ "$1" != "$(cat "$state" 2>/dev/null || echo 0)" ] || return 0
    printf '%s\n' "$1" > "$state" || { echo "could not write the state for $mount" >&2; rc=1; }
  }
  if [ "$level" -gt "$last" ]; then
    ok=1
    if [ "$last" -lt 1 ] && [ "$level" -ge 1 ]; then if send warning "$mount" "$pct" "$WARN"; then new=1; save 1; else ok=0; fi; fi
    if [ "$ok" = 1 ] && [ "$level" -ge 2 ]; then if send urgent "$mount" "$pct" "$URGENT"; then new=2; save 2; else ok=0; fi; fi
    [ "$ok" = 1 ] || rc=1
  fi
  save "$new"
  echo "checked: $mount ${pct}% (level $level, mailed $new)"
done
exit "$rc"
