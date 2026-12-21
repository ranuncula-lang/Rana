package rana

/** Build step: write the snapshot of the checked prelude (rana.check.Snapshot) to the file given.
  * usage: GenPrelude FILE */
object GenPrelude:
  def main(args: Array[String]): Unit =
    Driver.useSnapshot = false
    rana.check.Snapshot.sizes = System.getenv("RANA_SNAPSHOT_SIZES") != null
    val b =
      try Driver.makeSnapshot()
      catch case e: Diag.Error => { System.err.println(e.render); sys.exit(1) }
    val f = java.nio.file.Paths.get(args(0))
    Option(f.getParent).foreach(java.nio.file.Files.createDirectories(_))
    java.nio.file.Files.write(f, b)
    println(s"GenPrelude: ${b.length} bytes in $f")
