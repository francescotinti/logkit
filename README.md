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
| `TRollingFileAppender` | a file that is put aside when it passes `MaxBytes`, when the day changes (`Daily`), or both; `MaxFiles` says how many of those put aside are kept |
| `TMemoryAppender` | the last `MaxLines` lines in memory: for tests, or a page that shows the latest |
| `TMailAppender` (unit `logkit.mail`) | a mail for an error, with the lines before it; repeated errors counted in one summary (below) |
| `TSocketAppender` (unit `logkit.socket`) | each event to another machine, over TCP or UDP; with `TSyslogLayout`, to a syslog server (below) |
| `TDatabaseAppender` (unit `logkit.database`) | each event a row of a table, written by an object of your program (below) |
| `TAsyncAppender` (unit `logkit.async`) | a queue and a thread of its own in front of other appenders: the program does not wait for the disk (below) |

Every appender has a `Threshold`: events under it are not written by that appender (errors only
in one file, everything in another). `Written` and `Failures` count: a line that cannot be
written is counted, it does not stop the program that wanted to write it.

Rolling by size alone uses the names of `logrotate`: `shop.log.1` is the newest, `shop.log.2`
the one before. With `Daily` the file put aside takes the day of what it holds,
`shop.log.2026-12-21`, and a number after it when a day has more than one
(`shop.log.2026-12-21.2`); the oldest by time of last change are deleted. The day is the one of
the place, or of `Offset` when `LocalTime` is false. Nothing is compressed, unless a pattern says so (below).

`UsePattern` (in a configuration, `filePattern`) says where the files put aside go and what they
are called, as in log4j2:

    Rolling.UsePattern('/var/log/shop/archive/%d{yyyy-MM}/shop.%d{yyyy-MM-dd}.%i.log');

- `%d{format}` is the moment of the first line the file holds, made of `yyyy MM dd HH mm ss`
  (`%d` alone is `%d{yyyy-MM-dd}`). It also says what a period is for `Daily`: with `HH` in it
  the file is put aside every hour, with only `yyyy-MM` every month.
- `%i` is a number from 1; the highest is the newest of its period, also after the oldest were
  deleted and after a restart. Without `%i` a second file of the same period takes a number at
  the end (`shop.2026-12-21.log.2`).
- Folders that are missing are created; a folder can carry a date, not the number.
- `MaxFiles` deletes only files of the folder where the last one went whose whole name is one
  the pattern can give: the fixed text where it is, digits where the date and the number go.
  Any other file is left alone, so the folder can be shared; for the same reason the name must
  have some fixed text at its start or at its end. With a date in the folder (one folder a
  month) `MaxFiles` counts inside each folder.
- A file that cannot be put aside (the folder cannot be made, no room) is counted in
  `RollFailures` and writing goes on in the same file: no line is lost for that. By size, it is
  tried again when as much again has been written.
- A pattern ending in `.gz` compresses the files put aside:

      Rolling.UsePattern('/var/log/shop/archive/shop.%d{yyyy-MM-dd}.%i.log.gz');

  The file is moved under the name without `.gz` and compressed in a thread of its own
  (`logkit.gzip`): who writes does not wait for it. When the compressed copy is whole it takes
  the place of the file, with the same time of last change. It is written with the Deflate of
  the Blaise library (`Compression.Gzip`), nothing of the system, a megabyte at a time, each a
  member of the gzip file: memory stays the same however large the file, and `gzip`, `zcat` and
  `zgrep` read the members as one text. `MaxFiles` counts compressed and not yet compressed
  together. `Close` does not wait for the compression, `WaitForCompression` does; a file left
  uncompressed by a program that was stopped is compressed at the next file put aside (those of
  the same folder). A file that cannot be compressed stays as it is (`CompressFailures`).
  `.zip`, `.bz2` and `.xz` are refused.

