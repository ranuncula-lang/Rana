#!/bin/sh
# Builds dist/tls/https (everything static but the C library) and dist/tls/https-static (everything), and
# runs them against a local server. Needs the opam packages tls and ca-certs, libgmp.a and OpenSSL.
set -e
cd "$(dirname "$0")/../.."
out=$PWD/dist/tls
rm -rf "$out" && mkdir -p "$out/gmp" "$out/build"
cp experiments/tls/main.ml "$out/build/"
# a folder with libgmp.a only, so that the linker does not take libgmp.so
ln -s "$(cc -print-file-name=libgmp.a)" "$out/gmp/"
cd "$out/build"
# digestif has a version in C and one in OCaml; the program chooses
link() { ocamlfind ocamlopt -O3 -package digestif.c,tls.unix,ca-certs,ptime.clock,fmt -linkpkg main.ml -o "$@"; }
link ../https -ccopt "-L$out/gmp"
link ../https-static -ccopt -static
cd .. && rm -rf build
strip https https-static
ls -l https https-static
for p in https https-static; do echo "$p:"; ldd $p || true; done

openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -addext subjectAltName=DNS:localhost -days 2 \
  -keyout key.pem -out cert.pem 2>/dev/null
openssl s_server -quiet -accept 18443 -cert cert.pem -key key.pem -www 2>/dev/null & server=$!
trap 'kill $server' EXIT
sleep 1
unset HTTPS_PROXY
for p in ./https ./https-static; do
  $p https://localhost:18443/ cert.pem
  # not signed by a root of the system; another name
  ! $p https://localhost:18443/
  ! $p https://127.0.0.1:18443/ cert.pem
done
