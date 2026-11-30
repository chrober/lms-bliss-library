# Candidate inventory contract

This is an experimental contract and artifact format. Development branches of
the two hosts integrate it; no released plugin or native binary consumes this
shared format directly. The integration and refresh behavior described below
are tested with isolated fixtures, not yet validated in an installed server.

## Inputs and validity

- A scope is explicitly `{kind: "all"}` or `{kind: "library", id: "..."}`. Missing or unknown library IDs must not silently become unrestricted.
- Source identity has nonempty `lyrion_database`, `bliss_database`, `scan_generation`, `media_roots` and `membership` values. The basic builder accepts opaque caller-supplied strings. The experimental verified builder obtains database fingerprints itself; `SourceIdentity::media_roots_fingerprint` hashes the exact ordered root list. The host must still supply and revalidate scan, media roots, selected library and membership generation.
- The inventory holds sorted, unique positive Bliss row IDs and an integrity digest over canonical UTF-8 JSON. This prototype limits IDs to 15 decimal digits; the supported representation and range must be settled before production adoption.
- The membership digest hashes the scope and sorted Lyrion track IDs; it detects changed membership even when counts match. Source capture streams ordered IDs into the existing canonical digest without retaining the membership array. The full builder still materializes membership and candidate arrays.
- Overlapping roots can produce multiple valid Bliss file identities for one
  local track; all matching aliases are considered. A collision absent from
  Bliss does not block the build. If an identity present in Bliss resolves to
  two different local tracks, the build fails closed instead of choosing an
  arbitrary track, including when the Bliss row is ignored. This conservative
  restriction still affects unrelated scopes and requires further work.
- An inventory is valid only if its schema, scope, all source identities, canonical content and digest match. This comparison alone cannot establish that supplied identities are current or that the rows are eligible.
- `BundleGuard` checks the contract version and hashes the bundled module set
  and worker. It rejects incompatible copies already loaded in the process.
  This prevents silent mixing; updating the two plugins independently to
  incompatible bundles can therefore make the second host fail closed.

## Host integration boundary

Better Call Bliss sends the optimizer an `lms-local-candidate-inventory-v1` artifact containing `allowed_row_ids`, while Lab's mixer reads a JSON array of file paths. Neither binary accepts the shared format directly. The Better Call Bliss development branch verifies the shared row IDs against its existing inventory, preserving its host-specific identity and audit artifacts. `OptimizerAdapter` exists but is not used by that host. Lab's development branch uses `MixerAdapter` to resolve the shared row IDs to file identities and publish a native JSON array. The adapter rejects partial duplicate-file sets, and caches a checksummed path envelope as well as the native artifact. Hosts revalidate source freshness before use.

The source-capture API can stream ordered member IDs to a host callback while
computing the shared membership digest. Better Call Bliss uses that stream to
derive its existing membership checksum, avoiding a second host membership
scan on a warm hit. The shared capture still reads membership on each worker
request; this does not yet meet the plan's no-rescan warm-path objective.

The prototype builder acquires Lyrion membership and Bliss rows using read-only connections, delegates filename/CUE mapping to the caller, and rejects changes detected via SQLite `data_version` and database file metadata during a build. `build_verified` additionally checks candidate-relevant database identities before and after the build. `capture_source_verified` captures those identities and membership without mapping candidates; a worker can use it to find a cached inventory before attempting a full build. Checks cannot prevent a change after validation or establish an atomic snapshot spanning both databases. `FileIdentity::make_mapper` supplies a reusable Lyrion URL/media-root mapper with CUE suffixes and precomputed root descriptors; parity with both hosts, all supported operating systems and unusual encodings still requires integration tests. The caller still validates the named library and scan/root generation. Do not run this synchronous code on the Lyrion event loop.

`Worker` launches a separate executable and exposes non-blocking polling, terminal status and cancellation. `bin/build-inventory.pl` reads a request file, bootstraps the Lyrion OS and utility modules, builds a verified inventory and writes JSON to its private stdout file. It requests lower CPU priority on Unix. Lab's development branch invokes this worker; Better Call Bliss invokes the shared builder inside its existing background worker. Synthetic builds have passed using the Pi's actual Lyrion modules. Process cleanup, escalation for workers that ignore termination, cancellation races, lifecycle across shutdown, Windows, and larger-library performance require further work.

The candidate worker opens read-only SQLite observer connections and hashes a
deterministic, length-framed stream of candidate-relevant rows. Lyrion identity
covers local audio track IDs, URLs and track numbers; Bliss identity covers row
IDs, files and eligibility, including ignored rows needed for ambiguity checks.
Library membership and media roots have separate identities. Consequently an
unrelated listening-history update does not invalidate a candidate inventory.
Subsequent checks within that worker reuse the fingerprint only while file
identity and the observers' `PRAGMA data_version` remain unchanged. A detected
change fails the worker; fingerprints are never reused across worker processes.
This detects normal SQLite commits and file replacements, not arbitrary
out-of-band byte edits that evade both metadata and SQLite change detection.

These identities cover only candidate membership and file mapping. Host-owned
metadata artifacts can depend on additional data, such as track durations,
recording IDs and artist credits, and must maintain their own broader freshness
checks. They must not use the candidate-only fingerprint as proof that those
additional fields are unchanged.

