---
title: "Architecture"
description: "Layered architecture and design principles."
category: "architecture"
order: 1
---

# Architecture Overview

## Design Principle

The Fingerprint Engine is a **deterministic computation engine**. It is not
a service: it knows nothing about transport, queues, databases,
authentication, or business logic. Every module depends **inward**:

```mermaid
graph TD
    MODEL[model] --> CORE[core]
    MODEL --> SER[serialization]
    CORE --> ENG[engine]
    SER --> ENG
    IO[io] --> ADP[adapter]
    ADP --> WK[worker]
    ENG --> WK
```

`model` depends on nothing. `core` and `serialization` depend on `model`;
`engine` depends on `core` and `serialization`. `io` depends on nothing;
`adapter` depends on `io`; `worker` depends on `engine` and `adapter`. There
are no circular imports, no global mutable state, and no hidden allocations
in the core algorithms.

## Layer 1: Model (`src/model/`)

The runtime data model — feature definitions, the compile-time registry, and
the fingerprint value types. Depends on nothing.

```
src/model/
├── feature.zig        # FeatureType, FeatureDefinition
├── definitions.zig    # 102 FeatureIDs with types and weights across 21 categories
├── registry.zig       # Compile-time feature registry
├── value.zig          # FeatureValue tagged union
├── feature_binding.zig # Feature (id + value)
├── metadata.zig       # FingerprintMetadata
├── fingerprint.zig    # Fingerprint
└── root.zig           # Public facade
```

## Layer 2: Core (`src/core/`)

Deterministic algorithms only — same input, same output, any platform.

```
src/core/
├── hashing/           # SHA-256: feature, fingerprint, incremental hasher
├── normalization/     # Type + bounds validation
├── validation/        # Required-feature checking
├── similarity/        # Feature-level and weighted fingerprint scoring
├── entropy/           # Shannon entropy
├── risk/              # Risk scoring and flagging
└── root.zig           # Public facade
```

## Layer 2: Serialization (`src/serialization/`)

Versioned binary and JSON codecs for the model (schema v2 body + v1 compat).

```
src/serialization/
├── binary.zig         # Versioned TLV ("FNGR" magic, v2 body, v1 compat)
├── json.zig           # Human-readable JSON
├── codec.zig          # Comptime CodecID/Codec interface
├── integrity.zig      # SHA-256 payload integrity helpers
└── root.zig
```

## Layer 3: Engine (`src/engine/`)

The deterministic computation boundary. Versioned `Operation`/`Status`/
`CodecID`, immutable `Request`, caller-owned `Response`, and `process()`
with a comptime dispatch table plus per-op handlers (`validate`, `normalize`,
`serialize`, `deserialize`, `hash`, `entropy`, `similarity`, `risk`,
`package`). The engine imports no io/transport code.

## Layer 4: IO, Adapters, Worker

```
src/io/                # Transport-independent async primitives (no deps)
├── message.zig        # Arena-backed Message / MessagePool
├── ring_buffer.zig    # Bounded FIFO
├── channel.zig        # Typed Channel
├── completion.zig     # Embedded Completion
├── executor.zig       # Deterministic single-threaded Executor
├── frame.zig          # FPKG Frame envelope
├── reader.zig         # Fixed-buffer Reader
├── writer.zig         # Fixed-buffer Writer
├── dispatcher.zig     # Comptime Dispatcher
└── root.zig

src/adapter/           # Transport implementations (depend on io only)
├── transport.zig      # Comptime transport.check + FPKG framing helpers
├── loopback.zig       # In-memory queues / stdin-stdout pipes
├── tcp.zig            # FPKG request/response server
└── amqp/              # AMQP 0-9-1 client, protocol, types, result publisher

src/cmd/                # CLI layer (ADR-011) — shared worker + ingress apps
├── main.zig            # Combined `fingerprint` binary: worker|ingress subcommands
├── worker.zig          # Worker app: start --transport=loopback|tcp, --publish=none|amqp
└── ingress.zig         # Ingress app: start --listen=host:port --worker=host:port (S4)
```

