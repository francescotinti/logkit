program TestRunner;

uses
  blaise.testing,
  blaise.testing.runner.text,
  logkit.tests;

begin
  Halt(RunAll());
end.
