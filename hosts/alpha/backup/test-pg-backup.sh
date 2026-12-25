#!/usr/bin/env bash
# Checks for pg-backup.sh; uses only temporary files and stubs. Never contacts
# alpha, Postgres or Object Storage.
#
# The rclone stub keeps a fake bucket in a directory, so uploads, listings,
# the prune guard and the tiers behave as they would against the bucket.
# Needs bash 4.4+, GNU coreutils (timeout, stat -c, touch -d) and findutils.
set -euo pipefail

source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

cat > "$work/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -u && $2 == postgres ]] || exit 1
shift 2
exec "$@"
EOF
cat > "$work/bin/pg_dump" <<'EOF'
#!/usr/bin/env bash
printf 'partial dump\n'
[[ ${FAIL_STAGE:-} != dump ]] || exit 23
if [[ ${STALL_DUMP:-0} == 1 ]]; then echo $$ > "$STALL_PIDFILE"; exec sleep 30; fi
# Ignores TERM and then completes: only the script's own TERM trap can stop
# the run from publishing.
if [[ ${STALL_DUMP:-0} == ignore ]]; then echo $$ > "$STALL_PIDFILE"; trap '' TERM; sleep 3; fi
printf 'complete dump\n'
EOF
cat > "$work/bin/pg_restore" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
[[ ${FAIL_STAGE:-} != verify ]] || exit 24
EOF
cat > "$work/bin/pg_dumpall" <<'EOF'
#!/usr/bin/env bash
printf 'partial globals\n'
[[ ${FAIL_STAGE:-} != globals ]] || exit 25
printf 'complete globals\n'
EOF
cat > "$work/bin/rclone" <<'EOF'
#!/usr/bin/env bash
# Fake rclone: "hetzner:<path>" is "$FAKE_BUCKET/<path>". Supports the calls
# pg-backup.sh makes: copy (local or remote source, --include, --min-age,
# --max-age) and lsf (--include, --format sp). RCLONE_STALL names one kind of
# call (main, catchup, promote, lsf-hourly, lsf-tier) that sleeps instead.
# RCLONE_ARGS gets one line per call: the kind, then every argument.
set -euo pipefail
cmd=$1; shift
args=("$@")
pos=(); inc=(); min_age=; max_age=; fmt=
while [ $# -gt 0 ]; do
  case $1 in
    --include) inc+=("$2"); shift 2 ;;
    --min-age) min_age=$2; shift 2 ;;
    --max-age) max_age=$2; shift 2 ;;
    --format) fmt=$2; shift 2 ;;
    --separator|--transfers|--checkers|--timeout|--contimeout|--retries|--low-level-retries) shift 2 ;;
    --stats) shift 2 ;;
    --files-only|--stats-one-line|-v) shift ;;
    -*) echo "rclone stub: unknown flag $1" >&2; exit 2 ;;
    *) pos+=("$1"); shift ;;
  esac
