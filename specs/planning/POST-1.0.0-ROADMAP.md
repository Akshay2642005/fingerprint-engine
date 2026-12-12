# Post-1.0.0 Roadmap — deepen, lanes, and reference architectures

Status: **exploration complete** (four max-effort explorer subagents, 2026-12-12;
awaiting user pick for the deepening grilling loop)
Base: `master` @ `31a3ce9` / `develop` @ `a8908a8` — stable v1.0.0 shipped
2026-12-12 (PR #92, tag `v1.0.0`): engine + SDK aligned at 1.0.0, npm/GHCR
`latest` = 1.0.0, 599/599 tests (572 unit + 27 integration), SDK 31/31.
Method: `deepen-architecture` (tech-stack vocabulary from
`specs/architecture/tech-stack.md` — itself stale at v0.5.0, see §6 — plus
ADRs in `specs/decisions/`, 90-day churn ranking) + `find-skills`
(leaderboard → CLI search → install-count/source verification).

Vocabulary (used exactly): **Module** (anything with an Interface and an
Implementation), **Interface** (everything a caller must know), **Seam**
(where the Interface lives), **Adapter** (concrete thing satisfying an
Interface at a Seam), **Depth** (1 shallow … 5 deep), **Leverage** (what
callers get), **Locality** (what maintainers get). Hard gate honored: no
Interfaces are designed in this document — candidates only.

## 1. Deepening candidates (ranked; Depth ≤ 2 first)

Churn magnets (90d): `tests/root.zig` 13, `src/cmd/worker/worker.zig` 11,
`tests/worker/worker_test.zig` 8, `integration_tests.zig` 6, workflows 6+6,
`publisher.zig` 5. (Specs planning files churn most — process, not code.)

| # | Candidate | Depth | Effort | Dependency category |
|---|---|---|---|---|
| D1 | AMQP Client state machine + Publisher Seam leak | 2 | L | remote-but-owned, local-substitutable in tests |
| D2 | Worker frame handling (`serve` orchestration), zero direct tests | 2 | L | in-process + remote-but-owned |
| D3 | Async connection contexts triplicated (tcp / TcpClient / ingress HTTP) | 2 | L | local-substitutable |
| D4 | `src/cmd/` startup duplication (worker vs ingress) | 2 | M | in-process + local-substitutable |
| D5 | `src/io/` test-only shallow cluster (Executor/Dispatcher/Channel/MessagePool) | 1 | S | in-process |
| D6 | Test surface: spawn harness + `tests/root.zig` quine registry | 2 / 1 | M / S–M | local-substitutable / in-process |
| D7 | `src/obs/` per-component render/callback glue (core registry = 3) | 1 glue | S–M | in-process + local-substitutable |
| D8 | `src/scripts.zig` grab-bag (1009 lines; hardcodes guest/guest past ADR-017) | 1 | M | mixed |
| D9 | `build.zig` import-list sprawl (same 9-import list ×4) | 2 | M | in-process |

**D1 — AMQP Client/Publisher (the BUG-018 site).** Files:
`src/adapter/amqp/client.zig` (1830 lines, 19 pub fns), `protocol.zig`,
`publisher.zig`. Interface leaks ordering/lifetime invariants (split-phase
publish, two-step get, borrowed-slice lifetimes), three coexisting stash
mechanisms for out-of-order frames, `fatal()` process-exit as an error mode
at ~15 sites, and correctness state (`last_basic_return`) cleared/checked by
the Publisher caller — the Seam leaks. Deletion test: the push-consumer path
has **no production caller** (tests only) — hypothetical Seam. Open inference
needing a broker probe: `republishToDlq` never checks `last_basic_return`,
so an unroutable DLQ republish may count as success (possible ADR-016 §3 gap).
Solution sketch: pull confirm/return/stash handling fully inside the Client
Module (one publish outcome to callers); explicit keep/remove decision for
push-consumer. Benefits: Locality (races concentrate), Leverage (Publisher/
scripts stop re-implementing vigilance), Tests (loopback peer becomes the
test surface; CI coverage becomes non-vacuous). Aligns ADR-016 §2.

**D2 — Worker frame handling.** `serve()` (worker.zig:442-574) has zero
direct tests while surrounding pure helpers are well tested; one frame is
decoded ~5 times, the SignalPackage is re-decoded and canonicalize/risk/
entropy recomputed for the envelope after the engine hashed it; context
dispatch (`splitInbound` vs `collection_event.contextOf`) is written twice
with different defaults. Solution: one deep Module owning decode-once →
process → reply → publish(+envelope); `serve` becomes transport plumbing.
Constraints: ADR-007 statelessness, ADR-016 §1 reply-first ordering.

**D3 — Connection contexts ×3.** The same 2-slot/generation/deadline race
protocol is hand-copied in `src/adapter/tcp.zig`, `src/adapter/client.zig`,
and ingress `http.zig` (1026 lines; `handlePost` also mixes HMAC/gauge/
pool/status concerns). Solution: one bounded-connection Module over `io.IO`
used by all three. Must not merge the ADR-014 scrape thread (ADR-014 §3).

**D4 — App-shell duplication.** Identical `splitHostPort` ×3 (+2 variants),
`peerGone`, `main()` GPA boilerplate, scrape bring-up, metrics callbacks
across worker/ingress; the listening log line is a stderr-scrape test
contract. Solution: shared leaf startup Module (the `shutdown.zig` pattern),
esting below both apps (ADR-011: ingress import map never gains `engine`).

**D5 — `src/io/` shallow cluster (deletion test fails).** Executor/
Dispatcher/Channel/MessagePool have no production callers (tests only);
`dispatcher.zig` even claims consumers that don't exist. Contrast: `io.IO`
(3 platform Adapters), `QueueType`, `Reader`/`Writer` earn their keep.
Solution: remove or demote the four consumer-less Modules + their tests.
ADR-005 friction is real but its own "only when a consumer needs them" rule
applies retroactively.

**D6 — Test surface.** `integration_tests.zig` (1488 lines) hand-rolls
spawn/port/teardown ~27 times with a bind-close-rebind TOCTOU and sleep-based
waits; `tests/root.zig` is a quine (string copy of itself; adding a test file
fails until `SNAP_UPDATE=1`). Solution: deepen `src/testing/` into a harness
Module; replace the quine mechanism (design-phase choice). Explicit non-goal:
the harness must NOT share FPKG framing with the code under test (e2e would
go tautological — deletion test inverts by design there).

**D7 — `src/obs/` glue.** The comptime metrics core is Depth 3; the
per-component one-line `render` pass-throughs and dual context+fn scrape
options are Depth 1 (deletion test: wrappers vanish). Solution: fold
prefix/render/ready wiring into the scrape/registry Module; keep ADR-014
comptime-declared/bounded-cardinality rules.

**D8 — `scripts.zig` grab-bag.** 1009-line if-chain dispatcher; `--address`
parsing copied ×3 (a 6th host:port parser); credentials hardcoded
`guest`/`guest` ×3, bypassing ADR-017 env-only sourcing; inspectors reach
through `publisher.client.*` (Seam leak). Solution: per-subcommand Modules,
shared env credential resolution, consume Publisher through its Interface.

**D9 — `build.zig` import sprawl.** The worker 9-import list is repeated for
cmd/test/scripts/integration roots; adding an import breaks silently elsewhere.
Solution: build-graph bundles declared once, preserving per-app import maps
(ADR-011's ingress-excludes-engine rule is load-bearing).

Not candidates (verified earning their keep): transport Seam (Loopback+Tcp
Adapters), `io.IO` platform backends, `Reader`/`Writer`, `ProbeBackoff`.

## 2. TigerBeetle: adoption map + license erratum

**Erratum (landed with this document):** `ROADMAP-v1.0.0.md` D-v1-3 claims
"upstream TigerBeetle is BSL". Verified 2026-12-12: TigerBeetle has been
**Apache-2.0 since 2021-01-28** (LICENSE commit `61d9f592`), no BSL period
exists. The reference-only conclusion stands on the zero-dependency rule
and D-v1-4 (no compute-side store), not license. Full research: simulator-
first culture (VOPR/DST as bulk of testing, seeded replay, fault injection,
assertions-on), benchmark-as-merge-gate (fixed-seed canonical workload),
comptime-switch IO facade (0.18 unified backends; clients moved io_uring→
epoll under seccomp pressure — vindicating ADR-005's caution), weekly
releases with per-release "oldest supported client/replica" windows,
TigerStyle mechanical enforcement (`tidy.zig`), self-funded Jepsen (2025).
No Product Hunt launch — channels were HN, own conference, talks, and a
playable WASM simulator.

Top adoptions for this project (full map in explorer report):
1. **Seeded deterministic simulation at io/adapter/worker seams** (Adapt;
   minor 1.1–1.2; L). Engine determinism + in-process loopback transport +
   user-space `io` already lay the groundwork; simulated broker faults
   (confirm-timeout, deliver-during-confirm) are exactly BUG-018's class.
2. **Real-broker CI service job** (Adopt; patch 1.0.x; S) — complementary
   to DST, already recorded as follow-up.
3. **Canonical-workload benchmark gate** with fixed seed in CI (Adapt;
   minor 1.1; S–M) over the existing 12-benchmark harness.
4. **Compatibility-window artifacts** per release + subscribed breaking-
   change channel + CHANGELOG automation (Adapt; patch→minor; S–M).
5. **Internals docs per subsystem + adversarial review artifact**
   (Adopt; S/M).
Explicit rejects: LSM/storage engine, VSR consensus, multiversion-binary
machinery, Aegis-128L checksums (breaks WASM surface + ADR-012 frozen
integrity), vendoring any TigerBeetle code (zero-dep rule, regardless of
Apache-2.0 permissiveness).

## 3. Semver lanes

### Patch 1.0.x (hardening/hygiene, no wire/API break)

| # | Item | Effort |
|---|---|---|
| P1 | RabbitMQ `services:` CI job (live-broker e2e stops passing vacuously) | S–M |
| P2 | Automated chaos drill (m8-slo scenarios as scheduled compose workflow) | M |
| P3 | Bookkeeping: `verifications/v1.0.0.md`, tick ROADMAP criteria 2/5, refresh SESSION `ci_cd:` | S |
| P4 | Website sweep: homepage `@next` install text still stale on master, deployment.md "fix planned" wording, `website/package.json` internal version 0.5.0, ci.yml "warn-only while provisional" label (pins are authoritative now) | S |
| P5 | `SECURITY.md` made real: placeholder disclosure email, supported-versions `0.1.x`, wrong Zig version + `jsonDecode` claims | S |
| P6 | Golden re-capture cadence + pin-reset runbook | S–M |
| P7 | Docker `HEALTHCHECK` wired to `/readyz` (audit H-3 residual) | S |
| P8 | Audit leftovers: C-1 assertion density in core (largest documented CONVENTIONS gap), `wasm.zig` schema_version=1 inconsistency | M |
| P9 | Zig toolchain **assessment** (0.15/0.16); upgrade itself is a standalone epic (see Major) | S assess / L execute |

Note on scout drift corrected at synthesis: the tag→npm fix (P-item in the
ecosystem survey) already shipped in 1.0.0 (PR #92), and a full-stack root
`compose.yml` (rabbitmq+worker+ingress) already exists.

### Minor 1.1 — "Operational trust & deploy ergonomics" (recommended first minor)

Helm chart + k8s reference (probes/metrics surfaces exist per ADR-014);
multi-region active-passive + air-gap guidance; per-signal coverage metrics
(ADR-014's named revisit trigger, bounded 102 ids); SLO dashboards-as-code
from m8-slo targets; worker↔ingress shared-secret frame auth (new ADR-018,
SECURITY_PLAN open Q1); multi-instance replay-cache posture doc; M7.1
compute-only affordances (expose pair-scoring similarity via scripts for
platform calibration — resolution stays platform-side per D-v1-8); ledger
reference improvements (retention/deletion SQL, AES-GCM example); OTLP as
documented sidecar path (not in-engine code); DST simulator track (§2.1)
starts here. Prototype/attend: deterministic simulation is the credibility
engine; deployability is the adopter unblock.

### Minor 1.2 — M9 wave A: SDK ergonomics + consent

React/Vue/Svelte wrappers, script-tag drop-in, SSR safety, retry/backoff,
offline queue (all additive per SDK deprecation policy); consent-gating
retention metadata into the envelope (ADR-013 amendment + envelope-version
header bump — minor-class per ADR-012 additive path, coordinated platform
release); per-signal confidence/entropy + anti-tamper down-weighting
(behavior-changing minor, digests unchanged, golden resets deliberate).

### Minor 1.3 — M9 wave B: signal breadth (batched golden reset)

New categories as appended FeatureIDs (ADR-012 additive; registry lock
forbids renumbering, not growth): fonts/emoji probes, audio hardening,
sensors (permission-state patterns), server-side TLS/JA3 hints at ingress,
webview/mobile detection, **WebGPU adapter/limits/features** (capability-
tolerated, absent in Firefox), **Client Hints + UA/UAData/platform
consistency anti-tamper** (post-UA-reduction spoofing signal). Batched
because every category forces golden re-capture + determinism-matrix
extension + stable-core membership review.

### Major 2.0 (only when additive paths are exhausted)

SignalPackage schema v3 (escape hatch, dual-decode, feature-detect never
version-sniff); FPKG envelope bump; dropping v1 compat paths; mandatory
ingress HMAC (ADR revising D-v1-2 default); SDK breaking cleanup (none
currently deprecated — no forced removals). Zig 0.14.1→0.16/0.17 upgrade is
a standalone epic (D1 precedent: own story first, bisectable; supersedes
ADR-001) — strategically gating (OTel SDK, std TLS/Deflate, ecosystem
currency) but a major-class delivery, sequenced parallel to minors, never
bundled into them. Ecosystem scout's cautionary data point: Bun rewrote
Zig→Rust (2026) over GC-boundary memory bugs — this project's no-GC,
no-FFI-lifetime design sits on the safe side of that lesson; keep manual
memory boring and bounded.

## 4. Enterprise-readiness blockers (ranked)

1. **End-to-end product lives in another repo** (auth/tenancy M10, matching,
   ledger implementation — all platform-side by locked decision): from here
   an enterprise can verify contracts but not run the product end-to-end.
2. **Security-disclosure surface is not real** (P5 above) — fails page one
   of any vendor security review.
3. **No authenticated reference topology** (TLS/rate-limit proxy-by-default,
   HMAC optional, worker↔ingress unauthenticated, no Helm reference).
4. **Reliability evidence is manual** (P1/P2): vacuous-CI e2e + one-time
   chaos drill make m8-slo claims unauditable by third parties.
5. **Privacy/GDPR story is fragmentary** (no consolidated retention/deletion
   reference, consent metadata deferred to 1.2, multi-instance nonce
   caveat). Model assurance honesty is an asset: `MODEL_GOVERNANCE.md`
   states no empirical calibration dataset exists in-repo.

## 5. Adoption/visibility bets (from ecosystem survey)

1. Hosted playground with per-signal breakdown (two digests, drift
   visualisation) — FingerprintJS/ThumbmarkJS funnel pattern; assets exist
   (`examples/demo.html` is dev-only today). Highest attention-per-effort.
2. Public benchmarks page + badge with reproducible methodology
   (TigerBeetle/Lightpanda formula; 12 benchmarks already exist).
3. WebGPU + Client-Hints-consistency pack demoed in the playground
   (1.3 signals, first-mover "post-UA-reduction" framing).
4. 30-second self-host already largely true (`compose.yml` + GHCR) —
   document it as the front door; Helm as enterprise fast-follow.
5. AI-agent/headless heuristic flags at ingress (flags, not decisions —
   compute-only posture as differentiator) + hand-rolled OTLP/JSON export
   over ADR-015 request_id (zero-dep; official Zig OTel SDK is alpha and
   needs ≥0.15.1).

## 6. Documentation debt found along the way

- `specs/architecture/tech-stack.md` is v0.5.0-era (wrong layout, 385 tests,
  "ingress planned") — refresh is a P3-class patch item.
- `CLAUDE.md` claims a `src/root.zig` facade that doesn't exist (per-
  subsystem roots + build graph are the real facade).
- ROADMAP done-criteria 2/5 un-ticked post-cut; SESSION `ci_cd:` block stale.

## 7. Skills shortlist (`find-skills`, verified)

Verification: install counts from skills.sh CLI/leaderboard (Dec 2026);
stars via `gh repo view`. Prefer >1K installs + reputable sources.

| Skill | Source | Installs | Stars | Install | Link |
|---|---|---|---|---|---|
| brainstorming | obra/superpowers | 464.7K (CLI) | 336,632 | `npx skills add https://github.com/obra/superpowers --skill brainstorming` | https://skills.sh/obra/superpowers/brainstorming |
| improve-codebase-architecture | mattpocock/skills | ~1.4M (all-time board) | 345,305-repo | `npx skills add mattpocock/skills@improve-codebase-architecture` | https://skills.sh/mattpocock/skills/improve-codebase-architecture |
| grill-me | mattpocock/skills | ~1.7M (all-time board) | (same repo) | `npx skills add mattpocock/skills@grill-me` | https://skills.sh/mattpocock/skills/grill-me |
| grill-with-docs | mattpocock/skills | ~1.4M (all-time board) | (same repo) | `npx skills add mattpocock/skills@grill-with-docs` | https://skills.sh/mattpocock/skills/grill-with-docs |
| domain-modeling | mattpocock/skills | trending-board listed | (same repo) | `npx skills add mattpocock/skills@domain-modeling` | https://skills.sh/mattpocock/skills/domain-modeling |
| find-skills | vercel-labs/skills | 4.7M (#1 all-time) | — | already attached in this session | https://skills.sh/vercel-labs/skills/find-skills |

Note: `deepen-architecture` + `find-skills` were already attached/invoked for
this exploration. The CLI search for `improve-codebase-architecture` also
surfaces many low-install mirrors (13–14 installs) — install from
mattpocock/skills only. Nothing installed yet; awaiting user go-ahead.

## 8. Recommended sequencing

Patches P1–P5 first (trust hygiene), then **1.1 deploy/operational trust +
DST track**, 1.2 SDK ergonomics + consent, 1.3 signal breadth wave.
2.0 stays unpulled until additive paths exhaust; Zig upgrade is its own
parallel major-prep epic. Next step per the deepen-architecture skill is
the grilling loop on **one** picked candidate (D1–D9) — no interface
designs until then.
