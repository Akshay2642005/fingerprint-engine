//! Grab bag of automation scripts around Fingerprint Engine.
//!
//! Design rationale:
//! - Bash is not cross platform, suffers from high accidental complexity, and
//!   is a second language. We strive to centralize on Zig for all of the things.
//! - While build.zig is great for _building_ software using a graph of tasks
//!   with dependency tracking, higher-level orchestration is easier if you
//!   just write direct imperative code.
//! - To minimize the number of things that need compiling and improve link
//!   times, all scripts are subcommands of a single binary.
//!
//!   This is a special case of the following rule-of-thumb: length of
//!   `build.zig` should be O(1).
const std = @import("std");
const model = @import("model");
const serialization = @import("serialization");
const engine = @import("engine");
const io = @import("io");
const adapter = @import("adapter");
const stdx = @import("stdx");
const version_info = @import("version");
const log = @import("log");

/// Routes `std.log` (the AMQP client's `std.log.scoped(.amqp)`) through the
/// application logger (specs/architecture/logging.md, F-2/S3), so
/// `amqp get --quiet` can silence the connection dump. The comptime level
/// stays `.debug` — the TigerBeetle pattern — so the runtime filter in
/// `log.shouldLog` is the only gate.
pub const std_options = std.Options{
    .log_level = .debug,
    .logFn = log.logFn,
};

const usage =
    \\Usage:
    \\
    \\  zig build scripts -- [-h | --help]
    \\
    \\  zig build scripts -- help
    \\
    \\  zig build scripts -- generate fixture <name>
    \\    Write a canonical test fixture under tests/fixtures/ and print the
    \\    engine's hash of it — the digest the worker e2e tests pin as a
    \\    compile-time constant. Run from the repository root.
    \\
    \\  zig build scripts -- hash <file.bin>
    \\    Hash a SignalPackage v2 body with the engine's in-process hash op
    \\    (same code path as `generate fixture` / `worker request`) and print
    \\    `digest: <64-hex>` plus feature count and schema version. Exits
    \\    non-zero if the package fails to decode or hash. Layer 1 of the
    \\    browser golden matrix uses this to pin per-engine digests
    \\    (specs/quality/browser-matrix-design.md).
    \\
    \\  zig build scripts -- docker build-worker [--tag=name]
    \\    Build the worker container image (deploy/Dockerfile.worker);
    \\    defaults to the fingerprint-worker:<version> tag.
    \\
    \\  zig build scripts -- docker run [--tag=name]
    \\    Run the worker image in the foreground, publishing port 8080.
    \\
    \\  zig build scripts -- worker request [--listen=host:port]
    \\    Send the canonical signal package fixture to a running worker
    \\    (default 127.0.0.1:8080 — point it at the container's published
    \\    port) and print the reply: status, full digest and the
    \\    resize-stable core digest (both cross-checked against an
    \\    in-process engine call), feature count, schema version.
    \\
    \\  zig build scripts -- amqp [--address=host:port]
    \\    Live AMQP smoke test against a broker (default 127.0.0.1:5672):
    \\    declare the fingerprint exchange, bind a throwaway queue to it,
    \\    publish a reply frame through the worker publisher, and verify it
    \\    round-trips back out of the broker. Requires a reachable RabbitMQ.
    \\
    \\  zig build scripts -- amqp get [--address=host:port] [--count=N]
    \\    [--timeout-ms=N]
    \\    Subscribe to live traffic: bind a throwaway queue to every result
    \\    routing key, then poll the broker and decode each message as an
    \\    FPKG frame (message type, integrity, status, full + core digest). Messages are
    \\    consumed as they are read; exits after --count messages or
    \\    --timeout-ms of polling.
    \\
    \\  zig build scripts -- amqp dlq [--address=host:port] [--count=N]
    \\    [--timeout-ms=N]
    \\    Read messages from the dead-letter queue (fingerprint.dlq). Each
    \\    message is decoded as an FPKG frame and printed. Messages are
    \\    consumed as they are read; exits after --count messages or
    \\    --timeout-ms of polling.
    \\
;

