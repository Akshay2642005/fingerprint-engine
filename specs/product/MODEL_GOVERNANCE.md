# Model governance — weights, flags, stable-core, and calibration

Status: **recorded** (2026-12-12, v1.0.0-rc.1 hardening — story e13s04).
This is the dropped M8 scope item ("model semantics, weights governance and
calibration docs"; roadmap criterion 7 in
`specs/planning/ROADMAP-v1.0.0.md`). It records where the shipped model
parameters live, how their behaviour is pinned, how they may change, and —
plainly — what calibration evidence does and does not exist in this repo.
It introduces no new parameters and changes no shipped behaviour.

## Where weights and flags live

There is one source of truth. Every feature's weight and flags are declared
at compile time in **`src/model/definitions.zig`**, as one `definitions`
entry per `FeatureID` (registry 0–101):

- `weight` (`FeatureWeight = u8`, `src/model/feature.zig`) — the feature's
  contribution to the weighted models below. Hand-set integers (e.g.
  `CanvasHash`/`WebGLHash` 100, `UserAgent` 90); the three metadata
  features carry weight 0 and are never hashed.
- `flags` (`FeatureFlags`, a packed 1-byte struct in
  `src/model/feature.zig`): `stable`, `high_entropy`, `required`,
  `sensitive`, and `core` (plus reserved bits). Named presets
  (`stable_required`, `critical_core`, …) are defined next to the struct;
  `definitions.zig` uses the presets.

`src/model/registry.zig` exposes the table (`Registry.get`/`all`/`count`)
and the tolerant wire lookup; it holds no second copy of the parameters.
The three scoring models all consume this one table — similarity
(weighted per-feature aggregation), entropy (weighted Shannon bits), and
risk (flags, coverage, and bound violations) — as described in
`website/src/docs/concepts/scoring.md`.

## Golden-pinned weight behaviour

Weights are not free-floating: their observable behaviour is pinned by
deterministic test data, so a weight edit fails loudly instead of silently
changing scores.

- **Similarity fixture.** `tests/fixtures/datasets/similarity_suite.json`
  holds fingerprints with expected similarity scores and is exercised by
  `tests/data/fingerprints/fingerprints_test.zig`. Changing a weight that
  feeds similarity changes the scores and breaks this pin; the fixture's
  expected values must then be updated deliberately, in the same change,
  with the reason recorded (see "Changing weights" below).
- **Golden digests.** The cross-browser golden matrix pins collected signal
  values per engine (see determinism below). A change that alters which
  signals are collected or canonicalized resets those pins — a new
golden capture is a deliberate, recorded event, never a silent drift.
- **Stable-core pins.** `core_signature` (below) pins subset membership.

## Determinism evidence: the per-signal matrix

`specs/quality/signal-determinism-matrix.md` is the per-signal
determinism record and the evidence base for which signals may feed
digests and scores. Its findings, from the authoritative CI golden capture
(3 engines × 3 repeats, `ubuntu-24.04`) plus a local Brave 10×10 sweep:

- **No run-to-run non-determinism** in any engine; zero volatile signals.
- Every cross-environment difference (38 signals) is environmental
  (OS/UA/GPU/fonts/codecs/voices), never noise.
- Signals carry determinism classes (`stable`/`env`/`device`, and
  `condition` = `y*`, stable only while the underlying condition holds:
  permissions, battery, connection). Only the first three classes may feed
  the stable-core digest; `condition` signals are excluded by contract
  (`specs/quality/signal-determinism-contract.md`).

## Stable-core and `core_version` governance

The stable-core subset is the locked 24-feature set hashed into
`core_digest` (D-v1-5/D-v1-7): `core_subset` in `src/model/definitions.zig`,
with membership also carried by the `.core` flag on each entry. The
governance is enforced by the build, not by convention:

- A **comptime lock guard** in `definitions.zig` fails compilation if the
  `.core` flags and `core_subset` membership disagree, if a core feature is
  `sensitive`, if a metadata feature (weight 0) is core, or if the subset
  is not in strictly ascending `FeatureID` order.
- `core_signature` is an FNV-1a signature of the subset id sequence,
  asserted by the test suite. Any edit to `core_subset` breaks the pin and
  forces a deliberate **two-key update**: update the pinned signature *and*
  bump `core_version` (`src/model/definitions.zig`, currently `1`) in the
  same change.
- `core_version` is what consumers compare: a `core_digest` is only
  comparable against digests carrying the same `core_version` (ADR-013).
  Changing the subset definition without bumping it would make a model
  change masquerade as device drift.
- Selection rule and exclusions (geometry, zoom, update-drift, and
  condition signals are out; selection rationale per feature) live in
  `specs/quality/signal-determinism-contract.md`.

## Changing weights or flags

- **Weights** are model parameters, not tuning knobs with a runtime /
  config surface: a change is a code change to `definitions.zig`, reviewed
  like one. It must update the similarity fixture's expected scores where
  they move, and the change description must say why the new weighting is
  intended. There is no per-deployment weight override in the engine.
- **Non-core flags** (`stable`/`required`/`high_entropy`/`sensitive`)
  change validation, entropy, and risk behaviour; the same pin discipline
  applies — affected golden/fixture expectations are updated deliberately
  in the same change.
- **Core membership** follows the two-key rule above (signature +
  `core_version` bump) and needs a determinism-contract rationale: a
  candidate must be durable per the matrix classes.
- **Registry ids** (0–101) are locked for 1.0 (ADR-012); ids are never
  renumbered or reused.

## Calibration statement

**There is no empirical recalibration dataset in this repository, and no
calibration result is claimed.** The weights in `definitions.zig` are
hand-set integers; they were not fitted against a labelled corpus of
fraudulent vs legitimate collections held here, and this document invents
no accuracy, false-positive, or separation figures.

What exists as evidence for the shipped model is exactly:

1. **Determinism** — the matrix above: identical environments reproduce
   identical signals run-to-run, so digests and scores are replayable.
2. **Golden pins** — the cross-browser golden digests and the similarity
   fixture pin the current behaviour byte-for-byte / score-for-score; any
   future recalibration would show up as an explicit pin reset.
3. **Subset lock** — `core_version` + `core_signature` make stable-core
   changes explicit and comparable only within a version.

Empirical recalibration against live, labelled traffic is out of scope
for the engine repo (no data source exists here; see
`specs/planning/v1.0.0-rc.1.md` "Out of scope"). If it is ever undertaken,
it belongs with whoever owns labelled production data (the platform),
and its input would be a deliberate weight change through the process
above — with the golden pins reset on purpose and recorded here.

## Sources

- `src/model/definitions.zig` (`definitions`, `core_subset`,
  `core_version`, `core_signature`, comptime lock guard)
- `src/model/feature.zig` (`FeatureWeight`, `FeatureFlags`, presets,
  `FeatureID` 0–101)
- `src/model/registry.zig` (`Registry`, `isCore`/`coreSubset`)
- `website/src/docs/concepts/scoring.md` (the three models; similarity
  fixture pin)
- `tests/fixtures/datasets/similarity_suite.json`,
  `tests/data/fingerprints/fingerprints_test.zig`
- `specs/quality/signal-determinism-matrix.md`,
  `specs/quality/signal-determinism-contract.md`
- ADR-012 (wire/registry freeze), ADR-013 (`core_version` semantics)
