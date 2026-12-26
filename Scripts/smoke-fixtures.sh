#!/bin/bash
# Makes the smoke-launch targets from the test fixtures and prints one path per
# line: a JPEG, a HEIC, and a folder that holds both and a PNG.
#
#   Scripts/smoke-fixtures.sh <new or empty folder>
#
# There is no RAW target: the project has no RAW sample with a clear licence.
set -eu
[ $# -eq 1 ] || { echo "usage: $0 <folder>" >&2; exit 2; }
fixtures="$(cd "$(dirname "$0")/.." && pwd)/Packages/ShrikeKit/Tests/ShrikeCoreTests/Fixtures"
out="$1"
mkdir -p "$out/jpeg" "$out/heic" "$out/folder"
# Each single photo gets its own folder, so no neighbour can be shown for it.
/bin/cp -f "$fixtures/small.jpg" "$out/jpeg/smoke-photo.jpg"
/bin/cp -f "$fixtures/small.heic" "$out/heic/smoke-photo.heic"
/bin/cp -f "$fixtures/small.jpg" "$fixtures/small.heic" "$fixtures/small.png" "$out/folder/"
printf '%s\n' "$out/jpeg/smoke-photo.jpg" "$out/heic/smoke-photo.heic" "$out/folder"
