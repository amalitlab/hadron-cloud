#!/usr/bin/env bash
# Hourly Postgres backup on alpha. Installed at /usr/local/sbin/pg-backup.sh,
# run by pg-backup.timer as root.
#
# - pg_dump -Fc per database (custom format, compressed, pg_restore-able)
# - pg_dumpall --globals-only for roles
# - Runs pg_dump as the postgres OS user (peer auth) but redirects in the
#   root shell, because postgres can't write under /root/ (runbook gotcha).
# - Staging (#8, restored by #12): every file is written to a hidden
#   `.<name>.partial.XXXXXX` file and gets its final name only after every
#   producer and the TOC check succeeded. A run that fails or is killed never
#   leaves a truncated file under a final name, so nothing truncated is
#   uploaded. An existing final name is never overwritten.
# - Offsite: uploads dumps + globals to the bucket baragaun-alpha-backups under
#   hourly/; the first run of each UTC day also copies them (server side) to
#   daily/, and on Sundays to weekly/. Retention is the bucket's lifecycle
#   rules (hourly 3d, daily 30d, weekly 90d), so this script never deletes
#   offsite. A bounded catch-up uploads local files the normal 3 h window
#   missed (#12), up to 48 h old, and never older than the install marker
#   (see below).
# - Local retention: prune_local runs on EVERY exit (EXIT trap). An aged file
#   is deleted only when hourly/ holds a file of the same name and size.
# - Bounds (#19, #34): every rclone call has a wall-clock limit and rclone's
#   own I/O limits; the upload's limit follows this run's size, and every step
#   after the dumps fits one run budget under the unit's TimeoutStartSec,
#   which is the backstop. A run that hits a
#   bound fails the unit and leaves its files local for the next run.
# - Stale alert (#12): a final-named local file older than RETENTION_HOURS +
#   STALE_MARGIN_HOURS has no verified offsite copy (otherwise the prune
#   removed it, or the prune's listing failed this run).
#   Each one is logged as `stale-local:` and fails the unit.
set -euo pipefail
# ${arr[-1]} needs bash 4.3, an empty array under set -u needs 4.4.
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "pg-backup.sh needs bash 4.4 or later" >&2; exit 2
fi

BACKUP_DIR=${PG_BACKUP_DIR:-/root/backup}
DATABASES=(hadron hadrontool_gmail hadrontool_google_cal hadrontool_google_drive hadrontool_ms_exchange hadrontool_slack hadrontool_telegram hadrontool_webfetch)
RETENTION_HOURS=8    # 2026-11-30 Holger: local 8 h (was 12 h since 2026-11-07); off-site tiers are the longer history
STALE_MARGIN_HOURS=2
HOST=alpha
BUCKET="hetzner:baragaun-alpha-backups"
REMOTE="${BUCKET}/hourly"
NOW=$(date -u +%s)   # one clock reading, so a run crossing midnight keeps one day
TS=$(date -u -d "@$NOW" +%Y-%m-%d-%H%M)
DAY=$(date -u -d "@$NOW" +%Y-%m-%d)
DOW=$(date -u -d "@$NOW" +%u)

