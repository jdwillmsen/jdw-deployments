#!/usr/bin/env python3
"""Retention and per-archive metrics for the FWB nightly archives.

Age alone is not a safe reason to delete a world backup: a loss that goes
unnoticed for longer than the window rotates the last good archive out. This
decides what may go from what each archive holds, not only how old it is.

Subcommands:
  census   read the map's /metrics on stdin, print "chunks=N lost=M"
  trim     decide, delete (unless --dry-run) and write the Prometheus text
"""
import argparse
import glob
import os
import re
import sys
import tempfile
import time

ARCHIVE_RE = re.compile(r"^fwb-(\d{8}T\d{6}Z)\.tar\.gz$")
STAMP_RE = re.compile(r"^\d{8}T\d{6}Z$")
DAY_RE = re.compile(r"^\d{8}$")
SAMPLE_RE = re.compile(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{[^}]*\})?\s+(\S+)")
HOLD_REASONS = ("world-loss-ledger", "chunk-regression", "chunks-unknown")


def census(text, max_age, now):
    chunks = lost = 0
    seen_chunks = False
    stamp = None
    for line in text.splitlines():
        m = SAMPLE_RE.match(line)
        if not m:
            continue
        name, _, value = m.groups()
        try:
            v = float(value)
        except ValueError:
            continue
        if name == "mcmap_world_chunks":
            chunks += int(v)
            seen_chunks = True
        elif name == "mcmap_world_chunks_lost":
            lost += int(v)
        elif name == "mcmap_world_census_last_success_timestamp_seconds":
            stamp = v
    # A count the census took hours ago describes some other world. Better no
    # number than a plausible wrong one: retention treats "unknown" as a reason
    # to keep everything.
    if not seen_chunks or stamp is None or now - stamp > max_age:
        return ""
    return "chunks=%d lost=%d" % (chunks, lost)


def read_meta(path):
    """The sidecar's fields, or None if it is there and cannot be read."""
    meta = {}
    try:
        with open(path) as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                if sep:
                    meta[k] = v
    except FileNotFoundError:
        pass
    except (OSError, ValueError) as e:
        print("WARNING: cannot read %s, keeping its archive this run: %s" % (path, e), file=sys.stderr)
        return None
    return meta


def as_int(v):
    return int(v) if v is not None and re.fullmatch(r"\d+", v) else None


def load(dirpath, backfill):
    archives = []
    for path in glob.glob(os.path.join(dirpath, "fwb-????????T??????Z.tar.gz")):
        m = ARCHIVE_RE.match(os.path.basename(path))
        if not m:
            continue
        meta = read_meta(path + ".meta")
        unreadable = meta is None
        meta = meta or {}
        q = meta.get("quiesced")
        a = {
            "stamp": m.group(1),
            "path": path,
            "bytes": os.path.getsize(path),
            "quiesced": int(q) if q in ("0", "1") else None,
            # A recorded count wins over a backfilled one: the job measured it
            # the night it was taken, an operator's figure is for archives that
            # predate the measurement.
            "chunks": as_int(meta.get("chunks")),
            "ldb_files": as_int(meta.get("ldb_files")),
            "ldb_bytes": as_int(meta.get("ldb_bytes")),
            "ldb_zero": as_int(meta.get("ldb_zero")),
            # Only a mark for the archive's own month counts, or a copied
            # sidecar could expire a recent archive.
            "monthly": m.group(1)[:6] if meta.get("monthly") == m.group(1)[:6] else None,
            "unreadable": unreadable,
        }
        if a["chunks"] is None:
            a["chunks"] = backfill.get(a["stamp"])
        archives.append(a)
    archives.sort(key=lambda a: a["stamp"], reverse=True)
    return archives


