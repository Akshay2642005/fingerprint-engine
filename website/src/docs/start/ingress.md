---
title: "Ingress setup"
description: "Run the HTTP ingress — the only component that speaks HTTP — and configure its worker pool, body cap, and logging via flags or environment variables."
category: "start"
order: 3
crumbs: ["start", "ingress"]
---

# Ingress setup

The ingress is the **only** component allowed to speak HTTP. It terminates the
browser SDK's `POST /v1/fingerprints`, validates the package's integrity
headers, wraps the body in an **FPKG frame**, forwards it to a pooled worker over
TCP, and translates the worker's FPKG reply back into an HTTP response.

It contains **no engine code** — `engine` is not even in its import graph. The
ingress is a pure boundary: parse, validate, forward, relay.

```mermaid
flowchart LR
  SDK[Browser SDK] -->|HTTP POST| ING[Ingress]
  ING -->|FPKG frame| WK[Worker pool]
  WK -->|FPKG reply| ING
  ING -->|WorkerReply| SDK
```

## Build and run

The ingress ships as a standalone binary (`zig build ingress`) and as the
`fingerprint ingress` subcommand of the combined binary (`zig build fingerprint`).
Both are equivalent.

```bash
# standalone
zig build ingress --release=safe
./zig-out/bin/ingress start --listen=0.0.0.0:8080 --worker=127.0.0.1:8080

# or combined
zig build fingerprint --release=safe
./zig-out/bin/fingerprint ingress start --listen=0.0.0.0:8080 --worker=127.0.0.1:8080
```

In containers, the `deploy/Dockerfile.ingress` image already sets the entrypoint
to `/usr/local/bin/ingress`, so the compose `command` is just the flags:

```yaml
ingress:
  build:
    context: .
    dockerfile: deploy/Dockerfile.ingress
  ports:
    - "8080:8080"
  environment:
    - FPKG_WORKERS=worker1:8080,worker2:8080,worker3:8080
  command:
    - "start"
    - "--listen=0.0.0.0:8080"
```

## Flags

```
ingress start --listen=host:port --worker=host:port [--worker=...]
               [--max-body=bytes] [--log-level=level]
               [--log-format=text|json]
               [--metrics-listen=host:port|off]
               [--readiness-ttl-ms=ms]

ingress version
ingress help
```

| Flag | Default | Description |
| ---- | ------- | ----------- |
| `--listen` | _(required)_ | `host:port` to bind for HTTP. Port `0` picks an ephemeral port (announced on stderr). IPv6 bracket notation `[::1]:8080` is accepted. |
| `--worker` | _(required, repeatable)_ | Worker pool seed, `host:port`. Repeat it to add more workers, or set `FPKG_WORKERS` instead. |
| `--max-body` | `1048576` (1 MiB) | POST body cap in bytes; requests above it get `413`. Far below the 16 MiB FPKG cap and comfortably above a real package. |
| `--log-level` | `info` | `err` \| `warn` \| `info` \| `debug`. |
| `--log-format` | `text` | `text` \| `json`. |
| `--metrics-listen` | `:9090` | Metrics + readiness listener (`/metrics`, `/readyz`); never the HTTP port. `off` disables the surface. See [Monitoring](/docs/operating/monitoring/). |
| `--readiness-ttl-ms` | `30000` | How long a pooled worker connection counts as proof of liveness. `/readyz` lags a dead worker by at most this plus one health tick (~2 s). Lower it when a rollout needs `/readyz` to react faster. |

At least one worker must be reachable or the ingress refuses to start
(`no workers (pass --worker=host:port or set FPKG_WORKERS)`).

## Environment variables

Flags win over environment variables, which win over defaults.