The idea of an archive folder is the one of `EnhancedDailyRollingFileAppender` in
[openutils-log4j](https://github.com/openmindlab/openutils-log4j) (Apache-2.0); nothing of its
code is here.

## Not waiting for the disk

    Files := TRollingFileAppender.Create('file', '/var/log/shop/shop.log', Layout);
    Behind := TAsyncAppender.Create('async', 1024);
    Behind.AddTarget(Files);
    RootLogger().AddAppender(Behind);
    …
    LogRepository().CloseAll();     // before the program ends

`Append` puts the event in a queue and returns; a thread of the appender takes the events from
the queue, in order, and gives them to the appenders behind, which compose the text and write
it. It is log4j's `AsyncAppender`.

- The queue has a limit (`Capacity`, 1024 if not said). When it is full, with `Blocking` (the
  default) the thread that logs waits for room: no line is lost, and a disk that stays slow
  slows the program as it would without the queue. With `Blocking := False` the event is thrown
  away and counted (`Discarded`; `LogAsyncDiscarded(Repository)` sums the queues of a
  repository, for a program that wants to say so).
- `Close` (and so `CloseAll`, and a new configuration) writes what waits, stops the thread and
  closes the appenders behind. **What is in the queue when the program is killed, or ends
  without closing, is lost**: a program that uses the queue calls `CloseAll` before it ends.
  What is logged after `Close` goes straight to the appenders behind.
- The context of an event is copied when it enters the queue.
- `Flush` returns when everything that was in the queue has been written. `Waits` and
  `Highest` say how many times a thread waited for room and the most the queue held.

What it buys depends on the disk. On a fast one it costs a little instead: with Pascal Server
Pages answering 80 000 requests a second and logging each as JSON into a rolling file, the
queue made the server between 0 and 5% slower over two series of runs (the write is already a
small part of a request, and the queue adds a copy of the event and a second thread). It is for
a slow or irregular disk, where a write can take milliseconds; that case was not measured.

## A mail for an error

The library does not speak SMTP: the program gives a `TLogMailSender` (one method, `Send`), which
sends a message the way the program sends its mail. The appender decides when, and what it says.

    Mail := TMailAppender.Create('mail', TPatternLayout.Create('%d %-5p %c - %m%n'), Sender);
    Mail.Recipients := 'who-is-on-call@example.com';
    Mail.UseSubject('[shop] %p %c: %m');
    Mail.SummarySeconds := 300;
    Behind := TAsyncAppender.Create('mail-queue');
    Behind.AddTarget(Mail);
    RootLogger().AddAppender(Behind);

- An event at `TriggerLevel` or above (`llError` if not said) sends a mail.
- **The subject comes from a pattern**, so in a mailbox two different errors are two different
  lines and the same error is one conversation. One line, at most 150 bytes.
- **The lines before.** Events under the trigger level are not sent: the last `BufferSize` (20)
  are kept and go in the mail of the next error, before its line.
- **Repeated errors.** With `SummarySeconds`, an error like one already sent in the last so many
  seconds is counted instead of sent; when the time is over one mail says how many more there
  were (`[41 more] …`) with the last of them. "Like" is the same logger, level and exception
  class, and the same message with its numbers masked (`MaskDigits`): "order 41 failed" and
  "order 42 failed" are one error.
- **A ceiling.** `MaxPerHour` (30; 0 for none) whatever happens; the mails not sent are counted
  (`HeldBack`) and the next one says how many they were.
- `Written` counts the mails sent, `Failures` those the sender could not send. A sender that
  fails or raises does not stop the program that logs.

The appender has no thread of its own. The time of a summary is looked at when another event
arrives, when the program calls `LogMailTick(Repository, InstantNow())` (once a second is
enough) and at `Close`. The event that causes a mail waits for the sender: put the appender
behind a `TAsyncAppender`, as above. A sender must not log to a logger that leads back to the
same appender.

The subject from a pattern, the lines before the error and the summary of repeated errors are
ideas of [openutils-log4j](https://github.com/openmindlab/openutils-log4j)
(`DynamicSubjectSMTPAppender`, `AlternateSMTPAppender`, `ExtendedSmtpAppender`; Apache-2.0);
nothing of its code is here.

## To another machine

    Far := TSocketAppender.Create('far', 'logs.example.com', 5170, False, TJsonLayout.Create());
    Behind := TAsyncAppender.Create('far-queue');
    Behind.Add(Far);
    LogRepository().AddAppender('', Behind);

The text of each event, as the layout composes it, goes to `host:port` over TCP (`False`) or
UDP (`True`). With a `TJsonLayout` that is one JSON object per line, what the TCP and UDP
inputs of Logstash, Vector and Fluent Bit read. It is log4j's `SocketAppender`.

- **Creating it does not connect**: a collector that is down does not stop the program from
  starting. The first event connects; the name is looked up at every connection.
- **An event that cannot be sent is counted (`Failures`) and lost**: nothing is kept for later
  (log4j's `immediateFail = true`, the only way here).
- After a connection that failed, nothing is tried for `ReconnectDelayMs` (5 seconds): the
  events in between fail at once. 0 tries at every event.
- Connecting waits at most `ConnectTimeoutMs`, and sending at most `WriteTimeoutMs` when the
  other side does not read (2 seconds each): for that long whoever logs waits, so **put it
  behind a `TAsyncAppender`**, as above.
- **TCP gives no receipt**: what was sent just before the other side went away can be lost
  without anyone knowing. Before each event the appender looks whether the other side has
  closed, so a collector that was restarted is noticed at the first event after it, which is
  the one lost; a cable that is pulled is noticed only when the system says so.
- UDP: one datagram per event, at most 65507 bytes of text (a longer one is a failure); nobody
  says whether it arrived. A name with several addresses (`localhost` is often `::1` before
  `127.0.0.1`): when the system reports that a datagram was refused, the event is sent again to
  the next address, which is then the one used; the datagram before it is lost.
- `Reopen` closes the connection: the next event opens a new one.

IPv4 and IPv6, as the system resolves the name.

### TLS

    Far := TSocketAppender.Create('far', 'logs.example.com', 6514, False, Layout);
    Far.UseTls('/etc/shop/collector-ca.pem', '');    // '' and '': the system's certificates, the host's name

- **The certificate of the other side is always verified**, and so is its name: there is no way
  to turn that off. For a collector with a certificate of your own, give the PEM file of who
  signed it; for an address in numbers, or a name that is not the one in the certificate, say
  the name as the second argument.
- **Which TLS**: OpenSSL 3 when the machine has it (`libssl.so.3`, loaded at the first
  connection, not needed to start the program): TLS 1.2 and 1.3. When it has not, the TLS of
  Blaise's library, written in Pascal: **TLS 1.3 only**, so a collector that stops at TLS 1.2
  refuses the connection (`LastError` says `protocol_version`). If the program has installed a
  provider of its own (`GTlsProvider`), that one. `LogTlsInUse` says which.
- A connection that fails for its certificate is a failure like any other: counted, tried again
  after the delay; `LastError` says why.
- **Not from inside a fiber**: under Blaise's fiber scheduler the handshake would park the
  fiber with the appender's lock held, so the connection is refused there (`LastError`). Put
  the appender behind a `TAsyncAppender`, whose thread is not a fiber.
- Not there: a certificate of the client, UDP (DTLS).

Tested against a TLS server of the test program (Blaise's TLS 1.3, with the certificate of
`src/test/tls`, made for the tests: its key is no secret) through both providers, and by hand
against `openssl s_server` with `-tls1_2` and `-tls1_3`.

### HTTP

    Web := THttpAppender.Create('web', 'https://logs.example.com/ingest', TJsonLayout.Create());
    Web.Header('Authorization', 'Bearer ' + Token);
    Web.BatchSize := 100;       // 1 if not said: a request for each event
    Web.BatchMillis := 1000;    // the first of a group does not wait longer than this

`THttpAppender` (unit `logkit.http`) sends the events with POST (or PUT) to a collector.

- **The body is the text of the events, one after the other**, as the layout wrote them. With
  `TJsonLayout` that is a JSON object on each line (NDJSON, `application/x-ndjson`), which
  Vector, Fluent Bit, Logstash and VictoriaLogs read as it is. The formats that want an envelope
  of their own are **not** made: the push of Loki, the `_bulk` of Elasticsearch with its action
  lines.
- **An answer from 200 to 299 means written; any other, and no answer, means not written**, for
  every event of the request: counted in `Failures`, and lost (nothing is kept to be sent
  again). `LastStatus` and `LastError` say what happened.
- **Groups**: with `BatchSize` above 1 the events wait in memory until there are that many, or
  the body passes 1 MB, or the oldest has waited `BatchMillis`. That time is looked at by the
  thread of the `TAsyncAppender` the appender is behind (about once a second), or by the program
  with `LogHttpTick` when there is no queue. `Close` sends what waits; a program that is killed
  loses it.
- **The connection is kept** between the requests when the answer says its length. One that the
  collector closed in the meantime is opened again and the request made again once: an event
  can then arrive twice, when the collector had taken the request and closed before answering.
- `https://` is TLS as above: the certificate and its name always verified, `UseTls` for the PEM
  file of who signed it.
- Each request waits for its answer (`ReadTimeoutMs`, 5000): put the appender behind a
  `TAsyncAppender`. After a silence or a failure to connect nothing is tried for
  `ReconnectDelayMs`.
- A header cannot be Host, Content-Length, Content-Type (that is `ContentType`), Connection or
  Transfer-Encoding, nor hold an end of line. An address with a name and a password in it is
  refused: they belong in a header.
- Not there: compression of the body, redirects (a 301 is a failure), proxies, HTTP/2.

Tested against an HTTP server of the test program, plain and over TLS (answers that say no,
connections that end in every way, a collector that keeps silent); not against a real collector.

### Syslog

    Layout := TSyslogLayout.Create(True);        // True: RFC 5424; False: the old BSD format
    Layout.AppName := 'shop';
    Layout.NewLine := True;                      // over TCP: an end of line after each message
    Far := TSocketAppender.Create('syslog', 'logs.example.com', 514, False, Layout);

`TSyslogLayout` (unit `logkit.syslog`) composes syslog messages, for a socket appender that
sends to rsyslog, syslog-ng or the collector of a cloud. It is log4j's `SyslogAppender`.

    <134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [mdc@32473 logger="shop.orders" request="7f3a"] paid
    <134>Dec 22 11:05:09 web1 shop[4242]: shop.orders - paid

- The priority is `Facility` × 8 + the severity: `FATAL` 2, `ERROR` 3, `WARN` 4, `INFO` 6,
  `DEBUG` and `TRACE` 7. `Facility` is `LOCAL0` (16) if not said; `LogSyslogFacility` gives
  the number of a name.
- `HostName` and `ProcessId` are filled in from the system; `AppName` is yours to say.
- RFC 5424 carries the context of the event as structured data (`IncludeContext`, `ContextId`,
  `EnterpriseNumber`: 32473, the number reserved for examples, unless you say yours). The BSD
  format has no place for it, nor for the year and the milliseconds.
- The logger's name is the first of the structured data (RFC 5424) or stands in front of the
  message (BSD), unless `IncludeLogger` is false.
- An exception follows the message (`paid EDbError: database is locked`). A message is always
  one line: control characters become spaces.
- Over TCP messages are told apart by the end of line (`NewLine`); the length in front (the
  other way of RFC 6587) is not there.

Read back by a real rsyslog 8 (UDP and TCP, both formats, UTF-8 text, structured data).

## To a table

`TDatabaseAppender` makes a row of each event. The library knows no database: who writes the rows is
an object of your program, a `TLogRowWriter`, as for the mail.

```pascal
type
  TMyWriter = class(TLogRowWriter)
  public
    function WriteRows(const Connection, Table: string; Columns: TList<TLogColumn>; Rows: TList<TLogRow>;
      out Problem: string): Boolean; override;
  end;

Rows := TDatabaseAppender.Create('rows', 'app_logs', TMyWriter.Create());
Rows.AddTimestamp('logged_at');
Rows.AddColumn('level', '%p');
Rows.AddColumn('logger', '%c');
Rows.AddColumn('request', '%X{request}').EmptyIsNull := True;
Rows.AddColumn('message', '%m');
Rows.BufferSize := 50;
Queue := TAsyncAppender.Create('queue');
Queue.AddTarget(Rows);
```

- A column takes its value from a pattern, or is the moment of the event (`AddTimestamp`: milliseconds
  since 1970-01-01 UTC, as a decimal text, for the writer to turn into what the table wants). Every
  value reaches the writer as a text, with a mark for `NULL`; the writer passes them as parameters of
  its statement. There is no `literal` as in log4j: a text of the configuration never goes into a
  statement as it is.
- The names of the table and of the columns do go into the statement, so they are checked when the
  appender is made: letters, digits and underscores (`LogIsSqlName`), one dot allowed in the table
  for a schema.
- **The appender does not create the table**: it belongs to your schema.
- `BufferSize` rows are written together, in one call (one transaction, if the writer makes one), or
  fewer when the oldest has waited `BufferMillis`. `Close` writes what waits; a program that is killed
  loses it.
- Rows the writer could not write are counted in `Failures` and lost (`LastError` says why). After a
  failure nothing is tried for `ReconnectIntervalMs` (5 seconds), and the rows that come meanwhile fail
  at once: a database that is down does not make every event wait for it.
- Put it behind a `TAsyncAppender`: a row costs the time of the database. And never write to the log
  from inside the writer.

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

## JSON

`TJsonLayout` (unit `logkit.json`) writes each event as one line, for the programs that collect
logs:

    {"time":"2026-12-22T11:05:09.102Z","level":"INFO","logger":"shop.orders","message":"paid","error":{"class":"EDbError","message":"database is locked"},"context":{"request":"7f3a"}}

The moment is in universal time; `error` and `context` are there only when the event has them.
`Fixed('app', 'shop')` adds a member to every line.

## The context of a piece of work

What log4j calls the ThreadContext: values that every line of a request carries. Here it is not
tied to the thread — in Blaise a fiber resumes on another thread, and a logging library should
not bring the scheduler with it. The piece of work owns a `TLogContext` and logs through loggers
bound to it (unit `logkit.context`):

    Context := TLogContext.Create();
    Context.Put('request', RequestId);
    Log := GetBoundLogger('shop.orders', Context);
    Log.Info('order confirmed');          // carries request=…
    Context.Put('user', UserName);        // from here on, the user too

A `TBoundLogger` is a small object: one for each request is fine. A context belongs to one piece
of work and is not protected for several threads at once.

## Configuration from a file

Unit `logkit.config`, in the style of log4j2's `.properties`:

    property.folder = ${env:SHOP_LOGS:-/var/log/shop}

    appender.console.type = Console
    appender.console.layout.pattern = %d %-5p %c - %m%n

    appender.file.type = RollingFile
    appender.file.name = main
    appender.file.fileName = ${folder}/shop.log
    appender.file.layout.type = JsonLayout
    appender.file.policies.size.size = 10MB
    appender.file.policies.time.interval = 1
    appender.file.strategy.max = 14
    appender.file.filter.threshold.level = info

    rootLogger.level = info
    rootLogger.appenderRef.a.ref = console
    rootLogger.appenderRef.b.ref = main

    logger.orders.name = shop.orders
    logger.orders.level = debug
    logger.orders.additivity = false
    logger.orders.appenderRef.a.ref = main

| | |
|---|---|
| `Console` | `target` = `SYSTEM_ERR` (default) or `SYSTEM_OUT` |
| `File` | `fileName` |
| `RollingFile` | `fileName`; `policies.size.size` (`KB`, `MB`, `GB`); `policies.time.interval = 1` for a file a day, or a period of the pattern; `strategy.max`; `filePattern` (above: `archive/shop.%d{yyyy-MM-dd}.%i.log`, with `.gz` at the end to compress) |
| `Memory` | `maxLines` |
| `SMTP` | `to`; `subject` (a pattern, `%p %c: %m` if not said); `triggerLevel` (`error`); `bufferSize` (20); `burstSummarizingSeconds` (0: every error is a mail); `maxPerHour` (30). The sender is the one the program gave with `LogMailUse` before reading the file: host, port, sender address and credentials are the program's business, and keys such as `smtpHost` are refused |
| `Socket` | `host`, `port`; `protocol` = `TCP` (default) or `UDP`; `connectTimeoutMillis` (2000), `writeTimeoutMillis` (2000), `reconnectionDelayMillis` (5000; 0 tries at every event). `protocol` = `SSL` (or `TLS`) for TLS over TCP, with `ssl.trustStore.location` (a PEM file, not a Java key store) and `ssl.hostName`; `ssl.verifyHostName = false` is refused |
| `Syslog` | a `Socket` with the layout of syslog: `host`, `port`, `protocol` and the timeouts as above; `format` = `RFC5424` (default; log4j's is `BSD`, which has no place for the context) or `BSD`; `facility` (`LOCAL0`); `appName`; `hostName` (the machine's); `newLine` (`true` over TCP, `false` over UDP); `includeLogger` (`true`); for RFC 5424 `includeMDC` (`true`), `mdcId` (`mdc`), `enterpriseNumber` (32473). No `layout.…` keys |
| `Http` | `url` (`http://` or `https://`, with the `ssl.` keys of `Socket`); `method` = `POST` (the default) or `PUT`; `headers.NAME = value` (a value can come from the environment: `${env:LOG_TOKEN}`); `contentType`; `batchSize` (1), `batchMillis` (1000); `connectTimeoutMillis`, `writeTimeoutMillis`, `readTimeoutMillis`, `reconnectionDelayMillis` |
| `Database` | `tableName`; `connection` (which database: a text for the program's writer); `columnMapping.X.name` with `columnMapping.X.pattern`, or with `columnMapping.X.isEventTimestamp = true`; `columnMapping.X.nullIfEmpty`; `bufferSize` (1), `bufferMillis` (1000), `reconnectIntervalMillis` (5000). No layout, no `literal`. The program says who writes with `LogDatabaseUse`: without it the file is refused |
| `Async` | `appenderRef.X.ref` = the appenders it stands in front of (not another `Async`); `bufferSize` (1024); `blocking` = `true` (default) or `false`; `filter.threshold.level`. No layout: the appenders behind have theirs |
| every appender | `name` (otherwise its identifier in the file), `layout.type` = `PatternLayout` (default, with `layout.pattern`) or `JsonLayout` (with `layout.fixed.KEY = value`), `filter.threshold.level` |

`rootLogger = info, console, main` is the short form. `${name}` is a property of the file,
`${env:NAME}` a variable of the environment, `${env:NAME:-text}` with what to use when it is
not set. Lines that start with `#` or `!` are comments.

    LogConfigureFile(LogRepository(), 'log.properties');

    Config := TLogConfigFile.Create(LogRepository(), 'log.properties');
    Config.Load();
    …
    Config.ReloadIfChanged();     // every few seconds: applies the file if its text changed

Applying a configuration replaces all of the one in force; loggers already held by the program
stay valid. Nothing is applied unless everything is right: an unknown key, a level that does not
exist, a file that cannot be opened are an `ELogConfig` with the line (`Line`, `Problem`), and
what was in force stays. A wrong file is reported once by `ReloadIfChanged`, not at every call.

Not from log4j2: compression other than `.gz`, intervals other than 1, `%d` letters other than those above,
`fileIndex`, `Delete` actions (there is `strategy.max`), filters other than the
threshold, asynchronous loggers (there is the `Async` appender), `monitorInterval` (the program calls `ReloadIfChanged` when
it wants).

## Threads

The lock of the repository protects levels, appenders and the list of loggers, and is held by a
thread that logs only for the time of seeing where its event goes. The text of the event is
composed by that thread outside any lock; each appender has its own lock for the write (and for
rolling, reopening, closing). Lines from several threads do not mix, threads that log to
different files do not wait for each other, and those on the same file wait only for the write.
The locks are the system's mutex.

On the machine where it was written, one line with a date costs about 3 µs from the call to the
write; a server with a line for each request (Pascal Server Pages, 24 threads, 80 000 requests a
second) runs as fast as with its previous hand-written log.

## Building

[PasBuild](https://github.com/graemeg/PasBuild) and Blaise v0.18.0-SNAPSHOT (its main branch at commit
`742b5a5`, 2026-12-30, or later): the network appenders call two routines of Blaise's runtime that
were renamed after v0.17.0 (`_WouldBlock`, `_Interrupted`), so an older compiler builds the library
but the program does not start ("undefined symbol").

    ./build.sh            # builds and runs the tests: expected "OK (79 tests)"
    ./build.sh install    # into the local PasBuild repository

`PASBUILD` and `BLAISE` say where the two programs are.

Tested with eight threads logging at once into a rolling file (every line arrives whole, once),
and through the queue of an `Async` appender (also in order, thread by thread).
Tested with other files in the folder of the files put aside: none is deleted.
The mail appender is tested with a sender that records; a real relay is the program's side.
The socket appender is tested against listeners of the test program, on the loopback address: a
collector that stops and comes back, one that never reads, datagrams.
Not tested: a pattern on another disk than the file (the move becomes a copy), two programs writing the same rolling file (each would put it aside on its own: give
each program its file), a disk that fills up, a day that changes while the program runs for real
(the tests give the events their moment).
