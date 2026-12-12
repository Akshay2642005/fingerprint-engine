# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.0] - 2026-12-12

First stable 1.0.0. The engine and the browser SDK ship aligned at `1.0.0`:
this tag publishes the GitHub release and GHCR images (with `:latest` moving
to `1.0.0`) and the SDK to npm `latest`.

### Added

- **Two-digest fingerprint result, delivered end-to-end** (since v0.7.2/rc.1):
  every reply carries the full digest plus the resize-stable core digest
  (`coreDigestHex`, `coreFeatureCount`, `coreVersion`). `coreDigestHex` is
  the identity key — it survives resize, fullscreen, minimise and zoom;
  `digestHex` remains the full signature and changes with window geometry.
- **Envelope dead-lettering (ADR-016 completed):** unroutable
  `collection_event` publishes now share the reply path's exactly-once DLX
  republish and counters instead of being silently dropped.
- **Full-semver version reporting:** binaries print the complete version
  including prerelease suffixes during the rc.1/rc.2 cycle.

### Fixed

- **BUG-018 — AMQP consumer no longer aborts on early deliveries:**
  `basic.deliver` frames arriving during the publisher-confirm wait are
  stashed and handed to the next `consume_next()` call instead of
  terminating the client. (CI previously passed vacuously — no workflow
  provided a broker for the live e2e.)
- **Release pipeline:** prerelease tags mark GitHub releases as prereleases
  and keep GHCR `:latest` on stable tags; the tag-driven npm job now
  installs SDK dependencies (pinned `tsc` on PATH) before building, and
  only runs when the SDK version equals the tag.

### Removed (breaking)

- **Deprecated credential flags removed** — `--amqp-user`
  and `--amqp-password` no longer parse (ADR-017 §2, deprecated since
  v0.7.0). Migrate to the `FPKG_AMQP_USER` / `FPKG_AMQP_PASSWORD`
  environment variables. Half-pair env credentials fail startup; the
  `guest`/`guest` development default warns loudly. `--amqp-address` and
  `--amqp-vhost` are unchanged.

## [1.0.0-rc.2] - 2026-12-12

> Pre-release — engine version synced to the browser SDK. No functional
> changes since `1.0.0-rc.1`; this cut aligns every version surface at rc.2.

### Changed

- Engine bumped to `1.0.0-rc.2`, matching
  `@akshay2642005/fingerprint-sdk@1.0.0-rc.2` already published on npm
  `@next`. The release run's Publish to npm job failed at the
  `zig build clients:browser` step (`tsc: FileNotFound` — the tag-driven
  job lacks the npm-install/tsc-PATH steps `sdk-publish.yml` has, and the
  build runs before the already-published check), so the tag published
  nothing to npm; dist-tags are unchanged (`next` = rc.2, `latest` = 0.4.1)
  and GHCR `:latest` remains on the last stable tag (v0.7.2). The pipeline
  fix is planned with the stable 1.0.0 cut.

## [1.0.0-rc.1] - 2026-12-12

> Pre-release — engine only. The browser SDK stays at `1.0.0-rc.2` on npm
> `@next`; this tag does not publish npm (the release pipeline's
> version-differ guard skips the publish step), and GHCR `:latest` stays on
> the last stable tag.

### Fixed

- **AMQP push consumer no longer aborts on early deliveries (BUG-018).**
  With publisher confirms always on, a `basic.deliver` routed to a
  same-channel consumer could arrive while the client awaited the publish
  confirm, and the client terminated with `Unexpected basic.deliver (no
  active consumer)`. Early deliveries are now stashed and handed to the
  next `consume_next()` call. CI never caught this because no workflow
  provides a broker; the live-broker e2e now passes with a broker present.
- **Unroutable `collection_event` envelopes dead-letter instead of dropping.**
  The envelope publish now shares the ADR-016 `publishWithDlq` path with the
  reply publish: exactly one DLX republish, `unroutable`/`dlq`/`dlq_failed`
  counters, no silent drops (e13s02).

### Changed

- **ADR-017 credential follow-through completed.** Setting only one of
  `FPKG_AMQP_USER`/`FPKG_AMQP_PASSWORD` fails startup; the `guest`/`guest`
  development default now warns loudly; `.env.example` added, `.env`
  gitignored, and `compose.yml` interpolates `${FPKG_AMQP_USER:-guest}` /
  `${FPKG_AMQP_PASSWORD:-guest}` (e13s03). The deprecated
  `--amqp-user`/`--amqp-password` flags remain through the RC and are
  removed at stable 1.0.0.
