#!/bin/sh
# Builds the command `rana` for this machine and packs it as OUT/rana-<version>-<os>-<arch>.tar.gz, the name that the
# bundle of the Scala version has. It contains one folder of the same name:
#   bin/rana   the command. It needs no other file, so it can be moved or linked to
#   LICENSE, THIRD-PARTY-NOTICES.txt
# On Linux the command is linked statically with glibc, so it runs on every distribution. (The `memcpy` of musl makes
# programs that work with many short texts up to 1.7 times slower.) This needs libc.a, which is in libc6-dev.
# usage: dist-native.sh OUT
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 1 ] || { echo "usage: dist-native.sh OUT" >&2; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$root"
target=$(rustc -vV | sed -n 's/^host: //p')
# with --target the flags are not for what runs during the build, such as macros, which cannot be static
case $target in
  *-linux-gnu) export RUSTFLAGS="${RUSTFLAGS:-} -C target-feature=+crt-static" ;;
esac
cargo build --release --locked -p rana-cli --target "$target"
command=${CARGO_TARGET_DIR:-target}/$target/release/rana
version=$("$command" --version | sed -n '1s/^rana \([^ ]*\).*/\1/p')
[ -n "$version" ] || { echo "dist-native.sh: no version in the output of rana --version" >&2; exit 1; }
case $target in
  *-linux-*)
    os=linux
    if readelf -lW "$command" | grep -q INTERP || readelf -dW "$command" | grep -q NEEDED; then
      echo "dist-native.sh: $command is not linked statically" >&2
      exit 1
    fi ;;
  *-darwin) os=macos ;;
  *) echo "dist-native.sh: no name for $target" >&2; exit 1 ;;
esac
name=rana-$version-$os-${target%%-*}
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$name/bin"
cp "$command" "$stage/$name/bin/rana"
cp ../LICENSE "$stage/$name/"
python3 tools/notices.py rana-cli "$target" > "$stage/$name/THIRD-PARTY-NOTICES.txt"
chmod -R u=rwX,go=rX "$stage/$name"
tar -C "$stage" -czf "$out/$name.tar.gz" "$name"
echo "$out/$name.tar.gz"
