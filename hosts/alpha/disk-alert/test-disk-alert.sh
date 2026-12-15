#!/usr/bin/env bash
# Checks for disk-alert.sh with stubbed df, curl and stat; touches only temporary files.
set -euo pipefail
src=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat > "$work/bin/df" <<'S'
#!/usr/bin/env bash
# df -P PATH: the percentage per path comes from $DF_<name> (/ -> ROOT, else the path with / as _)
p=${@: -1}; v=DF_$([ "$p" = / ] && echo ROOT || echo tmp); m=${MOUNT_OF_PGDATA:-/}
[ "$p" = / ] && m=/ || m=${PG_MOUNT:-/tmp}
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 100 1 99 %s%% %s\n' "${!v}" "$m"
S
cat > "$work/bin/curl" <<'S'
#!/usr/bin/env bash
cat >> "$CURL_LOG"; echo "-- call" >> "$CURL_LOG"
[ "${CURL_FAIL:-0}" = 1 ] && { printf 500; exit 0; }
printf 202
S
cat > "$work/bin/stat" <<'S'
#!/usr/bin/env bash
case $2 in %u) echo "${STAT_UID:-0}" ;; %a) echo "${STAT_MODE:-600}" ;; esac
S
chmod +x "$work/bin/"*
printf 'RESEND_API_KEY=re_SECRET123\nMAIL_FROM="alpha <a@example.test>"\nMAIL_TO=me@example.test\n' > "$work/env"
fails=0
run() { # name, then env assignments and args after "--"
  PATH="$work/bin:$PATH" DISK_ALERT_ENV_FILE="$work/env" DISK_ALERT_STATE_DIR="$work/state" CURL_LOG="$work/curl.log" \
    DISK_ALERT_PATHS="/ /tmp" "$@" bash "$src/disk-alert.sh" ${ARGS:-} > "$work/out" 2>&1 || echo "rc=$?" >> "$work/out"
}
ok() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; cat "$work/out"; fails=$((fails+1)); fi; }
calls() { grep -c -- '-- call' "$work/curl.log" 2>/dev/null || true; }
reset() { rm -rf "$work/state" "$work/curl.log"; : > "$work/curl.log"; ARGS=; }

reset; run env DF_ROOT=50 DF_tmp=50 PG_MOUNT=/pg
ok "below 80%: no mail" '[ "$(calls)" = 0 ]'

reset; run env DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "85%: one warning mail" '[ "$(calls)" = 1 ] && grep -q "(warning)" "$work/curl.log"'
run env DF_ROOT=86 DF_tmp=50 PG_MOUNT=/pg
ok "still over 80% on the next run: no second mail" '[ "$(calls)" = 1 ]'
run env DF_ROOT=92 DF_tmp=50 PG_MOUNT=/pg
ok "92%: the urgent mail follows, once" '[ "$(calls)" = 2 ] && grep -q "(urgent)" "$work/curl.log"'
run env DF_ROOT=93 DF_tmp=50 PG_MOUNT=/pg
ok "still urgent: no more mail" '[ "$(calls)" = 2 ]'
run env DF_ROOT=70 DF_tmp=50 PG_MOUNT=/pg
run env DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "after falling well below 80%, a new crossing mails again" '[ "$(calls)" = 3 ]'

reset; run env DF_ROOT=95 DF_tmp=50 PG_MOUNT=/pg
ok "a jump to 95% mails warning and urgent" '[ "$(calls)" = 2 ]'

reset; run env DF_ROOT=10 DF_tmp=91 PG_MOUNT=/pg
ok "the postgres filesystem is checked on its own mount" 'grep -q "/pg" "$work/curl.log" && [ "$(calls)" = 2 ]'

reset; run env DF_ROOT=85 DF_tmp=85 PG_MOUNT=/
ok "two paths on one mount: one mail, not two" '[ "$(calls)" = 1 ]'

reset; ARGS="--warn 5 --urgent 10"; run env DF_ROOT=40 DF_tmp=40 PG_MOUNT=/
ok "override run, two paths on one mount: its two alerts once, not twice" '[ "$(calls)" = 2 ]'

reset; ARGS="--warn 5 --urgent 10"; run env DF_ROOT=40 DF_tmp=40 PG_MOUNT=/pg
ok "override run: both alerts for each filesystem in one run" '[ "$(calls)" = 4 ]'
ok "override run leaves no state" '[ ! -e "$work/state" ] || [ -z "$(ls -A "$work/state")" ]'
ARGS="--warn 5 --urgent 10"; run env DF_ROOT=40 DF_tmp=40 PG_MOUNT=/pg
ok "override run repeats (no state read)" '[ "$(calls)" = 8 ]'

reset; run env CURL_FAIL=1 DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "a failed send exits non-zero" 'grep -q "rc=1" "$work/out"'
run env DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "...and the next run retries it" '[ "$(calls)" = 2 ]'