- Browser SDK already published separately as
  `@akshay2642005/fingerprint-sdk@1.0.0-rc.2` on npm `@next` (via the SDK
  Publish workflow; this engine tag does not publish npm). The release
  carries the v0.7.2 API addition: `WorkerReply` now exposes
  `coreDigestHex`, `coreFeatureCount` and `coreVersion` from the 72-byte v2
  result payload, so consumers can key identity on the resize-stable core
  digest instead of the geometry-sensitive full digest. v1 replies still
  parse unchanged.

## [0.7.2] - 2026-12-08

### Fixed

- **The resize-stable core digest now reaches every consumer.** The engine has
  always computed two digests: a full digest over every signal and a core digest
  over the 24-feature stable subset, with window geometry, viewport size,
  `devicePixelRatio` and orientation deliberately excluded from the core. Only
  the full digest was delivered, so the same machine produced a different
  fingerprint after any resize, fullscreen toggle, minimise or zoom, and
  captures were not comparable. Live reproduction on 1920×1080 versus 1280×800
  produced full digests `dae3f8a3…` and `b10e7e86…` with an identical core
  digest `0706d14d…`. `parseWorkerReply` parsed only the 36-byte v1 prefix and
  discarded the core triple; `WorkerReply` had no fields for it; `scripts amqp
  get` printed only the full digest; and the SDK docs described `WorkerReply`
  without it.

### Added

- `WorkerReply.coreDigestHex`, `coreFeatureCount` and `coreVersion`, parsed from
  v2 worker replies (bytes 37–73). `coreDigestHex` is the documented identity
  key; `digestHex` remains the full signature and is documented as unsuitable
  for identity. v1 replies still parse, leaving the core fields `undefined`.
- `zig build scripts -- worker request` prints the core digest and verifies it
  against the local engine; `amqp get` and `amqp dlq` print the core digest,
  core feature count and `core_version` alongside the full digest.

## [0.7.1] - 2026-11-13

### Fixed

- **Ingress readiness no longer trusts a dead connection.** `/readyz` and
  `fpkg_ingress_worker_pool_healthy` counted pooled client objects rather than
  reachable workers, and the refresh only ran when the pool was empty, so an
  ingress whose workers all died kept reporting ready until the next request
  failed. The health tick is now gated on elapsed time (~2 s) and runs on every
  iteration, not just idle ones; each tick drops and reconnects connections
  idle past a readiness TTL (default 30 s, configurable via
  `--readiness-ttl-ms`). Failed probes back off per slot (5 s doubling to a
  60 s cap) so dead seeds cannot stall the accept loop.
- **Metrics and probe ports are no longer published to the host.** `compose.yml`
  declares the ingress (`9090`) and worker (`9091`) operational ports with
  `expose:` per ADR-014 §4. A new `compose.override.yml` publishes them on
  loopback for local development only.

### Added

- `--readiness-ttl-ms` ingress flag: how long a pooled worker connection counts
  as proof of liveness before the health tick re-probes it (default 30000).
  `/readyz` lags a dead worker by at most this plus one health tick.

## [0.7.0] - 2026-11-11

### Added

- **M8 observability and operations** — request IDs are minted or honored at
  ingress, carried through `signal_package_context_v2`, logged by the worker,
  and attached to AMQP headers without changing the frozen event envelope.
- **AMQP publish recovery** — mandatory publishing detects unroutable events,
  sends them once to the broker DLQ, reports truthful publish metrics, and
  reconnects once before the next collection after a transport outage.
- **Chaos and SLO acceptance record** — `specs/quality/m8-slo.md` defines the
  availability, latency, readiness, broker outage, worker death, and DLQ gates.

### Changed

- Compose supplies AMQP credentials through `FPKG_AMQP_USER` and
  `FPKG_AMQP_PASSWORD`; the legacy CLI flags remain deprecated for compatibility.

## [0.6.0] - 2026-10-27

### Added

- **Ingress request authentication (HMAC + replay window)** — setting
  `FPKG_HMAC_SECRET` makes the ingress require an HMAC-SHA256 signature over
  `fpkg-hmac-v1 / collected_at / nonce / sha256(body)` in the new
  `x-fpkg-collected-at`, `x-fpkg-nonce`, and `x-fpkg-signature` headers, and
  fail closed otherwise: a missing or malformed header, a forged MAC, a
  timestamp outside the freshness window (`FPKG_HMAC_WINDOW_MS`, default 5
  minutes, past or future), and a replayed nonce are all rejected before the
  body is framed (401/409). MACs are compared in constant time, nonces are
  remembered in a bounded fixed-size cache, and `FPKG_HMAC_SECRET_PREVIOUS`
  supports rotation. Unset by default, in which case the ingress keeps
  trusting the network (D-v1-2). The browser SDK cannot hold a secret, so
  signing is for a trusted edge or platform gateway.