# --- Bounds (#19, sized in #34) ---------------------------------------------
# Wall-clock limit per rclone step (`timeout`, then SIGKILL KILL_AFTER later)
# plus rclone's own limits on every call. The environment overrides exist for
# test-pg-backup.sh; production uses the defaults.
#
# The main copy's limit is derived from the bytes it will send (#34): the
# files in its window that hourly/ lacks (this run's, and a missed hour's), at the rate
# floor, times 1.25, plus COPY_LEAD_S before the first byte moves (rclone
# reads and hashes the big dump first: 2.5 min for 1.94 GiB on 2026-12-26),
# never under 15 min. The floor is the rate #27 measured at rclone's default
# multipart concurrency (latency-bound path, rtt 176 ms): 1.94 GiB is then
# about 25.5 min, so a healthy slow upload is not killed. UPLOAD_PARALLEL
# should make it faster; the bound does not count on that.
# Every step after the dumps shares RUN_BUDGET, counted from the start of the
# run and 3 min under the unit's TimeoutStartSec=45min (the EXIT trap's prune
# needs at most about 90 s): the copy's limit is cut so the promotes this run
# still owes fit, and the catch-up gets what is left, or is skipped.
COPY_TIMEOUT=${PG_BACKUP_COPY_TIMEOUT:-}           # set: a fixed limit (tests); empty: derived
RATE_FLOOR_KIBPS=${PG_BACKUP_RATE_FLOOR_KIBPS:-1331}   # 1.3 MiB/s, #27 (2026-12-26)
COPY_LEAD_S=180
COPY_MIN_S=900
RUN_BUDGET=${PG_BACKUP_RUN_BUDGET:-42m}
CATCHUP_TIMEOUT=${PG_BACKUP_CATCHUP_TIMEOUT:-12m}  # at most; less when the budget is short
LIST_TIMEOUT=${PG_BACKUP_LIST_TIMEOUT:-1m}         # one tier listing; under systemd's 90 s stop timeout
PROMOTE_TIMEOUT=${PG_BACKUP_PROMOTE_TIMEOUT:-3m}   # server-side copy of one run's files
KILL_AFTER=${PG_BACKUP_KILL_AFTER:-30s}
CATCHUP_MIN_AGE_S=10800    # 3 h: younger files are the main copy's
CATCHUP_MAX_AGE_S=172800   # 48 h, under hourly/'s 3 d lifecycle: never re-upload a file whose hourly copy expired
RCLONE_BOUNDS=(--timeout 2m --contimeout 30s --retries 2 --low-level-retries 5)
# Upload log (#30, evidence for #27): on the two upload copies only, a
# transfer-rate line every minute and rclone's per-file, retry and timeout
# messages, so the journal tells a slow upload from a stalled one. Not on the
# listings or the promote (short, server-side). -v logs file names and
# errors, never the remote's credentials.
UPLOAD_LOG=(--stats 1m --stats-one-line -v)
# Upload throughput (#34): the path is latency-bound (about 0.45 MB/s per
# connection), so throughput follows the number of parts in flight. 16 parts
# of 16 MiB for each file above rclone's 200 MiB multipart cutoff (only the
# hadron dump): about 4x the default 4 parts, buffering 16 x 16 MiB = 256 MiB
# of RAM per such file (three in the main copy's 3 h window, this run's and
# two missed hours': 768 MiB; four at the window's edge, which --transfers 4
# also caps: 1 GiB). The small dumps go in one PUT each and are not affected.
# Uploads only.
UPLOAD_PARALLEL=(--s3-upload-concurrency 16 --s3-chunk-size 16M)
secs() {   # secs <duration>: 90, 90s, 2m or 1h as seconds
  case $1 in
    *h) echo $(( ${1%h} * 3600 )) ;;
    *m) echo $(( ${1%m} * 60 )) ;;
    *s) echo $(( ${1%s} )) ;;
    *) echo $(( $1 )) ;;
  esac
}
budget_left() {   # seconds of RUN_BUDGET left now
  echo $(( $(secs "$RUN_BUDGET") - ($(date -u +%s) - NOW) ))
}
bounded() {
  local limit=$1; shift
  timeout --kill-after="$KILL_AFTER" "$limit" rclone "$@" "${RCLONE_BOUNDS[@]}"
}

mkdir -p "$BACKUP_DIR"

# --- Install marker (#28 review) -------------------------------------------------
# The script before #12 wrote final names directly, so a final-named file it
# left may be truncated. Nothing older than the first run of this script is
# ever uploaded: both uploads are bounded by the marker's age (plus 60 s, so
# the first run's own files, written after the marker, always qualify). A pre-install
# file that is not offsite yet is never uploaded, is not pruned, and raises
# the stale alert, so an operator checks it (README, "Install / update").
INSTALL_MARKER="$BACKUP_DIR/.pg-backup-staged-since"
[ -e "$INSTALL_MARKER" ] || touch "$INSTALL_MARKER"
INSTALLED_AT=$(stat -c %Y "$INSTALL_MARKER")
max_age() {   # max_age <seconds>: the smaller of the limit and the marker's age now, plus 60 s
  local limit=$1 since=$(( $(date -u +%s) - INSTALLED_AT + 60 ))
  (( since < limit )) && limit=$since
  echo "${limit}s"
}

