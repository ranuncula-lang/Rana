#!/bin/sh
# Downloads the sources the experiments need into vendor/ (not committed) and checks their SHA-256.
# `fetch.sh spec` gets only the reference interpreter, which the WASI version contains.
set -e
only=$1
cd "$(dirname "$0")/.."
mkdir -p vendor && cd vendor
get() { # DIR SHA256 URL
  [ -d "$1" ] && return
  [ -n "$only" ] && [ "$only" != "$1" ] && return
  curl -fsSL -o "$1.archive" "$3"
  echo "$2  $1.archive" | sha256sum -c -
  mkdir "$1"
  case "$3" in *.zip) unzip -q "$1.archive" -d "$1" ;; *) tar xf "$1.archive" -C "$1" ;; esac
  inner=$(ls "$1")
  mv "$1" "$1.tmp" && mv "$1.tmp/$inner" "$1" && rmdir "$1.tmp" && rm "$1.archive"
}
get spec 6dae267d47b92ac1d6cb47b34ab4108c4cf7471f35969bf75676a1620a9284cb \
  https://github.com/WebAssembly/spec/archive/opam-2.0.2.zip
get re e32eb4c6f319ff74241da9e1b00032f990241347271baf3adb468faaaa616147 https://github.com/ocaml/ocaml-re/archive/refs/tags/1.14.0.tar.gz
get wasm3 cab79ce74bcac25bbf80b5ebe14af9795b9bac30b05ee8f620a3bc8002f3b8e6 https://github.com/wasm3/wasm3/archive/refs/tags/v0.9.0.tar.gz
get wasmtime a700878350b2bd6ac51396504acb7c5ef89817dd8e72f9e8a7be5888396c65e2 \
  https://github.com/bytecodealliance/wasmtime/releases/download/v52.0.1/wasmtime-v52.0.1-x86_64-linux-c-api.tar.xz
# only the interpreter's library is needed
[ ! -d spec ] || rm -rf spec/document spec/test spec/papers
