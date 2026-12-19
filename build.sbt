// Rana on Scala 3: one shared code base, two targets (JVM and Scala.js WebAssembly).
// Environment-dependent code lives only in rana/jvm and rana/js (package rana.platform).
import org.scalajs.linker.interface.ModuleKind

ThisBuild / scalaVersion := "3.10.1"
ThisBuild / organization := "org.ranuncula"
ThisBuild / version := "0.1.0-SNAPSHOT"
ThisBuild / scalacOptions ++= Seq("-deprecation", "-feature", "-Wunused:imports")

lazy val rana = crossProject(JSPlatform, JVMPlatform)
  .crossType(CrossType.Full)
  .in(file("rana"))
  .settings(
    name := "rana",
    Compile / sourceGenerators += Def.task {
      // embed the prelude (the OCaml version's src/prelude.rncl, from the ranuncula submodule) as a string constant
      val src = (ThisBuild / baseDirectory).value / "ranuncula" / "src" / "prelude.rncl"
      val out = (Compile / sourceManaged).value / "rana" / "PreludeSource.scala"
      val text = IO.read(src)
      IO.write(out, "package rana\n\nobject PreludeSource:\n  val text: String = " + "\"\"\"" + text + "\"\"\"\n")
      Seq(out)
    }.taskValue,
    Compile / sourceGenerators += Def.task {
      // embed the standard regex extension (the OCaml version's stdext/regex.wasm) as base64, in pieces below the
      // JVM's limit on string constants
      val src = (ThisBuild / baseDirectory).value / "ranuncula" / "stdext" / "regex.wasm"
      val out = (Compile / sourceManaged).value / "rana" / "StdextRegex.scala"
      val b64 = java.util.Base64.getEncoder.encodeToString(IO.readBytes(src))
      val parts = b64.grouped(60000).map("\"" + _ + "\"").mkString(",\n    ")
      IO.write(out, "package rana\n\nobject StdextRegex:\n  def base64: String = Array(\n    " + parts + "\n  ).mkString\n")
      Seq(out)
    }.taskValue
  )
  .jvmSettings(
    libraryDependencies ++= Seq("com.dylibso.chicory" % "runtime" % "1.7.5", "com.dylibso.chicory" % "compiler" % "1.7.5"),
    Compile / mainClass := Some("rana.Main"),
    run / fork := true,
    run / javaOptions += "-Xss4m"
  )
  .jsSettings(
    scalaJSUseMainModuleInitializer := false,
    scalaJSLinkerConfig ~= {
      _.withESFeatures(_.withESVersion(org.scalajs.linker.interface.ESVersion.ES2022).withUseWebAssembly(true))
        .withModuleKind(ModuleKind.ESModule)
    }
  )