# --- Exit handling: staging cleanup, local prune, stale check ----------------
# The EXIT trap runs after every exit, including a failed step, a bound that
# fired and SIGTERM from systemd (the TERM/HUP/INT traps turn the signal into a
# normal exit so the EXIT trap runs with a non-zero status). Only SIGKILL skips
# it; a .partial file left by that is never uploaded and is removed once it is
# older than RETENTION_HOURS.
#
# prune_local (2026-10-19, Holger-authorized after the 2026-10-17 disk-full
# outage):
#  - a zero-byte dump/globals file is a failed backup and is always removed;
#  - an AGED file (older than RETENTION_HOURS) is removed only if a file of the
#    SAME NAME and SIZE is verifiably offsite; if the offsite listing fails or
#    times out, nothing aged is deleted;
#  - the run's exit status is preserved.
# PG_BACKUP_PRUNE_ONLY=1 skips the dump and upload (ops/test); PG_BACKUP_PRUNE_DRY=1
# only prints what would be removed.
PRUNE_ONLY=${PG_BACKUP_PRUNE_ONLY:-0}
PRUNE_DRY=${PG_BACKUP_PRUNE_DRY:-0}
FINAL_NAMES=(\( -name "*-${HOST}-*.dump" -o -name "globals-${HOST}-*.sql" \))

staged_files=()
cleanup_staging() {
  local staged
  for staged in "${staged_files[@]}"; do
    rm -f -- "$staged"
  done
}

rm_logged() {   # rm_logged <label> <file>
  if [ "$PRUNE_DRY" = 1 ]; then echo "would-$1: $2"; else rm -f -- "$2" && echo "$1: $2"; fi
}

prune_local() {
  local f name size listing line remote_name remote_size
  while IFS= read -r f; do
    rm_logged pruned-empty "$f"
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f "${FINAL_NAMES[@]}" -size 0)
  # .partial files of a run that was SIGKILLed (no trap ran).
  while IFS= read -r f; do
    rm_logged pruned-partial "$f"
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name ".*.partial.*" -mmin "+$((RETENTION_HOURS * 60))")
  if ! listing=$(bounded "$LIST_TIMEOUT" lsf --files-only --format "sp" --separator ";" "$REMOTE/" \
        --include "*-${HOST}-*.dump" --include "globals-${HOST}-*.sql" 2>/dev/null); then
    echo "prune: offsite listing failed; keeping every aged local file" >&2
    return 0
  fi
  declare -A offsite=()
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    remote_size=${line%%;*}; remote_name=${line#*;}
    offsite["$remote_name"]=$remote_size
  done <<< "$listing"
  while IFS= read -r f; do
    name=$(basename "$f"); size=$(stat -c %s "$f")
    if [ "${offsite[$name]:-x}" = "$size" ]; then
      rm_logged pruned "$f"
    fi
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f "${FINAL_NAMES[@]}" \
            -size +0 -mmin "+$((RETENTION_HOURS * 60))")
}

# Returns non-zero when a final-named file is older than the prune could ever
# have left it with an offsite copy.
check_stale() {
  local f found=0
  while IFS= read -r f; do
    echo "stale-local: $f (older than $((RETENTION_HOURS + STALE_MARGIN_HOURS)) h, no verified offsite copy of the same size; a file older than the install marker needs a manual check)" >&2
    found=1
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f "${FINAL_NAMES[@]}" \
            -size +0 -mmin "+$(((RETENTION_HOURS + STALE_MARGIN_HOURS) * 60))")
  [ "$found" = 0 ]
}

on_exit() {
  local rc=$1
  cleanup_staging
  prune_local || true
  if ! check_stale && [ "$rc" = 0 ]; then rc=3; fi
  echo "exit: $rc" >&2
  exit "$rc"
}
trap 'on_exit $?' EXIT
# Without these, bash still runs the EXIT trap on a fatal TERM, but with
# $? = 0, so on_exit would log and judge a killed run as a success.
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 130' INT
[ "$PRUNE_ONLY" = 1 ] && exit 0

# --- Dumps, staged ---------------------------------------------------------------
final_files=()
stage() {   # stage <final name>: appends its staging file to staged_files and the name to final_files
  local out=$1 staged
  if [[ -e "$out" ]]; then
    echo "refusing to overwrite existing backup: $out" >&2
    return 1
  fi
  staged=$(mktemp "$BACKUP_DIR/.$(basename "$out").partial.XXXXXX")
  staged_files+=("$staged")
  final_files+=("$out")
}

for db in "${DATABASES[@]}"; do
  stage "$BACKUP_DIR/${db}-${HOST}-${TS}.dump"
  staged=${staged_files[-1]}
  sudo -u postgres pg_dump -Fc -d "$db" > "$staged"
  # Verify the dump has a readable TOC before trusting it. Input via
  # redirect: the root shell opens the file (postgres can't read /root),
  # and no pipe means no SIGPIPE when pg_restore stops after the TOC.
  sudo -u postgres pg_restore -l < "$staged" > /dev/null