done
path() { if [[ $1 == hetzner:* ]]; then local p=${1#hetzner:}; echo "$FAKE_BUCKET/${p%/}"; else echo "${1%/}"; fi; }
matches() { local g; [ ${#inc[@]} = 0 ] && return 0; for g in "${inc[@]}"; do [[ $1 == $g ]] && return 0; done; return 1; }
minutes() { case $1 in *h) echo $(( ${1%h} * 60 )) ;; *s) echo $(( ${1%s} / 60 )) ;; *) echo "rclone stub: bad age $1" >&2; exit 2 ;; esac; }
kind=$cmd
if [ "$cmd" = copy ]; then
  if [[ ${pos[0]} == hetzner:* ]]; then kind=promote; elif [ -n "$min_age" ]; then kind=catchup; else kind=main; fi
else
  if [[ ${pos[0]} == */hourly* ]]; then kind=lsf-hourly; else kind=lsf-tier; fi
fi
echo "$kind" >> "$RCLONE_CALLS"
echo "$kind ${args[*]}" >> "$RCLONE_ARGS"
if [ "${RCLONE_STALL:-}" = "$kind" ]; then echo $$ > "$STALL_PIDFILE"; exec sleep 30; fi
src=$(path "${pos[0]}")
case $cmd in
  copy)
    if [ "$kind" = main ] && [ "${FAIL_UPLOAD:-0}" = 1 ]; then exit 26; fi
    dst=$(path "${pos[1]}"); mkdir -p "$dst"
    age=(); [ -n "$max_age" ] && age+=(-mmin "-$(minutes "$max_age")"); [ -n "$min_age" ] && age+=(-mmin "+$(minutes "$min_age")")
    [ -d "$src" ] || exit 0
    while IFS= read -r f; do
      n=$(basename "$f")
      matches "$n" || continue
      if [ -f "$dst/$n" ] && [ "$(stat -c %s "$dst/$n")" = "$(stat -c %s "$f")" ]; then continue; fi
      if [ "$kind" = promote ] && [ "${PROMOTE_DROP:-0}" = 1 ] && [ -z "${dropped:-}" ]; then dropped=1; continue; fi
      cp -p -- "$f" "$dst/$n"
      if [ "$kind" = main ]; then echo "$n" >> "$UPLOAD_MANIFEST"; fi
      if [ "$kind" = catchup ]; then echo "$n" >> "$CATCHUP_MANIFEST"; fi
    done < <(find "$src" -maxdepth 1 -type f "${age[@]}" | sort)
    ;;
  lsf)
    [ -d "$src" ] || exit 0
    for f in "$src"/*; do
      [ -f "$f" ] || continue
      n=$(basename "$f"); matches "$n" || continue
      if [ "$fmt" = sp ]; then echo "$(stat -c %s "$f");$n"; else echo "$n"; fi
    done
    ;;
  *) echo "rclone stub: unknown command $cmd" >&2; exit 2 ;;
esac
exit 0
EOF
# ln wrapper: records each publish link, so a copy in place of a hard link
# (a kill mid-copy would leave a truncated final name) fails case 2.
real_ln=$(command -v ln)
printf '#!/usr/bin/env bash\n[ -n "${LN_LOG:-}" ] && echo "$*" >> "$LN_LOG"\nexec %s "$@"\n' "$real_ln" > "$work/bin/ln"
chmod +x "$work/bin/"*

n_files=$(( $(bash -c "$(grep '^DATABASES=' "$source_dir/pg-backup.sh"); echo \${#DATABASES[@]}") + 1 ))

prepare_case() {
  case_dir="$work/$1"
  mkdir -p "$case_dir/backup" "$case_dir/bucket"
  # Pin the run's timestamp so a case can make a second run in another "minute".
  sed 's|^TS=\$(date -u -d "@\$NOW" +%Y-%m-%d-%H%M)$|TS=${TEST_TS:-$(date -u -d "@$NOW" +%Y-%m-%d-%H%M)}|' \
    "$source_dir/pg-backup.sh" > "$case_dir/pg-backup.sh"
  grep -q '^TS=\${TEST_TS' "$case_dir/pg-backup.sh" || { echo "test hook for TS did not apply" >&2; exit 1; }
  : > "$case_dir/upload-manifest"; : > "$case_dir/catchup-manifest"; : > "$case_dir/rclone-calls"; : > "$case_dir/rclone-args"
}

env_args() {   # sets ENV_ARGS for one run
  ENV_ARGS=(PATH="$work/bin:$PATH" PG_BACKUP_DIR="$case_dir/backup" FAKE_BUCKET="$case_dir/bucket"
    UPLOAD_MANIFEST="$case_dir/upload-manifest" CATCHUP_MANIFEST="$case_dir/catchup-manifest"
    RCLONE_CALLS="$case_dir/rclone-calls" RCLONE_ARGS="$case_dir/rclone-args" STALL_PIDFILE="$case_dir/stall.pid" LN_LOG="$case_dir/ln-calls"
    PG_BACKUP_COPY_TIMEOUT="${COPY_T:-15m}" PG_BACKUP_CATCHUP_TIMEOUT="${CATCHUP_T:-12m}"
    PG_BACKUP_LIST_TIMEOUT="${LIST_T:-1m}" PG_BACKUP_PROMOTE_TIMEOUT="${PROMOTE_T:-3m}" PG_BACKUP_KILL_AFTER=1s)
}
run_env() { env_args; env "${ENV_ARGS[@]}" "$@"; }
# Starts the script in the background in its own session, with $pid the
# script's own process (env and setsid exec it). The caller passes extra
# VAR=value words.
start_bg() {
  env_args
  : > "$case_dir/stall.pid"
  setsid env "${ENV_ARGS[@]}" "$@" bash "$case_dir/pg-backup.sh" > "$case_dir/run.log" 2>&1 & pid=$!
  for _ in $(seq 100); do [ -s "$case_dir/stall.pid" ] && break; sleep 0.1; done
  [ -s "$case_dir/stall.pid" ] || fail "stub did not start"
  [[ $(ps -o args= -p "$pid") == *pg-backup.sh* ]] || fail "\$pid is not the script: $(ps -o args= -p "$pid")"
  [[ $(ps -o sid= -p "$pid" | tr -d ' ') == "$pid" ]] || fail "script does not lead its own session"
}
run_backup() {
  run_env bash "$case_dir/pg-backup.sh" > "$case_dir/run.log" 2>&1
}
fail() { echo "FAIL ($case_dir): $*" >&2; sed 's/^/  log: /' "$case_dir/run.log" >&2 2>/dev/null || true; exit 1; }
count() { find "$case_dir/$1" -maxdepth 1 -type f -name "$2" | wc -l | tr -d ' '; }
final_count() { echo $(( $(count backup '*-alpha-*.dump') + $(count backup 'globals-alpha-*.sql') )); }
hourly() { echo "$case_dir/bucket/baragaun-alpha-backups/hourly"; }

# 1. A failed producer leaves nothing: no final name, no .partial, no upload.
for failure in dump verify globals; do
  prepare_case "$failure"
  if FAIL_STAGE="$failure" run_backup; then fail "expected $failure to fail"; fi
  [[ -z $(find "$case_dir/backup" -maxdepth 1 -type f ! -name .pg-backup-staged-since -print) ]] || fail "file left after $failure failure"
  [[ ! -s "$case_dir/upload-manifest" ]] || fail "rclone uploaded after $failure failure"
done

# 2. A good run publishes every file, uploads them, promotes to daily/, and
#    leaves a stray .partial from an earlier SIGKILL alone and un-uploaded.
prepare_case interrupted
printf 'interrupted partial\n' > "$case_dir/backup/.hadron-alpha-old.dump.partial.dead"
TEST_TS=2026-12-24-1015 run_backup || fail "good run failed"
[[ $(final_count) == "$n_files" ]] || fail "expected $n_files final files"
[[ $(wc -l < "$case_dir/upload-manifest" | tr -d ' ') == "$n_files" ]] || fail "expected $n_files uploads"
! grep -q partial "$case_dir/upload-manifest" || fail "a .partial file was uploaded"
[[ -f "$case_dir/backup/.hadron-alpha-old.dump.partial.dead" ]] || fail "fresh stray .partial was removed"
[[ -z $(find "$case_dir/backup" -maxdepth 1 -name '.*.partial.*' ! -name '*.dead') ]] || fail "this run left a .partial"
[[ $(count bucket/baragaun-alpha-backups/daily '*-alpha-*') == "$n_files" ]] || fail "daily/ not promoted"
[[ $(grep -c '\.partial\.' "$case_dir/ln-calls" 2>/dev/null) == "$n_files" ]] || fail "final names not made by hard-linking the staged files"

# 3. A same-minute invocation must not truncate a completed backup.
dump=$(find "$case_dir/backup" -maxdepth 1 -name 'hadron-alpha-*.dump' -print -quit)
before=$(sha256sum "$dump")
if TEST_TS=2026-12-24-1015 run_backup; then fail 'expected existing final name to refuse a second run'; fi
[[ $(sha256sum "$dump") == "$before" ]] || fail "existing dump changed"

# 4. Upload failure: files stay local under final names, no .partial left.
prepare_case upload
if FAIL_UPLOAD=1 run_backup; then fail 'expected upload failure'; fi
[[ $(final_count) == "$n_files" ]] || fail "files not kept after upload failure"
[[ -z $(find "$case_dir/backup" -maxdepth 1 -name '*.partial.*' -print) ]] || fail ".partial left after upload failure"

# 5. SIGTERM. $pid is the script itself (start_bg checks it), and `wait`
#    returns only after its EXIT trap has finished, so the checks do not race.
#  5a. TERM to the script alone while a dump stub that ignores TERM finishes
#      normally. Nothing may be published, and the EXIT trap must see 143:
#      without the TERM trap bash still runs it, but with $? = 0 (bash 5.2),
#      so the `exit: 143` line is what proves the TERM trap.
prepare_case killed-trap
start_bg STALL_DUMP=ignore
kill -TERM "$pid"
rc=0; wait "$pid" || rc=$?
[[ $rc == 143 ]] || fail "TERMed run exited $rc, expected 143"
grep -qx 'exit: 143' "$case_dir/run.log" || fail "EXIT trap did not see 143 (the TERM trap)"
[[ $(final_count) == 0 ]] || fail "TERMed run published a final-named file"
[[ -z $(find "$case_dir/backup" -maxdepth 1 -name '.*.partial.*' -print) ]] || fail "TERMed run left its .partial"
[[ ! -s "$case_dir/upload-manifest" ]] || fail "TERMed run uploaded"
#  5b. systemd's stop: TERM to every process of the run (its cgroup; here
#      its session, since timeout(1) moves itself into a process group of
#      its own) mid-dump. No final name, staging removed; the next run is normal.
prepare_case killed
start_bg STALL_DUMP=1
kill -TERM $(ps -o pid= -s "$pid")
rc=0; wait "$pid" || rc=$?
[[ $rc == 143 ]] || fail "killed run exited $rc, expected 143"
[[ $(final_count) == 0 ]] || fail "killed run left a final-named file"
[[ -z $(find "$case_dir/backup" -maxdepth 1 -name '.*.partial.*' -print) ]] || fail "killed run left its .partial"
[[ ! -s "$case_dir/upload-manifest" ]] || fail "killed run uploaded"
TEST_TS=2026-12-24-1115 run_backup || fail "run after the kill failed"
[[ $(wc -l < "$case_dir/upload-manifest" | tr -d ' ') == "$n_files" ]] || fail "run after the kill did not upload"
#  5c. systemd's stop during a stalled bounded upload: exit 143 well before
#      the bound, the published files stay local, nothing half-uploaded.
prepare_case killed-upload
start_bg RCLONE_STALL=main
start=$SECONDS
kill -TERM $(ps -o pid= -s "$pid")
rc=0; wait "$pid" || rc=$?
[[ $rc == 143 ]] || fail "run TERMed in the upload exited $rc, expected 143"
(( SECONDS - start < 20 )) || fail "run TERMed in the upload did not stop promptly"
[[ $(final_count) == "$n_files" ]] || fail "published files not kept after TERM in the upload"
[[ ! -s "$case_dir/upload-manifest" ]] || fail "stalled upload uploaded"

# 6. A SIGKILLed run's .partial (no trap ran) older than retention is pruned,
#    never uploaded.
prepare_case sigkill
printf 'cut\n' > "$case_dir/backup/.hadron-alpha-2026-12-24-0015.dump.partial.Ab12Cd"
touch -d '9 hours ago' "$case_dir/backup/.hadron-alpha-2026-12-24-0015.dump.partial.Ab12Cd"
run_backup || fail "run with an old .partial failed"
[[ -z $(find "$case_dir/backup" -maxdepth 1 -name '.*.partial.*' -print) ]] || fail "old .partial not pruned"
grep -q '^pruned-partial: ' "$case_dir/run.log" || fail "no pruned-partial line"

# 7. Stalled upload (#19): the copy bound fires, the run exits 124 and the
#    dumps stay local; the next run uploads them.
prepare_case stall-copy
start=$SECONDS
rc=0; COPY_T=2s RCLONE_STALL=main TEST_TS=2026-12-24-1215 run_backup || rc=$?
[[ $rc == 124 ]] || fail "stalled copy exited $rc, expected 124"
(( SECONDS - start < 20 )) || fail "stalled copy was not bounded"
[[ $(final_count) == "$n_files" ]] || fail "dumps not kept after the stall"
[[ ! -d "$(hourly)" || -z $(ls -A "$(hourly)") ]] || fail "stalled copy uploaded something"
TEST_TS=2026-12-24-1315 run_backup || fail "run after the stall failed"
[[ $(count bucket/baragaun-alpha-backups/hourly 'hadron-alpha-2026-12-24-1215.dump') == 1 ]] || fail "stalled run's dump not uploaded by the next run"

# 8. Stalled listing in the EXIT trap: the run still ends, nothing aged is pruned.
prepare_case stall-lsf
printf 'old dump\n' > "$case_dir/backup/hadron-alpha-2026-12-23-2315.dump"
touch -d '9 hours ago' "$case_dir/backup/hadron-alpha-2026-12-23-2315.dump"
mkdir -p "$(hourly)"; cp -p "$case_dir/backup/hadron-alpha-2026-12-23-2315.dump" "$(hourly)/"
start=$SECONDS
rc=0; LIST_T=2s RCLONE_STALL=lsf-hourly run_backup || rc=$?
(( SECONDS - start < 20 )) || fail "stalled listing was not bounded"
[[ -f "$case_dir/backup/hadron-alpha-2026-12-23-2315.dump" ]] || fail "aged file pruned without a listing"
grep -q 'offsite listing failed' "$case_dir/run.log" || fail "no listing-failed line"
[[ $rc == 0 ]] || fail "stalled prune listing changed the exit to $rc (the prune never fails a run)"

# 9. Stalled promote: the run fails, daily/ is not marked promoted.
prepare_case stall-promote
rc=0; PROMOTE_T=2s RCLONE_STALL=promote run_backup || rc=$?
[[ $rc == 124 ]] || fail "stalled promote exited $rc, expected 124"
! grep -q '^promoted: ' "$case_dir/run.log" || fail "stalled promote printed promoted:"

# 10. Catch-up (#12): a 5 h old local dump missing offsite is uploaded; one
#     9 h old is uploaded and then pruned in the same run; one 50 h old is
#     never uploaded and raises the stale alert (exit 3).
prepare_case catchup
touch -d '100 hours ago' "$case_dir/backup/.pg-backup-staged-since"   # installed long ago
for age in 5 9 50; do
  f="$case_dir/backup/hadron-alpha-old-${age}h.dump"; printf 'old %s\n' "$age" > "$f"; touch -d "$age hours ago" "$f"
done
rc=0; TEST_TS=2026-12-24-1415 run_backup || rc=$?
[[ $rc == 3 ]] || fail "expected exit 3 for the 50 h stranded dump, got $rc"
[[ -f "$(hourly)/hadron-alpha-old-5h.dump" ]] || fail "5 h dump not caught up"
[[ -f "$(hourly)/hadron-alpha-old-9h.dump" ]] || fail "9 h dump not caught up"
[[ ! -f "$case_dir/backup/hadron-alpha-old-9h.dump" ]] || fail "9 h dump not pruned after catch-up"
[[ ! -f "$(hourly)/hadron-alpha-old-50h.dump" ]] || fail "50 h dump re-uploaded (past the 48 h limit)"
grep -q '^stale-local: .*hadron-alpha-old-50h.dump' "$case_dir/run.log" || fail "no stale-local line for the 50 h dump"
! grep -q 'stale-local: .*old-5h' "$case_dir/run.log" || fail "5 h dump reported stale"
grep -qx 'hadron-alpha-old-5h.dump' "$case_dir/catchup-manifest" || fail "catch-up manifest missing the 5 h dump"
grep -qx 'hadron-alpha-2026-12-24-1415.dump' "$case_dir/upload-manifest" || fail "main upload missed this run's dump"
! grep -q -- '-2026-12-24-1415\.' "$case_dir/catchup-manifest" || fail "catch-up uploaded this run's files"

# 11. Stalled catch-up: the bound fires, this run's upload still counts, the
#     run fails after the promote.
prepare_case stall-catchup
rc=0; CATCHUP_T=2s RCLONE_STALL=catchup run_backup || rc=$?
[[ $rc == 124 ]] || fail "stalled catch-up exited $rc, expected 124"
grep -q '^uploaded: ' "$case_dir/run.log" || fail "no uploaded: line"
grep -q '^promoted: daily/' "$case_dir/run.log" || fail "promote skipped after a cut-short catch-up"

# 12. Install marker (#28 review): a final-named file older than the marker
#     (written by the script before #12, possibly truncated) is never
#     uploaded, by the catch-up or the main upload, and is not pruned; it
#     raises the stale alert once old enough. A newer one is caught up.
prepare_case marker
touch -d '1 hour ago' "$case_dir/backup/.pg-backup-staged-since"
for age in 2 5 7 11; do   # 2 h: inside the main upload's 3 h window; 5, 7: catch-up's
  f="$case_dir/backup/hadron-alpha-pre-${age}h.dump"; printf 'maybe truncated %s\n' "$age" > "$f"; touch -d "$age hours ago" "$f"
done
rc=0; run_backup || rc=$?
[[ $rc == 3 ]] || fail "expected exit 3 for the 11 h pre-install dump, got $rc"
for age in 2 5 7 11; do
  [[ ! -f "$(hourly)/hadron-alpha-pre-${age}h.dump" ]] || fail "pre-install ${age} h dump was uploaded"
  [[ -f "$case_dir/backup/hadron-alpha-pre-${age}h.dump" ]] || fail "pre-install ${age} h dump was removed"
done
grep -q '^stale-local: .*hadron-alpha-pre-11h.dump' "$case_dir/run.log" || fail "no stale-local line for the 11 h pre-install dump"
[[ $(wc -l < "$case_dir/upload-manifest" | tr -d ' ') == "$n_files" ]] || fail "this run's files not uploaded with the marker set"
#     A file newer than the marker is caught up as usual.
prepare_case marker-newer
touch -d '6 hours ago' "$case_dir/backup/.pg-backup-staged-since"
f="$case_dir/backup/hadron-alpha-post-5h.dump"; printf 'staged\n' > "$f"; touch -d '5 hours ago' "$f"
run_backup || fail "run with a post-install dump failed"
[[ -f "$(hourly)/hadron-alpha-post-5h.dump" ]] || fail "post-install 5 h dump not caught up"
#     The first run creates the marker.
[[ -f "$work/killed/backup/.pg-backup-staged-since" ]] || fail "first run did not create the install marker"

# 13. Promote check: a promote that leaves a file missing fails the run.
prepare_case promote-short
rc=0; PROMOTE_DROP=1 run_backup || rc=$?
[[ $rc != 0 ]] || fail "short promote did not fail the run"
grep -q "promote: daily/ holds $((n_files - 1)) of $n_files" "$case_dir/run.log" || fail "no short-promote line"
! grep -q '^promoted: ' "$case_dir/run.log" || fail "short promote printed promoted:"

# 14. Upload log (#30): both upload copies carry the rate and -v flags; the
#     listings and the promote carry none of them.
prepare_case upload-log
touch -d '100 hours ago' "$case_dir/backup/.pg-backup-staged-since"
f="$case_dir/backup/hadron-alpha-old-5h.dump"; printf 'old\n' > "$f"; touch -d '5 hours ago' "$f"
TEST_TS=2026-12-24-1415 run_backup || fail "upload-log run failed"
for kind in main catchup; do
  line=$(grep "^$kind " "$case_dir/rclone-args") || fail "no $kind call recorded"
  [[ $(grep -c "^$kind " "$case_dir/rclone-args") == 1 ]] || fail "expected one $kind call"
  [[ " $line " == *" --stats 1m "* ]] || fail "$kind call lacks --stats 1m: $line"
  [[ " $line " == *" --stats-one-line "* ]] || fail "$kind call lacks --stats-one-line: $line"
  [[ " $line " == *" -v "* ]] || fail "$kind call lacks -v: $line"
done
grep -q '^promote ' "$case_dir/rclone-args" || fail "no promote call recorded"
grep -q '^lsf-' "$case_dir/rclone-args" || fail "no listing recorded"
! grep -E '^(promote|lsf-[a-z]+) ' "$case_dir/rclone-args" | grep -qE -- ' (--stats|--stats-one-line|-v)( |$)' \
  || fail "a listing or the promote got an upload log flag: $(grep -E '^(promote|lsf-)' "$case_dir/rclone-args")"

echo 'pg-backup tests passed'
