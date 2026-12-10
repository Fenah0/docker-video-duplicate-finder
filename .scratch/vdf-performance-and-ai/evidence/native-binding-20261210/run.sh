#!/bin/bash
# Compare VDF process-mode vs native-mode sampling on one folder, read-only.
# Usage: run.sh <host folder> <parallelism>
set -u
W=/tmp/VideoDuplicateFinder/native-test-20261210
SRC="$1"; PAR="${2:-4}"
IMG=jlesage/video-duplicate-finder:latest
for mode in process native; do
  rm -rf "$W/db-$mode"; mkdir -p "$W/db-$mode"
  extra=""; [ "$mode" = native ] && extra="--native-ffmpeg"
  start=$(date +%s.%N)
  docker run --rm --name vdf-native-test-$mode \
    --cpuset-cpus 16-31,48-63 --cpu-shares 256 \
    --entrypoint /cli/vdf-cli \
    -v "$W/cli:/cli:ro" -v "$W/settings.json:/work/settings.json:ro" \
    -v "$W/db-$mode:/db" -v "$SRC:/test:ro" \
    $IMG scan --settings /work/settings.json --include /test --db /db \
    --parallelism "$PAR" --checkpoint-interval 0 $extra > "$W/$mode.log" 2>&1
  rc=$?
  end=$(date +%s.%N)
  echo "$mode rc=$rc seconds=$(echo "$end - $start" | bc)"
  docker run --rm --entrypoint /cli/vdf-cli -v "$W/cli:/cli:ro" -v "$W/db-$mode:/db" \
    $IMG db export --db /db --output /db/export.json >> "$W/$mode.log" 2>&1
  echo "$mode export rc=$?"
done
