# Fingerprint Engine — Plan

Current: **v1.0.0-rc.2 shipped** (2026-12-12) — the current pre-release:
the engine version synced to the SDK with no functional changes since
**v1.0.0-rc.1** (also 2026-12-12; hardening cut: BUG-018 AMQP early-deliver
fix, envelope dead-lettering, ADR-017 credential completion, full-semver
version reporting, release pre-release guards; plan:
`specs/planning/v1.0.0-rc.1.md`). The rc.2 tag did not publish npm (its
Publish to npm job failed at the `clients:browser` build; fix planned with
stable): npm `next` = `1.0.0-rc.2`, `latest` = `0.4.1`, and GHCR `:latest`
still carries the **v0.7.2** stable images — **v0.7.2 shipped** (2026-12-08)
remains the last stable, delivering the resize-stable core digest to every
consumer (BUG-017): `WorkerReply` surfaces
`coreDigestHex`/`coreFeatureCount`/`coreVersion` from the 72-byte v2 result,
with the SDK published as `1.0.0-rc.2` on npm `@next`. Stable **1.0.0 has
not shipped yet** and is the next cut. Follows **v0.7.1** (2026-11-13,
readiness truthfulness + metrics-port hygiene), **v0.7.0** (2026-11-11, M8
"Observability & ops": ADR-014/015/016/017), **v0.6.0** (2026-10-27, M7
"Event envelope + platform ledger contract"), and **v0.5.0** (2026-10-21, M6
"API & determinism contract"). The full distributed-engine roadmap
(M1–M8) is **complete**; the remaining milestones (M9–M10, toward stable
v1.0.0) are defined in
[`specs/planning/ROADMAP-v1.0.0.md`](./ROADMAP-v1.0.0.md).
(see `specs/planning/PHASES.yaml` → next_phase). This file
replaces the pre-rework M1–M4 integration/quality plan (see
`specs/archive/` for the superseded items).

## Milestones

| Milestone | Scope | Status |
|-----------|-------|--------|
| M1 — Fill the gaps | fixtures, test utils, CI, package metadata (original 11-phase plan) | ✅ done |
| M2 — Integration SDKs | npm browser package; PyPI/Cargo dropped with the native SDK | ✅ done |
| M3 — Production readiness | benchmarks, fuzz, docs, security | ✅ done |
| M4 — Distributed rework | Zig 0.14.1, layered repo, engine/io/adapter/worker, AMQP, TS SDK, Docker | ✅ done (v0.2.0–v0.2.2) |
| M5 — Platform integration | **ingress** + full-stack compose + AMQP result publisher + release surface | ✅ done (v0.4.0) |
| M6 — API & determinism contract | Freeze wire + SDK; lock registry; cross-browser golden; event schema | ✅ done (v0.5.0) |
| M7 — Event envelope + platform ledger contract | Two-digest result + `collection_event` envelope on AMQP; platform Postgres/MongoDB ledger (idempotent on `package_id`); no Zig store (D-v1-4) | ✅ done (v0.6.0) |
| M7.1 — Identity anchoring (platform, compute-only, optional) | Platform resolves `identity_id` from stable-core digest equality + core similarity; no matching in core | ⏳ planned |
| M8 — Observability & ops | Prometheus metrics, `request_id` tracing, probes, chaos SLO; plus broker-side DLQ (ADR-016) and env-only AMQP creds (ADR-017) | ✅ done (v0.7.0; patches v0.7.1/v0.7.2) |
| M9 — Signal breadth, quality & SDK ergonomics | Confidence/entropy, anti-tamper, new categories; SDK wrappers/consent | ⏳ planned |
| M10 — Platform integration (auth/api_key) | Platform owns auth/api_key/tenant; ledger feeds platform matching | ⏳ planned |

## M5 plan (delivered)

Sequenced by the 2026-08-08 audit (`specs/quality/audits/2026-08-08.md`); each slice
shipped in v0.4.0 (and follow-up PR #31):

| Slice | Contents | Status |
|-------|----------|--------|
| S1 | BUG-001 (SDK reply field swap) + H-1 tcp idle timeouts + H-2 graceful shutdown | ✅ done |
| S2 | Version single source of truth (BUG-002/003) | ✅ done |
| S3 | Application logging (`src/log.zig`, `--log-level`/`--log-format`, `--quiet`) | ✅ done |
| S4 | HTTP ingress MVP — executable, FPKG translation, worker pool, /healthz, Dockerfile, compose, CI, GHCR, e2e | ✅ done |
| S5 | AMQP push consumer + dead-letter queue | ✅ done |
| S6 | Full-stack compose + ingress release surface + docs refresh | ✅ done (compose DNS fix in PR #31) |

## Delivered in the rework (M4)

- Deterministic engine (Operation/Status/Request/Response, comptime dispatch).
- FPKG envelope + SignalPackage v2 + integrity; v1 compat.
- Async IO primitives; loopback/tcp adapters; AMQP 0-9-1 result publisher.
- Worker executable + Docker image (GHCR); hand-written TS browser SDK
  (collect → package → POST; middleware); WASM infra-only.
- O(1) `zig build` system; docs site; CONVENTIONS.md; CI/release pipelines;
  457 tests green.

## Out of scope for this repo

- The Go fraud platform (rules, matching at scale, admin workspace, AI
  agents) — separate repository, consumes our AMQP events (D15/D18/D19).
- Native SDK / C ABI (D10).
- RabbitMQ on the inbound path (D16 — inbound is FPKG request/response).

## Done criteria for M5

- [x] `zig build test --summary all` green after every slice.
- [x] Browser demo → ingress → worker → AMQP loop runs from `docker compose up`.
- [x] Ingress image published to GHCR; release notes list both images.
- [x] S1–S6 verification checklists signed off (see `specs/quality/verifications/`).