- **Platform ledger reference schema** — `deploy/ledger/` ships the
  platform-side persistence contract for the ADR-013 envelope: Postgres DDL
  (`collection_events`, `uuid` primary key on the SDK-minted `package_id`,
  btree indexes on `fingerprint_id`/`session_id`/timestamps, `jsonb_path_ops`
  GIN over `signals`), the equivalent MongoDB validator plus unique/partial/
  wildcard indexes, and a generated example envelope
  (`tests/fixtures/ledger/collection-event-v2.json`) that the encoder produces
  through the real worker reply path so it cannot drift. Ingestion guidance
  (48-byte frame-header strip, epoch-ms conversion, `ON CONFLICT DO NOTHING` /
  error 11000 idempotency, signals privacy) is in `deploy/ledger/README.md`.
  The engine gains no database dependency.
- **Two-digest fingerprint result** — `fingerprint_result` v2 appends
  `core_digest[32]`, `core_feature_count u16`, and `core_version u16` after
  the unchanged 36-byte v1 prefix (72 bytes total). The stable-core digest is
  the same canonical hash restricted to the registry's core subset, so the
  full digest stays byte-identical and 1.0 consumers that stop at 36 bytes are
  unaffected. Pinned by a compile-time layout guard plus window-resize,
  core-subset-equivalence, and golden-digest tests.
- **Per-collection event envelope** — new outbound-only message type
  `collection_event = 10` carrying the ADR-013 deterministic JSON document
  (`schema_version`, `package_id`, `session_id`, `fingerprint_id`,
  `core_digest`, counts, status, entropy, risk, timestamps, SDK version, and
  canonicalized signals) so a platform ledger can store one row per
  collection without re-joining the live `result.*` fanout. Keys are emitted
  in a frozen order; digests are lower-hex.
- **Worker publishes the envelope** — with `--publish=amqp`, every successful
  `signal_package` / `signal_package_context` now also publishes one
  `collection_event` frame under `result.collection-event`, after the
  unchanged digest reply. The envelope is rebuilt from the same package the
  engine hashed (canonicalized order, v2 digests parsed from the reply) and
  carries the ingress context when the collection arrived over HTTP. Failed
  collections and non-collection frames emit nothing; build/publish failures
  are logged and dropped, so a ledger gap can always fall back to the live
  fanout.
- **`x-fpkg-session-id` through the ingress** — a new optional CORS-allowed
  request header is validated at the boundary (1–128 bytes of
  `[A-Za-z0-9._:-]`, 400 otherwise) and forwarded to the worker in the new
  inbound message type `signal_package_context = 11`, together with the
  ingress arrival time
  (`[u16 session_len][session][i64 ingress_received_at][body]`). The worker
  strips the header and hashes the inner body unchanged, so the digest never
  depends on the context; direct TCP/loopback clients still send a plain
  `signal_package` frame.

### Changed

- **Security plan refreshed for v0.6.0** — `specs/security/SECURITY_PLAN.md`
  now documents the M7 attack surface instead of the pre-ingress one: the
  closed H-1 idle timeout, the optional HMAC boundary (fail-closed, bounded
  replay cache, rotation, what it does and does not prove), the two outbound
  surfaces and exactly what leaves the engine (the digest-only reply vs the
  signal-bearing `collection_event` envelope, best-effort by design), the
  boundary-cap table, the three replay/idempotency layers, PII/at-rest policy
  for the platform-owned ledger, the AMQP-credential CLI-flag gap (S5/M8), and
  the scope that stays platform-side (TLS, rate limits, authn/tenancy, ledger
  reads/retention, DLQ).

## [0.5.0] - 2026-10-21

> Engine milestone release (M6 — API & determinism contract). The browser SDK
> is versioned independently and ships as `1.0.0-rc.1` under npm `@next`; the
> engine tag does not publish npm.

### Added

- **Wire ABI pin** — `tests/serialization/abi_pin_test.zig` pins the FPKG
  header, SignalPackage v1 and v2 bodies, and decode round-trips at compile
  time, so the ADR-012 ABI table cannot drift from code.
- **Registry renumbering guard** — `src/model/feature.zig` carries a 102-entry
  anchor table plus a `comptime` `@field` check; changing or reclaiming a
  `FeatureID` fails the build.
- **Capability negotiation** — the SDK appends an optional sorted/deduped
  `signals` tail to the SignalPackage v2 body; the engine tolerates its absence
  and never hashes it. Unknown feature ids and short/malformed values decode
  tolerantly instead of failing the package.
- **Cross-browser determinism gate** — a 3×3 Chromium/Firefox/WebKit runner
  compares digests against checked-in goldens and fails CI on any drift. The
  per-signal triage matrix and the stable-core contract are documented in
  `specs/quality/`.
- **Stable-core subset** — the registry marks the RFC-defined core features
  with `core` + `core_version = 1`, guarded at comptime and pinned by a core
  signature.

