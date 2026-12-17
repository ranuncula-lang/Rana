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
tr ':' '\n' < rana/jvm/target/classpath.txt | grep '\.jar$' | xargs -I{} cp {} dist/jvm/lib/
CP=$(cd dist/jvm && ls lib/*.jar | tr '\n' ':' | sed 's/:$//')
cat > dist/jvm/rana <<LAUNCH
#!/bin/sh
d=\$(dirname "\$0")
JAVA=\${JAVA:-java}
[ -x "\$d/runtime/bin/java" ] && JAVA="\$d/runtime/bin/java"
AOT=""
[ -f "\$d/rana.aot" ] && [ -z "\${RANA_NO_AOT:-}" ] && AOT="-XX:AOTCache=\$d/rana.aot"
exec "\$JAVA" -Xss4m -XX:+UseSerialGC -XX:TieredStopAtLevel=\${RANA_TIER:-4} \$AOT -cp "$(echo $CP | sed "s#lib/#\$d/lib/#g")" rana.Main "\$@"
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
    -cp "$(ls $d/lib/*.jar | tr '\n' ':')" rana.Main run tests/programs/08-effect-nested.rncl > /dev/null
done
du -sh dist/jvm dist/jvm-jlink dist/jvm-jlink/runtime dist/jvm/rana.aot
