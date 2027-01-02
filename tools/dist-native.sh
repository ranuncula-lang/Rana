#!/bin/bash
# Build the native version of rana with GraalVM Native Image (the standard rana from 0.16.3).
#   tools/dist-native.sh            dist/native (bin/rana, lib/workers when target/workers-runtime exists)
#   tools/dist-native.sh --release  the bundle packed as dist/rana-<version>-<os>-<arch>.tar.gz
#   tools/dist-native.sh --bundle   the same bundle, not packed (dist/rana-<version>-<os>-<arch>)
# Needs GraalVM 25 (GRAALVM_HOME, or native-image on PATH) and sbt. A bundle is
#   LICENSE, THIRD-PARTY-NOTICES.txt
#   bin/rana           the executable (it may be called through a symbolic link); the checked prelude
#                      (prelude.snap) and the standard regex extension, translated into classes at build time
#                      (rana.GenRegexClasses), are inside it
#   legal/             the licenses and notices of what Native Image compiles into the executable: the JDK's
#                      modules (legal/<module>, as in a JDK) and GraalVM's (legal/graalvm: LICENSE_NATIVEIMAGE.txt,
#                      the license of the Native Image runtime, and GraalVM's LICENSE.txt)
#   lib/workers/       the runtime of a Cloudflare Worker for `rana bundle --target workers` (tools/dist-workers.mjs
#                      made it in target/workers-runtime; required for --release and --bundle). rana finds lib/
#                      beside the folder of the executable (rana.platform.Platform.bundleLib).
# The reachability metadata (reflection, resources, the HTTP server's provider) is in
# rana/jvm/src/main/resources/META-INF/native-image/org.ranuncula/rana, collected with native-image-agent over the
# tests. RANA_NATIVE_OPTS: more options for native-image (-Ob for a quick build to test with).
set -euo pipefail
cd "$(dirname "$0")/.."
release=""
case "${1:-}" in --release) release=pack ;; --bundle) release=folder ;; "") ;; *) echo "dist-native.sh: unknown option $1" >&2; exit 2 ;; esac
ni=native-image
[ -n "${GRAALVM_HOME:-}" ] && ni="$GRAALVM_HOME/bin/native-image"
command -v "$ni" > /dev/null || { echo "dist-native.sh: no native-image (set GRAALVM_HOME to a GraalVM 25)" >&2; exit 1; }
graal=$(cd "$(dirname "$(command -v "$ni")")/.." && pwd -P)
mkdir -p rana/jvm/target
# the class path is the last line with jars (without colours: sbt colours its output on CI runners)
sbt -batch -no-colors ranaJVM/package "export ranaJVM/Runtime/fullClasspath" | grep -v '^\[' | grep '\.jar' | tail -1 > rana/jvm/target/classpath.txt
version=$(sed -n 's/^  val version = "\(.*\)"$/\1/p' rana/shared/src/main/scala/rana/Driver.scala)
[ -n "$version" ] || { echo "dist-native.sh: no version in Driver.scala" >&2; exit 1; }
# rana.jar in place of the classes folder of the class path
jar=$(ls rana/jvm/target/scala-3.10.1/rana_3-*.jar)
cp_=$(tr ':' '\n' < rana/jvm/target/classpath.txt | grep '\.jar$' | { echo "$jar"; cat; } | tr '\n' ':' | sed 's/:$//')

platform() {
  local os arch
  case "$(uname -s)" in Linux) os=linux ;; Darwin) os=macos ;; *) os=$(uname -s | tr 'A-Z' 'a-z') ;; esac
  case "$(uname -m)" in x86_64|amd64) arch=x86_64 ;; aarch64|arm64) arch=aarch64 ;; *) arch=$(uname -m) ;; esac
  echo "$os-$arch"
}

if [ -n "$release" ]; then d="dist/rana-$version-$(platform)"; else d=dist/native; fi
rm -rf "$d"
mkdir -p "$d/bin" "$d/lib"
# -march=compatibility: the executable runs on any processor of the architecture (not only on one like the
# builder's). -R:StackSize: the stack of the threads rana starts (rana serve evaluates requests on them), as
# -Xss4m of the JVM version; the main thread's stack is the one the system gives (ulimit -s).
# The character set of file names and of the environment (sun.jnu.encoding) is fixed when the image is built, from
# the locale of the build: building under C.UTF-8 makes it UTF-8 under any locale, as the JVM version's launcher
# does with LC_ALL=C.UTF-8 (on macOS it is UTF-8 in any case).
# -R:MaximumHeapSizePercent=25: the heap may grow to a quarter of the memory (of the machine, or of its container),
# as the JVM version's default; Native Image's default, 80%, would let a program that keeps memory exceed a container's
# limit and be killed before Rana's memory limit (half of the memory, --max-memory) or OutOfMemoryError (R0001) stops
# it.
# -H:-ParseRuntimeOptions: the arguments reach rana (and a program's Io.args) as they are, as with the JVM version;
# otherwise the executable would take -D... and -XX:... out of them.
if [ "$(uname -s)" = Linux ]; then export LC_ALL=C.UTF-8; fi
# --enable-native-access: the files of WASI (rana.platform.wasi.Posix) call the C library.
# shellcheck disable=SC2086
"$ni" -cp "$cp_" -o "$d/bin/rana" --enable-native-access=ALL-UNNAMED -O2 -march=compatibility -R:StackSize=4m -R:MaximumHeapSizePercent=25 \
  -H:+UnlockExperimentalVMOptions -H:-ParseRuntimeOptions -H:-UnlockExperimentalVMOptions -H:+ReportExceptionStackTraces ${RANA_NATIVE_OPTS:-} rana.Main
rm -f "$d/bin/"*.txt
cp LICENSE THIRD-PARTY-NOTICES.txt "$d/"
mkdir -p "$d/legal/graalvm"
[ -d "$graal/legal" ] || { echo "dist-native.sh: no legal folder in $graal" >&2; exit 1; }
cp -RL "$graal/legal/." "$d/legal/"
for f in LICENSE.txt LICENSE_NATIVEIMAGE.txt; do
  # at the top of a GraalVM download; in lib/svm or share/ in the graalvm-ce of nixpkgs
  found=""
  for dir in "$graal" "$graal/lib/svm" "$graal/share"; do
    if [ -z "$found" ] && [ -f "$dir/$f" ]; then cp "$dir/$f" "$d/legal/graalvm/"; found=1; fi
  done
  [ -n "$found" ] || { echo "dist-native.sh: no $f in $graal" >&2; exit 1; }
done
chmod -R u+w "$d/legal"
if [ -d target/workers-runtime ]; then cp -R target/workers-runtime "$d/lib/workers"
elif [ -n "$release" ]; then echo "dist-native.sh: no target/workers-runtime (run node tools/dist-workers.mjs)" >&2; exit 1
else rmdir "$d/lib"; fi
"$d/bin/rana" --version
if [ "$release" = pack ]; then
  rm -f "$d.tar.gz"
  tar -C dist -czf "$d.tar.gz" "$(basename "$d")"
  ls -l "$d.tar.gz"
else
  du -sh "$d/bin/rana"
fi