Each app builds standalone (`zig build worker`, `zig build ingress`) and is
also dispatched by the combined binary (`zig build fingerprint`). The worker
is a thin shell: receive FPKG frame → deserialize → `engine.process()`
→ serialize → reply (and optionally publish result events to AMQP). It ships
as a Docker container (`deploy/Dockerfile.worker`); the ingress ships as
`deploy/Dockerfile.ingress`. There is **no native SDK and no C ABI**.

## Layer 5: Browser SDK (`src/clients/browser/`)

Hand-written TypeScript SDK. The browser **never computes the canonical
fingerprint**: collectors emit plain `Signal[]`, `package.ts` serializes a
versioned SignalPackage v2 body (mirroring `serialization/binary.zig`
byte-for-byte), and `transport.ts` POSTs it to the ingress with `x-fpkg-*`
headers plus a SHA-256 integrity header. `middleware.ts` surfaces the fraud
platform's blocking decisions (`assertAllowed()`/`onSessionBlocked()`).

```
src/clients/browser/
├── src/               # index.ts, types.ts, package.ts, transport.ts, middleware.ts, collectors/
│   └── generated/     # tables.ts + config.ts — generated by zig, single source of truth
├── dist/              # generated by `zig build clients:browser` (tsc + surface guard)
├── README.md          # npm package readme
├── package.json       # npm metadata; ESM only
└── tsconfig.json
```

`zig build clients:browser` derives `FeatureID`/`FeatureType` from the Zig
model (single source of truth), injects the package version and ingress URL
(`--ingress-url` option → `FINGERPRINT_INGRESS_URL` env → built-in default),
runs `tsc`, then verifies the dist surface (no wasm, no fingerprint compute).

The WebAssembly module at `src/wasm.zig` is an infra artifact only — it
serves the benchmark harness and wasmtime test containers. It is **not**
shipped in the npm package.

## Event Flow

```mermaid
sequenceDiagram
    participant B as Browser SDK
    participant I as Ingress
    participant W as Worker (Docker)
    participant F as Fraud platform
    participant M as SDK middleware
    B->>I: POST SignalPackage v2 (x-fpkg-* + SHA-256 headers)
    I->>W: FPKG request frame
    W->>W: engine.process: validate, normalize, hash, entropy, risk
    W-->>I: reply frame (u8 status + two digests)
    I-->>B: HTTP reply (worker digest)
    W-->>F: AMQP result event (routing key result.*)
    F-->>M: WebSocket session.blocked push
    M-->>B: assertAllowed / onSessionBlocked callbacks
```

Workers run the same deterministic engine as stateless, replayable
computation. The canonical fingerprint is produced only server-side.

## Binary Format

The SignalPackage v2 body uses a versioned TLV (Type-Length-Value) encoding,
little-endian throughout:

```mermaid
flowchart TD
  PKG["<pre style='text-align:left;font-family:monospace;font-size:13px;line-height:1.55;margin:0'>SignalPackage v2 Body — TLV, little-endian
┌────────────────────────────────────────────────────┐
│ Magic     · FNGR                           4 bytes │
│ Schema    · u16 = 2                        2 bytes │
│ SdkLen    · u16                            2 bytes │
│ Sdk       · UTF-8                        len bytes │
│ Collected · i64 (ms epoch)                 8 bytes │
│ PkgId     · [16]u8  (replay id)           16 bytes │
│ Count     · u16                            2 bytes │
│ Features  · × N (TLV records)                      │
│  FeatureID u16 | Type u8 | Len u32 | Payload len B │
└────────────────────────────────────────────────────┘</pre>"]
```

The wire layout, byte by byte (offsets are from the start of the body; `len`
is the SDK version length):

