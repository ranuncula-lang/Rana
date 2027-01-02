#!/bin/bash
# Build the JVM command line.
#   tools/dist-jvm.sh            dist/jvm (uses the installed JDK) and dist/jvm-jlink (with a runtime made by jlink)
#   tools/dist-jvm.sh --release  only the bundle with its runtime, packed as dist/rana-<version>-<os>-<arch>-jvm.tar.gz
#   tools/dist-jvm.sh --bundle   the same bundle, not packed (dist/rana-<version>-<os>-<arch>-jvm)
# From 0.16.3 the standard rana is the native version (tools/dist-native.sh, dist/rana-<version>-<os>-<arch>.tar.gz);
# this JVM version is kept beside it.
# RANA_JAR_MTIME=<seconds>: set the modification times of the bundle's files before training, for a place that
# sets them so afterwards (the Nix store sets them to 1; see flake.nix).
# A bundle is
#   LICENSE, THIRD-PARTY-NOTICES.txt
#   bin/rana           the launcher (it may be called through a symbolic link)
#   lib/*.jar          Rana and its libraries; lib/prelude.snap, the checked prelude (also in rana.jar)
#   lib/rana.aot       JDK AOT cache (JEP 483/514; JDK 25), trained on tests/programs/08-effect-nested.rana
#   lib/workers/       the runtime of a Cloudflare Worker for `rana bundle --target workers` (tools/dist-workers.mjs
#                      made it in target/workers-runtime; required for --release and --bundle)
#   runtime/           java.base, java.net.http, jdk.httpserver (rana serve) and jdk.unsupported, made by jlink
#                      (not in dist/jvm)
# The AOT cache works only with the JVM that made it, and only while the jars keep their modification times; the
# folder may be moved (the JVM accepts class paths with a different common prefix). A cache that does not fit is
# left unused without a message. Build each platform on itself.
set -euo pipefail
cd "$(dirname "$0")/.."
release=""
case "${1:-}" in --release) release=pack ;; --bundle) release=folder ;; "") ;; *) echo "dist-jvm.sh: unknown option $1" >&2; exit 2 ;; esac
mkdir -p rana/jvm/target
# the class path is the last line with jars (without colours: sbt colours its output on CI runners)
sbt -batch -no-colors ranaJVM/package "export ranaJVM/Runtime/fullClasspath" | grep -v '^\[' | grep '\.jar' | tail -1 > rana/jvm/target/classpath.txt
version=$(sed -n 's/^  val version = "\(.*\)"$/\1/p' rana/shared/src/main/scala/rana/Driver.scala)
[ -n "$version" ] || { echo "dist-jvm.sh: no version in Driver.scala" >&2; exit 1; }