| Variable | Equivalent | Notes |
| -------- | ---------- | ----- |
| `FPKG_WORKERS` | repeated `--worker` | Comma-separated `host:port` list, e.g. `worker1:8080,worker2:8080`. Read when no `--worker` is given. |
| `FPKG_LOG_LEVEL` | `--log-level` | `err` \| `warn` \| `info` \| `debug`. |
| `FPKG_LOG_FORMAT` | `--log-format` | `text` \| `json`. |
| `FPKG_HMAC_SECRET` | — | When set (≥ 32 characters), **every** POST must be HMAC-signed — see [Request authentication](#request-authentication-hmac). Unset = authentication off (the ingress trusts the network). |
| `FPKG_HMAC_SECRET_PREVIOUS` | — | Previous secret, also accepted during rotation. |
| `FPKG_HMAC_WINDOW_MS` | `300000` | Freshness/replay window in ms (accepted range 1000–3600000). |

Example — point the ingress at three workers purely through the environment:

```bash
export FPKG_WORKERS=worker1:8080,worker2:8080,worker3:8080
export FPKG_LOG_LEVEL=debug
./zig-out/bin/ingress start --listen=0.0.0.0:8080
```

## Request authentication (HMAC)

Authentication is **off unless `FPKG_HMAC_SECRET` is set**. Unset, the
ingress trusts the network (D-v1-2) and accepts unsigned POSTs. Set — to a
secret of at least 32 characters, or startup exits rather than running
weakened — and every POST must prove possession of the secret, fail-closed:
unsigned or malformed requests are rejected *before* the body is framed.

The browser SDK cannot hold a secret, so enabling this obliges callers to
sign server-side — the platform gateway or a trusted edge in front of the
SDK, never the browser itself.

Each signed request carries three headers:

| Header | Value |
| ------ | ----- |
| `x-fpkg-collected-at` | Epoch milliseconds, decimal. |
| `x-fpkg-nonce` | 16–64 lowercase hex characters, **fresh per attempt** (a retry with the same body needs a new nonce). |
| `x-fpkg-signature` | `hmac-sha256=<64 lowercase hex chars>` — HMAC-SHA256 over the canonical string below. |

The signed string binds timestamp, nonce, and body, so a captured signature
cannot be re-aimed at a different body or timestamp:

```text
fpkg-hmac-v1\n<collected_at>\n<nonce>\n<sha256(body) as lowercase hex>
```

Rejections (fixed reason strings; nothing derived from the request is
echoed back, and secrets/nonces are never logged):

| Case | Status |
| ---- | ------ |
| Missing or malformed signature headers | `401` |
| Timestamp outside the window — older than the window, or future-dated beyond it (`FPKG_HMAC_WINDOW_MS`, default 300000 ms = 5 min, past or future; checked before the MAC) | `401` |
| Invalid signature | `401` |
| Replayed nonce (a valid request's nonce is remembered for the window) | `409` |
| Replay cache exhausted (65 536 slots; expired entries are compacted, live nonces are never evicted) | `503` |

Verification is fail-closed and the MAC comparison is constant-time against
every accepted key, so rotation does not leak which key matched. The cache
is per ingress process: a nonce is only spent on the instance that saw it,
so multi-instance deployments either accept that or pin a client to an
instance at the proxy.

**Rotation:** set the new key as `FPKG_HMAC_SECRET` and the old one as
`FPKG_HMAC_SECRET_PREVIOUS`, roll the signers, then unset the previous key
after one window has elapsed. Both keys share one nonce space, so rotation
opens no replay hole.

## Multiple workers (load balancing)

The ingress holds a pool of workers and load-balances frames across them. Add
workers by repeating `--worker` (or by listing them in `FPKG_WORKERS`). Each
worker runs independently and statelessly, so the pool scales horizontally with
zero coordination:

```bash
./zig-out/bin/ingress start \
  --listen=0.0.0.0:8080 \
  --worker=worker1:8080 \
  --worker=worker2:8080 \
  --worker=worker3:8080
```

Because the engine is deterministic, any worker in the pool produces the identical
digest for the identical package — so placement is arbitrary and safe. See
[Worker](/docs/start/worker/) for how to run the worker containers and
[Self-host](/docs/start/self-host/) for a ready-made three-worker compose file.

## Next steps

- [Worker](/docs/start/worker/) — the computation side of the pool.
- [Self-host](/docs/start/self-host/) — a full compose file with ingress + 3 workers.
- [Guides: Serialization](/docs/internals/serialization/) — the FPKG frame the ingress and worker exchange.
