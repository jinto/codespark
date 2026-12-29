#!/bin/bash
# Builds the session holder for Linux servers: static executables, one archive per CPU.
#
#   linux.sh [x86_64 | aarch64]...      both when none is named
#
# Leaves vendor/ghostty/zig-out-linux/codespark-sessions-<cpu>.tar.gz. Done at once
# when nothing it is made from has changed, so every app build can call it.
set -euo pipefail
cd "$(dirname "$0")"
GHOSTTY=$(cd ../../../vendor/ghostty && pwd)
OUT="$GHOSTTY/zig-out-linux"
[ $# -gt 0 ] || set -- x86_64 aarch64

# The versioned keg comes first, as in scripts/build-ghostty.sh.
ZIG=${ZIG:-}
[ -n "$ZIG" ] || for c in /opt/homebrew/opt/zig@0.17/bin/zig "$(command -v zig || true)"; do
  [ -x "$c" ] && ZIG=$c && break
done
[ -n "$ZIG" ] || { echo "error: zig not found. brew install zig@0.17"; exit 1; }

# From Xcode the environment describes a Mac target; none of it is meant for this one.
clean() { env -i HOME="$HOME" PATH="$PATH" ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} "$@"; }

build() {
  local cpu=$1 target=$1-linux-musl here="$OUT/$1" pin
  # Its own prefix and cache: the archive has the same name as the Mac's, which a
  # shared zig-out would replace under the app.
  pin=$(git -C "$GHOSTTY" rev-parse HEAD)
  if [ "$(cat "$here/pin" 2>/dev/null)" != "$pin" ]; then
    rm -rf "$here"; mkdir -p "$here"
    (cd "$GHOSTTY" && clean "$ZIG" build -Demit-lib-vt=true -Dtarget="$target" -Doptimize=ReleaseFast --prefix "$here" --cache-dir "$here/cache")
    rm -rf "$here/cache"   # 250 MB, and next to be used when the pin moves
    echo "$pin" > "$here/pin"
  fi
  local made
  made=$(cat "$here/pin" state.h state.c wire.h holder.c linux.sh | git hash-object --stdin)
  [ "$(cat "$here/made" 2>/dev/null)" = "$made" ] && [ -f "$OUT/codespark-sessions-$cpu.tar.gz" ] && return
  clean "$ZIG" cc -target "$target" -static -s -D_GNU_SOURCE -std=c17 -Wall -Wextra -Werror -O2 -I"$GHOSTTY/include" \
    -o "$here/codespark-sessions" state.c holder.c "$here/lib/libghostty-vt.a"
  # The same input has to give the same bytes: servers name their copy after them.
  touch -t 202601010000 "$here/codespark-sessions"
  (cd "$here" && COPYFILE_DISABLE=1 tar --format ustar -cf - codespark-sessions) \
    | gzip -9n > "$here/archive"
  mv "$here/archive" "$OUT/codespark-sessions-$cpu.tar.gz"
  echo "$made" > "$here/made"
}

jobs=()
for cpu in "$@"; do build "$cpu" & jobs+=($!); done
for job in "${jobs[@]}"; do wait "$job"; done