/// Fixture packages are defined here, in the same model code the engine
/// uses, so the bytes can never drift from what the worker actually hashes.
const fixtures = .{
    .signal_package_v2 = struct {
        const name = "signal-package-v2";
        const path = "tests/fixtures/fingerprints/signal-package-v2.bin";

        const package_id = [16]u8{
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10,
        };

        fn fingerprint() model.Fingerprint {
            return .{
                .metadata = .{
                    .schema_version = serialization.schema_version_v2,
                    .sdk_version = "0.2.0",
                    .collected_at = 1700000000123,
                    .package_id = package_id,
                },
                .features = &.{
                    model.Feature{ .id = model.FeatureID.UserAgent, .value = .{ .String = "Mozilla/5.0" } },
                    model.Feature{ .id = model.FeatureID.CookieEnabled, .value = .{ .Boolean = true } },
                    model.Feature{ .id = model.FeatureID.HardwareConcurrency, .value = .{ .Integer = 8 } },
                },
            };
        }
    },
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    // Logging config from FPKG_LOG_LEVEL/FPKG_LOG_FORMAT (no CLI flags at
    // this level; `amqp get --quiet` raises the floor later).
    log.initFromEnv(alloc, null, null);

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    const subcommand = if (args.len > 1) args[1] else "help";
    if (std.mem.eql(u8, subcommand, "help") or
        std.mem.eql(u8, subcommand, "-h") or
        std.mem.eql(u8, subcommand, "--help"))
    {
        try std.io.getStdOut().writer().writeAll(usage);
        return;
    }

    if (std.mem.eql(u8, subcommand, "generate")) {
        try generate(alloc, args);
        return;
    }

    if (std.mem.eql(u8, subcommand, "hash")) {
        try hashCommand(alloc, args);
        return;
    }

    if (std.mem.eql(u8, subcommand, "docker")) {
        try dockerCommand(alloc, args);
        return;
    }

    if (std.mem.eql(u8, subcommand, "worker")) {
        try workerCommand(alloc, args);
        return;
    }

    if (std.mem.eql(u8, subcommand, "amqp")) {
        try amqpCommand(alloc, args);
        return;
    }

    log.scripts.err("unknown subcommand '{s}'\n\n{s}", .{ subcommand, usage });
    std.process.exit(1);
}

/// Default image tag, derived from the package version (ADR-011) so it
/// matches `zig build docker:worker`.
const default_tag = "fingerprint-worker:" ++ version_info.version;

/// docker build-worker [--tag=name] / docker run [--tag=name]. Child stdio
/// is inherited so docker's own progress and interactive output flow through.
fn dockerCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    const sub = if (args.len > 2) args[2] else "";
    var tag: []const u8 = default_tag;
    if (args.len > 3) {
        for (args[3..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--tag=")) {
                tag = arg["--tag=".len..];
            } else {
                log.scripts.err("docker: unknown option '{s}'\n\n{s}", .{ arg, usage });
                std.process.exit(1);
            }
        }
    }

    if (std.mem.eql(u8, sub, "build-worker")) {
        try runChild(alloc, &.{ "docker", "build", "-f", "deploy/Dockerfile.worker", "-t", tag, "." });
        try std.io.getStdOut().writer().print("built {s}\n", .{tag});
    } else if (std.mem.eql(u8, sub, "run")) {
        try runChild(alloc, &.{ "docker", "run", "--rm", "-p", "8080:8080", tag });
    } else {
        log.scripts.err("docker: expected build-worker or run\n\n{s}", .{usage});
        std.process.exit(1);
    }
}

/// Spawns `argv` with inherited stdio and exits with its status.
fn runChild(alloc: std.mem.Allocator, argv: []const []const u8) !void {
    var child = std.process.Child.init(argv, alloc);
    child.spawn() catch {
        log.scripts.err("docker: failed to launch docker (is it installed and running?)", .{});
        std.process.exit(1);
    };
    const term = try child.wait();
    switch (term) {
        .Exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(1),
    }
}

