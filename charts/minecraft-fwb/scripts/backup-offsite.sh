#!/bin/sh
# Copies the newest world archives from the backup claim to the owner's Drive,
# encrypted client-side. A failure is recorded in $RESULT_DIR/failed and the
# script still exits 0: the publish step turns a recorded failure into a failed
# Job only after it has published what did verify, so one bad run keeps the
# last good freshness value ageing instead of overwriting it.
set -eu

: "${RCLONE_CONFIG:?}" "${RESULT_DIR:?}" "${SRC:?}" "${DEST:?}"
: "${DRIVE_RAW:?}" "${DRIVE_ROOT:?}" "${KEEP:?}"
: "${DRIVE_BUDGET_BYTES:?}" "${DRIVE_MIN_FREE_BYTES:?}"
: "${MIN_BYTES:?}" "${MAX_AGE_SECONDS:?}" "${BACKUP_JOB:?}"
: "${REGRESS_PCT:?}" "${ACK_DIR:?}"

mkdir -p "$RESULT_DIR"
: > "$RESULT_DIR/failed"
rm -f "$RESULT_DIR/world.prom" "$RESULT_DIR/world.gauges"

note() { echo "$*"; }
fail() { echo "FAIL: $*" >&2; echo "$*" >> "$RESULT_DIR/failed"; }

num() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
}

for v in "$KEEP" "$DRIVE_BUDGET_BYTES" "$DRIVE_MIN_FREE_BYTES" "$MIN_BYTES" "$MAX_AGE_SECONDS" "$REGRESS_PCT"; do
  num "$v" || { fail "setting '$v' is not a number"; exit 0; }
done
[ "$KEEP" -ge 1 ] || { fail "KEEP must be at least 1"; exit 0; }

# Exit 3 is rclone's "directory not found", which for a destination that has
# never been written is an empty listing rather than an error. Anything else
# non-zero is a real failure and must not read as "nothing there".
names() {
  set +e
  out="$(rclone lsf "$1" --files-only --max-depth 1 --include "$2")"
  rc=$?
  set -e
  case "$rc" in
    0) [ -z "$out" ] || printf '%s\n' "$out" | sort ;;
    3) : ;;
    *) return "$rc" ;;
  esac
}

size_of() {
  set +e
  out="$(rclone lsf "$1" --files-only --max-depth 1 --format s --include "$2")"
  rc=$?
  set -e
  case "$rc" in
    0) printf '%s' "$out" ;;
    3) : ;;
    *) return "$rc" ;;
  esac
}

json_num() {
  tr -d ' \n' | sed -n "s/.*\"$1\":\([0-9]*\).*/\1/p"
}

used_bytes() {
  set +e
  out="$(rclone size "$1" --json)"
  rc=$?
  set -e
  case "$rc" in
    0) printf '%s' "$out" | json_num bytes ;;
    3) echo 0 ;;
    *) return "$rc" ;;
  esac
}

# The stamp in the name is when the world was copied, which is the age that
# matters for recovery; upload time says nothing about how much a restore loses.
stamp_epoch() {
  s="$(printf '%s' "$1" | sed -n 's/^fwb-\([0-9]\{8\}T[0-9]\{6\}Z\)\.tar\.gz$/\1/p')"
  [ -n "$s" ] || return 1
  date -u -D '%Y%m%dT%H%M%SZ' -d "$s" +%s
}

# The budget covers the whole Drive folder, which the database dumps share, so
# it is the folder's size that is read, not this job's own subfolder.
drive_guard() {
  need="$1"
  used="$(used_bytes "$DRIVE_RAW")" || used=""
  free="$(rclone about "$DRIVE_ROOT" --json | json_num free)" || free=""
  if ! num "$used" || ! num "$free"; then
    fail "drive: cannot read folder size ('$used') or free space ('$free'); refusing to upload"
    return 1
  fi
  {
    echo "offsite_remote_used_bytes{remote=\"drive\"} $used"
    echo "offsite_remote_free_bytes{remote=\"drive\"} $free"
  } > "$RESULT_DIR/world.gauges"
  if [ $((used + need)) -gt "$DRIVE_BUDGET_BYTES" ]; then
    fail "drive: $used used + $need to add exceeds the $DRIVE_BUDGET_BYTES byte budget"
    return 1
  fi
  if [ $((free - need)) -lt "$DRIVE_MIN_FREE_BYTES" ]; then
    fail "drive: $free free minus $need to add leaves less than $DRIVE_MIN_FREE_BYTES"
    return 1
  fi
}

