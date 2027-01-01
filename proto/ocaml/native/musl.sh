#!/bin/sh
# musl.sh PREFIX [CC]: makes PREFIX/bin/musl-gcc, a C compiler with musl, and PREFIX/ocaml, the runtime of OCaml and its
# Unix library compiled with it: ocamlopt takes them, and not its own, with `-I PREFIX/ocaml -cc PREFIX/bin/musl-gcc`.
# What ocamlopt itself makes does not depend on the C library. CC is gcc, or one for another processor.
set -e
mkdir -p "$1" && prefix=$(cd "$1" && pwd)
cc=${2:-gcc}
ocaml=5.4.1
[ "$(ocamlfind ocamlopt -version 2>/dev/null || ocamlopt -version)" = $ocaml ] || { echo "this needs OCaml $ocaml" >&2; exit 1; }
where=$(ocamlfind ocamlopt -where 2>/dev/null || ocamlopt -where)
work=$(mktemp -d)
trap 'c=$?; [ $c = 0 ] || tail -40 "$work/log" >&2; rm -rf "$work"; exit $c' EXIT
cd "$work"
get() { # DIR SHA256 URL
  curl -fsSL -o archive "$3"
  echo "$2  archive" | sha256sum -c - >&2
  mkdir "$1"
  tar xf archive -C "$1" --strip-components=1
}
# the release of musl.libc.org and the fixes that Debian has made since, as Ubuntu keeps them
pool=http://archive.ubuntu.com/ubuntu/pool/universe/m/musl
get musl d585fd3b613c66151fc3249e8ed44f77020cb5e6c1e635a616d3f9f82460512a $pool/musl_1.2.6.orig.tar.gz
get debian a01d837ef541178dbe58d30806d3995eaabdd9a02e5d06cf5873ab5b0c9c4159 $pool/musl_1.2.6-2.debian.tar.xz
get ocaml d4528517aaa1a44b8e2b1bc109a1ed0a5e0014f3ddc4feb8906b11a7e063e89a \
  https://github.com/ocaml/ocaml/archive/refs/tags/$ocaml.tar.gz
jobs=$(getconf _NPROCESSORS_ONLN)
(cd musl
 while read -r p; do patch -s -p1 < "../debian/patches/$p"; done < ../debian/patches/series
 CC=$cc ./configure --prefix="$prefix" --syslibdir="$prefix/lib" --disable-shared --enable-wrapper=gcc > /dev/null
 make -s -j"$jobs"
 make -s install) > log 2>&1
(cd ocaml
 # a constant in musl, 8 kB. With AVX-512 or AMX the kernel wants more, and the program would not start
 sed -i 's/SIGSTKSZ/sysconf(_SC_SIGSTKSZ)/; s/^#include "caml\/alloc.h"/#include <unistd.h>\n&/' runtime/signals.c
 ./configure --target="$($cc -dumpmachine)" CC="$prefix/bin/musl-gcc -static" --disable-ocamldoc --disable-ocamltest --disable-debugger --without-zstd
 make -j"$jobs" runtime/libasmrun.a
 mkdir -p "$prefix/ocaml"
 cp runtime/libasmrun.a "$prefix/ocaml/"
 cd otherlibs/unix
 ar t "$where/libunixnat.a" | sed 's/\..*/.c/' | xargs -P "$jobs" -n 1 "$prefix/bin/musl-gcc" -O2 -fPIC -DCAML_NAME_SPACE -DNATIVE_CODE -I../../runtime -c
 "$($cc -print-prog-name=ar)" rcs "$prefix/ocaml/libunixnat.a" ./*.o) > log 2>&1
