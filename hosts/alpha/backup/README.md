# Postgres backups on alpha

**Hourly** `pg_dump -Fc` of each database in `DATABASES` (`hadron` and the seven tool databases;
see the script) plus `pg_dumpall --globals-only` (roles), written to
`/root/backup/` with the `<db>-alpha-YYYY-MM-DD-HHMM` UTC naming
convention, then uploaded offsite to **Hetzner Object Storage**.

This is the platform's **baseline backup** today. The hourly logical dump
is portable and has a documented restore procedure; a full restore test
remains to be done. Dumps were about 360 MiB each on 2026-09-29, so local
retention and disk headroom need monitoring. pgBackRest **streaming** backups
(spec `001-pgbackrest-doppler` in `baragaun-cloud`) remain the planned
*upgrade* for sub-hour RPO and point-in-time recovery.
The two are complementary (PITR + portable logical dumps), not either/or.

## Retention

| Copy | Location | Retention | Pruned by |
|---|---|---|---|
| Local | `/root/backup/` | **8 hours** (`RETENTION_HOURS=8`, since 2026-11-30; 12 hours from 2026-11-07) | `prune_local` in `pg-backup.sh`, on every exit |
| Offsite hourly | `hetzner:baragaun-alpha-backups/hourly/` | 3 days | bucket lifecycle rule |
| Offsite daily | `hetzner:baragaun-alpha-backups/daily/` | 30 days | bucket lifecycle rule |
| Offsite weekly | `hetzner:baragaun-alpha-backups/weekly/` | 90 days | bucket lifecycle rule |