/// worker request [--listen=host:port] — one FPKG round-trip against a
/// running worker. The request wraps the canonical signal package fixture;
/// the reply's digest is cross-checked against an in-process engine call so
/// a mismatch means the worker binary drifted, not that framing changed.
fn workerCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    const sub = if (args.len > 2) args[2] else "";
    if (!std.mem.eql(u8, sub, "request")) {
        log.scripts.err("worker: expected 'request'\n\n{s}", .{usage});
        std.process.exit(1);
    }
    var listen: []const u8 = "127.0.0.1:8080";
    if (args.len > 3) {
        for (args[3..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--listen=")) {
                listen = arg["--listen=".len..];
            } else {
                log.scripts.err("worker: unknown option '{s}'\n\n{s}", .{ arg, usage });
                std.process.exit(1);
            }
        }
    }
    const colon = std.mem.lastIndexOfScalar(u8, listen, ':') orelse {
        log.scripts.err("worker: invalid --listen '{s}' (expected host:port)", .{listen});
        std.process.exit(1);
    };
    const host = listen[0..colon];
    const port = std.fmt.parseInt(u16, listen[colon + 1 ..], 10) catch {
        log.scripts.err("worker: invalid port in --listen '{s}'", .{listen});
        std.process.exit(1);
    };

    const F = fixtures.signal_package_v2;
    const payload = try std.fs.cwd().readFileAlloc(alloc, F.path, 1 << 16);
    defer alloc.free(payload);

    var frame_buf: [io.frame.header_size + 1 << 16]u8 = undefined;
    const frame = try buildRequestFrame(payload, &frame_buf);

    var stream = std.net.tcpConnectToHost(alloc, host, port) catch {
        log.scripts.err("worker: could not connect to {s} (is the worker running?)", .{listen});
        std.process.exit(1);
    };
    defer stream.close();
    try stream.writeAll(frame);

    var reply_buf: [io.frame.header_size + 1 << 16]u8 = undefined;
    const reply = try readReplyFrame(stream.reader(), &reply_buf);

    const stdout = std.io.getStdOut().writer();
    var header_buf: [io.frame.header_size]u8 = undefined;
    @memcpy(&header_buf, reply[0..io.frame.header_size]);
    var header_reader = io.Reader.init(&header_buf);
    const header = try io.frame.FrameHeader.decode(&header_reader);
    const reply_payload = reply[io.frame.header_size..];
    if (reply_payload.len < 1) return error.Truncated;

    const status = std.meta.intToEnum(engine.Status, reply_payload[0]) catch {
        try stdout.print("reply: message_type={s} status=invalid byte {d}\n", .{ @tagName(header.message_type), reply_payload[0] });
        std.process.exit(1);
    };
    try stdout.print("message_type: {s}\n", .{@tagName(header.message_type)});
    try stdout.print("status:       {s}\n", .{@tagName(status)});
    if (status != .ok or reply_payload.len < 33) return;

    // Independent reference: the same engine call the worker performs.
    var result_buf: [128]u8 = undefined;
    var response = engine.Response.init(.hash, &result_buf);
    var request = engine.Request{ .operation = .hash, .codec = .binary, .payload = payload };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try engine.process(&request, &response, arena.allocator());
    const expected = if (response.status == .ok) response.slice()[0..32] else null;

    const got = reply_payload[1..33];
    if (expected) |want| {
        if (std.mem.eql(u8, want, got)) {
            try stdout.print("digest:       {s} (matches local engine)\n", .{std.fmt.bytesToHex(got, .lower)});
        } else {
            try stdout.print("digest MISMATCH: worker={s} local={s}\n", .{
                std.fmt.bytesToHex(got, .lower),
                std.fmt.bytesToHex(want, .lower),
            });
            std.process.exit(1);
        }
    } else {
        try stdout.print("digest:       {s} (local reference unavailable)\n", .{std.fmt.bytesToHex(got, .lower)});
    }
    if (reply_payload.len >= 37) {
        try stdout.print("features:     {d}\n", .{std.mem.readInt(u16, reply_payload[33..35], .little)});
        try stdout.print("schema:       {d}\n", .{std.mem.readInt(u16, reply_payload[35..37], .little)});
    }
    // The v2 tail carries the stable core digest: the only value that survives
    // a window resize, so it is what an operator should compare across runs.
    if (reply_payload.len >= 73) {
        const core = reply_payload[37..69];
        const local_core = if (response.status == .ok and response.slice().len >= 68)
            response.slice()[36..68]
        else
            null;
        if (local_core) |want| {
            if (std.mem.eql(u8, want, core)) {
                try stdout.print("core digest:  {s} (matches local engine)\n", .{std.fmt.bytesToHex(core, .lower)});
            } else {
                try stdout.print("core digest MISMATCH: worker={s} local={s}\n", .{
                    std.fmt.bytesToHex(core, .lower),
                    std.fmt.bytesToHex(want, .lower),
                });
                std.process.exit(1);
            }
        } else {
            try stdout.print("core digest:  {s} (local reference unavailable)\n", .{std.fmt.bytesToHex(core, .lower)});
        }
        try stdout.print("core features: {d}  core version: {d}\n", .{
            std.mem.readInt(u16, reply_payload[69..71], .little),
            std.mem.readInt(u16, reply_payload[71..73], .little),
        });
    }
}

/// Wraps `payload` in an FPKG request frame (signal_package, binary codec).
fn buildRequestFrame(payload: []const u8, buf: []u8) ![]const u8 {
    const header = io.frame.FrameHeader{
        .message_type = .signal_package,
        .codec = .binary,
        .payload_len = @intCast(payload.len),
        .integrity = io.frame.FrameHeader.integrityOf(payload),
    };
    var w = io.Writer.init(buf);
    try header.encode(&w);
    @memcpy(buf[io.frame.header_size .. io.frame.header_size + payload.len], payload);
    return buf[0 .. io.frame.header_size + payload.len];
}

/// Reads one FPKG frame from the stream and validates header + integrity.
fn readReplyFrame(reader: anytype, buf: []u8) ![]const u8 {
    var header_buf: [io.frame.header_size]u8 = undefined;
    try reader.readNoEof(&header_buf);
    var header_reader = io.Reader.init(&header_buf);
    const header = try io.frame.FrameHeader.decode(&header_reader);
    const total = io.frame.header_size + header.payload_len;
    if (total > buf.len) return error.FrameTooLarge;
    @memcpy(buf[0..io.frame.header_size], &header_buf);
    try reader.readNoEof(buf[io.frame.header_size..total]);
    if (!header.integrityValid(buf[io.frame.header_size..total])) return error.IntegrityMismatch;
    return buf[0..total];
}