def decide(archives, keep, hard_max, protect_pct, regress_pct, lost, baseline, budget=0, reserve=0, budget_only=False,
           spared=()):
    """Returns (delete, protected, held_reasons, max_chunks).

    Integer arithmetic throughout: chunk counts are integers and a float
    threshold would make "within 1%" depend on rounding at the boundary.
    """
    counted = [a for a in archives if a["chunks"] is not None and (not baseline or a["stamp"] >= baseline)]
    max_chunks = max((a["chunks"] for a in counted), default=None)
    protected = {}
    if max_chunks is not None:
        # Only the newest archive at the maximum: a flat stretch (an unvisited
        # world) would otherwise tie every night and protect all of them,
        # leaving nothing deletable and the claim to fill.
        for a in counted:
            if a["chunks"] == max_chunks:
                protected[a["stamp"]] = "highest-chunk-count"
                break
        # Newest first, so the first match is the newest.
        for a in counted:
            if a["quiesced"] == 1 and a["chunks"] * 100 >= max_chunks * (100 - protect_pct):
                protected.setdefault(a["stamp"], "newest-quiesced-near-max")
                break

    held = []
    if lost:
        held.append("world-loss-ledger")
    if archives:
        newest = archives[0]
        if newest["chunks"] is None:
            held.append("chunks-unknown")
        elif max_chunks is not None and newest["chunks"] * 100 < max_chunks * (100 - regress_pct):
            held.append("chunk-regression")

    delete = []
    # Oldest first, from the beyond-window tail only.
    tail = [a for a in archives[keep:] if a["stamp"] not in protected]
    if budget_only:
        pass
    elif not held:
        delete = tail[::-1]
    else:
        # Disk is finite and a full volume fails every backup, which is worse
        # than losing an unprotected old archive. Under a hold only the
        # overflow past hard_max goes, and never a protected archive.
        excess = len(archives) - hard_max
        delete = tail[::-1][:max(excess, 0)]
    # A byte budget on top of the count, because the claim is sized in bytes and
    # an archive has grown from 661 MB to 819 MB since the count was chosen.
    # Same candidates as above: never a protected archive, never one inside the
    # window.
    if budget:
        used = sum(a["bytes"] for a in archives if a not in delete) + reserve
        for a in tail[::-1]:
            if used <= budget:
                break
            if a not in delete:
                delete.append(a)
                used -= a["bytes"]
    # Spared last, never earlier: the rules above then pick exactly the archives
    # they would pick if nothing were kept monthly, so sparing one can only keep
    # more.
    delete = [a for a in delete if a["stamp"] not in spared]
    # An old copy still counts above, and on a night without the baseline one
    # from before an accepted shrink is the "best" archive: it takes the
    # protection and the bytes of a night. So a night goes only if it would go
    # without the old copies as well.
    old_copies = [a for a in archives[keep:] if a["stamp"] in spared]
    if delete and old_copies:
        without = decide([a for a in archives if a not in old_copies], keep, hard_max, protect_pct, regress_pct,
                         lost, baseline, budget, reserve, budget_only)[0]
        delete = [a for a in delete if a in without]
    return delete, protected, held, max_chunks


def month_index(yyyymm):
    return int(yyyymm[:4]) * 12 + int(yyyymm[4:6])


def shift_month(yyyymm, delta):
    idx = month_index(yyyymm) + delta
    year, month = divmod(idx - 1, 12)
    return "%04d%02d" % (year, month + 1)


def parse_now(value):
    if not value:
        return time.strftime("%Y%m%d", time.gmtime())
    if DAY_RE.match(value):
        return value
    if STAMP_RE.match(value):
        return value[:8]
    return ""


def good_monthly(archive, min_bytes):
    # Size floor is the job's own check; a chunk count is only written for a
    # quiesced archive the map counted, which is the chunk-count check.
    return archive["bytes"] >= min_bytes and archive["chunks"] is not None


