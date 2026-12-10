#!/usr/bin/env bash
# SE-TS-003 lab catalog backup (training only)
# Writes one tar archive of SRC_DIR into DEST_DIR, flushes it to disk, and keeps only the newest archive.
set -u
LOG="${LOGS_DIRECTORY:-/tmp}/backup.log"
SRC="${SRC_DIR:?}"; DEST="${DEST_DIR:?}"
s=$(date +%s.%N)
printf 'epoch=%s event=start src=%s dest=%s pid=%s\n' "$(date +%s)" "$SRC" "$DEST" "$$" >> "$LOG"
mkdir -p "$DEST"
out="$DEST/catalog-$(date +%Y%m%d-%H%M%S).tar"
st=ok
# read the catalog from disk, not from memory: drop its pages from the page cache first (the backup must not pollute the cache)
for f in "$SRC"/*; do [[ -f $f ]] && dd if="$f" iflag=nocache count=0 status=none 2>/dev/null; done
tar -cf "$out" -C "$SRC" . 2>>"$LOG" || st=fail
sync -d "$out" 2>/dev/null || sync
mb=$(( $(stat -c %s "$out" 2>/dev/null || echo 0) / 1048576 ))
find "$DEST" -maxdepth 1 -name 'catalog-*.tar' ! -path "$out" -delete 2>/dev/null
e=$(date +%s.%N)
printf 'epoch=%s event=end src=%s dest=%s archive_mb=%s run_seconds=%s status=%s\n' "$(date +%s)" "$SRC" "$DEST" "$mb" \
  "$(awk -v a="$s" -v b="$e" 'BEGIN{printf "%.1f", b-a}')" "$st" >> "$LOG"
[[ $st == ok ]]
