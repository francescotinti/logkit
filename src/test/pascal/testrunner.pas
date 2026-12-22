program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  logkit.tests,
  logkit.config.tests,
  logkit.async.tests,
  logkit.mail.tests;

begin
  Halt(RunAll());
end.