### Changed

- **ADR-012 adopted** — versioning and compatibility contract for the envelope,
  body schema, and SDK, including the breaking-vs-additive table and the v3
  escape hatch.
- **SDK toolchain pinned** — TypeScript `5.9.3`, `types: []`, a type-level
  surface test, and `npm run verify` (typecheck + types + runtime).
- **SDK publishing decoupled from engine tags** — `sdk-publish.yml` publishes
  the SDK from `package.json` via OIDC; `release.yml` skips npm when the tag and
  package version differ.

### Tests

- Engine suite: **491/491** (468 unit + 23 integration).
- SDK: **28/28** runtime contract tests plus the type-level surface suite.

## [SDK 1.0.0-rc.1] - 2026-10-21

> **Pre-release** — install with `npm install @akshay2642005/fingerprint-sdk@next`.
> This is the frozen SDK 1.0 surface; no `latest` promotion until 1.0.0 final.

### Added

- **SDK: frozen 1.0 public API surface** — `specs/product/SDK_API_SURFACE.md`
  now enumerates every supported export and the error contract. New
  `packageSignals()` collects and serializes a `SignalPackage` without sending
  it (the roadmap's `package()` step; the identifier differs because `package`
  is a strict-mode reserved word). `CollectResult` gains `status` and `error`,
  so transport failures — and accepted POSTs whose reply body cannot be read —
  are observable instead of collapsing to `sent: false` with no detail.
  All changes are additive over 0.4.1.

### Changed

- **SDK: reproducible TypeScript surface** — `typescript` is pinned to
  `5.9.3`, `tsconfig` sets `"types": []` so ambient `@types` cannot leak into
  the emitted declarations, and `npm run typecheck` is available. The SemVer +
  deprecation rulebook is published in
  `specs/product/SDK_DEPRECATION_POLICY.md`, including the two-minor
  deprecation window and the PR checklist.

### Tests

- **SDK contract suite** — `tests/clients/browser/contract.test.mjs` pins the
  collect→package→POST round trip: posted bytes, `x-fpkg-*` headers, body /
  package-id / signal-count agreement, worker-reply parsing, and the 2xx,
  non-2xx, network, and worker-rejection paths.
  `tests/clients/browser/types/surface.ts` compiles the frozen signatures and
  negative cases against `dist/index.d.ts` (`npm run test:types`, wired into
  CI).

### Documentation

- **SDK 1.0 release conventions** — `specs/product/SDK_RELEASE_CONVENTIONS.md`
  records the version/tag contract, `next` vs `latest` dist-tags, the canary
  procedure (pack → clean-consumer install → `publish --dry-run`), OIDC
  publishing, and the 1.0.0 checklist. SDK publishing is now decoupled from
  engine tags via the manual `sdk-publish.yml` workflow (OIDC; pre-releases go
  to `@next`); `release.yml` skips npm when the tag and package version differ
  instead of failing the engine release.

## [0.4.1] - 2026-08-29

### Fixed

- **AMQP connection in Docker** — the `worker` image connects to RabbitMQ by
  container name (`rabbitmq:5672`). Hostname resolution now goes through
  `getaddrinfo`, so `docker compose up` starts the full rabbitmq + worker +
  ingress stack without an `invalid --amqp-address` error.
- **Docker compose container-name DNS resolution** — `worker` and `ingress`
  previously failed to connect to `rabbitmq`/`worker` by container name
  because `std.net.Address.parseIp` only accepts IP literals. Connections now
  resolve hostnames via `getaddrinfo` (`transport.resolveHost`).
- **Docker images now exec the binary via `ENTRYPOINT`** — restructured
  `ENTRYPOINT`/`CMD` so `tini` launches the service directly; `CMD` carries
  only the `start` subcommand.

## [0.4.0] - 2026-08-24

### Added

- **AMQP push consumer** (`basic.consume` + `basic_qos`): the client now
  supports broker-initiated delivery via `consume_next()` /
  `consume_body()` / `consumer_ack()` / `consumer_nack()`, in addition to
  the existing polling `basic.get` model.
- **Dead-letter queue (DLQ) topology**: publisher declares `fingerprint.dlx`
  exchange and `fingerprint.dlq` queue on connect. Result queues (declared
  by consumers) can set `x-dead-letter-exchange=fingerprint.dlx` to
  automatically route failed/rejected messages to the DLQ.
- **`zig build scripts -- amqp dlq`**: reads messages from the DLQ, decodes
  each as an FPKG frame, and prints a readable summary (same as `amqp get`
  but on the DLQ queue).
- Consumer e2e test (`tests/adapter/amqp_test.zig`) — skips gracefully
  when no broker is reachable.
- **Full-stack compose**: `docker compose up` now runs rabbitmq + worker +
  ingress. The ingress connects to the worker via `--worker=worker:8080`.