/// amqp [--address=host:port] — live broker smoke test. Declares the
/// fingerprint exchange (idempotent), binds a throwaway queue to it, pushes
/// a reply frame through the worker publisher, and verifies it round-trips
/// back out of the broker. Prints PASS and exits 0 on success.
fn amqpCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 2 and std.mem.eql(u8, args[2], "get")) {
        return amqpGetCommand(alloc, args[2..]);
    }
    if (args.len > 2 and std.mem.eql(u8, args[2], "dlq")) {
        return amqpDlqCommand(alloc, args[2..]);
    }
    var address: []const u8 = "127.0.0.1:5672";
    if (args.len > 2) {
        for (args[2..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--address=")) {
                address = arg["--address=".len..];
            } else {
                log.scripts.err("amqp: unknown option '{s}'\n\n{s}", .{ arg, usage });
                std.process.exit(1);
            }
        }
    }
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse {
        log.scripts.err("amqp: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };
    const host = address[0..colon];
    const port = std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch {
        log.scripts.err("amqp: invalid port in --address '{s}'", .{address});
        std.process.exit(1);
    };
    const parsed = std.net.Address.parseIp(host, port) catch {
        log.scripts.err("amqp: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };

    const stdout = std.io.getStdOut().writer();

    // The worker publisher: connects, enables confirms, declares the exchange.
    var publisher = adapter.amqp_publisher.Publisher.init(alloc, .{
        .address = parsed,
        .user_name = "guest",
        .password = "guest",
        .virtual_host = "/",
        .message_size_max = io.frame.header_size + (1 << 16),
    }) catch |err| {
        log.scripts.err("amqp: connect failed: {s} (is RabbitMQ running at {s}?)", .{ @errorName(err), address });
        std.process.exit(1);
    };
    defer publisher.deinit(alloc);
    try stdout.print("connected to {s}; exchange '{s}' declared\n", .{ address, adapter.amqp_publisher.exchange_name });

    // Throwaway queue bound to every result routing key.
    const queue_name = try std.fmt.allocPrint(alloc, "fpkg-test-{x}", .{stdx.unique_u128()});
    defer alloc.free(queue_name);
    try publisher.client.queue_declare(.{
        .queue = queue_name,
        .passive = false,
        .durable = false,
        .exclusive = true,
        .auto_delete = true,
        .arguments = .{},
    });
    try publisher.client.queue_bind(.{
        .queue = queue_name,
        .exchange = adapter.amqp_publisher.exchange_name,
        // Direct exchange: bind the exact key of the message we publish below.
        .routing_key = adapter.amqp_publisher.routingKey(.fingerprint_result),
        .no_wait = false,
    });
    try stdout.print("queue '{s}' bound to {s}\n", .{ queue_name, adapter.amqp_publisher.routingKey(.fingerprint_result) });

    // Publish a reply frame exactly as the worker would (fingerprint_result).
    const payload = &[_]u8{ 0, 0xdb, 0x29, 0xfc, 0x13 }; // status ok + digest head
    var frame_buf: [io.frame.header_size + 16]u8 = undefined;
    const frame = try adapter.buildFrame(.fingerprint_result, .binary, payload, &frame_buf);
    try publisher.publish_reply(frame);
    try stdout.print("published {d} bytes under result.fingerprint-result\n", .{frame.len});

    // Read it back and compare byte-for-byte.
    const message = try publisher.client.get_message(.{ .queue = queue_name, .no_ack = false });
    const message_info = message orelse {
        log.scripts.err("amqp: FAIL — queue empty after publish", .{});
        std.process.exit(1);
    };
    const body = try publisher.client.get_message_body();
    defer publisher.client.nack(.{
        .delivery_tag = message_info.delivery_tag,
        .requeue = false,
        .multiple = false,
    }) catch {};

    if (!std.mem.eql(u8, body, frame)) {
        log.scripts.err("amqp: FAIL — body mismatch ({d} != {d} bytes)", .{ body.len, frame.len });
        std.process.exit(1);
    }
    try stdout.print("amqp: PASS — {d} bytes round-tripped identically\n", .{body.len});
}

const amqp_get_usage =
    \\Usage:
    \\
    \\  zig build scripts -- amqp get [--address=host:port] [--count=N]
    \\    [--timeout-ms=N] [--quiet]
    \\
    \\Subscribe to live traffic on the fingerprint exchange. A throwaway
    \\queue is bound to every result routing key, then basic.get polls the
    \\broker; each message is decoded as an FPKG frame and printed (message
    \\type, integrity, status, full + core digest). Messages are consumed
    \\as they are read. Exits after --count messages or --timeout-ms of polling.
    \\
    \\Options:
    \\  --address=host:port  broker address (default 127.0.0.1:5672)
    \\  --count=N            stop after N messages (default: until timeout)
    \\  --timeout-ms=N       stop after N ms of polling (default 10000;
    \\                       0 = poll forever until interrupted)
    \\  --quiet              suppress connection diagnostics (log level err)
    \\
;

/// amqp get — live message inspector (see amqp_get_usage).
fn amqpGetCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    var address: []const u8 = "127.0.0.1:5672";
    var count: usize = 0;
    var timeout_ms: u64 = 10_000;
    var quiet = false;

    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--address=")) {
            address = arg["--address=".len..];
        } else if (std.mem.startsWith(u8, arg, "--count=")) {
            count = std.fmt.parseInt(usize, arg["--count=".len..], 10) catch {
                log.scripts.err("amqp get: invalid --count '{s}'", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--timeout-ms=")) {
            timeout_ms = std.fmt.parseInt(u64, arg["--timeout-ms=".len..], 10) catch {
                log.scripts.err("amqp get: invalid --timeout-ms '{s}'", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try std.io.getStdOut().writer().writeAll(amqp_get_usage);
            return;
        } else {
            log.scripts.err("amqp get: unknown option '{s}'\n\n{s}", .{ arg, amqp_get_usage });
            std.process.exit(1);
        }
    }

    // --quiet raises the log floor to err before the broker connection, so
    // the AMQP client's connection chatter is suppressed (data still prints
    // to stdout). CLI beats FPKG_LOG_LEVEL, per specs/architecture/logging.md.
    if (quiet) log.level = .err;

    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse {
        log.scripts.err("amqp get: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };
    const host = address[0..colon];
    const port = std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch {
        log.scripts.err("amqp get: invalid port in --address '{s}'", .{address});
        std.process.exit(1);
    };
    const parsed = std.net.Address.parseIp(host, port) catch {
        log.scripts.err("amqp get: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };

    const stdout = std.io.getStdOut().writer();

    // Reuse the worker publisher for the connection: it enables confirms and
    // declares the exchange, exactly as the worker's own connection does.
    var publisher = adapter.amqp_publisher.Publisher.init(alloc, .{
        .address = parsed,
        .user_name = "guest",
        .password = "guest",
        .virtual_host = "/",
        .message_size_max = io.frame.header_size + (1 << 16),
    }) catch |err| {
        log.scripts.err("amqp get: connect failed: {s} (is RabbitMQ running at {s}?)", .{ @errorName(err), address });
        std.process.exit(1);
    };
    defer publisher.deinit(alloc);

    // Throwaway exclusive queue bound to every result routing key, so this
    // inspector sees every message type the worker can publish.
    const queue_name = try std.fmt.allocPrint(alloc, "fpkg-inspect-{x}", .{stdx.unique_u128()});
    defer alloc.free(queue_name);
    try publisher.client.queue_declare(.{
        .queue = queue_name,
        .passive = false,
        .durable = false,
        .exclusive = true,
        .auto_delete = true,
        .arguments = .{},
    });
    inline for (std.meta.fields(io.frame.MessageType)) |field| {
        const message_type: io.frame.MessageType = @enumFromInt(field.value);
        try publisher.client.queue_bind(.{
            .queue = queue_name,
            .exchange = adapter.amqp_publisher.exchange_name,
            .routing_key = adapter.amqp_publisher.routingKey(message_type),
            .no_wait = false,
        });
    }
    try stdout.print("amqp get: listening on exchange '{s}' (queue '{s}', {d} routing keys)\n", .{
        adapter.amqp_publisher.exchange_name,
        queue_name,
        std.meta.fields(io.frame.MessageType).len,
    });

    const deadline: u64 = if (timeout_ms == 0)
        std.math.maxInt(u64)
    else
        @as(u64, @intCast(std.time.milliTimestamp())) + timeout_ms;

    var seen: usize = 0;
    while (true) {
        if (timeout_ms != 0 and @as(u64, @intCast(std.time.milliTimestamp())) >= deadline) break;

        const message = publisher.client.get_message(.{ .queue = queue_name, .no_ack = false }) catch |err| {
            log.scripts.err("amqp get: get_message failed: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        const message_info = message orelse {
            // Queue empty — poll instead of hammering the broker.
            std.time.sleep(250 * std.time.ns_per_ms);
            continue;
        };
        defer publisher.client.nack(.{
            .delivery_tag = message_info.delivery_tag,
            .requeue = false,
            .multiple = false,
        }) catch {};

        try stdout.print("message: tag={d} queue_depth={d}\n", .{
            message_info.delivery_tag,
            message_info.message_count,
        });
        if (!message_info.has_body) {
            try stdout.print("  (no body)\n", .{});
            continue;
        }
        const body = try publisher.client.get_message_body();
        try printFpkgMessage(stdout, body);
        seen += 1;
        if (count != 0 and seen >= count) break;
    }
}

const amqp_dlq_usage =
    \\Usage:
    \\
    \\  zig build scripts -- amqp dlq [--address=host:port] [--count=N]
    \\    [--timeout-ms=N] [--quiet]
    \\
    \\Read messages from the dead-letter queue (fingerprint.dlq). Each
    \\message is decoded as an FPKG frame and printed (message type,
    \\integrity, status, full + core digest). Messages are consumed as they
    \\are read. Exits after --count messages or --timeout-ms of polling.
    \\
    \\Options:
    \\  --address=host:port  broker address (default 127.0.0.1:5672)
    \\  --count=N            stop after N messages (default: until timeout)
    \\  --timeout-ms=N       stop after N ms of polling (default 10000;
    \\                       0 = poll forever until interrupted)
    \\  --quiet              suppress connection diagnostics (log level err)
    \\
;

/// amqp dlq — read messages from the dead-letter queue.
fn amqpDlqCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    var address: []const u8 = "127.0.0.1:5672";
    var count: usize = 0;
    var timeout_ms: u64 = 10_000;
    var quiet = false;

    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--address=")) {
            address = arg["--address=".len..];
        } else if (std.mem.startsWith(u8, arg, "--count=")) {
            count = std.fmt.parseInt(usize, arg["--count=".len..], 10) catch {
                log.scripts.err("amqp dlq: invalid --count '{s}'", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.startsWith(u8, arg, "--timeout-ms=")) {
            timeout_ms = std.fmt.parseInt(u64, arg["--timeout-ms=".len..], 10) catch {
                log.scripts.err("amqp dlq: invalid --timeout-ms '{s}'", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try std.io.getStdOut().writer().writeAll(amqp_dlq_usage);
            return;
        } else {
            log.scripts.err("amqp dlq: unknown option '{s}'\n\n{s}", .{ arg, amqp_dlq_usage });
            std.process.exit(1);
        }
    }

    if (quiet) log.level = .err;

    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse {
        log.scripts.err("amqp dlq: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };
    const host = address[0..colon];
    const port = std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch {
        log.scripts.err("amqp dlq: invalid port in --address '{s}'", .{address});
        std.process.exit(1);
    };
    const parsed = std.net.Address.parseIp(host, port) catch {
        log.scripts.err("amqp dlq: invalid --address '{s}' (expected host:port)", .{address});
        std.process.exit(1);
    };

    const stdout = std.io.getStdOut().writer();

    // Reuse the publisher for the connection; it declares the DLX and DLQ
    // topology on init.
    var publisher = adapter.amqp_publisher.Publisher.init(alloc, .{
        .address = parsed,
        .user_name = "guest",
        .password = "guest",
        .virtual_host = "/",
        .message_size_max = io.frame.header_size + (1 << 16),
    }) catch |err| {
        log.scripts.err("amqp dlq: connect failed: {s} (is RabbitMQ running at {s}?)", .{ @errorName(err), address });
        std.process.exit(1);
    };
    defer publisher.deinit(alloc);
    try stdout.print("amqp dlq: polling queue '{s}' on exchange '{s}'\n", .{
        adapter.amqp_publisher.dlq_name,
        adapter.amqp_publisher.dlx_name,
    });

    const deadline: u64 = if (timeout_ms == 0)
        std.math.maxInt(u64)
    else
        @as(u64, @intCast(std.time.milliTimestamp())) + timeout_ms;

    var seen: usize = 0;
    while (true) {
        if (timeout_ms != 0 and @as(u64, @intCast(std.time.milliTimestamp())) >= deadline) break;

        const message = publisher.client.get_message(.{ .queue = adapter.amqp_publisher.dlq_name, .no_ack = false }) catch |err| {
            log.scripts.err("amqp dlq: get_message failed: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        const message_info = message orelse {
            std.time.sleep(250 * std.time.ns_per_ms);
            continue;
        };
        defer publisher.client.nack(.{
            .delivery_tag = message_info.delivery_tag,
            .requeue = false,
            .multiple = false,
        }) catch {};

        try stdout.print("dlq message: tag={d} queue_depth={d}\n", .{
            message_info.delivery_tag,
            message_info.message_count,
        });
        if (!message_info.has_body) {
            try stdout.print("  (no body)\n", .{});
            continue;
        }
        const body = try publisher.client.get_message_body();
        try printFpkgMessage(stdout, body);
        seen += 1;
        if (count != 0 and seen >= count) break;
    }
}

/// Decodes an FPKG frame (as published by the worker) and prints a readable
/// summary: message type, codec, payload size, integrity verdict, and — for
/// fingerprint results — status, digest, feature count, schema version.
fn printFpkgMessage(w: anytype, body: []const u8) !void {
    if (body.len < io.frame.header_size) {
        try w.print("  body: {d} bytes (too short for an FPKG header)\n", .{body.len});
        return;
    }
    var header_buf: [io.frame.header_size]u8 = undefined;
    @memcpy(&header_buf, body[0..io.frame.header_size]);
    var header_reader = io.Reader.init(&header_buf);
    const header = io.frame.FrameHeader.decode(&header_reader) catch |err| {
        try w.print("  frame: decode failed: {s}\n", .{@errorName(err)});
        return;
    };
    const payload = body[io.frame.header_size..];
    try w.print("  frame: type={s} codec={s} payload={d} bytes integrity={s}\n", .{
        @tagName(header.message_type),
        @tagName(header.codec),
        payload.len,
        if (io.frame.FrameHeader.integrityValid(header, payload)) "OK" else "MISMATCH",
    });
    if (payload.len < 1) return;
    const status = std.meta.intToEnum(engine.Status, payload[0]) catch {
        try w.print("  status: invalid byte {d}\n", .{payload[0]});
        return;
    };
    try w.print("  status: {s}\n", .{@tagName(status)});
    if (header.message_type == .fingerprint_result and payload.len >= 37) {
        try w.print("  digest:  {s}\n", .{std.fmt.bytesToHex(payload[1..33], .lower)});
        try w.print("  features: {d}  schema: {d}\n", .{
            std.mem.readInt(u16, payload[33..35], .little),
            std.mem.readInt(u16, payload[35..37], .little),
        });
        // Geometry is in the full digest, so it flips on any resize; the core
        // digest is the stable identity key and must be visible here.
        if (payload.len >= 73) {
            try w.print("  core digest: {s}\n", .{std.fmt.bytesToHex(payload[37..69], .lower)});
            try w.print("  core features: {d}  core version: {d}\n", .{
                std.mem.readInt(u16, payload[69..71], .little),
                std.mem.readInt(u16, payload[71..73], .little),
            });
        }
    }
}

fn generate(alloc: std.mem.Allocator, args: []const []const u8) !void {
    const name = if (args.len > 2) args[2] else "";
    if (!std.mem.eql(u8, name, "fixture") or args.len < 4) {
        log.scripts.err("usage: zig build scripts -- generate fixture <name>", .{});
        std.process.exit(1);
    }
    const fixture_name = args[3];
    if (std.mem.eql(u8, fixture_name, fixtures.signal_package_v2.name)) {
        return generateSignalPackageV2(alloc);
    }
    log.scripts.err("unknown fixture '{s}'\n\n{s}", .{ fixture_name, usage });
    std.process.exit(1);
}

/// hash <file.bin> — Layer 1 of the browser golden matrix: hash a
/// SignalPackage v2 body with the engine's in-process hash op and print the
/// digest. Identical engine path to `generate fixture` and `worker request`
/// (Request{.operation=.hash} + arena scratch), so a snapshot re-serialized
/// by the TS SDK and hashed here proves SDK↔engine byte agreement.
fn hashCommand(alloc: std.mem.Allocator, args: []const []const u8) !void {
    const path = if (args.len > 2) args[2] else "";
    if (path.len == 0 or std.mem.startsWith(u8, path, "-")) {
        log.scripts.err("usage: zig build scripts -- hash <file.bin>", .{});
        std.process.exit(1);
    }

    const payload = std.fs.cwd().readFileAlloc(alloc, path, 1 << 20) catch |err| {
        log.scripts.err("hash: cannot read '{s}': {s}", .{ path, @errorName(err) });
        std.process.exit(1);
    };
    defer alloc.free(payload);

    var result_buf: [128]u8 = undefined;
    var response = engine.Response.init(.hash, &result_buf);
    const request = engine.Request{ .operation = .hash, .codec = .binary, .payload = payload };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try engine.process(&request, &response, arena.allocator());

    const stdout = std.io.getStdOut().writer();
    if (response.status != .ok) {
        log.scripts.err("hash: {s} failed: {s}", .{ path, @tagName(response.status) });
        std.process.exit(1);
    }
    const slice = response.slice();
    if (slice.len < 36) {
        log.scripts.err("hash: unexpected response length {d}", .{slice.len});
        std.process.exit(1);
    }
    const feature_count = std.mem.readInt(u16, slice[32..34], .little);
    const schema_version = std.mem.readInt(u16, slice[34..36], .little);
    try stdout.print("digest: {s}\n", .{std.fmt.bytesToHex(slice[0..32], .lower)});
    try stdout.print("features: {d}  schema: {d}\n", .{ feature_count, schema_version });
}

/// Serializes the canonical v2 signal package, writes it under
/// tests/fixtures/, and prints its engine hash. Also writes the JSON
/// manifest (signal-package-v2.signals.json) describing the exact signals +
/// metadata, so the TS parity test can rebuild the bytes via the browser
/// package serializer (DESIGN §9.4.6).
fn generateSignalPackageV2(alloc: std.mem.Allocator) !void {
    const F = fixtures.signal_package_v2;
    const fp = F.fingerprint();

    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try serialization.encode(fbs.writer(), fp);

    // ADR-012 capability tail (DESIGN §9.4.7): the fixture is the SDK
    // stand-in, so it carries the same tail the browser SDK emits today —
    // feature ids as `signals_count u16 | signals u16 ×count`, sorted
    // ascending and deduplicated. The tail is metadata (not hashed), so the
    // engine digest stays pinned to the pre-tail value.
    // story: m6-sdk-signals
    const ids = try alloc.alloc(u16, fp.features.len);
    defer alloc.free(ids);
    for (fp.features, 0..) |feat, i| ids[i] = @intFromEnum(feat.id);
    std.mem.sort(u16, ids, {}, struct {
        fn lessThan(_: void, a: u16, b: u16) bool {
            return a < b;
        }
    }.lessThan);
    var uniq_len: usize = 0;
    for (ids) |id| {
        if (uniq_len == 0 or ids[uniq_len - 1] != id) {
            ids[uniq_len] = id;
            uniq_len += 1;
        }
    }
    try serialization.encodeCapabilityTail(fbs.writer(), ids[0..uniq_len]);
    const bytes = fbs.getWritten();

    var file = try std.fs.cwd().createFile(F.path, .{});
    defer file.close();
    try file.writeAll(bytes);

    try writeSignalPackageManifest(alloc, fp);

    var result_buf: [128]u8 = undefined;
    var response = engine.Response.init(.hash, &result_buf);
    var request = engine.Request{ .operation = .hash, .codec = .binary, .payload = bytes };
    // The engine decodes the package into scratch; an arena contains the
    // allocations, matching the worker's service loop.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try engine.process(&request, &response, arena.allocator());

    const stdout = std.io.getStdOut().writer();
    try stdout.print("wrote {s} ({d} bytes)\n", .{ F.path, bytes.len });
    if (response.status != .ok) {
        try stdout.print("hash failed: {s}\n", .{@tagName(response.status)});
        std.process.exit(1);
    }
    try stdout.print("digest: {s}\n", .{std.fmt.bytesToHex(response.slice()[0..32], .lower)});
}

/// Writes the JSON manifest for the v2 fixture. Values are JSON scalars;
/// byte payloads are lowercase hex strings (the TS test hex-decodes them
/// when the declared type is Bytes/BytesArray). Type names match the
/// generated FeatureType table exactly.
fn writeSignalPackageManifest(alloc: std.mem.Allocator, fp: model.Fingerprint) !void {
    var out = std.ArrayList(u8).init(alloc);
    defer out.deinit();
    const w = out.writer();

    try w.writeAll("{\n");
    try w.print("  \"schema_version\": {d},\n", .{fp.metadata.schema_version});
    try w.writeAll("  \"sdk_version\": ");
    try writeJsonString(w, fp.metadata.sdk_version);
    try w.writeAll(",\n");
    try w.print("  \"collected_at\": {d},\n", .{fp.metadata.collected_at});
    try w.print(
        "  \"package_id\": \"{s}\",\n",
        .{std.fmt.fmtSliceHexLower(&fp.metadata.package_id)},
    );
    try w.writeAll("  \"signals\": [\n");
    for (fp.features, 0..) |feat, i| {
        try w.writeAll("    { ");
        try w.print("\"id\": {d}, ", .{@intFromEnum(feat.id)});
        try w.writeAll("\"type\": ");
        try writeJsonString(w, @tagName(feat.value));
        try w.writeAll(", \"value\": ");
        try writeManifestValue(w, feat.value);
        try w.writeAll(" }");
        if (i + 1 < fp.features.len) try w.writeAll(",");
        try w.writeAll("\n");
    }
    try w.writeAll("  ]\n}\n");

    const manifest_path = "tests/fixtures/fingerprints/signal-package-v2.signals.json";
    try std.fs.cwd().writeFile(.{ .sub_path = manifest_path, .data = out.items });
    const stdout = std.io.getStdOut().writer();
    try stdout.print("wrote {s}\n", .{manifest_path});
}

/// Encodes a value as a JSON literal (no surrounding quotes added).
fn writeManifestValue(w: anytype, value: model.FeatureValue) !void {
    switch (value) {
        .Boolean => |v| try w.writeAll(if (v) "true" else "false"),
        .Integer => |v| try w.print("{d}", .{v}),
        .Float => |v| try w.print("{d}", .{v}),
        .String => |v| try writeJsonString(w, v),
        .Bytes => |v| try w.print("\"{s}\",", .{std.fmt.fmtSliceHexLower(v)}),
        .StringArray => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeJsonString(w, item);
            }
            try w.writeAll("]");
        },
        .IntegerArray => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{d}", .{item});
            }
            try w.writeAll("]");
        },
        .FloatArray => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{d}", .{item});
            }
            try w.writeAll("]");
        },
        .BytesArray => |items| {
            try w.writeAll("[");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("\"{s}\",", .{std.fmt.fmtSliceHexLower(item)});
            }
            try w.writeAll("]");
        },
    }
}

/// Writes a JSON string literal (quotes included) with the minimal escaping
/// required by JSON: quote, backslash, and control characters.
fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(c);
            },
            0x08 => try w.writeAll("\\b"),
            0x0C => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => |cc| {
                if (cc < 0x20) {
                    try w.print("\\u{x:0>4}", .{cc});
                } else {
                    try w.writeByte(cc);
                }
            },
        }
    }
    try w.writeByte('"');
}
