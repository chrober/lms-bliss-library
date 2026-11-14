# Bliss Library

Bliss Library is an experimental, host-neutral Perl component for sharing a
Lyrion candidate-library inventory. It is bundled by its hosts, not installed
as a separate Lyrion plugin.

## Status

Development branches of [Better Call Bliss](https://github.com/chrober/lms-better-call-bliss)
and [Bliss Mixer Lab](https://github.com/chrober/lms-blissmixer-lab) use the
same on-disk snapshot for matching database generations and library scopes.
Lab also prepares a file-path artifact for its native mixer. Better Call Bliss
retains its existing audit and identity artifacts. These changes have not been
released or validated in an installed production server.

The shared runtime remembers successfully requested scopes. After a Lyrion
scan, it refreshes those scopes in a low-priority worker; it does not build
snapshots for every available virtual library. Foreground use still verifies
the current database, scope and scan identities, so a completed scan is not
treated as proof that later Bliss analysis has finished.

Both hosts must bundle identical component files. Incompatible copies are
rejected rather than mixed in one server process. Background refresh is
best-effort; a missing or invalid cache is rebuilt on demand. In a running
server, each host can reuse its last verified unchanged scope without another
membership scan. The first request after restart and the other host's first
request still verify source data. Initial builds hash database content and use multiple arrays; production-scale latency,
Windows behavior, lifecycle cleanup and cache retention remain to be verified.
If two local tracks have the same Bliss-relative file identity, the current
implementation fails closed because it cannot unambiguously associate that
identity with one track.

See [CONTRACT.md](CONTRACT.md) for the artifact and correctness contract.

## Tests

Run `prove -l t` with Perl, `DBI`, `DBD::SQLite`, `JSON::PP`, `Digest::SHA`,
`Proc::Background`, and `Test::More`. Worker integration also requires the
Lyrion Perl modules or the test stubs. Tests use synthetic databases.

## License

GPL-3.0-only; see [LICENSE](LICENSE).
