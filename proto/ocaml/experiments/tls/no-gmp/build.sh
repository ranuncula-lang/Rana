#!/bin/sh
# Builds dist/tls-no-gmp/https and https-static: the client of experiments/tls with z.ml in place of zarith, so without
# GMP. mirage-crypto, x509, tls and ca-certs are compiled again, unchanged, since they are compiled against zarith.
# Needs the opam packages that tls and ca-certs depend on, and OpenSSL.
set -e
cd "$(dirname "$0")/../../.."
out=$PWD/dist/tls-no-gmp src=$PWD/vendor/tls
rm -rf "$out" && mkdir -p "$out/build/zarith" "$out/build/app" "$src"
while read name url; do
  [ -d "$src/$name" ] || { mkdir "$src/$name.part" && curl -fsSL "$url" | tar xz --strip-components=1 -C "$src/$name.part" &&
    mv "$src/$name.part" "$src/$name"; }
  cp -R "$src/$name" "$out/build/"
done <<URLS
mirage-crypto https://github.com/mirage/mirage-crypto/archive/refs/tags/v2.4.1.tar.gz
x509 https://github.com/mirleft/ocaml-x509/archive/refs/tags/v1.3.0.tar.gz
tls https://github.com/mirleft/ocaml-tls/archive/refs/tags/v2.1.5.tar.gz
ca-certs https://github.com/mirage/ca-certs/archive/refs/tags/v1.0.3.tar.gz
kdf https://github.com/robur-coop/kdf/archive/refs/tags/v1.1.2.tar.gz
URLS
cp src/big.ml "$out/build/zarith/rana_big.ml"
cp experiments/tls/no-gmp/z.ml experiments/tls/no-gmp/z.mli "$out/build/zarith/"
cp experiments/tls/net.ml experiments/tls/main.ml "$out/build/app/"
cd "$out/build"
echo '(lang dune 3.17)' > dune-project
printf '(lang dune 3.17)\n(package (name zarith))\n' > zarith/dune-project
echo '(library (name zarith) (public_name zarith) (wrapped false))' > zarith/dune
cat > app/dune <<'D'
(executable (name main) (libraries digestif.c tls.unix ca-certs ptime.clock fmt) (link_flags (:include flags)))
(rule (with-stdout-to flags (echo "(%{env:LINK=})")))
D
link() { dune build --root . --profile release app/main.exe && install -m 755 _build/default/app/main.exe "$out/$1"; }
link https
LINK="-ccopt -static" link https-static
cd "$out" && rm -rf build
strip https https-static
ls -l https https-static
cd ../..
experiments/tls/test.sh dist/tls-no-gmp/https dist/tls-no-gmp/https-static