- **`fingerprint-ingress` image published to GHCR** alongside the worker
  in the release pipeline.
- **Cross-platform native binaries** in release artifacts:
  `fingerprint`, `worker`, and `ingress` executables for Linux x86_64
  (musl), Linux aarch64 (musl), macOS x86_64, and macOS aarch64.

### Changed

- Version bumped to 0.4.0 across `build.zig.zon` and `package.json`.

## [0.3.0] - 2026-08-17

### Added

- **Shared CLI folder `src/cmd/` (ADR-011)**: the worker and ingress apps
  live side by side — `main.zig` (combined `fingerprint` binary,
  `worker|ingress` subcommands plus top-level `version`/`help`),
  `worker.zig`, `ingress.zig` (S4 CLI scaffold: `start`/`version`/`help`,
  parse fully implemented and unit-tested; the HTTP server is the next
  backlog slice). Three build targets ship three executables:
  `zig build fingerprint` (combined), `zig build worker`,
  `zig build ingress` (standalone). Distribution works both ways: Docker
  images (`deploy/Dockerfile.worker`, `deploy/Dockerfile.ingress`,
  `zig build docker:worker` / `docker:ingress`) run the component binary;
  binary releases can ship the single `fingerprint` artifact or the
  individual components. `worker start ...` stays byte-compatible.
- **Version single source of truth (ADR-011)**: `build.zig` parses
  `.version` from `build.zig.zon` at comptime and injects it as the
  `version` build-options module (TigerBeetle pattern); the "0.0.0-dev"
  `build_options` fallback stubs are gone. The CLI, AMQP properties, wasm
  metadata, and image tags all derive from the one `.version` in the
  manifest — a drift is impossible by construction.
- CI `cmd-build` job: builds the combined `fingerprint` and standalone
  `ingress` binaries, smoke-tests `fingerprint version`,
  `fingerprint worker version`, `ingress version`, and uploads artifacts.
- **Completion-based async IO layer** (`src/io/linux.zig` epoll,
  `src/io/windows.zig` IOCP, `src/io/darwin.zig` kqueue;
  `src/io/common.zig`, `src/io/queue.zig`): a TigerBeetle-style event
  loop with `Completion`/`submit`/`flush`, deadline races, and `cancel`.
- **Worker TCP transport rebuilt on the io layer (S1)**: sockets are
  always non-blocking, reads race a deadline completion and fail
  `error.ConnectionTimedOut` on every platform (H-1), and `acceptWait`
  races accept against a wait deadline so graceful shutdown stays
  responsive (H-2).
- `zig build scripts -- amqp get [--address=host:port] [--count=N]
  [--timeout-ms=N]` — live broker inspector: binds a throwaway queue to
  all nine result routing keys, polls `basic.get`, decodes each FPKG
  frame, and nacks after reading.
- **Application logging** (`src/log.zig`): Level/Scope/Format enum,
  text/json output, UTC timestamps. Worker, ingress, scripts, and
  fingerprint commands wire `--log-level=`/`--log-format=` flags with
  `FPKG_LOG_LEVEL`/`FPKG_LOG_FORMAT` env fallbacks (S3).
- **Flow logging** (S3b): worker/ingress/pool lifecycle lines at info,
  frame detail and access lines at debug. Worker ID propagated per
  connection. `amqp get --quiet` suppresses connection dump.
- **HTTP ingress server** (`src/cmd/ingress/http.zig`): bounded head
  read, body boundary checks, integrity/schema validation, FPKG framing,
  pooled worker forwarding, CORS, healthz probe, connection: close
  semantics (S4).
- **Worker pool** (`src/cmd/ingress/pool.zig`): pre-connects to N worker
  TCP endpoints, round-robin dispatch, per-seed error isolation.
- CI `test-macos` job: runs `zig build test` on macOS-15 to catch
  platform-specific regressions (D-4).
- CI `test-ts-sdk` job: builds the TS SDK dist and runs `node --test`
  against the browser SDK test suite (D-4).

### Changed

- **Git Flow adopted**: `master` is locked (protected) and only receives
  merges from `develop` after the full gate. `develop` is the integration
  branch. CI runs on pushes to and PRs targeting both branches.
- **IPv6 support**: `splitHostPort` in worker, ingress, and pool now
  accepts bracket notation `[::1]:8080` in addition to IPv4
  `0.0.0.0:8080` (R-7).
- **Binary encode buffer** raised from 1024 to 4096 bytes per feature
  (R-3).
- **Risk scoring thresholds** extracted to named constants
  (`MISSING_PENALTY_PER`, `MISSING_CAP`, etc.) in `core/risk/risk.zig`
  (C-5).
