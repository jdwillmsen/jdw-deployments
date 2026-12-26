#!/bin/bash
# Fetches the map's earlier renderer build from the configured store.
# MODE=check proves it can be fetched and unpacked, and writes nothing that
# outlives the pod. MODE=restore puts it back on the map's volume.
#
# It deletes only staging directories of its own: a damaged install is moved
# aside.
set -euo pipefail
set +x
umask 022

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

case "${MODE:?}" in check | restore) ;; *) fail "MODE must be check or restore" ;; esac
: "${S3_ENDPOINT:?}" "${S3_REGION:?}" "${S3_BUCKET:?}" "${S3_OBJECT:?}" "${ARCHIVE_SHA256:?}" "${BUILD_DIR:?}"
[[ $BUILD_DIR =~ ^[0-9a-f]{64}$ ]] || fail "BUILD_DIR must be a sha256, the name the map looks the build up by"

work=$(mktemp -d)
staging=
cleanup() {
  [ -z "$staging" ] || rm -rf "$staging"
  rm -rf "$work"
}
trap cleanup EXIT

aws --endpoint-url "$S3_ENDPOINT" --ca-bundle "${S3_CA_FILE:?}" --region "${S3_REGION:?}" \
  s3api get-object --bucket "$S3_BUCKET" --key "$S3_OBJECT" "$work/archive.tar.gz" >/dev/null ||
  fail "the copy could not be fetched"
got=$(sha256sum "$work/archive.tar.gz" | cut -d' ' -f1)
[ "$got" = "$ARCHIVE_SHA256" ] || fail "the copy has sha256 $got, not $ARCHIVE_SHA256; nothing was written"

# By mode bits, not by access: a scratch volume may forbid running programs.
runnable() { [ -f "$1" ] && [ -n "$(find "$1" -perm -u+x)" ]; }

unpack() {
  # The archive holds one directory, whatever it is called.
  tar -xzf "$work/archive.tar.gz" -C "$1" --strip-components=1 --no-same-owner
  [ -f "$1/unmined-cli" ] || fail "the archive holds no unmined-cli"
  runnable "$1/unmined-cli" || fail "unmined-cli in the archive is not executable"
}

# Whether every file of the archive is in a directory, byte for byte. Files the
# renderer wrote beside them are no fault.
holds() {
  local from=$1 into=$2 f
  while IFS= read -r -d '' f; do
    cmp -s "$from/$f" "$into/$f" || return 1
  done < <(cd "$from" && find . -type f -print0)
  runnable "$into/unmined-cli"
}

if [ "$MODE" = check ]; then
  mkdir "$work/unpacked"
  unpack "$work/unpacked"
  echo "OK: the copy was fetched, its sha256 matches and it unpacks; nothing was written to the map"
  exit 0
fi

tools=${TOOLS_DIR:?}
[ -d "$tools" ] || fail "no $tools: this is not a map volume that has installed a renderer"
# A killed run leaves its staging directory. One older than a run may last is
# nobody's any more; its name carries when it was made.
now=$(date +%s)
for old in "$tools"/.restore-*; do
  made=${old##*/.restore-}
  made=${made%%-*}
  if [[ $made =~ ^[0-9]+$ ]] && [ -d "$old" ] && [ $((now - made)) -gt "${MAX_RUN_SECONDS:?}" ]; then
    rm -rf "$old"
    echo "removed what an earlier interrupted run left"
  fi
done
# Neither name is one the map sweeps or picks a build from.
staging=$(mktemp -d "$tools/.restore-$now-XXXXXX")
chmod 755 "$staging"
unpack "$staging"

dest=$tools/$BUILD_DIR
if [ -e "$dest" ]; then
  if holds "$staging" "$dest"; then
    echo "OK: the build is already there and matches the copy; nothing was changed"
    exit 0
  fi
  aside=$dest.failed-$(date -u +%Y%m%dT%H%M%SZ)
  mv -T "$dest" "$aside"
  echo "the build that was there did not match the copy; it is kept as ${aside##*/}"
fi
mv -T "$staging" "$dest"
staging=
echo "OK: restored the build to ${dest##*/}; the map finds it on its next cycle, with no restart"
