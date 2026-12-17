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
      // embed the prelude (shared/src/main/rncl/prelude.rncl) as a string constant
      val src = (ThisBuild / baseDirectory).value / "rana" / "shared" / "src" / "main" / "rncl" / "prelude.rncl"
      val out = (Compile / sourceManaged).value / "rana" / "PreludeSource.scala"
      val text = IO.read(src)
      IO.write(out, "package rana\n\nobject PreludeSource:\n  val text: String = " + "\"\"\"" + text + "\"\"\"\n")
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
