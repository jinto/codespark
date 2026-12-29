#!/bin/bash
# Builds the session holder with sanitizers and tests it. Needs vendor/ghostty/zig-out (scripts/build-ghostty.sh).
set -euo pipefail
cd "$(dirname "$0")"
GHOSTTY=../../../vendor/ghostty
LIB="$GHOSTTY/zig-out/lib/libghostty-vt.a"   # by path: a dylib sits next to it
[ -f "$LIB" ] || { echo "error: $LIB missing — run scripts/build-ghostty.sh"; exit 1; }
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT
CC="xcrun clang -std=c17 -Wall -Wextra -Werror -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all -mmacosx-version-min=14.0 -I$GHOSTTY/include"
$CC -o "$OUT/test_state" state.c test_state.c "$LIB" &
$CC -DSTART_SECONDS=8 -DBEAT_SECONDS=1 -DSILENCE_SECONDS=4 -DRETRY_SECONDS=.2 -o "$OUT/holder" state.c holder.c remote.c "$LIB" &
xcrun clang -std=gnu17 -O1 -Wall -o "$OUT/test_holder" test_holder.c &
xcrun clang -std=gnu17 -O1 -Wall -o "$OUT/test_remote" test_remote.c &
for job in $(jobs -p); do wait "$job"; done
"$OUT/test_state" fixtures/*.vt
# The sanitizer hoards freed memory, and one test watches the holder's size.
ASAN_OPTIONS=quarantine_size_mb=1 "$OUT/test_holder" "$OUT/holder" "$@" &
ASAN_OPTIONS=quarantine_size_mb=1 "$OUT/test_remote" "$OUT/holder" "$@" || failed=1
wait $! || failed=1   # both, whatever the other says: they run from $OUT
exit ${failed:-0}