- **Assertion density** increased from 183 to 204 across hashing, risk,
  entropy, similarity, normalization, serialization, engine, frame,
  message, and registry (C-1).
- **handleConnection** split from 119 to 53 lines via `handleGet`,
  `handleUnsupported`, `handlePost` (C-2).
- **Version bumped** from 0.2.2 to 0.3.0 across `build.zig.zon` and
  `package.json`.
- AMQP default credentials (`guest`/`guest`) documented as dev-only (D-5).
- Specs and docs version references updated from v0.2.2 to v0.3.0.

### Fixed

- Browser SDK `parseWorkerReply()` no longer swaps `schema_version` and
  `feature_count` (BUG-001).
- Version single source of truth (BUG-002).
- **BUG-008**: Browser SDK CanvasHash/AudioHash/FontsHash now hash raw
  data to 32-byte SHA-256 digests via SubtleCrypto, conforming to the
  engine's registry types and bounds.
- **BUG-009**: `@enumFromInt` on untrusted wire/JS values replaced with
  `std.meta.intToEnum` + `validateFeatureId()` bounds check.
- **BUG-010**: Audio fingerprint rewritten to use `OfflineAudioContext`
  for deterministic rendering.
- **BUG-011**: `integerScore` i64 overflow fixed with saturating
  arithmetic.
- **BUG-012**: Jaccard array similarity clamped to 1.0 on all four
  helpers.
- **BUG-013**: `jsonEncode` invalid `\xNN` escapes changed to `\u00XX`.
- **BUG-014**: `engine.process` now rejects `codec=json` with
  `invalid_request`.
- **BUG-015**: Dead `collectAudioFingerprintSync` removed from browser
  SDK.
- **BUG-016**: `CSSCustomProperties` permanently false fixed —
  `CSS.supports("color", "--test: red")` changed to
  `CSS.supports("--test", "red")`.
- **R-1**: Comptime exhaustiveness check on `dispatch_table` — adding a
  new Operation without a handler row is now a compile error.
- **R-2**: Origin header buffer overflow guard — reflected Origin capped
  to 256 bytes in CORS headers.
- **R-4**: Boolean decode rejects non-canonical wire values (values other
  than 0 or 1).
- **R-5**: Frame reserved field must be zero on decode; non-zero values
  return `error.InvalidReserved`.
- **R-8**: WASM scratch aliasing guard — `add_string`/`add_bytes` copy
  data if the pointer falls inside the scratch buffer.
- Dead `Codec` struct and export removed from serialization (C-7).
- CI: macOS runner pinned to `macos-15` (Zig 0.14.1 incompatible with
  macOS 26 on `macos-latest`).
- CI: TS SDK tests now build the SDK dist before running (tests import
  from `dist/` which is not in git).

## [0.2.2] - 2026-08-08

### Added

- Worker image published to GitHub Container Registry from the release
  pipeline — `ghcr.io/akshay2642005/fingerprint-engine/fingerprint-worker`
  with `:latest` and version tags.

### Fixed

- Release pipeline: GHCR image tags are now lowercased (Docker requires
  lowercase repository names, but `github.repository` preserves case),
  fixing the v0.2.1 image-push failure.
- npm publish is idempotent — it skips when the exact version is already on
  the registry, so re-running a tag after a failed job never redeploys npm.

### Changed

- Version bumped to 0.2.2 across `build.zig`/`build.zig.zon`, the browser SDK
  `package.json`, and the worker container tag (`fingerprint-worker:0.2.2`).
- Specs status files refreshed for v0.2.2 (`release-plan.yaml`,
  `planning-status.yaml`, `state.yaml`, `SCOPE_LATEST`, `DESIGN.md`).

## [0.2.1] - 2026-08-08

### Added

- `examples/demo.html` rewired to the hand-written browser SDK — the dev-only
  example now imports the shipped `dist/index.js` (no WASM, no in-browser
  fingerprint), lets you set the ingress and decision WebSocket URLs at runtime,
  and shows the SignalPackage metadata, worker reply, and session decision gate.
- `src/clients/browser/README.md` — npm package readme covering install, quick
  start, collect options, integrity headers, and the session decision gate.

