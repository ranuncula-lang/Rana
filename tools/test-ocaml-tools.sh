#!/bin/sh
# Run the OCaml rana 0.11.1's tests of the command line (cli_test.ml), the language server (lsp_test.ml) and the
# adversarial reproducers (adversarial_test.ml) against this rana. The OCaml harnesses are compiled as they are
# (they need only OCaml and its unix library) in a work folder laid out like the OCaml repository, where
# bin/rana.exe starts this rana.
# Usage: tools/test-ocaml-tools.sh [cli|lsp|adversarial ...]   (default: all three)
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/target/ocaml-tools"
rana="${RANA:-$root/tools/rana-jvm}"
rm -rf "$work"
mkdir -p "$work/bin" "$work/build" "$work/docs"
cp -R "$root/tests" "$work/tests"
cp -R "$root/examples" "$work/examples"
cp "$root/docs/tutorial.md" "$root/docs/reference.typ" "$work/docs/"
# the version markers of the tests ({VERSION}: rana's version, {LANGUAGE_VERSION}: Major.Minor), from Driver.version
version=$(sed -n 's/^ *val version = "\([^"]*\)".*/\1/p' "$root/rana/shared/src/main/scala/rana/Driver.scala")
[ -n "$version" ] || { echo "no version in Driver.scala" >&2; exit 1; }
langver=$(echo "${version%%-*}" | cut -d. -f1-2)
grep -rlF -e '{VERSION}' -e '{LANGUAGE_VERSION}' "$work/tests" | while IFS= read -r f; do
  sed -i.bak -e "s/{VERSION}/$version/g" -e "s/{LANGUAGE_VERSION}/$langver/g" "$f" && rm -f "$f.bak"
done
printf '#!/bin/sh\nunset _JAVA_OPTIONS JAVA_TOOL_OPTIONS\nexec %s "$@"\n' "$rana" > "$work/bin/rana.exe"
chmod +x "$work/bin/rana.exe"
cp "$root/tests/support/json.ml" "$work/build/"
# json.ml uses Ranuncula.Errors.utf8_lossy; the messages of the tests are valid UTF-8, so the identity stands in
printf 'module Errors = struct let utf8_lossy s = s end\n' > "$work/build/ranuncula.ml"
export RANA_TEST_BAD_UTF8="$(printf 'a\377b')"
export LC_ALL=C.UTF-8
status=0
for t in ${@:-cli lsp adversarial}; do
  cp "$work/tests/${t}_test.ml" "$work/build/"
  if [ "$t" = lsp ]; then srcs="ranuncula.ml json.ml lsp_test.ml"; else srcs="${t}_test.ml"; fi
  (cd "$work/build" && ocamlfind ocamlopt -package unix -linkpkg $srcs -o "${t}_test" 2>&1 | grep -v "^Warning\|^File\|^ *[0-9]* |\|^ *\^" || true)
  echo "== $t"
  rc=0
  (cd "$work/tests" && "$work/build/${t}_test") > "$work/$t.log" 2>&1 || rc=$?
  cat "$work/$t.log"
  # failures listed in tests/known-failures.txt are expected; a run that stops without a count fails
  if [ $rc != 0 ] && ! grep -q " passed" "$work/$t.log"; then status=1; fi
  "$root/tools/known-failures.sh" "$t" "$work/$t.log" || status=1
done
exit $status