`Coordinator` is a prototype in-process scheduler. Requests with the same frozen scope and supplied source identities share a worker; its default limit is one concurrent worker, and other keys wait in FIFO order. Each subscriber can cancel independently; the worker is cancelled when the last subscriber leaves. A worker's lock-contention exit status 75 schedules a non-blocking retry, with exponential delay starting at two seconds, capped at 30 seconds and at 30 retries by default. Waiting jobs do not occupy a worker slot and can be cancelled. Exhausted retries report an error. Successful results are validated against the frozen identity before callbacks are delivered. A host must call `poll`, provide safe worker launch and result collection callbacks with unique output paths for every attempt, and report callback failures. The coordinator does not yet provide a process-wide singleton across independently bundled host copies, priority promotion, shutdown handling or automatic Lyrion timers. Collecting and copying a large result may still block its caller.

`BuildLock` is an experimental non-blocking advisory lock keyed by the frozen scope and source identities. Contention returns no guard; a different generation has a different lock. The lock is released when its guard is closed or its owning process exits, and its file descriptor is closed on `exec`. Lock files deliberately remain on disk: unlinking one while another process has it open could create two independently locked files for the same key. Processes must use the same lock directory and cooperate with this protocol; reliable locking on non-local filesystems and Windows has not been verified.

For the optional cached worker path, the spawned worker owns the lock while `CachedBuild` checks freshness, reuses or builds an inventory, checks freshness again and publishes a newly built result. A contending worker exits with status 75 rather than waiting. The caller supplies the exact scope and may provide the expected source identity; otherwise the worker captures it before locking. The caller must revalidate freshness before use; a successful check does not prevent later changes. The worker checks database fingerprints, media roots and scan generation, and still requires the host to verify named-library existence. Cache access and fingerprinting happen in the worker, not on the event loop. Supplied source identities must have been obtained and validated correctly, including their membership digest. The coordinator retry path has been tested with a real worker and a held lock, but its current API still requires an identity before launch and neither host uses it yet. Cross-process lifecycle and orphan handling, plus an efficient way to obtain and revalidate a current identity, remain open.

The prototype store writes a temporary file and uses an exclusive hard link to publish a content-addressed artifact without exposing partial writes or replacing an existing artifact. It checks both the filename digest and the internal contract on load. The cache index is keyed by normalized scope and all caller-provided source identities; it publishes an immutable pointer atomically and rejects conflicting artifacts for the same key. A hit is only as fresh as the source identities supplied by the caller. Invalid entries and artifacts are quarantined before rebuilding under the appropriate lock. Concurrent publication and lock contention are tested on Linux; installed-host coordination is not yet verified. Filesystems without hard-link support fail closed; Windows and other filesystems remain untested. No fsync/durability guarantee, retention or cleanup is implemented.

Production work must preserve the existing filename/CUE matching semantics and prove consistency across a build. It must coordinate concurrent builders across hosts and processes, keep active readers safe, and fail closed when scope or freshness cannot be established. The API and policy for worker lifecycle, cancellation, cleanup and incompatible vendored versions remain incomplete.

## Synthetic performance check

`bench/synthetic.pl` creates isolated temporary SQLite databases and removes them when it exits. On the development Pi, one 200,000-track fixture with 100,000 eligible candidates took 7.04 seconds for a cold build and 8.52 seconds for source capture plus a warm cache lookup before the native JSON change. A subsequent run with the same fixture size and `JSON::XS` took 5.49 seconds cold and 3.18 seconds warm; direct cache lookup fell from 5.89 to 0.75 seconds. In another run, initial conversion plus publication of cached mixer paths took 5.14 seconds; reusing them took 1.17 seconds, in addition to obtaining the shared inventory. These are single synthetic measurements, not latency guarantees or tests of live databases, Lyrion responsiveness, or both hosts. The codec falls back to `JSON::PP` when `JSON::XS` is unavailable, and tests compare their output for representative canonical artifacts. Conversion, real-library performance, source freshness and startup behavior require further work.

An isolated read-only worker using real Pi databases (approximately 196.5 MiB
Lyrion and 36.8 MiB Bliss) took 46.76 seconds cold and 25.07 seconds on a warm
hit before per-worker validation sessions. With a session, a subsequent build
took 19.15 seconds and a warm hit took 7.87 seconds. These are single
low-priority runs, not controlled end-to-end playback or preview benchmarks;
the source databases changed between the two build measurements.
After adding overlapping-root alias checks, another real-library run took
26.40 seconds cold and 12.53 seconds warm. Conditions were not controlled,
and the timings do not measure a complete host workflow.

The shared refresh runtime subscribes to Lyrion's `rescan done` notification,
debounces repeated events and serially refreshes previously requested scopes in
a low-priority worker, with bounded retries. It performs no periodic work while
idle and never prebuilds all virtual libraries. A scan notification does not
establish that subsequent Bliss analysis has completed; on-demand use must
still check the current identities and rebuild when needed. The refresh path
has fixture coverage, but has not yet been validated in an installed server.