- AMQP 0-9-1 adapter in `src/adapter/amqp/` — a synchronous client (`client.zig`) over a generated-style protocol layer (`spec.zig`/`protocol.zig`/`types.zig`) with publisher confirms on connect, `queue_declare`/`queue_bind` for consumers, and `get_message`/`get_message_body`/`nack` polling; plus a result publisher (`publisher.zig`) that converts each worker reply frame into one published message — routing key `result.<message-type>` (kebab-case), headers `fpkg-message-type`/`fpkg-envelope-version`, persistent delivery, timestamps, on the durable `fingerprint` direct exchange. Wired to the worker CLI as `--amqp-address`/`--amqp-user`/`--amqp-password`/`--amqp-vhost` (defaults `127.0.0.1:5672`, `guest`/`guest`, `/`). Broker topology and connection concerns live entirely behind the adapter; the engine and worker stay transport-free (D16).
- `zig build scripts -- amqp` — live broker smoke test: connects, declares the `fingerprint` exchange, binds a throwaway queue to `result.fingerprint-result`, publishes a frame, and verifies the round trip.
- `compose.yml` — local dev RabbitMQ 4 (management UI on 15672) for adapter and smoke-test work.
- AMQP adapter unit tests in `tests/adapter/amqp_test.zig` and worker-level publisher coverage in `tests/worker/worker_test.zig`.
- Deterministic worker executable in `src/worker/` — CLI (`start --transport=loopback|tcp [--listen=host:port] [--publish=none|amqp]`, `version`, `help`) with comptime transport injection: loopback moves FPKG frames over stdin/stdout pipes, tcp serves one request/response client at a time. Inbound message types map to specific engine operations (`signal_package` → `hash` is the canonical path); replies are FPKG frames whose payload is `u8 status | engine result`; poison frames are dropped and acked (D9, D16). The message type set gains `entropy_result` so the entropy operation has a distinct result frame. `--publish=amqp` routes reply frames to the broker through the AMQP adapter; publish failures are logged and the frame dropped, protocol violations are fatal.
- `deploy/Dockerfile.worker` — thin `alpine` runtime with `tini` as PID 1; the worker binary is built on the host by the zig build system (`zig build worker --release=safe`), nothing compiles inside the image. Exposed on 8080. Plus a CI `worker-build` job that builds the executable and uploads it as an artifact.
- `zig build docker:worker` — builds the worker container image from the prebuilt binary (tag `fingerprint-worker:0.2.1`, tracked to `build.zig.zon`), with `zig build scripts -- docker build-worker|run` helpers. CI gains a `docker-worker` job that builds the image and smoke-tests the entrypoint.
- `zig build scripts -- worker request [--listen=host:port]` — FPKG round-trip against a running worker (default `127.0.0.1:8080`, e.g. the container's published port): sends the canonical signal package fixture and prints the reply, cross-checking the digest against an in-process engine call.
- `zig build scripts -- generate fixture signal-package-v2` — writes the canonical v2 signal package fixture under `tests/fixtures/` and prints its engine hash. Worker e2e tests spawn the worker as a subprocess and speak the wire protocol directly (loopback pipe and tcp request/response), pinning that digest as a compile-time constant.
- Transport contract and adapter implementations in `src/adapter/` — comptime `transport.check` plus shared FPKG framing helpers (`buildFrame`/`decodeFrame`/`readFrameFrom` with a 16 MiB payload cap, integrity validated at the boundary), a `Loopback` transport (in-memory queues for tests, stdin/stdout pipes for processes), and a `Tcp` request/response server for the ingress → worker inbound path (D16). Adapters depend on `io` only; the engine and serialization stay transport-free.
- SignalPackage body v2 in `src/serialization/` — replay identity (`package_id` [16]u8), `sdk_version` and `collected_at` preserved on the wire (fixes the lossy v1 round-trip), version-field-driven encode/decode with v1 kept as a compatibility path, and a comptime `CodecID`/`Codec` interface (`codec.zig`) that the engine aliases as its single source of truth. Unknown body schema versions now map to `unsupported_version` at the engine boundary. SHA-256 payload integrity helpers (`integrity.zig`) keep serialization transport-free.
- Async IO primitives in `src/io/` — arena-backed `Message`/`MessagePool`, `RingBuffer`, typed `Channel`, embedded `Completion`, deterministic single-threaded `Executor`, FPKG `Frame` envelope, fixed-buffer `Reader`/`Writer`, and a comptime `Dispatcher` (zero dependencies, D7).
- Deterministic computation engine in `src/engine/` — versioned `Operation`/`Status`/`CodecID`, immutable `Request`, caller-owned `Response`, and `process()` with a comptime dispatch table plus per-op handlers (`validate`, `normalize`, `serialize`, `deserialize`, `hash`, `entropy`, `similarity`, `risk`, `package`) over the existing core algorithms (D3). The engine imports no io/transport code.

### Changed

- Docs site (`docs/`) rewritten for the distributed architecture — browser
  quick start moved to the TypeScript SDK (`configure`/`collect`), API page
  documents the engine/io/adapter/worker layers and the v2 wire format, and
  the architecture page reflects the real event flow and test counts. Mermaid
  diagrams (system flow, dependency graph, engine/worker sequence) added to
  the README and the docs site.
- Specs status files refreshed for v0.2.0/v0.2.1 (`release-plan.yaml`,
  `execution-status.yaml`, `planning-status.yaml`, `state.yaml`, `SCOPE_LATEST`).
- `CONVENTIONS.md` rewritten as a full style guide — the essence of style,
  safety (limits, assertions, determinism, memory), performance, and developer
  experience rules (naming, cache invalidation, off-by-one, tooling), with the
  project's operational conventions (commits, git, always-green, specs, tests)
  preserved.
- npm publishing is automated through the OIDC trusted publisher
  (`release.yml` `publish-npm` job) — v0.2.1 published straight from CI.
- Browser npm package is now strictly the runtime SDK — `dist/` ships only the UMD/ESM bundles and type declarations, no demo page. The browser demo moved to `examples/demo.html` at the repo root (dev-only, never published).
- Browser SDK rewritten as a hand-written TypeScript package (`src/clients/browser/src/`): `collect()` gathers plain `Signal[]`, `package.ts` serializes a versioned SignalPackage v2 body (mirroring `serialization/binary.zig` byte-for-byte, cross-checked by a golden parity test), and `transport.ts` POSTs it to the ingress URL (`--ingress-url` build option → `FINGERPRINT_INGRESS_URL` env → built-in default) with `x-fpkg-*` headers plus a SHA-256 integrity header. The browser never computes the canonical fingerprint. The base64-wasm-inlined UMD template and the wasm bindings are deleted; wasm stays in-repo for bench/test containers only. The package is ESM-only (`exports` map with `types`/`default` conditions, NodeNext module resolution so every import carries a `.js` extension).
- SDK middleware surface for the fraud platform (D17): `configure({ wsUrl })` opens the decision WebSocket, `assertAllowed()` returns the last-known decision, `onSessionBlocked(cb)` registers `session.blocked` callbacks — a client-side UX gate only; the app enforces.

### Added

- `zig build scripts -- generate fixture signal-package-v2` now also writes `signal-package-v2.signals.json` — the exact signals + metadata behind the `.bin` golden, feeding the TS parity test.
- TS SDK test suite (`tests/clients/browser/`, `node --test`, documented Node exception): golden parity (TS serializer vs Zig fixture bytes), wire-layout checks, middleware/transport unit tests with a mocked `fetch`.
- `src/build/dist_surface.zig` — dist surface guard run by `zig build clients:browser` after tsc: rejects `.wasm` files, wasm-instantiation markers (base64 blobs, `WebAssembly`, old engine exports) in any JS file, and `hash`/`compute` identifiers in the public `.d.ts` surface; unit-tested in `tests/build/dist_surface_test.zig`. The `dist/` tree is wiped before tsc so stale artifacts can never leak.
- Browser package TS tests are wired as `npm test --prefix src/clients/browser` (`node --test tests/clients/browser/`).

## [0.2.0] - 2026-08-07

### Added

- `zig build scripts` — single automation dispatcher binary with subcommands in `src/scripts/`.
- `zig build docs` — nested Zig project that snapshots `docs/` into `zig-out/docs/`.
- Self-verifying test registry at `tests/root.zig` — auto-discovers test files under `tests/`, fails with a "needs updating" message when the import list is stale (`SNAP_UPDATE=1` regenerates it), and supports `zig build test -- <filter>`.
- Integration and end-to-end smoke tests via `zig build test-integration` — the test binary contains no engine code and drives the pre-built `fingerprint-bench` and `scripts` executables as subprocesses (`src/integration_tests.zig`, `src/testing/shell.zig`).

### Changed

- Worker CLI diagnostics no longer pollute test output — `parse()` is pure (errors are returned, never printed) and `main()` owns stderr, printing the message plus usage exactly once per failed invocation.
- Toolchain downgraded from Zig 0.16.0 to **0.14.1** (`minimum_zig_version = "0.14.1"`); CI pinned to match.
- Build system unified into a single O(1) `build.zig` — tests, WASM, benchmarks, the browser npm package, docs, and automation scripts all build through `zig build`.
- Browser SDK `dist/` is now generated by Zig (`zig build clients:browser`) — the UMD/ESM bundles and `.d.ts` derive `FeatureID`/`FeatureType` from the Zig model (`src/model/feature.zig`), replacing the duplicated hand-maintained JS tables.
- Repository reorganized into layered modules (`src/{core,model,serialization,browser,clients,bench,build,scripts,docs_website}`) with dependencies flowing inward.
- Browser SDK relocated to `src/clients/browser/` and benchmarks to `src/bench/`.
- CI pipeline scoped to test + WASM build; the native library build job was removed.

### Removed

- Native server SDK and C ABI (`zig build native`, `src/server/`, `fingerprint.h`) — fingerprint workers ship as containers instead (decision D10).
- Node.js package build step (`build.mjs`) and the TypeScript dev dependency — the browser package builds with Zig only.
