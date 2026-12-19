#!/bin/bash
# Build the JVM command line in three forms (for startup measurements):
#   dist/jvm        jars + launcher using the installed JDK
#   dist/jvm/rana.aot   JDK AOT cache (JEP 483/514; JDK 25) trained on bench/hello.rncl and the test programs
#   dist/jvm-jlink  the same jars with a runtime made by jlink (java.base, java.net.http, jdk.unsupported)
set -eu
cd "$(dirname "$0")/.."
sbt -batch ranaJVM/package "export ranaJVM/Runtime/fullClasspath" | tail -1 > rana/jvm/target/classpath.txt
rm -rf dist/jvm dist/jvm-jlink
mkdir -p dist/jvm/lib
cp rana/jvm/target/scala-3.10.1/rana_3-*.jar dist/jvm/lib/rana.jar
# the snapshot of the checked prelude is also in the jar; a file beside it is read faster at startup
cp rana/jvm/target/scala-3.10.1/resource_managed/main/rana/prelude.snap dist/jvm/lib/prelude.snap
tr ':' '\n' < rana/jvm/target/classpath.txt | grep '\.jar$' | xargs -I{} cp {} dist/jvm/lib/
# rana and the Scala library first: classes are looked up along the class path in order
CP=$(cd dist/jvm && { ls lib/rana.jar lib/scala*.jar; ls lib/*.jar | grep -v -e 'lib/rana.jar' -e 'lib/scala'; } | tr '\n' ':' | sed 's/:$//')
cat > dist/jvm/rana <<LAUNCH
#!/bin/sh
d=\$(dirname "\$0")
JAVA=\${JAVA:-java}
[ -x "\$d/runtime/bin/java" ] && JAVA="\$d/runtime/bin/java"
AOT=""
# the JVM decodes file names with the locale's character set: under a locale that is not UTF-8 it runs with
# LC_ALL=C.UTF-8, and Rana gives the program, its child processes and extensions the environment as it was
if [ "\$(uname -s)" = Linux ]; then
  case "\${LC_ALL:-\${LC_CTYPE:-\${LANG:-}}}" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) ;;
    *) export RANA_SAVED_LC_ALL="\${LC_ALL+=\$LC_ALL}"; export LC_ALL=C.UTF-8 ;;
  esac
fi
[ -f "\$d/rana.aot" ] && [ -z "\${RANA_NO_AOT:-}" ] && AOT="-XX:AOTCache=\$d/rana.aot"
exec "\$JAVA" -Xss4m -XX:+UseSerialGC -XX:TieredStopAtLevel=\${RANA_TIER:-4} \$AOT -Drana.snapshot="\$d/lib/prelude.snap" -cp "$(echo $CP | sed "s#lib/#\$d/lib/#g")" rana.Main "\$@"
LAUNCH
chmod +x dist/jvm/rana
cp -r dist/jvm dist/jvm-jlink
jlink --add-modules java.base,java.net.http,jdk.unsupported --strip-debug --no-header-files --no-man-pages \
  --output dist/jvm-jlink/runtime
# AOT caches: one per runtime (a cache only works with the JVM that made it). Training runs cover the prelude,
# the evaluator and effects.
for d in dist/jvm dist/jvm-jlink; do
  J=java; [ -x $d/runtime/bin/java ] && J=$d/runtime/bin/java
  JAVA=$J RANA_NO_AOT=1 $J -XX:AOTCacheOutput=$d/rana.aot -Xss4m -XX:+UseSerialGC \
    -Drana.snapshot=$d/lib/prelude.snap -cp "$(echo $CP | sed "s#lib/#$d/lib/#g")" rana.Main run tests/programs/08-effect-nested.rncl > /dev/null
done
du -sh dist/jvm dist/jvm-jlink dist/jvm-jlink/runtime dist/jvm/rana.aot
