let () =
  Rana_restore.Restore.set Prelude_snapshot.data;
  Rana_host.Host.set ();
  Rana.Cli.main ()
