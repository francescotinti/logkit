program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  logkit.tests,
  logkit.config.tests,
  logkit.async.tests;

begin
  Halt(RunAll());
end.
