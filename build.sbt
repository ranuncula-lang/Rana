// Rana on Scala 3: one shared code base, two targets (JVM and Scala.js WebAssembly).
// Environment-dependent code lives only in rana/jvm and rana/js (package rana.platform).
import org.scalajs.linker.interface.ModuleKind

ThisBuild / scalaVersion := "3.10.1"
ThisBuild / organization := "org.ranuncula"
ThisBuild / version := "0.1.0-SNAPSHOT"
ThisBuild / scalacOptions ++= Seq("-deprecation", "-feature", "-Wunused:imports")

/** the snapshot of the checked prelude (rana.check.Snapshot), made by running rana.GenPrelude on the JVM build */
lazy val preludeSnap = taskKey[File]("the snapshot of the checked prelude")
lazy val regexClasses = taskKey[Seq[File]]("Chicory's translation of the standard regex extension to JVM classes")

lazy val rana = crossProject(JSPlatform, JVMPlatform)
  .crossType(CrossType.Full)
  .in(file("rana"))
  .settings(
    name := "rana",
    Compile / sourceGenerators += Def.task {
      // embed the prelude (rana/shared/src/main/rana/prelude.rana) as a string constant
      val src = (ThisBuild / baseDirectory).value / "rana" / "shared" / "src" / "main" / "rana" / "prelude.rana"
      val out = (Compile / sourceManaged).value / "rana" / "PreludeSource.scala"
      val text = IO.read(src)
      IO.write(out, "package rana\n\nobject PreludeSource:\n  val text: String = " + "\"\"\"" + text + "\"\"\"\n")
      Seq(out)
    }.taskValue,
    Compile / sourceGenerators += Def.task {
      // embed the standard regex extension (stdext/regex.wasm: the OCaml version's, plus compiled patterns by
      // number; stdext/build.sh) as base64, in pieces below the JVM's limit on string constants
      val src = (ThisBuild / baseDirectory).value / "stdext" / "regex.wasm"
      val out = (Compile / sourceManaged).value / "rana" / "StdextRegex.scala"
      val b64 = java.util.Base64.getEncoder.encodeToString(IO.readBytes(src))
      val parts = b64.grouped(60000).map("\"" + _ + "\"").mkString(",\n    ")
      IO.write(out, "package rana\n\nobject StdextRegex:\n  def base64: String = Array(\n    " + parts + "\n  ).mkString\n")
      Seq(out)
    }.taskValue
  )
  .jvmSettings(
    libraryDependencies ++= Seq("com.dylibso.chicory" % "runtime" % "1.7.5", "com.dylibso.chicory" % "compiler" % "1.7.5",
      "com.dylibso.chicory" % "log" % "1.7.5"),
    Compile / mainClass := Some("rana.Main"),
    run / fork := true,
    run / javaOptions ++= Seq("-Xss4m", "--enable-native-access=ALL-UNNAMED"),
    preludeSnap := {
      (Compile / compile).value
      val classes = (Compile / classDirectory).value
      val cp = (Compile / dependencyClasspath).value.files :+ classes
      val out = (Compile / resourceManaged).value / "rana" / "prelude.snap"
      val newest = (classes ** "*.class").get.map(_.lastModified).foldLeft(0L)(math.max)
      if (!out.exists || out.lastModified < newest) {
        val r = scala.sys.process.Process(Seq("java", "-Xss8m", "-cp", cp.mkString(java.io.File.pathSeparator),
          "rana.GenPrelude", out.getPath)).!
        if (r != 0) sys.error("rana.GenPrelude failed")
      }
      out
    },
    regexClasses := {
      (Compile / compile).value
      val classes = (Compile / classDirectory).value
      val cp = (Compile / dependencyClasspath).value.files :+ classes
      val dir = (Compile / resourceManaged).value
      val out = dir / "rana" / "stdext"
      val wasm = (ThisBuild / baseDirectory).value / "stdext" / "regex.wasm"
      val newest = ((classes ** "*.class").get :+ wasm).map(_.lastModified).foldLeft(0L)(math.max)
      val made = (out ** "*.class").get
      if (made.isEmpty || made.map(_.lastModified).min < newest) {
        IO.delete(out)
        val r = scala.sys.process.Process(Seq("java", "-cp", cp.mkString(java.io.File.pathSeparator),
          "rana.GenRegexClasses", dir.getPath)).!
        if (r != 0) sys.error("rana.GenRegexClasses failed")
      }
      (out ** "*.class").get
    },
    Compile / resourceGenerators += Def.task { preludeSnap.value +: regexClasses.value }.taskValue
  )
  .jsSettings(
    Compile / sourceGenerators += Def.task {
      // the snapshot of the checked prelude, made by the JVM build, as base64 (pieces below the JVM's limit on
      // string constants)
      val snap = (LocalProject("ranaJVM") / preludeSnap).value
      val out = (Compile / sourceManaged).value / "rana" / "PreludeSnap.scala"
      val b64 = java.util.Base64.getEncoder.encodeToString(IO.readBytes(snap))
      val parts = b64.grouped(60000).map("\"" + _ + "\"").mkString(",\n    ")
      IO.write(out, "package rana\n\nobject PreludeSnap:\n  def base64: String = Array(\n    " + parts + "\n  ).mkString\n")
      Seq(out)
    }.taskValue,
    scalaJSUseMainModuleInitializer := false,
    scalaJSLinkerConfig ~= {
      _.withESFeatures(_.withESVersion(org.scalajs.linker.interface.ESVersion.ES2022).withUseWebAssembly(true))
        .withModuleKind(ModuleKind.ESModule)
    }
  )