# the jar files of a bundle, in class path order: rana and the Scala library first (classes are looked up in order)
jars() { { ls "$1"/lib/rana.jar "$1"/lib/scala*.jar; ls "$1"/lib/*.jar | grep -v -e '/lib/rana.jar$' -e '/lib/scala'; } | sed "s#^$1/##"; }
classpath() { jars "$1" | sed "s#^#$2/#" | tr '\n' ':' | sed 's/:$//'; }

layout() {
  local d=$1
  rm -rf "$d"
  mkdir -p "$d/bin" "$d/lib"
  cp rana/jvm/target/scala-3.10.1/rana_3-*.jar "$d/lib/rana.jar"
  # a file beside the jars is read faster at startup than the copy in rana.jar
  cp rana/jvm/target/scala-3.10.1/resource_managed/main/rana/prelude.snap "$d/lib/prelude.snap"
  tr ':' '\n' < rana/jvm/target/classpath.txt | grep '\.jar$' | xargs -I{} cp {} "$d/lib/"
  cp LICENSE THIRD-PARTY-NOTICES.txt "$d/"
  if [ -d target/workers-runtime ]; then cp -R target/workers-runtime "$d/lib/workers"
  elif [ -n "$release" ]; then echo "dist-jvm.sh: no target/workers-runtime (run node tools/dist-workers.mjs)" >&2; exit 1; fi
  cat > "$d/bin/rana" <<LAUNCH
#!/bin/sh
# Rana $version. Find the bundle: follow symbolic links to this file, then take its absolute path
p=\$0
while [ -L "\$p" ]; do
  l=\$(readlink "\$p")
  case \$l in /*) p=\$l ;; *) p=\$(dirname "\$p")/\$l ;; esac
done
r=\$(cd "\$(dirname "\$p")/.." && pwd -P)
JAVA=\${JAVA:-java}
[ -x "\$r/runtime/bin/java" ] && JAVA="\$r/runtime/bin/java"
# the JVM decodes file names with the locale's character set: under a locale that is not UTF-8 it runs with
# LC_ALL=C.UTF-8, and Rana gives the program, its child processes and extensions the environment as it was
if [ "\$(uname -s)" = Linux ]; then
  case "\${LC_ALL:-\${LC_CTYPE:-\${LANG:-}}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) ;;
    *) export RANA_SAVED_LC_ALL="\${LC_ALL+=\$LC_ALL}"; export LC_ALL=C.UTF-8 ;;
  esac
fi
AOT=""
[ -f "\$r/lib/rana.aot" ] && [ -z "\${RANA_NO_AOT:-}" ] && AOT="-XX:AOTCache=\$r/lib/rana.aot -Xlog:aot=off"
# the files of WASI (rana.platform.wasi.Posix) call the C library
exec "\$JAVA" --enable-native-access=ALL-UNNAMED -Xss4m -XX:+UseSerialGC -XX:TieredStopAtLevel=\${RANA_TIER:-4} \$AOT -Drana.snapshot="\$r/lib/prelude.snap" -Drana.workers="\$r/lib/workers" -cp "$(classpath "$d" '$r')" rana.Main "\$@"
LAUNCH
  chmod +x "$d/bin/rana"
}

runtime() { jlink --add-modules java.base,java.net.http,jdk.httpserver,jdk.unsupported --strip-debug --no-header-files \
  --no-man-pages --output "$1/runtime"; }

# Training covers the prelude, the evaluator and effects. Absolute paths, as the launcher gives them.
train() {
  local d j=java
  d=$(cd "$1" && pwd -P)
  [ -x "$d/runtime/bin/java" ] && j="$d/runtime/bin/java"
  rm -f "$d/lib/rana.aot"
  [ -n "${RANA_JAR_MTIME:-}" ] && find "$d" -exec touch -h -d "@$RANA_JAR_MTIME" {} +
  "$j" -XX:AOTCacheOutput="$d/lib/rana.aot" --enable-native-access=ALL-UNNAMED -Xss4m -XX:+UseSerialGC -Drana.snapshot="$d/lib/prelude.snap" \
    -cp "$(classpath "$d" "$d")" rana.Main run tests/programs/08-effect-nested.rana > /dev/null
  # a run that cannot map the cache still works, so check here that it maps (AOTMode=on stops otherwise)
  "$j" -XX:AOTCache="$d/lib/rana.aot" -XX:AOTMode=on --enable-native-access=ALL-UNNAMED -Xss4m -XX:+UseSerialGC -cp "$(classpath "$d" "$d")" \
    rana.Main --version > /dev/null
}

platform() {
  local os arch
  case "$(uname -s)" in Linux) os=linux ;; Darwin) os=macos ;; *) os=$(uname -s | tr 'A-Z' 'a-z') ;; esac
  case "$(uname -m)" in x86_64|amd64) arch=x86_64 ;; aarch64|arm64) arch=aarch64 ;; *) arch=$(uname -m) ;; esac
  echo "$os-$arch"
}

if [ -n "$release" ]; then
  name="rana-$version-$(platform)-jvm"
  layout "dist/$name"
  runtime "dist/$name"
  train "dist/$name"
  "dist/$name/bin/rana" --version
  if [ "$release" = pack ]; then
    # tar keeps modification times, which the AOT cache checks
    rm -f "dist/$name.tar.gz"
    tar -C dist -czf "dist/$name.tar.gz" "$name"
    ls -l "dist/$name.tar.gz"
  fi
else
  layout dist/jvm
  train dist/jvm
  layout dist/jvm-jlink
  runtime dist/jvm-jlink
  train dist/jvm-jlink
  du -sh dist/jvm dist/jvm-jlink dist/jvm-jlink/runtime dist/jvm/lib/rana.aot
fi
