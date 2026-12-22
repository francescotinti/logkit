program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  logkit.tests,
  logkit.config.tests;

begin
  Halt(RunAll());
end.
