#!/bin/bash
# Builds the session holder and tests it: on a Mac with sanitizers, which needs
# vendor/ghostty/zig-out (scripts/build-ghostty.sh); on Linux the way linux.sh does.
set -euo pipefail
cd "$(dirname "$0")"
GHOSTTY=../../../vendor/ghostty
FAST="-DSTART_SECONDS=8 -DBEAT_SECONDS=1 -DSILENCE_SECONDS=4 -DRETRY_SECONDS=.2"
if [ "$(uname)" = Linux ]; then
  CPU=$(uname -m)
  ./linux.sh "$CPU"
  LIB="$GHOSTTY/zig-out-linux/$CPU/lib/libghostty-vt.a"
  OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
  CC="${ZIG:-zig} cc -target $CPU-linux-musl -static -D_GNU_SOURCE -Wall -O2 -I$GHOSTTY/include"
  $CC -std=c17 -o "$OUT/test_state" state.c test_state.c "$LIB"
  $CC -std=c17 $FAST -o "$OUT/holder" state.c holder.c "$LIB"
  $CC -std=gnu17 -o "$OUT/test_holder" test_holder.c
  "$OUT/test_state" fixtures/*.vt
  "$OUT/test_holder" "$OUT/holder" "$@"
  exit
fi
LIB="$GHOSTTY/zig-out/lib/libghostty-vt.a"   # by path: a dylib sits next to it
[ -f "$LIB" ] || { echo "error: $LIB missing — run scripts/build-ghostty.sh"; exit 1; }
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
CC="xcrun clang -std=c17 -Wall -Wextra -Werror -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -mmacosx-version-min=14.0 -I$GHOSTTY/include"
$CC -o "$OUT/test_state" state.c test_state.c "$LIB" &
$CC $FAST -o "$OUT/holder" state.c holder.c remote.c "$LIB" &
xcrun clang -std=gnu17 -O1 -Wall -o "$OUT/test_holder" test_holder.c &
xcrun clang -std=gnu17 -O1 -Wall -o "$OUT/test_remote" test_remote.c &
for job in $(jobs -p); do wait "$job"; done
"$OUT/test_state" fixtures/*.vt
# The sanitizer hoards freed memory, and one test watches the holder's size.
export ASAN_OPTIONS=quarantine_size_mb=1
"$OUT/test_holder" "$OUT/holder" "$@" & holder=$!
# Every test runs at once; a CI runner with three cores can't take both suites together.
[ "$(sysctl -n hw.ncpu)" -ge 8 ] || { wait $holder || failed=1; holder=; }
"$OUT/test_remote" "$OUT/holder" "$@" || failed=1
[ -z "$holder" ] || wait "$holder" || failed=1   # both, whatever the other says: they run from $OUT
exit ${failed:-0}
