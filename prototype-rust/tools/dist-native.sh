#!/bin/sh
# Builds the command `rana` for this machine and packs it as OUT/rana-<version>-<os>-<arch>.tar.gz, the name that the
# bundle of the Scala version has. It contains one folder of the same name:
#   bin/rana   the command. It needs no other file, so it can be moved or linked to
#   LICENSE, THIRD-PARTY-NOTICES.txt
# usage: dist-native.sh OUT   (Linux: the result runs with the glibc of this machine or a later one)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 1 ] || { echo "usage: dist-native.sh OUT" >&2; exit 2; }
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$root"
cargo build --release --locked -p rana-cli
command=${CARGO_TARGET_DIR:-target}/release/rana
version=$("$command" --version | sed -n '1s/^rana \([^ ]*\).*/\1/p')
[ -n "$version" ] || { echo "dist-native.sh: no version in the output of rana --version" >&2; exit 1; }
target=$(rustc -vV | sed -n 's/^host: //p')
case $target in
  *-linux-*) os=linux ;;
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
