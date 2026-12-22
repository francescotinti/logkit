# logkit

Logging for programs written in [Blaise](https://github.com/graemeg/blaise), on the model of
[log4j](https://logging.apache.org/log4j/2.x/): named loggers in a hierarchy, levels, appenders
and layouts. It is not an official Blaise library.

It grew out of [Pascal Server Pages](https://github.com/francescotinti/pascal-server-pages).
MIT licence. Linux x86-64 only. No dependencies besides Blaise's standard library.

## The four ideas

| log4j | Here |
|---|---|
| `Logger`, with names like `shop.orders.payment` | `TLogger`, from `GetLogger('shop.orders.payment')` |
| Levels `TRACE` `DEBUG` `INFO` `WARN` `ERROR` `FATAL`, `OFF` | `llTrace` … `llFatal`, `llOff` |
| `Appender` | `TConsoleAppender`, `TFileAppender`, `TMemoryAppender`; your own from `TLogAppender` |
| `Layout` | `TPatternLayout`; your own from `TLogLayout` |

## In a program

```pascal
uses
  logkit.event, logkit.layout, logkit.appender, logkit.logger;

var
  Orders: TLogger;
begin
  { once, at the start: where everything goes, and from which level }
  RootLogger().AddAppender(TConsoleAppender.Create('console', TPatternLayout.Create('%d %-5p %c - %m%n')));
  RootLogger().AddAppender(TFileAppender.Create('file', '/var/log/shop/shop.log', nil));
  RootLogger().SetLevel(llInfo);
  GetLogger('shop.orders').SetLevel(llDebug);      { more detail for one part only }

  { wherever something happens: keep the logger in a variable }
  Orders := GetLogger('shop.orders');
  Orders.Info('order 1042 confirmed');
  if Orders.IsDebugEnabled() then
    Orders.Debug('basket: ' + Describe(Basket));   { the text is built only if it is wanted }
  try
    Pay(Order);
  except
    on E: Exception do
      Orders.LogError(llError, 'payment failed for order 1042', E);
  end;
end.
```

    2026-12-22 12:05:09,102 INFO  shop.orders - order 1042 confirmed
    2026-12-22 12:05:09,340 ERROR shop.orders - payment failed for order 1042 EDbError: database is locked

## Loggers

A logger's parent is the logger of the nearest shorter name that exists: `shop.orders`, else
`shop`, else the root — in whatever order they were created. A logger with no level of its own
takes its parent's; the root starts at `INFO`. An event that passes the level goes to the
logger's appenders and then to its parent's, up to the root, unless the logger is told not to
(`SetAdditive(False)`). Until an appender is added, nothing is written anywhere.

`Trace`, `Debug`, `Info`, `Warn`, `Error`, `Fatal`, `Log(Level, …)`; `LogError(Level, Message,
Exception)`; `LogWith(Level, Message, Exception, Keys, Values)` attaches values to the event (a
request identifier, a user) for `%X{key}`. `IsEnabled`, `IsDebugEnabled`… cost one comparison and
take no lock.

`TLogRepository` holds the loggers; the program has one (`LogRepository()`), and a part that
wants its own, a test for example, creates another. `Reset` goes back to the start, `ReopenAll`
reopens the files after another program has rotated them (`logrotate`), `CloseAll` closes them.

## Appenders

| | |
|---|---|
| `TConsoleAppender` | standard error, or standard output |
| `TFileAppender` | a file, added to at the end, created if missing; each event is one write, nothing waits in memory. A file that cannot be opened is an `ELogFile` at creation |
| `TMemoryAppender` | the last `MaxLines` lines in memory: for tests, or a page that shows the latest |

Every appender has a `Threshold`: events under it are not written by that appender (errors only
in one file, everything in another). `Written` and `Failures` count: a line that cannot be
written is counted, it does not stop the program that wanted to write it.

## The pattern

| | |
|---|---|
| `%d` | the moment, in the time of the place: `2026-12-22 12:05:09,102` |
| `%d{ISO8601}`, `%d{HH:mm:ss}` | another format: `yyyy MM dd HH mm ss SSS`, `XXX` for the offset |
| `%p`, `%level` | the level; `%-5p` pads it to five |
| `%c`, `%logger` | the logger's name; `%c{1}` its last piece |
| `%m`, `%msg` | the message |
| `%X{key}`, `%X` | a value attached to the event, or all of them |
| `%ex` | the exception: `Class: message` |
| `%n`, `%%` | end of line, a percent sign |

`%-10.20c`: at least ten, padded on the right; at most twenty, losing the beginning, as in log4j.
A pattern that cannot be read is an `ELogPattern` with its position. An exception logged with a
pattern that has no `%ex` is added at the end of the line. Control characters in messages,
exceptions and attached values become `?`: what comes from outside cannot forge a line.

## Threads

Delivering an event and every change of levels or appenders happen under one lock of the
repository: lines from several threads do not mix. The lock is the system's mutex, held for the
time of a write.

## Building

[PasBuild](https://github.com/graemeg/PasBuild) and Blaise v0.17.0-SNAPSHOT or later.

    ./build.sh            # builds and runs the tests: expected "OK (15 tests)"
    ./build.sh install    # into the local PasBuild repository

`PASBUILD` and `BLAISE` say where the two programs are.

Not tested here: several threads logging at once (it is tested under load in Pascal Server
Pages, which uses this library).

## Coming

Rolling files (by size and by day), a JSON layout, a context that follows a request, and
configuration from a `.properties` file in the style of log4j2.