| Offset | Size | Field | Notes |
| ------ | ---- | ----- | ----- |
| `0` | 4 | Magic | ASCII `FNGR` |
| `4` | 2 | Schema Version | `u16` = 2 |
| `6` | 2 | SDK Version Length | `u16` byte length of the SDK version string |
| `8` | `len` | SDK Version | UTF-8, exactly `len` bytes |
| `8 + len` | 8 | Collected At | `i64` milliseconds since the Unix epoch |
| `16 + len` | 16 | Package ID | `[16]u8` replay identity |
| `32 + len` | 2 | Feature Count | `u16` number of feature records |
| `34 + len` | variable | Features | `Feature Count` TLV records |

Each feature record is itself a TLV triple:

| Offset (within record) | Size | Field |
| ----------------------- | ---- | ----- |
| `0` | 2 | FeatureID · `u16` |
| `2` | 1 | Type · `u8` |
| `3` | 4 | Payload Length · `u32` |
| `7` | `len` | Payload · `len` bytes |

Payloads are shaped by FeatureType: Boolean `u8` 0/1; Integer `i64`;
Float `u64` bitcast; String/Bytes `u32 len + bytes`; arrays `u32 count +
elements`. Unknown schema versions map to `unsupported_version` at the
engine boundary.

## Hashing Algorithm

Fingerprint hashing follows these steps:

1. **Hash metadata**: Schema version + SDK version + collection timestamp
2. **Sort features**: By FeatureID (deterministic order)
3. **Hash each feature**: Type tag + feature ID + value hash
4. **Combine**: Concatenate all hashes and compute final SHA-256

```zig
// Pseudocode
hash = SHA256()
hash.update(schema_version)
hash.update(sdk_version)
hash.update(collected_at)

for feature in sorted(features):
    hash.update(feature.id)
    hash.update(type_tag)
    hash.update(value_hash(feature.value))

return hash.final()
```

The `hash` operation emits **two** digests (ADR-013 §3): this full digest,
plus a stable-core digest composed identically over only the 24 features the
registry flags `core` (D-v1-7) — window geometry, viewport,
`devicePixelRatio`, and orientation are excluded, so the core digest is the
resize-stable identity key. Both travel in the 72-byte `fingerprint_result`
v2 payload: the 36-byte v1 prefix (digest + counts) followed by the core
triple (core digest, core feature count, `core_version`).

## Memory Management

### Zero-Allocation Paths

- Feature construction
- Single feature hashing
- Fingerprint digest computation
- Entropy calculation

### Allocator-Required Paths

- Binary/JSON serialization (uses ArrayList)
- Normalization (returns warning slices)
- Decoding (allocates feature arrays)

### Safety Patterns

```zig
// Error cleanup
const features = try allocator.alloc(Feature, count);
errdefer allocator.free(features);

// Deferred cleanup
defer {
    for (features) |f| freeFeatureValue(allocator, f.value);
    allocator.free(features);
}
```

## Concurrency Model

The core engine is single-threaded and deterministic:

- No global state
- No locks or atomics
- Thread safety via separate engine instances
- The async `Executor` lives at the transport boundary only — the core stays
  synchronous and deterministic

## Testing Strategy

### Unit Tests

- 572 unit tests across `tests/{model,core,serialization,engine,io,adapter,worker,build}/`
- Self-verifying registry (`tests/root.zig`) — `SNAP_UPDATE=1` regenerates the
  import list when it drifts
- `zig build test -- <filter>` runs only matching unit tests

### Integration / E2E Tests

- 27 integration/e2e tests in `src/integration_tests.zig` — the test binary
  contains no engine code and drives pre-built executables as subprocesses
  (`zig build test-integration`)
- Worker e2e tests speak the FPKG wire protocol directly (loopback pipe and
  tcp request/response), pinning the fixture digest as a compile-time constant
- TS SDK parity tests cross-check the TS serializer against the Zig golden
  fixture (`node --test`, the documented Node exception)

### Fuzz Tests

- `tests/fuzz/` — binary decode, normalization, hashing determinism (3 targets)

### Test Data

- Real browser fingerprints (Chrome, Firefox) in `tests/data/fingerprints/`
- Similarity matrix with expected scores in `tests/fixtures/`
- Golden signal-package-v2 fixture + signals manifest in `tests/fixtures/`
