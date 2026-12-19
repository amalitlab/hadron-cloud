# Disk-headroom alert on alpha

hadron-server#1973 (Holger, 2026-12-15: QIT = A, QLC = A). On 2026-10-15 alpha's root filesystem reached 100% with no alert and
Postgres crash-looped for 32 minutes. `disk-alert.sh` mails Holger at **80% used (warning)** and **90% used (urgent)**, from the host,
through Resend, with no dependency on the hadron-server container, Docker, Postgres or Hadron's API.

| What | Value |
|---|---|
| Cadence | every 5 minutes (`OnUnitActiveSec=5min`, 30 s jitter, first run 2 min after boot) |
| Thresholds | warning 80%, urgent 90% of the filesystem's used space (`df -P`) |
| Filesystems | the root filesystem and the one holding `/var/lib/postgresql` (`DISK_ALERT_PATHS`); a path on an already checked mount is skipped |
| Mail | one at each level per filesystem; a jump past both mails both; re-armed when use falls 3 points under the threshold |
| Content | "alpha", the mount point and percentages only |
| Missing path | a path in `DISK_ALERT_PATHS` that does not exist fails the unit (that filesystem would be unwatched) while the others are still checked |
| Duplicates | each send carries one `Idempotency-Key`, reused by curl's retries, so a lost answer does not mail twice |
| Failure | a send that fails fails the unit (`journalctl -u disk-alert.service`) and is retried on the next run |
| Key | `/etc/disk-alert/resend.env`, root-owned, mode 600 or 400, on alpha only: `RESEND_API_KEY` (send-only), `MAIL_FROM`, `MAIL_TO`. Passed to curl on stdin; never printed, logged or committed. The script refuses a key file that is not root-owned 600/400. |

## When the mail path itself is broken: a known limit

**If Resend refuses the mail (a revoked key, an outage), the unit fails and nobody is told.** The alert has no second route in this build. Hugo signed this limit off for it (team chat #184938); the follow-up that closes it is https://github.com/hadron-memory/hadron-cloud/issues/24 (a Netdata alert on the unit's failed state).

Until then, look for it yourself: `systemctl is-failed disk-alert.service` and `journalctl -u disk-alert.service`. After any key change run `disk-alert.sh --dry-run`, then the granted test run.

## Works with the container stopped (design)

The unit orders after `network-online.target` only. The script uses `df`, `awk` and `curl`, reads a local file and calls
`https://api.resend.com`. Nothing in it connects to the hadron-server container, the database or the Hadron API, and nothing in it
stops, restarts or signals anything.

## One test run with lowered thresholds

`disk-alert.sh --warn 5 --urgent 10` (or `DISK_ALERT_WARN`/`DISK_ALERT_URGENT`) lowers BOTH thresholds for that run, mails the
warning and the urgent alert for each filesystem at or above both, and neither reads nor writes the state, so production state is
untouched. `--dry-run` prints what it would send and needs no key. Do the test run under the register row, not otherwise.

## Files

| File | Installed at |
|---|---|
| `disk-alert.sh` | `/usr/local/sbin/disk-alert.sh` (0755, root) |
| `disk-alert.service` | `/etc/systemd/system/disk-alert.service` |
| `disk-alert.timer` | `/etc/systemd/system/disk-alert.timer` |
| `test-disk-alert.sh` | not installed; run `bash test-disk-alert.sh` (stubs `df`, `curl`, `stat`) |

Install (Hugo, under the register row): copy the three files, create the key file (mode 600, root), `systemctl daemon-reload`,
`systemctl enable --now disk-alert.timer`, then the one lowered-threshold run. State lives in `/run/disk-alert/state` (tmpfs, so a full disk cannot break it; one repeat mail after a reboot if the disk is still over a threshold).