done

stage "$BACKUP_DIR/globals-${HOST}-${TS}.sql"
sudo -u postgres pg_dumpall --globals-only > "${staged_files[-1]}"

# All producers and the TOC checks have succeeded. Hard-link each complete
# file to its final name; `ln` refuses an existing name, so a backup is never
# replaced. Globals are published first, so an interruption cannot leave a
# final dump without its matching globals. Each link is atomic on this
# filesystem; .partial files never match the upload filters.
for ((i=${#staged_files[@]}-1; i>=0; i--)); do
  ln -- "${staged_files[$i]}" "${final_files[$i]}"
  rm -f -- "${staged_files[$i]}"
  echo "ok: ${final_files[$i]} ($(du -h "${final_files[$i]}" | cut -f1))"
done
staged_files=()

# --- What the promotes still owe (#34) -------------------------------------
# Listed before the upload, so the budget reserves time only for a promote
# this run will make: an owed tier needs its listing, the copy and the check
# listing; a tier that already holds the day needs its one listing. A failed
# listing counts as owed. promote() lists again and decides by itself.
TIERS=(daily); [ "$DOW" = 7 ] && TIERS+=(weekly)
reserve=0
for tier in "${TIERS[@]}"; do
  if listing=$(bounded "$LIST_TIMEOUT" lsf "${BUCKET}/${tier}/" --files-only --include "*-${HOST}-${DAY}-*" 2>/dev/null) \
      && [ -n "$listing" ]; then
    reserve=$(( reserve + $(secs "$LIST_TIMEOUT") + $(secs "$KILL_AFTER") ))
  else
    reserve=$(( reserve + 2 * $(secs "$LIST_TIMEOUT") + $(secs "$PROMOTE_TIMEOUT") + 3 * $(secs "$KILL_AFTER") ))
  fi
done

# --- Offsite upload to Hetzner Object Storage ------------------------------
# Copy (not sync): never deletes remote objects. rclone skips already-uploaded
# files by size. --max-age 3h: this run's files and a missed hour or two
# first, so the newest backup is offsite as soon as possible.
if [ -n "$COPY_TIMEOUT" ]; then
  copy_limit=$COPY_TIMEOUT
  echo "copy-bound: $COPY_TIMEOUT (PG_BACKUP_COPY_TIMEOUT)"
else
  # The bytes the copy will send (#35 review): every local file it selects
  # (the filters and its --max-age window, this run's and missed hours')
  # that hourly/ does not hold at the same size. If the listing fails,
  # every selected file counts, which errs long.
  window_s=$(max_age 10800); window_s=${window_s%s}
  declare -A owed_offsite=()
  if listing=$(bounded "$LIST_TIMEOUT" lsf --files-only --format "sp" --separator ";" "$REMOTE/" \
        --include "*-${HOST}-*.dump" --include "globals-${HOST}-*.sql" 2>/dev/null); then
    while IFS= read -r line; do
      [ -n "$line" ] && owed_offsite["${line#*;}"]=${line%%;*}
    done <<< "$listing"
  fi
  bytes=0; pending=0
  while IFS= read -r f; do
    size=$(stat -c %s "$f")
    [ "${owed_offsite[$(basename "$f")]:-x}" = "$size" ] && continue
    bytes=$(( bytes + size )); pending=$(( pending + 1 ))
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f "${FINAL_NAMES[@]}" -newermt "@$(( $(date -u +%s) - window_s ))")
  derived=$(( COPY_LEAD_S + (bytes * 5 + 4 * RATE_FLOOR_KIBPS * 1024 - 1) / (4 * RATE_FLOOR_KIBPS * 1024) ))
  (( derived < COPY_MIN_S )) && derived=$COPY_MIN_S
  cap=$(( $(budget_left) - reserve ))
  (( cap < 60 )) && cap=60
  if (( derived > cap )); then
    copy_limit=${cap}s
    echo "copy-bound: ${cap}s (capped by the run budget; derived ${derived}s from ${bytes} bytes in ${pending} files at ${RATE_FLOOR_KIBPS} KiB/s x1.25 + ${COPY_LEAD_S}s)"
  else
    copy_limit=${derived}s
    echo "copy-bound: ${derived}s (${bytes} bytes in ${pending} files at ${RATE_FLOOR_KIBPS} KiB/s x1.25 + ${COPY_LEAD_S}s, at least ${COPY_MIN_S}s)"
  fi
fi
bounded "$copy_limit" copy "$BACKUP_DIR" "$REMOTE/" \
  --include "*-${HOST}-*.dump" --include "globals-${HOST}-*.sql" \
  --max-age "$(max_age 10800)" --transfers 4 --checkers 8 "${UPLOAD_PARALLEL[@]}" "${UPLOAD_LOG[@]}"
echo "uploaded: $REMOTE/ (this run: ${TS})"

# --- Catch-up (#12) ------------------------------------------------------------
# Local files 3-48 h old that hourly/ does not have yet (an upload outage of
# more than 3 h). Bounded by time, so a large backlog moves over several runs
# instead of holding the unit for hours (2026-10-28). Never older than 48 h:
# a local file whose hourly/ copy expired (3 d) must not be re-uploaded.
# Never older than the install marker.
# A failed or cut-short catch-up fails the run after the promote. One the
# run budget leaves under 30 s for is skipped without failing the
# run: the next run tries again, and a file that never gets offsite raises
# the stale alert.
# In the first 3 h after an install the marker's window ends before the files
# this step takes begin: nothing can qualify, and rclone refuses a --min-age
# above its --max-age (#39). It is skipped then, too, decided from the very
# value the call would pass.
catchup_rc=0
catchup_max_age=$(max_age "$CATCHUP_MAX_AGE_S")
catchup_left=$(( $(budget_left) - reserve ))
catchup_limit=$(secs "$CATCHUP_TIMEOUT")
(( catchup_limit > catchup_left )) && catchup_limit=$catchup_left
if (( catchup_left < 30 )); then
  echo "catch-up: skipped (the run budget leaves ${catchup_left}s); the next run continues"
elif (( ${catchup_max_age%s} <= CATCHUP_MIN_AGE_S )); then
  echo "catch-up: skipped (the install marker allows files up to ${catchup_max_age} old, the catch-up takes files over ${CATCHUP_MIN_AGE_S}s old: none can qualify)"
else
  bounded "${catchup_limit}s" copy "$BACKUP_DIR" "$REMOTE/" \
    --include "*-${HOST}-*.dump" --include "globals-${HOST}-*.sql" \
    --min-age "${CATCHUP_MIN_AGE_S}s" --max-age "$catchup_max_age" --transfers 1 --checkers 8 "${UPLOAD_PARALLEL[@]}" "${UPLOAD_LOG[@]}" || catchup_rc=$?
  if [ "$catchup_rc" = 0 ]; then
    echo "catch-up: done"
  else
    echo "catch-up: incomplete (exit $catchup_rc); the next run continues" >&2
  fi
fi

# --- Daily / weekly tiers (server-side copies; lifecycle rules expire them) --
# The first run of a UTC day that finds no daily/ copy for that day promotes
# this run's files; on Sundays the same files also go to weekly/. A promote
# cut short leaves part of that day's files in the tier, and later runs that
# day skip it (accepted limit, #19).
promote() {
  local tier=$1 listing
  if ! listing=$(bounded "$LIST_TIMEOUT" lsf "${BUCKET}/${tier}/" --files-only --include "*-${HOST}-${DAY}-*"); then
    echo "promote: ${tier}/ listing failed" >&2
    return 1
  fi
  [ -z "$listing" ] || return 0
  bounded "$PROMOTE_TIMEOUT" copy "$REMOTE/" "${BUCKET}/${tier}/" \
    --include "*-${HOST}-${TS}.dump" --include "globals-${HOST}-${TS}.sql"
  # copy with --include skips a missing source silently: count what arrived.
  if ! listing=$(bounded "$LIST_TIMEOUT" lsf "${BUCKET}/${tier}/" --files-only \
        --include "*-${HOST}-${TS}.dump" --include "globals-${HOST}-${TS}.sql"); then
    echo "promote: ${tier}/ check listing failed" >&2
    return 1
  fi
  if [ "$(grep -c . <<< "$listing")" != "${#final_files[@]}" ]; then
    echo "promote: ${tier}/ holds $(grep -c . <<< "$listing") of ${#final_files[@]} files for ${TS}" >&2
    return 1
  fi
  echo "promoted: ${tier}/ (${TS})"
}
promote daily
[ "$DOW" = 7 ] && promote weekly
exit "$catchup_rc"
