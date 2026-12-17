package rana

import rana.eval.StdOutput
import rana.platform.Platform

/** Command line of the JVM build: `rana run FILE.rncl`. */
object Main:
  def main(args: Array[String]): Unit =
    val code = args.toList match
      case List("--version") => println("rana " + Driver.version); 0
      case List("run", file) => run(file)
      case List(file) if file.endsWith(".rncl") => run(file)
      case _ =>
        System.err.println("usage: rana run FILE.rncl")
        2
    Platform.flush()
    System.exit(code)

  def run(file: String): Int =
    val src =
      try Platform.readFile(file)
      catch case e: java.io.IOException =>
        System.err.println(s"error: cannot read $file: ${e.getMessage}")
        return 2
    Driver.start(List((file, src)), StdOutput)._2 match
      case Driver.Status.Finished(c) => c
      case Driver.Status.Waiting(_) => rana.Diag.internal("the JVM build does not wait for operations")
