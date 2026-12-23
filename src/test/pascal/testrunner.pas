program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  logkit.tests,
  logkit.config.tests,
  logkit.async.tests,
  logkit.mail.tests,
  logkit.gzip.tests,
  logkit.socket.tests,
  logkit.syslog.tests,
  logkit.tls.tests,
  logkit.http.tests,
  logkit.database.tests;

begin
  Halt(RunAll());
end.