def select_monthly(archives, months, min_bytes, now_day):
    """Pick one archive per calendar month and name those past `months`.

    The first good archive of the month wins and is not replaced later: a
    monthly copy is a restore point for that month, not the best night in it.
    """
    if months < 1 or not now_day:
        return set(), []
    now_month = now_day[:6]
    oldest = shift_month(now_month, 1 - months)
    kept = {}
    expired = []
    by_month = {}
    for a in sorted(archives, key=lambda x: x["stamp"]):
        month = a["stamp"][:6]
        by_month.setdefault(month, []).append(a)
        if a.get("monthly") and month_index(a["monthly"]) < month_index(oldest):
            expired.append(a)
    for month, group in by_month.items():
        if month_index(month) < month_index(oldest) or month_index(month) > month_index(now_month):
            continue
        marked = [a for a in group if a.get("monthly") == month]
        if marked:
            kept[month] = marked[0]["stamp"]
            continue
        for a in group:
            if good_monthly(a, min_bytes):
                kept[month] = a["stamp"]
                break
    stamps = set(kept.values())
    expired = [a for a in expired if a["stamp"] not in stamps]
    return stamps, expired


def write_monthly_mark(archive, month):
    path = archive["path"] + ".meta"
    lines = []
    found = False
    try:
        with open(path) as f:
            for line in f:
                if line.startswith("monthly="):
                    lines.append("monthly=%s\n" % month)
                    found = True
                else:
                    lines.append(line if line.endswith("\n") else line + "\n")
    except FileNotFoundError:
        pass
    if not found:
        lines.append("monthly=%s\n" % month)
    # Rename over the meta so a crash cannot leave a half-written file.
    dirpath = os.path.dirname(path) or "."
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        mode = 0o644
    fd, tmp = tempfile.mkstemp(prefix=os.path.basename(path) + ".", dir=dirpath)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as f:
            f.writelines(lines)
        os.rename(tmp, path)
    except Exception:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def metrics(archives, protected, held, max_chunks, deleted_count, lost, job, baseline="", budget=0, claim=None,
            monthly_stamps=None, monthly_on=False):
    L = 'backup_job="%s",artifact="world"' % job
    out = []

    def gauge(name, help_, rows):
        if not rows:
            return
        out.append("# HELP %s %s" % (name, help_))
        out.append("# TYPE %s gauge" % name)
        out.extend("%s{%s} %d" % (name, labels, v) for labels, v in rows)

    def per(key, name, help_):
        gauge(name, help_, [('%s,archive="%s"' % (L, a["stamp"]), a[key]) for a in archives if a[key] is not None])

    per("bytes", "backup_archive_bytes", "Size in bytes of each retained archive.")
    per("chunks", "backup_archive_chunks", "Chunks the map counted in the world when each retained archive was taken. Absent where unknown.")
    per("quiesced", "backup_archive_quiesced", "1 if nothing was writing the world when that archive was copied.")
    per("ldb_files", "backup_archive_ldb_files", "LevelDB table files in each archive. A proxy for chunk count when the map's was unavailable.")
    per("ldb_bytes", "backup_archive_ldb_bytes", "Bytes of LevelDB table files in each archive.")
    per("ldb_zero", "backup_archive_ldb_zero_files", "Zero-byte LevelDB tables in each archive, the signature of a crash that lost written data.")
    gauge("backup_archive_protected",
          "1 if retention will not delete that archive for age: highest chunk count, or newest quiesced within the protect margin of it.",
          [('%s,archive="%s"' % (L, a["stamp"]), 1 if a["stamp"] in protected else 0) for a in archives])
    if max_chunks is not None:
        gauge("backup_archive_chunks_max",
              "Highest chunk count among retained archives at or after the acknowledged baseline. Falls only when that archive is deleted or a baseline is acknowledged.",
              [(L, max_chunks)])
    # The newest archive that has a count, not the newest archive: when a night
    # goes uncounted the series must keep its last value, or an alert reading
    # it would resolve because a measurement is missing rather than because the
    # world recovered.
    counted = [a for a in archives if a["chunks"] is not None and (not baseline or a["stamp"] >= baseline)]
    if counted:
        gauge("backup_last_artifact_chunks", "Chunks in the newest archive that has a count.", [(L, counted[0]["chunks"])])
    gauge("backup_newest_archive_counted", "1 if the newest archive has a chunk count.", [(L, 1 if archives and archives[0]["chunks"] is not None else 0)])
    gauge("backup_archive_total_bytes", "Bytes of all retained archives.", [(L, sum(a["bytes"] for a in archives))])
    monthly_stamps = monthly_stamps or set()
    nightly = [a for a in archives if a["stamp"] not in monthly_stamps]
    monthly = [a for a in archives if a["stamp"] in monthly_stamps]
    gauge("backup_nightly_archive_bytes", "Bytes of retained archives that are not monthly copies.", [(L, sum(a["bytes"] for a in nightly))])
    gauge("backup_monthly_archive_bytes", "Bytes of retained monthly copies.", [(L, sum(a["bytes"] for a in monthly))])
    gauge("backup_monthly_copies", "Monthly copies on disk after this run.", [(L, len(monthly))])
    if monthly_on:
        # A month, not "is this month missing": the value outlives the run that
        # wrote it, and only the reader knows what month it is by then.
        gauge("backup_monthly_newest_month",
              "Month of the newest kept monthly copy as year*12+month, 0 if there is none.",
              [(L, max((month_index(a["stamp"][:6]) for a in monthly), default=0))])
    gauge("backup_archive_monthly",
          "1 if that archive is the kept copy for its month.",
          [('%s,archive="%s",month="%s"' % (L, a["stamp"], a["stamp"][:6]), 1) for a in monthly])
    if budget:
        gauge("backup_retention_budget_bytes", "Bytes the retained archives may occupy before the oldest unprotected are deleted.", [(L, budget)])
    if claim:
        gauge("backup_claim_size_bytes", "Size the filesystem reports for the backup claim.", [(L, claim[0])])
        gauge("backup_claim_available_bytes", "Bytes available on the backup claim after this run.", [(L, claim[1])])
    if lost is not None:
        gauge("backup_world_lost_chunks", "Chunks in the map's loss ledger when the newest archive was taken. Cleared only by an operator's acknowledgement in the map.", [(L, lost)])
    gauge("backup_retention_held",
          "1 if retention is deleting nothing for age, by reason.",
          [('%s,reason="%s"' % (L, r), 1 if r in held else 0) for r in HOLD_REASONS])
    gauge("backup_retention_archives", "Archives on disk after this run's trim.", [(L, len(archives))])
    gauge("backup_retention_deleted", "Archives this run deleted.", [(L, deleted_count)])
    return "\n".join(out) + "\n"


