package rana

/** Build step: write the snapshot of the checked prelude (rana.check.Snapshot) to the file given.
  * usage: GenPrelude FILE */
object GenPrelude:
  def main(args: Array[String]): Unit =
    Driver.useSnapshot = false
    rana.check.Snapshot.sizes = System.getenv("RANA_SNAPSHOT_SIZES") != null
    val b = Driver.makeSnapshot()
    val f = java.nio.file.Paths.get(args(0))
    Option(f.getParent).foreach(java.nio.file.Files.createDirectories(_))
    java.nio.file.Files.write(f, b)
    println(s"GenPrelude: ${b.length} bytes in $f")