reset; run env DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "the key never appears in output" '! grep -q SECRET123 "$work/out"'
ok "the mail carries percentages only" '! grep -qi "postgres\|/var/lib" "$work/curl.log"'

reset; run env STAT_MODE=644 DF_ROOT=85 DF_tmp=50 PG_MOUNT=/pg
ok "a group/world-readable key file is refused, nothing sent" 'grep -q "rc=3" "$work/out" && [ "$(calls)" = 0 ]'

reset; ARGS="--dry-run"; run env STAT_MODE=644 DF_ROOT=95 DF_tmp=50 PG_MOUNT=/pg
ok "dry run needs no key and sends nothing" 'grep -q would-send "$work/out" && [ "$(calls)" = 0 ]'

reset; run env DF_ROOT=100 DF_tmp=100 PG_MOUNT=/pg; run env DF_ROOT=100 DF_tmp=100 PG_MOUNT=/pg; run env DF_ROOT=100 DF_tmp=100 PG_MOUNT=/pg
ok "a disk at 100% mails once per level over three runs" '[ "$(calls)" = 4 ]'
ok "each mail carries an Idempotency-Key" '[ "$(grep -c "Idempotency-Key" "$work/curl.log")" = 4 ]'

reset; run env DISK_ALERT_STATE_DIR=/dev/null/s DF_ROOT=85 DF_tmp=10 PG_MOUNT=/pg
ok "an unwritable state directory fails the run visibly, not silently" 'grep -q "rc=" "$work/out"'

reset; run env DISK_ALERT_PATHS="/ /nonexistent-path-for-test" DF_ROOT=50 DF_tmp=50 PG_MOUNT=/pg
ok "a missing path fails the unit and says so, still checking the rest" 'grep -q "rc=1" "$work/out" && grep -q "NOT watched" "$work/out" && grep -q "checked: /" "$work/out"'

reset; cat > "$work/env" <<'ENVF'
RESEND_API_KEY=re_SECRET123
MAIL_FROM="al\\pha \"x\" <a@example.test>"
MAIL_TO=me@example.test
ENVF
run env DF_ROOT=85 DF_tmp=10 PG_MOUNT=/pg
cat > "$work/payload.py" <<'PY'
import sys, re, json
line = [l for l in open(sys.argv[1]).read().splitlines() if l.startswith("data = ")][0]
cfg = re.sub(r"\\(.)", lambda m: {"t": "\t", "n": "\n", "r": "\r", "v": "\v"}.get(m.group(1), m.group(1)), line[len('data = "'):-1])
body = json.loads(cfg)
assert body["from"] == 'al\\pha "x" <a@example.test>', body
PY
ok "a MAIL_FROM with a quote and a backslash still yields a parseable JSON payload" 'python3 "$work/payload.py" "$work/curl.log"'
printf 'RESEND_API_KEY=re_SECRET123\nMAIL_FROM="alpha <a@example.test>"\nMAIL_TO=me@example.test\n' > "$work/env"

reset; ARGS="--warn 090 --urgent 095"; run env DF_ROOT=92 DF_tmp=10 PG_MOUNT=/pg
ok "thresholds with leading zeros are read as decimal" '[ "$(calls)" = 1 ] && ! grep -q "rc=" "$work/out"'

# the warning's progress is saved before the urgent send: a run killed during the urgent send does not re-mail the warning
reset; cat > "$work/bin/curl2" <<'S'
#!/usr/bin/env bash
cat >> "$CURL_LOG"; echo "-- call" >> "$CURL_LOG"
n=$(grep -c -- '-- call' "$CURL_LOG"); [ "$n" -ge 2 ] && kill -KILL "$(ps -o ppid= -p $PPID | tr -d ' ')"
printf 202
S
chmod +x "$work/bin/curl2"; cp "$work/bin/curl" "$work/bin/curl.real"; cp "$work/bin/curl2" "$work/bin/curl"
run env DF_ROOT=95 DF_tmp=10 PG_MOUNT=/pg
cp "$work/bin/curl.real" "$work/bin/curl"
ok "state records the warning even though the run died during the urgent send" '[ "$(cat "$work/state/_root" 2>/dev/null || cat "$work/state/"* | head -1)" = 1 ]'
: > "$work/curl.log"; run env DF_ROOT=95 DF_tmp=10 PG_MOUNT=/pg
ok "the next run sends only the urgent mail" '[ "$(calls)" = 1 ] && grep -q "(urgent)" "$work/curl.log"'

# an override run leaves PRE-EXISTING state untouched
reset; mkdir -p "$work/state"; echo 1 > "$work/state/_root"; ARGS="--warn 5 --urgent 10"; run env DF_ROOT=95 DF_tmp=10 PG_MOUNT=/pg
ok "override run does not rewrite existing state" '[ "$(cat "$work/state/_root")" = 1 ]'

reset; ARGS="--warn 90 --urgent 80"; run env DF_ROOT=50 DF_tmp=50 PG_MOUNT=/pg
ok "warn >= urgent is refused" 'grep -q "rc=2" "$work/out"'

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