meta_num() {
  printf '%s\n' "$1" | sed -n "s/^$2=\([0-9]*\)$/\1/p" | head -n 1
}

# Says why the older copies must be kept, or nothing. Size cannot tell a whole
# world from a gutted one, so this reads what the backup recorded in each .meta,
# and holds on the same signs the retention of the archives on the claim does.
expiry_hold() {
  newest_meta="$1.meta"
  metas="$2"
  base=""
  if [ -f "$ACK_DIR/baseline" ]; then
    base="$(tr -d ' \n' < "$ACK_DIR/baseline")"
    case "$base" in
      [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
      *) base="" ;;
    esac
  fi
  max=0
  newest=""
  lost=""
  for m in $metas; do
    st="${m#fwb-}"
    st="${st%%.*}"
    # Older than an acknowledged baseline is a world that was meant to shrink.
    if [ -n "$base" ] && [ "$st" != "$base" ] \
      && [ "$(printf '%s\n%s\n' "$st" "$base" | sort | head -n 1)" = "$st" ]; then
      continue
    fi
    text="$(rclone cat "$DEST/$m")" || { echo "cannot read $m"; return 0; }
    c="$(meta_num "$text" chunks)"
    if [ -n "$c" ] && [ "$c" -gt "$max" ]; then max="$c"; fi
    if [ "$m" = "$newest_meta" ]; then
      newest="$c"
      lost="$(meta_num "$text" lost)"
    fi
  done
  if [ -z "$newest" ]; then
    echo "$1 has no chunk count"
  elif [ $((newest * 100)) -lt $((max * (100 - REGRESS_PCT))) ]; then
    echo "$1 holds $newest chunks against $max off-site"
  elif [ -n "$lost" ] && [ "$lost" != 0 ]; then
    echo "$1 was taken with $lost chunks in the loss ledger"
  fi
}

