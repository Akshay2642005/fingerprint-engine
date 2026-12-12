---
title: "Worker setup"
description: "Run the stateless, deterministic worker — transports, AMQP publishing, and every flag and environment variable. Run one worker or a horizontally scaled pool."
category: "start"
order: 4
crumbs: ["start", "worker"]
---

# Worker setup

The worker is the stateless, deterministic computation container of the Fingerprint
Engine. It receives **FPKG-framed** messages, runs `engine.process()`, relays a
reply, and optionally publishes result events over AMQP. It contains no
application business logic — every computation happens in the engine.

```mermaid
flowchart LR
  ING[Ingress] -->|FPKG frame| WK[Worker]
  WK -->|engine.process| ENG[(Engine)]
  WK -->|AMQP event| RMQ[(RabbitMQ)]
  WK -.->|reply| ING
```

## Build and run

The worker ships as a standalone binary (`zig build worker`) and as the
`fingerprint worker` subcommand (`zig build fingerprint`). Both are equivalent.

```bash
# standalone
zig build worker --release=safe
./zig-out/bin/worker start --transport=tcp --listen=0.0.0.0:8080 --publish=amqp

# or combined
zig build fingerprint --release=safe
./zig-out/bin/fingerprint worker start --transport=tcp --listen=0.0.0.0:8080 --publish=amqp
```

The `deploy/Dockerfile.worker` image sets the entrypoint to `/usr/local/bin/worker`,
so in compose the `command` is just the flags.

## Flags

```
worker start --transport=loopback|tcp [--listen=host:port]
             [--publish=none|amqp]
             [--idle-timeout-ms=ms]
             [--amqp-address=host:port] [--amqp-vhost=vhost]
             [--log-level=level] [--log-format=text|json]
             [--metrics-listen=host:port|off]
worker version
worker help
```

| Flag | Default | Description |
| ---- | ------- | ----------- |
| `--transport` | `loopback` | `loopback` (stdin/stdout frames, for pipes/tests) or `tcp` (FPKG request/response server; requires `--listen`). |
| `--listen` | _(required for tcp)_ | `host:port` to bind for `--transport=tcp`. Port `0` picks an ephemeral port. |
| `--publish` | `none` | `none` or `amqp`. With `amqp`, every reply frame is published to the broker's durable `fingerprint` exchange under routing key `result.<message-type>`, with publisher confirms. |
| `--idle-timeout-ms` | `30000` | TCP client idle deadline in ms; `0` disables. A client that sends nothing for this long is disconnected so a stalled connection cannot wedge the accept loop. |
| `--amqp-address` | `127.0.0.1:5672` | Broker `host:port` for `--publish=amqp`. |
| `--amqp-vhost` | `/` | Broker virtual host. |
| `--log-level` | `info` | `err` \| `warn` \| `info` \| `debug`. |
| `--log-format` | `text` | `text` \| `json`. |
| `--metrics-listen` | `:9091` | Metrics + readiness listener (`/metrics`, `/readyz`); never the FPKG port. `off` disables the surface. See [Monitoring](/docs/operating/monitoring/). |

## Environment variables

Flags win over environment variables, which win over defaults — with one
exception: AMQP credentials, where the environment variables below win over
the deprecated flags.

| Variable | Equivalent | Notes |
| -------- | ---------- | ----- |
| `FPKG_LOG_LEVEL` | `--log-level` | `err` \| `warn` \| `info` \| `debug`. |
| `FPKG_LOG_FORMAT` | `--log-format` | `text` \| `json`. |
| `FPKG_AMQP_USER` | ~~`--amqp-user`~~ (deprecated) | Broker username. **This is the supported way to supply credentials.** |
| `FPKG_AMQP_PASSWORD` | ~~`--amqp-password`~~ (deprecated) | Broker password. **Never** pass it as a flag in production — flags are visible in process listings. |

Broker credentials come from the environment (ADR-017). If both a flag and
the env var are set, the env var wins (the worker warns when a non-default
flag value is thereby ignored), and a non-default flag value used on its own
logs a deprecation warning. The legacy
`--amqp-user` / `--amqp-password` flags are **removed at stable 1.0.0`.
Set only one of `FPKG_AMQP_USER` / `FPKG_AMQP_PASSWORD` and the worker
refuses to start (half-pair credential). Unset both, and they default to
`guest`/`guest` — the standard RabbitMQ development default, which the
worker now warns about loudly at startup — **never** ship that to
production; supply real credentials via
`FPKG_AMQP_USER` / `FPKG_AMQP_PASSWORD` (from your secret store or compose
`.env`). Rotating them means updating the env and restarting the worker.

## A minimal local worker

```bash
FPKG_AMQP_USER=guest FPKG_AMQP_PASSWORD=guest ./zig-out/bin/worker start \
  --transport=tcp \
  --listen=0.0.0.0:8080 \
  --publish=amqp \
  --amqp-address=rabbitmq:5672 \
  --amqp-vhost=/
```

(The `guest`/`guest` pair above is the local-development default from the
bundled RabbitMQ image; omit the env vars entirely for that same default,
and set real values — from your secret store — anywhere else.)

This is exactly what the bundled `compose.yml` runs. The worker connects to
`rabbitmq:5672` by container name and publishes result events to the
`fingerprint` exchange.

## Running multiple workers

Workers are fully stateless: each holds no state between frames (an arena resets
after every request), and the engine is deterministic, so any worker produces the
identical digest for the identical package. That makes scaling a matter of running
more worker processes — no shared cache, no coordination, no leader election.

```bash
# three independent workers on different ports
for p in 8080 8081 8082; do
  ./zig-out/bin/worker start --transport=tcp --listen=0.0.0.0:$p --publish=amqp \
    --amqp-address=rabbitmq:5672 &
done

# the ingress then points at all three
./zig-out/bin/ingress start --listen=0.0.0.0:8080 \
  --worker=127.0.0.1:8080 --worker=127.0.0.1:8081 --worker=127.0.0.1:8082
```

In Docker, run N worker services (see [Self-host](/docs/start/self-host/)); the ingress
reaches each by its service name through `FPKG_WORKERS`. Because the computation
is invariant, the pool size is purely an infrastructure decision driven by
throughput and availability — never algorithmic.

## Next steps

- [Ingress](/docs/start/ingress/) — the HTTP front that feeds the worker pool.
- [Self-host](/docs/start/self-host/) — a full compose file with the ingress and three workers.
- [Guides: Worker CLI](/docs/guides/worker-cli/) — the complete flag reference and FPKG message-type mapping.
