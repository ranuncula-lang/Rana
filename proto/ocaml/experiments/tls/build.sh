#!/bin/sh
# Builds dist/tls/https (everything static but the C library) and dist/tls/https-static (everything), and
# runs them against a local server. Needs the opam packages tls and ca-certs, libgmp.a and OpenSSL.
set -e
cd "$(dirname "$0")/../.."
out=$PWD/dist/tls
rm -rf "$out" && mkdir -p "$out/gmp" "$out/build"
cp experiments/tls/net.ml experiments/tls/main.ml "$out/build/"
# a folder with libgmp.a only, so that the linker does not take libgmp.so
ln -s "$(cc -print-file-name=libgmp.a)" "$out/gmp/"
cd "$out/build"
# digestif has a version in C and one in OCaml; the program chooses
link() { ocamlfind ocamlopt -O3 -package digestif.c,tls.unix,ca-certs,ptime.clock,fmt -linkpkg net.ml main.ml -o "$@"; }
link ../https -ccopt "-L$out/gmp"
link ../https-static -ccopt -static
cd .. && rm -rf build
strip https https-static
ls -l https https-static
for p in https https-static; do echo "$p:"; ldd $p || true; done
cd ../..
experiments/tls/test.sh dist/tls/https dist/tls/https-static