- **Local prune guard.** A local dump or globals file older than `RETENTION_HOURS` is deleted only when the `hourly/` listing has an object of the same name and size. If the listing fails, every aged file is kept. Empty files are removed. The prune runs from the EXIT trap, so it also runs after a failed dump or upload.
- **Off-site.** The script never deletes off-site objects; the bucket's lifecycle rules expire them. Each run first uploads with `rclone copy --max-age 3h` (this run's files and a missed hour or two), then a **catch-up** copies local files 3-48 h old that `hourly/` lacks, bounded to 12 min a run, so an outage longer than 3 h heals over the next runs (#12). A file older than 48 h is never re-uploaded: its `hourly/` copy may have expired (3 d). **Install marker:** the first run of this script creates `/root/backup/.pg-backup-staged-since`, and neither upload ever takes a file older than it, because the script before #12 wrote final names directly and may have left a truncated one. In the first 3 hours after an install nothing can qualify for the catch-up, so it is skipped (`catch-up: skipped (the install marker allows ...)`) and the run succeeds (#39). A cut-short catch-up fails the unit (exit 124) every hour until the backlog has drained; that is expected while it drains. The first run of each UTC day copies that run's files server-side to `daily/`, and on Sundays to `weekly/`.
- **Stale alert.** A final-named local file older than `RETENTION_HOURS` + 2 h has no *verified* off-site copy of the same size: either none exists, or this run's prune listing failed (then the log also says `offsite listing failed`). A pre-install file that was never uploaded lands here too and needs a manual check (see Install / update). Each run logs `stale-local: <file>` for it and fails the unit, so it shows in `journalctl` and on the host manager's health pass until an operator acts.
- **Why 8 hours.** On 2026-11-07 dumps were 1.4 GB each and two days of hourly dumps held 59 GB, so local retention went from two days to 12 hours (Holger, 2026-11-07). On 2026-11-30 the root disk reached 87%, and Holger cut it to 8 hours (option B of team chat #159825). The off-site tiers are the longer history, so local copies only cover the most recent few hours.
- **Operator flags.** `PG_BACKUP_PRUNE_ONLY=1` skips the dump and upload; `PG_BACKUP_PRUNE_DRY=1` prints `would-prune:` instead of deleting. `PG_BACKUP_DIR` overrides `/root/backup`.

## Staging, bounds and cut-short runs

- **Exit status.** Every run ends with an `exit: <status>` line: 0 ok, 3 stale alert, 124 a bound fired, 143 SIGTERM, other values a failed step.
- **Staging (#8, restored by #12).** Every dump and the globals file are written to a hidden `.<name>.partial.XXXXXX` file, checked (`pg_restore -l` for dumps) and hard-linked to the final name only after every producer succeeded, globals first. An existing final name is never overwritten. `.partial` files never match the upload filters; the run's own are removed on exit, and one left by a SIGKILL is removed once older than `RETENTION_HOURS`. Files are created by `mktemp`, so dumps are now mode 0600 (were 0644); only root reads `/root/backup` (0700) anyway.
- **Bounds (#19, sized in #34).** Every rclone call carries `--timeout 2m --contimeout 30s --retries 2 --low-level-retries 5` and a wall-clock limit (`timeout`, SIGKILL 30 s later). The **upload's** limit follows what it will send: the bytes of every file in its 3 h window that `hourly/` does not hold at the same size (this run's, and a missed hour's; listed first, and if that listing fails every file in the window counts), at the rate floor of 1.3 MiB/s (what #27 measured at rclone's default concurrency), times 1.25, plus 3 min before the first byte moves (rclone reads the big dump first), never under 15 min. For a 1.94 GiB `hadron` dump that is about 35 min. Every step after the dumps shares one **run budget** of 42 min from the start of the run: before the upload the script lists `daily/` (and `weekly/` on Sundays) and reserves time for each promote this run still owes (6.5 min each, or the 1.5 min listing if the tier already holds the day); the upload's limit is cut to fit (logged `copy-bound: ... capped by the run budget`), and the catch-up gets at most 12 min of what is left. With under 30 s left the catch-up is skipped (`catch-up: skipped`), which does not fail the run; a file that never gets offsite still raises the stale alert. Each listing is bounded at 1 min, each promote copy at 3 min. The unit's `TimeoutStartSec=45min` is the backstop: budget, two kill-afters and the EXIT trap's prune (about 90 s) end by about 44.5 min, and the timer starts runs at :15-:25, so a stopped run is gone before the next start window. Every run logs its upload limit as `copy-bound: <s>s (...)`.
- **At the measured rate (1.3 MiB/s).** A normal hour's upload of 1.94 GiB (about 28.5 min with the 3 min lead) fits uncapped; the day's first run owes a daily promote, so its limit is cut to about 32 min; the first run on a Sunday owes two, so its limit is about 26 min and would cut that upload. Raising the throughput (below) is what is meant to make room; the `copy-bound:` and rate lines of the first runs after an install tell whether it did.
- **Upload throughput (#34).** Both upload copies run with `--s3-upload-concurrency 16 --s3-chunk-size 16M`: the path to Object Storage is latency-bound (rtt 176 ms, about 0.45 MB/s a connection, #27), so throughput follows the parts in flight, 16 instead of rclone's default 4. Only files above rclone's 200 MiB multipart cutoff (the `hadron` dump) are affected; each buffers 16 x 16 MiB = 256 MiB of RAM, three at once (this run's and two missed hours' in the 3 h window: 768 MiB), four at the window's edge (1 GiB; `--transfers 4` allows no more). The listings and the promote do not take these flags.
- **A step hits its bound.** The run fails (exit 124), the EXIT trap prunes as usual, and this run's files stay local under their final names for the next run's upload or catch-up.
- **The backstop fires.** systemd sends SIGTERM to every process of the run; the script exits 143 after its EXIT trap (staging removed, prune with its 1 min listing bound, about 90 s at worst, inside `TimeoutStopSec=120s`). Killed during a dump, nothing gets a final name.
- **A promote cut short** leaves part of that day's files in `daily/`/`weekly/`; later runs that day skip it (accepted limit). A promote that completes but finds fewer files in the tier than the run published fails the run.
- **Catch-up order.** rclone takes files in name order with `--transfers 1`; if one old dump ever needs longer than the catch-up's limit (at most 12 min, less when the budget is short), it is retried first each run and blocks the rest. A 1.94 GiB `hadron` dump needs about 25 min at 1.3 MiB/s, so a catch-up of it only finishes at the raised throughput (#34); the log names the run's exit and `catch-up: incomplete` so it is visible.
- **A cut-short upload** may leave incomplete multipart parts in the bucket unless the bucket has an abort-incomplete-multipart rule (not checked; #27).
- **Upload log (#30).** The two upload copies (this run's and the catch-up) run with `--stats 1m --stats-one-line -v`, so `journalctl -u pg-backup.service` shows one rclone `INFO` line a minute with bytes moved, percent, rate and ETA (for example `INFO  :   310 MiB / 548 MiB, 57%, 1.402 MiB/s, ETA 2m49s`), plus one line per file copied and any retry or timeout error. A steady low rate points at I/O starvation, 0 B/s stretches with errors at the network or object storage (#27). Volume: at most about 27 stats lines a run, plus one per file. The listings and the promote log as before. `-v` prints file names and errors, not the remote's credentials.
- **Not changed here:** `IOSchedulingClass=idle`; whether it causes the slow uploads is #27.

`test-pg-backup.sh` covers, against a fake bucket: failed producers, staging, a refused second run in the same minute, upload failure, SIGTERM to the script alone and to the whole run (mid-dump and mid-upload), a SIGKILL leftover, each bound firing, the catch-up and its 48 h limit, the install marker, the first runs after an install (#39), a short promote, the upload flags (#30, #34), the size-derived upload limit (with its listing failing, a file offsite at another size and one past the 3 h window, #36) and the run budget, including a Sunday with both promotes owed (#34). Not covered: a promote listing failure, an `ln` failure mid-publish, and real rclone's size+modtime comparison: the fake compares size only, and so does the sizing of the upload limit, which therefore counts too few bytes when rclone re-sends a file whose size matches but whose modtime differs. Needs bash 4.4+ (the script refuses older).

Hetzner's nightly **server snapshots** (enabled separately) also capture
`/root/backup` at daily granularity. The offsite leg here adds hourly
granularity and a logical, portable copy (snapshots are block-level and
won't help with logical/app-level corruption).

## Files

| File | Installed at |
|---|---|
| `pg-backup.sh` | `/usr/local/sbin/pg-backup.sh` (mode 0755) |
| `pg-backup.service` | `/etc/systemd/system/pg-backup.service` |
| `pg-backup.timer` | `/etc/systemd/system/pg-backup.timer` (enabled) — `OnCalendar=*-*-* *:15:00 UTC` |

## Offsite prerequisites (one-time)

The upload uses [rclone](https://rclone.org/) with an S3 remote named
`hetzner` pointing at Hetzner Object Storage.

```bash
ssh root@alpha 'apt-get install -y rclone'
```

`/root/.config/rclone/rclone.conf` (mode **0600**, root-only) holds the
remote. **Credentials are NOT committed to this repo** — they live only on
the host (Doppler-managed is the eventual home). The config shape:

```ini
[hetzner]
type = s3
provider = Other
access_key_id = <HETZNER_OBJECT_STORAGE_ACCESS_KEY>
secret_access_key = <HETZNER_OBJECT_STORAGE_SECRET>
endpoint = https://nbg1.your-objectstorage.com
region = nbg1
acl = private
```

Bucket `baragaun-alpha-backups` must exist (created in the Hetzner console, 2026-10-28) with lifecycle rules expiring `hourly/` after 3 days, `daily/` after 30 and `weekly/` after 90. The old bucket `hadron-internal/alpha/` is no longer written.

> **Note — same-provider offsite leg.** alpha is itself a Hetzner host, so
> Hetzner Object Storage shares the provider. That's an accepted convenience
> tradeoff for this baseline; spec 001 deliberately targets Backblaze B2 to
> satisfy the 3-2-1 "different provider" goal.

## Install / update

```bash
scp hosts/alpha/backup/pg-backup.sh root@alpha:/usr/local/sbin/pg-backup.sh
scp hosts/alpha/backup/pg-backup.{service,timer} root@alpha:/etc/systemd/system/
ssh root@alpha 'chmod 755 /usr/local/sbin/pg-backup.sh && systemctl daemon-reload && systemctl enable --now pg-backup.timer'
```

Before installing a change, run `bash hosts/alpha/backup/test-pg-backup.sh`
locally. It stubs the Postgres and rclone commands in a temporary directory;
it does not contact alpha or Object Storage.

## Operate

```bash
ssh root@alpha systemctl start pg-backup.service        # run now
ssh root@alpha systemctl list-timers pg-backup.timer    # next run
ssh root@alpha journalctl -u pg-backup.service -n 30    # last log
ssh root@alpha 'rclone ls hetzner:baragaun-alpha-backups/hourly/ | tail'   # offsite contents
ssh root@alpha PG_BACKUP_PRUNE_ONLY=1 PG_BACKUP_PRUNE_DRY=1 /usr/local/sbin/pg-backup.sh   # what the local prune would delete
```

## Restore

Dumps are Postgres custom format (`-Fc`), restored with `pg_restore`. `/root`
is `0700`, so the `postgres` user cannot open files there directly — feed every
file via shell redirection (`<`) so the root shell opens it before privileges
drop to `postgres` (same trick the backup script uses).

```bash
# If restoring from offsite, pull the dump into /root/backup first:
ssh root@alpha 'rclone copy hetzner:baragaun-alpha-backups/hourly/hadron-alpha-<TS>.dump /root/backup/'   # or daily/, weekly/

# Inspect the TOC
sudo -u postgres pg_restore -l < /root/backup/hadron-alpha-<TS>.dump | head

# Restore roles first if rebuilding from scratch
sudo -u postgres psql < /root/backup/globals-alpha-<TS>.sql

# Restore into a fresh DB (dumps are made WITHOUT --clean)
sudo -u postgres createdb hadron_restore -O hadron
sudo -u postgres pg_restore -d hadron_restore < /root/backup/hadron-alpha-<TS>.dump
```

**Encrypted columns won't decrypt** unless `HADRON_ENCRYPTION_KEY` matches
the producing host — a restore elsewhere yields ciphertext for those
columns (same caveat as `hadron-server`'s `db:dev-from-prod`).

## Limitations / next steps

- **No failure alerting.** A failing run is only visible in `journalctl`.
  Cheapest fix: a healthchecks.io dead-man's-switch pinged at the end of
  `pg-backup.sh` (and `OnFailure=` on the unit).
- **Installing over the old script:** files the old script left are never uploaded by this one (install marker). Ones already offsite are pruned as before. One that is not offsite raises `stale-local:` after 10 h: check it with `pg_restore -l`, then upload it by hand (`rclone copy`) if it is good or delete it if it is truncated. Check alpha's bash first (`bash --version`, 4.4 or later).
- **Disk headroom.** On 2026-11-07, two days of hourly dumps (1.4 GB each) held 59 GB with the root disk at 80%. That prompted the 12-hour local retention, cut to 8 hours on 2026-11-30 at 87%. The local set now grows only with dump size, about 8 × the dump size. The host manager's prod-health tick reports above 85%.
- **MongoDB is not yet covered** (no `mongodump` timer).
- **Host config** (Komodo/Traefik/certs under `/root/komodo/`) is not yet
  in any backup — easy add: tar it into the same job.
