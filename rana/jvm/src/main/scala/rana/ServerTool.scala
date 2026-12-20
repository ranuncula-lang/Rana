package rana

import rana.eval.Output

/** A70 prototype, the JVM side:
  *   bundle FILE.rncl OUT.bin [--no-prune]   check a server program and write its bytes for the Worker
  *   request OUT.bin METHOD URL               run one request with the bytes (to compare with the Worker) */
object ServerTool:
  def main(argv: Array[String]): Unit =
    argv.toList match
      case "bundle" :: file :: out :: rest =>
        val bytes = java.nio.file.Files.readAllBytes(java.nio.file.Path.of(file))
        val base = Option(java.nio.file.Path.of(file).toAbsolutePath.getParent).fold(".")(_.toString)
        try
          val (b, ws) = Server.bundle(List((file, Driver.decode(file, bytes))), base, prune = !rest.contains("--no-prune"))
          ws.foreach(w => System.err.println(w.render))
          java.nio.file.Files.write(java.nio.file.Path.of(out), b)
          System.err.println(s"bundle: ${b.length} bytes")
        catch case e: Diag.Error =>
          e.warnings.foreach(w => System.err.println(w.render))
          System.err.println(e.render)
          sys.exit(2)
      case "request" :: bin :: method :: url :: Nil =>
        val t0 = System.nanoTime()
        val prog = Server.read(java.nio.file.Files.readAllBytes(java.nio.file.Path.of(bin)))
        val t1 = System.nanoTime()
        val out = new Output:
          def out(s: String): Unit = System.out.print(s)
          def err(s: String): Unit = System.err.print(s)
        val inst = new Server.Instance(prog, out)
        val t2 = System.nanoTime()
        inst.handle(Server.Req(method, url, Nil, Array())) match
          case Right(r) =>
            println(s"status ${r.status} headers ${r.headers} body ${new String(r.body, "UTF-8")}")
          case Left(_) => println("waiting (not on the JVM)")
        System.err.println(f"read ${(t1 - t0) / 1e6}%.1f ms (prelude code ${rana.check.Snapshot.lastReadPreludeNs / 1e6}%.1f, program ${rana.check.Snapshot.lastReadProgramNs / 1e6}%.1f), compile ${(t2 - t1) / 1e6}%.1f ms, request ${(System.nanoTime() - t2) / 1e6}%.1f ms")
      case _ =>
        System.err.println("usage: ServerTool bundle FILE.rncl OUT.bin [--no-prune] | request OUT.bin METHOD URL")
        sys.exit(2)
