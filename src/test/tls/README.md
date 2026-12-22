Certificates for the tests of TLS (`logkit.tls.tests`), made on 2026-12-22 with `openssl`, valid
until December 2036:

- `ca.pem`: a certificate authority made for these tests (its key was thrown away);
- `server.pem`, `server.key`: a certificate for `localhost` and `127.0.0.1` signed by it, and its key;
- `other-ca.pem`: another authority, that signed nothing.

The key protects nothing: it is public on purpose. Do not use any of these outside the tests.