def parse_backfill(path):
    out = {}
    if path and os.path.exists(path):
        with open(path) as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                if not line.strip():
                    continue
                if sep and STAMP_RE.match(k) and v.isdigit():
                    out[k] = int(v)
                else:
                    # An unprotected archive is the cost of a typo here, so say
                    # which line was dropped.
                    print("WARNING: ignoring malformed chunks line %r in the retention acknowledgement" % line.strip(), file=sys.stderr)
    return out


def main(argv):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("census")
    c.add_argument("--max-age", type=int, default=3600)
    t = sub.add_parser("trim")
    t.add_argument("--dir", required=True)
    t.add_argument("--keep", type=int, required=True)
    t.add_argument("--hard-max", type=int, required=True)
    t.add_argument("--protect-pct", type=int, default=1)
    t.add_argument("--regress-pct", type=int, default=2)
    t.add_argument("--lost", default="", help="ledger total at backup time, empty if unknown")
    t.add_argument("--baseline", default="", help="acknowledged baseline stamp; older archives stop counting")
    t.add_argument("--backfill", default="", help="file of STAMP=COUNT for archives taken before counts were recorded")
    t.add_argument("--job", default="backup")
    t.add_argument("--quiet", action="store_true", help="print only deletions, for the pass before the archive is built")
    t.add_argument("--budget-bytes", type=int, default=0)
    t.add_argument("--reserve-bytes", type=int, default=0, help="space the incoming archive and its staging will need")
    t.add_argument("--budget-only", action="store_true", help="delete only to fit the budget; used before the archive is built")
    t.add_argument("--min-bytes", type=int, default=0, help="size floor a monthly copy must already have passed")
    t.add_argument("--monthly-months", type=int, default=12, help="calendar months to keep one monthly copy; 0 disables")
    t.add_argument("--now", default="", help="UTC day YYYYmmdd or stamp; default is today")
    t.add_argument("--metrics-out", default="")
    t.add_argument("--dry-run", action="store_true")
    a = p.parse_args(argv)

    if a.cmd == "census":
        print(census(sys.stdin.read(), a.max_age, time.time()))
        return 0

    if a.baseline and not STAMP_RE.match(a.baseline):
        # Ignored, not fatal: this runs after the archive is written, and a
        # typo must not stop the run publishing. Ignoring it only makes
        # retention stricter, since every old archive keeps counting.
        print("WARNING: ignoring baseline %r, not a YYYYmmddTHHMMSSZ stamp" % a.baseline, file=sys.stderr)
        a.baseline = ""
    if a.keep < 1 or a.hard_max < a.keep:
        print("FATAL: need 1 <= keep <= hard-max", file=sys.stderr)
        return 1
    lost = as_int(a.lost)
    archives = load(a.dir, parse_backfill(a.backfill))
    now_day = parse_now(a.now)
    if a.now and not now_day:
        print("WARNING: ignoring --now %r, not a YYYYmmdd day or stamp" % a.now, file=sys.stderr)
        now_day = parse_now("")
    monthly_stamps, expired_monthly = select_monthly(
        archives, a.monthly_months, a.min_bytes, now_day)
    delete, protected, held, max_chunks = decide(archives, a.keep, a.hard_max, a.protect_pct, a.regress_pct, lost, a.baseline,
                                                 a.budget_bytes, a.reserve_bytes, a.budget_only,
                                                 monthly_stamps | {ar["stamp"] for ar in expired_monthly}
                                                 | {ar["stamp"] for ar in archives if ar["unreadable"]})
    # Expiry is a deletion for age, so it obeys holds and protection like any
    # other. The pre-build pass cannot judge either: it has no ledger total and
    # has not seen tonight's archive.
    if not a.budget_only and not held:
        delete.extend(ar for ar in expired_monthly if ar["stamp"] not in protected)
    for stamp in monthly_stamps:
        protected.setdefault(stamp, "monthly")

    for ar in archives:
        if a.quiet and ar not in delete:
            continue
        status = "delete" if ar in delete else "keep"
        why = protected.get(ar["stamp"], "")
        print("%s %s chunks=%s quiesced=%s%s" % (status, os.path.basename(ar["path"]), ar["chunks"], ar["quiesced"], " (%s)" % why if why else ""))
    if not a.quiet:
        print("max_chunks=%s held=%s" % (max_chunks, ",".join(held) or "no"))
    if held and not a.quiet:
        print("WARNING: retention held (%s); deleting only what exceeds %d archives" % (",".join(held), a.hard_max), file=sys.stderr)

    if not a.dry_run:
        for ar in delete:
            os.remove(ar["path"])
            try:
                os.remove(ar["path"] + ".meta")
            except FileNotFoundError:
                pass
        if not a.budget_only:
            remaining_marks = [ar for ar in archives if ar not in delete and ar["stamp"] in monthly_stamps]
            for ar in remaining_marks:
                month = ar["stamp"][:6]
                # A full claim can refuse even this small write. The metrics
                # below must still tell what this run deleted.
                if ar["monthly"] != month:
                    try:
                        write_monthly_mark(ar, month)
                    except (OSError, ValueError) as e:
                        print("WARNING: cannot mark %s as the copy for %s, the next run tries again: %s"
                              % (os.path.basename(ar["path"]), month, e), file=sys.stderr)
                        continue
                    ar["monthly"] = month
    if a.metrics_out:
        remaining = [ar for ar in archives if ar not in delete]
        try:
            st = os.statvfs(a.dir)
            claim = (st.f_blocks * st.f_frsize, st.f_bavail * st.f_frsize)
        except OSError:
            claim = None
        kept_monthly = {ar["stamp"] for ar in remaining if ar["stamp"] in monthly_stamps}
        text = metrics(remaining, protected, held, max_chunks, len(delete), lost, a.job, a.baseline, a.budget_bytes, claim,
                       kept_monthly, a.monthly_months > 0)
        with open(a.metrics_out, "w") as f:
            f.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