sync_world() {
  all="$(names "$SRC" 'fwb-????????T??????Z.tar.gz')" \
    || { fail "world: cannot list $SRC"; return 1; }
  wanted="$(printf '%s\n' "$all" | tail -n "$KEEP")"
  [ -n "$wanted" ] || { fail "world: no archive found in $SRC"; return 1; }

  # Each archive travels with its .meta, which records whether it was
  # quiesced and its chunk count; a missing meta is not an error.
  items=""
  for a in $wanted; do
    items="$items $a"
    sm="$(size_of "$SRC" "$a.meta")" || { fail "world: cannot size $a.meta"; return 1; }
    [ -z "$sm" ] || items="$items $a.meta"
  done

  need=0
  todo=""
  damaged=""
  for n in $items; do
    sb="$(size_of "$SRC" "$n")" || { fail "world: cannot size $n"; return 1; }
    num "$sb" || { fail "world: source size of $n is '$sb'"; return 1; }
    rb="$(size_of "$DEST" "$n")" || { fail "world: cannot list $DEST"; return 1; }
    if [ "$rb" != "$sb" ]; then
      # An upload replaces the off-site file of the same name, so the source is
      # judged before any byte moves, not by what lands.
      case "$damaged" in *" ${n%.meta} "*) continue ;; esac
      why=""
      if num "$rb" && [ "$sb" -lt "$rb" ]; then
        why="is smaller ($sb bytes) than the copy off-site ($rb)"
      else
        case "$n" in
          *.meta) ;;
          *)
            if [ "$sb" -lt "$MIN_BYTES" ]; then
              why="is $sb bytes, below the $MIN_BYTES floor"
            elif ! gzip -t "$SRC/$n"; then
              why="does not decompress"
            fi ;;
        esac
      fi
      if [ -n "$why" ]; then
        damaged="$damaged $n "
        fail "world: not uploading $n: the source $why"
        continue
      fi
      # Budgeted at its encrypted size: crypt adds a 32-byte header and 16
      # bytes per 64 KiB block, and the budget and reserve are Drive's bytes.
      need=$((need + sb + 32 + (sb + 65535) / 65536 * 16))
      todo="$todo $n"
    fi
  done

  if [ -n "$todo" ]; then
    # One check for the whole set before any byte moves, so a refusal never
    # leaves half of it uploaded.
    drive_guard "$need" || return 1
    for n in $todo; do
      rclone copyto "$SRC/$n" "$DEST/$n" --transfers 1 \
        || { fail "world: copy of $n failed"; return 1; }
    done
  else
    note "world: every wanted file is already off-site"
  fi

  # Success is the copy being there at the source's size, checked after the
  # fact: rclone copy exits 0 having copied nothing.
  verified=1
  for n in $items; do
    sb="$(size_of "$SRC" "$n")"
    rb="$(size_of "$DEST" "$n")" || { fail "world: cannot list $DEST"; return 1; }
    floor=0
    case "$n" in *.meta) ;; *) floor="$MIN_BYTES" ;; esac
    if [ "$rb" != "$sb" ] || ! num "$rb" || [ "$rb" -lt "$floor" ]; then
      fail "world: $n is '$sb' bytes at the source but '$rb' off-site (floor $floor)"
      verified=0
    fi
  done

  newest="$(printf '%s\n' "$wanted" | tail -n 1)"
  nb="$(size_of "$DEST" "$newest")" || { fail "world: cannot list $DEST"; return 1; }
  nsrc="$(size_of "$SRC" "$newest")"
  if [ "$nb" = "$nsrc" ] && num "$nb" && [ "$nb" -ge "$MIN_BYTES" ]; then
    ts="$(stamp_epoch "$newest")" || { fail "world: cannot read a stamp from $newest"; return 1; }
    {
      echo "backup_last_success_timestamp_seconds{backup_job=\"$BACKUP_JOB\",artifact=\"world\"} $ts"
      echo "backup_last_artifact_bytes{backup_job=\"$BACKUP_JOB\",artifact=\"world\"} $nb"
      echo "backup_max_age_seconds{backup_job=\"$BACKUP_JOB\",artifact=\"world\"} $MAX_AGE_SECONDS"
      echo "backup_min_artifact_bytes{backup_job=\"$BACKUP_JOB\",artifact=\"world\"} $MIN_BYTES"
    } > "$RESULT_DIR/world.prom"
    note "world: $newest verified off-site, $nb bytes"
  else
    fail "world: $newest is '$nsrc' bytes at the source but '$nb' off-site on the second read"
    verified=0
  fi

  # Expiry is permanent and named per file inside world/: nothing here can
  # reach the database dumps or anything else on the account, and a trashed
  # copy would keep counting against the quota for 30 days. It runs only when
  # the full set of KEEP archives verified, and removes only archive and meta
  # names whose stamp is strictly older than the oldest wanted archive, so
  # off-site can never fall below KEEP archives, and copies newer than the
  # source's (a source that shrank or was restored from an older state) stay.
  [ "$verified" = 1 ] || return 1
  count="$(printf '%s\n' "$wanted" | wc -l | tr -d ' ')"
  if [ "$count" != "$KEEP" ]; then
    note "world: only $count of $KEEP archives at the source; not expiring anything"
    return 0
  fi
  ostamp="$(printf '%s\n' "$wanted" | head -n 1 | sed 's/^fwb-\(.*\)\.tar\.gz$/\1/')"
  held_a="$(names "$DEST" 'fwb-????????T??????Z.tar.gz')" || { fail "world: cannot list $DEST"; return 1; }
  held_m="$(names "$DEST" 'fwb-????????T??????Z.tar.gz.meta')" || { fail "world: cannot list $DEST"; return 1; }
  # Expiry trusts this listing, the last read before it deletes: every wanted
  # archive must still be in it, or an archive that vanished mid-run would
  # leave fewer than KEEP off-site once the older ones go.
  for a in $wanted; do
    printf '%s\n' "$held_a" | grep -qxF "$a" \
      || { fail "world: $a is missing off-site at expiry; not expiring anything"; return 1; }
  done
  held="$held_a
$held_m"
  # Names carry no spaces; globbing off and newline-only splitting make a
  # surprising name inert rather than expanded.
  oldifs="$IFS"
  IFS='
'
  set -f
  old=""
  for n in $held; do
    [ -n "$n" ] || continue
    st="${n#fwb-}"
    st="${st%%.*}"
    lowest="$(printf '%s\n%s\n' "$st" "$ostamp" | sort | head -n 1)"
    if [ "$lowest" = "$st" ] && [ "$st" != "$ostamp" ]; then
      old="$old$n
"
    fi
  done
  if [ -n "$old" ]; then
    why="$(expiry_hold "$newest" "$held_m")"
    if [ -n "$why" ]; then
      set +f
      IFS="$oldifs"
      fail "world: expiry held, keeping every older copy: $why"
      return 1
    fi
  fi
  for n in $old; do
    rclone deletefile "$DEST/$n" --drive-use-trash=false \
      || { set +f; IFS="$oldifs"; fail "world: could not delete expired $n"; return 1; }
    note "world: expired $n"
  done
  set +f
  IFS="$oldifs"
}

sync_world || :
exit 0
