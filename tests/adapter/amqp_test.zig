//! AMQP adapter tests: adapter-level behavioral checks plus wire-codec checks
//! that do not require a broker (connection-refused against an unused port).
//!
//! The AMQP client/codec inline unit tests (SendBuffer, ReceiveBuffer,
//! Confirms, frame and property-flags encode/decode) are defined in
//! src/adapter/amqp/ and run standalone, e.g. `zig test src/adapter/amqp/client.zig`.
const std = @import("std");
const stdx = @import("stdx");
const io = @import("io");
const adapter = @import("adapter");
const amqp = adapter.amqp;
const version_info = @import("version");

test "amqp: connection properties carry the injected product version (BUG-002)" {
    // The AMQP handshake advertises the product version; it must match the
    // build's single source of truth, never a hardcoded constant.
    const options = amqp.ConnectOptions{
        .host = try std.net.Address.parseIp("127.0.0.1", 5672),
        .user_name = "guest",
        .password = "guest",
        .vhost = "/",
    };
    try std.testing.expectEqualStrings(version_info.version, options.properties.version);
}

test "amqp: connect to a closed port fails cleanly" {
    // Bind an ephemeral listener, note the port, then close it so the port
    // is guaranteed closed before the client tries to connect.
    const address = std.net.Address.parseIp("127.0.0.1", 0) catch unreachable;
    var stream_server = address.listen(.{ .reuse_address = true }) catch unreachable;
    const port = stream_server.listen_address.getPort();
    stream_server.deinit();

    var client = try amqp.Client.init(std.testing.allocator, .{
        .message_count_max = 8,
        .message_body_size_max = 64 * 1024,
        .reply_timeout_ms = 1000,
    });
    defer client.deinit(std.testing.allocator);

    const options = amqp.ConnectOptions{
        .host = try std.net.Address.parseIp("127.0.0.1", port),
        .user_name = "guest",
        .password = "guest",
        .vhost = "/",
    };
    try std.testing.expectError(error.ConnectionRefused, client.connect(options));
}

test "amqp: to_case kebab maps underscores used in headers" {
    // Header names in the AMQP table use kebab-case; assert the stdx helper
    // agrees with the wire names the codec expects. `to_case` yields a
    // comptime-only slice, so concatenating at comptime materializes it as
    // static data (the production pattern).
    const kebab = comptime "x-" ++ stdx.to_case("message_ttl", .@"kebab-case");
    try std.testing.expectEqualStrings("x-message-ttl", kebab);
}

test "amqp: publisher routing keys are kebab-cased per message type" {
    const publisher = adapter.amqp_publisher;
    try std.testing.expectEqualStrings("result.signal-package", publisher.routingKey(.signal_package));
    try std.testing.expectEqualStrings("result.validation-result", publisher.routingKey(.validation_result));
    try std.testing.expectEqualStrings("result.fingerprint-result", publisher.routingKey(.fingerprint_result));
    try std.testing.expectEqualStrings("result.risk-result", publisher.routingKey(.risk_result));
    try std.testing.expectEqualStrings("result.similarity-result", publisher.routingKey(.similarity_result));
    try std.testing.expectEqualStrings("result.entropy-result", publisher.routingKey(.entropy_result));
    try std.testing.expectEqualStrings("result.diagnostics", publisher.routingKey(.diagnostics));
    try std.testing.expectEqualStrings("result.fingerprint-computed", publisher.routingKey(.fingerprint_computed));
    try std.testing.expectEqualStrings("result.collection-event", publisher.routingKey(.collection_event));
}

test "amqp: publisher header names match the routing key message type" {
    const publisher = adapter.amqp_publisher;
    try std.testing.expectEqualStrings("fingerprint-result", publisher.messageTypeName(.fingerprint_result));
    try std.testing.expectEqualStrings("signal-package", publisher.messageTypeName(.signal_package));
    try std.testing.expectEqualStrings("collection-event", publisher.messageTypeName(.collection_event));
}

test "amqp: publish_reply rejects frames larger than message_size_max" {
    // No broker needed: the size guard must reject before any I/O.
    var client = try amqp.Client.init(std.testing.allocator, .{
        .message_count_max = 1,
        .message_body_size_max = 4096,
        .reply_timeout_ms = 1000,
    });
    defer client.deinit(std.testing.allocator);
    var publisher = adapter.amqp_publisher.Publisher{
        .client = client,
        .message_size_max = 64,
    };

    var frame_buf: [io.frame.header_size + 128]u8 = undefined;
    const frame = try adapter.buildFrame(.fingerprint_result, .binary, &[_]u8{0} ** 128, &frame_buf);
    try std.testing.expectError(error.BodyTooLarge, publisher.publish_reply(frame));
}

test "amqp: push consumer e2e (requires live broker)" {
    // Skip gracefully if no broker is reachable.
    var client = try amqp.Client.init(std.testing.allocator, .{
        .message_count_max = 1,
        .message_body_size_max = io.frame.header_size + (1 << 16),
        .reply_timeout_ms = 2000,
    });
    defer client.deinit(std.testing.allocator);

    const address = std.net.Address.parseIp("127.0.0.1", 5672) catch unreachable;
    client.connect(.{
        .host = address,
        .user_name = "guest",
        .password = "guest",
        .vhost = "/",
    }) catch return; // skip — broker not reachable

    // Declare exchange.
    try client.exchange_declare(.{
        .exchange = adapter.amqp_publisher.exchange_name,
        .type = "direct",
        .passive = false,
        .durable = true,
        .auto_delete = false,
        .internal = false,
    });

    // Declare a throwaway result queue with DLX args (mirrors real topology).
    const queue_name = try std.fmt.allocPrint(std.testing.allocator, "fpkg-consume-test-{x}", .{stdx.unique_u128()});
    defer std.testing.allocator.free(queue_name);
    try client.queue_declare(.{
        .queue = queue_name,
        .passive = false,
        .durable = false,
        .exclusive = true,
        .auto_delete = true,
        .arguments = .{},
    });
    try client.queue_bind(.{
        .queue = queue_name,
        .exchange = adapter.amqp_publisher.exchange_name,
        .routing_key = adapter.amqp_publisher.routingKey(.fingerprint_result),
        .no_wait = false,
    });

    // Set QoS and register consumer.
    try client.qos(.{ .prefetch_count = 1 });
    try client.consume(.{ .queue = queue_name, .no_ack = false });

    // Publish a test frame.
    var frame_buf: [io.frame.header_size + 16]u8 = undefined;
    const test_payload = &[_]u8{ 0, 0xdb, 0x29, 0xfc, 0x13, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A };
    const frame = try adapter.buildFrame(.fingerprint_result, .binary, test_payload, &frame_buf);

    const TestBody = struct {
        data: []const u8,
        fn vtableWrite(context: *const anyopaque, buffer: []u8) usize {
            const self: *const @This() = @ptrCast(@alignCast(context));
            @memcpy(buffer[0..self.data.len], self.data);
            return self.data.len;
        }
        fn body(self: *const @This()) amqp.Encoder.Body {
            return .{ .context = self, .vtable = &.{ .write = &vtableWrite } };
        }
    };
    const test_body = TestBody{ .data = frame };
    try client.publish(.{
        .exchange = adapter.amqp_publisher.exchange_name,
        .routing_key = adapter.amqp_publisher.routingKey(.fingerprint_result),
        .mandatory = false,
        .immediate = false,
        .properties = .{
            .content_type = "application/octet-stream",
            .delivery_mode = .persistent,
        },
        .body = test_body.body(),
    });

    // Receive via push consumer.
    const delivery = try client.consume_next();
    try std.testing.expectEqualStrings(adapter.amqp_publisher.routingKey(.fingerprint_result), delivery.routing_key);
    try std.testing.expectEqualStrings(adapter.amqp_publisher.exchange_name, delivery.exchange);
    try std.testing.expect(!delivery.redelivered);

    const body = try client.consume_body();
    try std.testing.expectEqual(frame.len, body.len);
    try std.testing.expectEqualSlices(u8, frame, body);

    // Ack the delivery.
    try client.consumer_ack(delivery.delivery_tag, false);
}

// story: e13s01 (BUG-018) — broker-push simulation over a socketpair.
// The peer end plays the broker: frames are pre-written, then the
// client's public API (consume/publish/consume_next) consumes them.
// No listener or broker is needed, so these run headlessly in CI.
fn encodeDeliverFrame(enc: *amqp.Encoder, delivery_tag: u64, routing_key: []const u8) void {
    enc.begin_frame(.{ .type = .method, .channel = .current });
    enc.write_method_header(.{ .class = 60, .method = 60 });
    enc.write_short_string("ctag-1");
    enc.write_int(u64, delivery_tag);
    enc.write_int(u8, 0); // redelivered bit 0 clear
    enc.write_short_string("fpkg.test");
    enc.write_short_string(routing_key);
    enc.finish_frame(.method);
}

fn encodeDeliverContent(enc: *amqp.Encoder, body: []const u8) void {
    const properties: amqp.Encoder.BasicProperties = .{
        .content_type = "application/octet-stream",
        .delivery_mode = .persistent,
    };
    enc.begin_frame(.{ .type = .header, .channel = .current });
    enc.begin_header(.{ .class = 60, .weight = 0 });
    properties.encode(enc);
    enc.finish_frame(.header);
    if (body.len > 0) {
        enc.begin_frame(.{ .type = .body, .channel = .current });
        enc.write_bytes(body);
        enc.finish_header(body.len);
        enc.finish_frame(.body);
    } else {
        enc.finish_header(0);
    }
}

fn encodeConsumeOkFrame(enc: *amqp.Encoder) void {
    enc.begin_frame(.{ .type = .method, .channel = .current });
    enc.write_method_header(.{ .class = 60, .method = 21 });
    enc.write_short_string("ctag-1");
    enc.finish_frame(.method);
}

fn encodeAckFrame(enc: *amqp.Encoder, delivery_tag: u64) void {
    enc.begin_frame(.{ .type = .method, .channel = .current });
    enc.write_method_header(.{ .class = 60, .method = 80 });
    enc.write_int(u64, delivery_tag);
    enc.write_int(u8, 0); // multiple = false
    enc.finish_frame(.method);
}

fn encodeBrokerFrames(buf: []u8, build: *const fn (*amqp.Encoder) void) usize {
    var enc = amqp.Encoder.init(buf);
    build(&enc);
    return enc.index;
}

const BrokerPeer = struct {
    client_fd: std.posix.socket_t,
    peer_fd: std.posix.socket_t,

    fn init() !BrokerPeer {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        // Loopback TCP pair instead of socketpair: std.c.socketpair is an
        // extern "c" dependency that forces libc linkage on Linux, where
        // the build deliberately stays libc-free (Darwin-only libc link).
        const address = std.net.Address.parseIp("127.0.0.1", 0) catch unreachable;
        var server = try address.listen(.{ .reuse_address = true });
        defer server.deinit();
        const port = server.listen_address.getPort();
        const client_stream = try std.net.tcpConnectToHost(
            std.testing.allocator,
            "127.0.0.1",
            port,
        );
        const accepted = try server.accept();
        // Bound every client read so a broken frame sequence fails the
        // test with AMQPReplyTimeout instead of hanging the suite.
        const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
        _ = std.posix.setsockopt(
            client_stream.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&tv),
        ) catch {};
        return .{ .client_fd = client_stream.handle, .peer_fd = accepted.stream.handle };
    }

    fn stream(self: BrokerPeer) std.net.Stream {
        return .{ .handle = self.client_fd };
    }

    fn write(self: BrokerPeer, bytes: []const u8) !void {
        const peer: std.net.Stream = .{ .handle = self.peer_fd };
        try peer.writeAll(bytes);
    }

    fn deinit(self: BrokerPeer) void {
        std.posix.close(self.peer_fd);
    }
};

fn newLoopbackClient(broker: BrokerPeer) !amqp.Client {
    var client = try amqp.Client.init(std.testing.allocator, .{
        .message_count_max = 1,
        .message_body_size_max = 4096,
        .reply_timeout_ms = 2000,
    });
    client.stream = broker.stream();
    return client;
}

test "amqp: basic.deliver during publish-confirm is stashed (BUG-018)" {
    // story: e13s01 — broker routes the just-published message and
    // pushes basic.deliver on the same channel before the confirm.
    const broker = try BrokerPeer.init();
    defer broker.deinit();
    var client = try newLoopbackClient(broker);
    defer client.deinit(std.testing.allocator);

    const buf = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(buf);

    // Register the consumer, then simulate the broker pushing the
    // delivery ahead of the publisher-confirm ack for our publish.
    try broker.write(buf[0..encodeBrokerFrames(buf, &encodeConsumeOkFrame)]);
    try client.consume(.{ .queue = "q", .consumer_tag = "ctag-1", .no_ack = false });

    const Frames = struct {
        fn build(enc: *amqp.Encoder) void {
            encodeDeliverFrame(enc, 42, "result.test");
            encodeDeliverContent(enc, "early-deliver-body");
            encodeAckFrame(enc, 1);
        }
    };
    try broker.write(buf[0..encodeBrokerFrames(buf, &Frames.build)]);
    try client.publish(.{
        .exchange = "fpkg.test",
        .routing_key = "result.test",
        .mandatory = false,
        .immediate = false,
        .properties = .{},
        .body = null,
    });

    const delivery = try client.consume_next();
    try std.testing.expectEqualStrings("ctag-1", delivery.consumer_tag);
    try std.testing.expectEqual(@as(u64, 42), delivery.delivery_tag);
    try std.testing.expect(!delivery.redelivered);
    try std.testing.expectEqualStrings("fpkg.test", delivery.exchange);
    try std.testing.expectEqualStrings("result.test", delivery.routing_key);
    try std.testing.expectEqualStrings(
        "application/octet-stream",
        delivery.properties.content_type.?,
    );
    try std.testing.expectEqualSlices(u8, "early-deliver-body", try client.consume_body());
    try client.consumer_ack(delivery.delivery_tag, false);
}

test "amqp: basic.deliver coalesced with consume-ok is stashed (BUG-018)" {
    // story: e13s01 — consume-ok and the first delivery arrive in one
    // read chunk; consume_next is not armed when deliver is decoded.
    const broker = try BrokerPeer.init();
    defer broker.deinit();
    var client = try newLoopbackClient(broker);
    defer client.deinit(std.testing.allocator);

    const buf = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(buf);
    const Frames = struct {
        fn build(enc: *amqp.Encoder) void {
            encodeConsumeOkFrame(enc);
            encodeDeliverFrame(enc, 43, "result.coalesced");
            encodeDeliverContent(enc, "coalesced-body");
        }
    };
    try broker.write(buf[0..encodeBrokerFrames(buf, &Frames.build)]);
    try client.consume(.{ .queue = "q", .consumer_tag = "ctag-1", .no_ack = false });

    const delivery = try client.consume_next();
    try std.testing.expectEqual(@as(u64, 43), delivery.delivery_tag);
    try std.testing.expectEqualStrings("result.coalesced", delivery.routing_key);
    try std.testing.expectEqualSlices(u8, "coalesced-body", try client.consume_body());
}

test "amqp: basic.ack interleaved inside a delivery is stashed (BUG-018)" {
    // story: e13s01 — ack lands between deliver and its content frames
    // during the publish-confirm wait.
    const broker = try BrokerPeer.init();
    defer broker.deinit();
    var client = try newLoopbackClient(broker);
    defer client.deinit(std.testing.allocator);

    const buf = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(buf);
    try broker.write(buf[0..encodeBrokerFrames(buf, &encodeConsumeOkFrame)]);
    try client.consume(.{ .queue = "q", .consumer_tag = "ctag-1", .no_ack = false });

    const Frames = struct {
        fn build(enc: *amqp.Encoder) void {
            encodeDeliverFrame(enc, 44, "result.interleaved");
            encodeAckFrame(enc, 1);
            encodeDeliverContent(enc, "interleaved-body");
        }
    };
    try broker.write(buf[0..encodeBrokerFrames(buf, &Frames.build)]);
    try client.publish(.{
        .exchange = "fpkg.test",
        .routing_key = "result.interleaved",
        .mandatory = false,
        .immediate = false,
        .properties = .{},
        .body = null,
    });

    const delivery = try client.consume_next();
    try std.testing.expectEqual(@as(u64, 44), delivery.delivery_tag);
    try std.testing.expectEqualSlices(u8, "interleaved-body", try client.consume_body());
}

test "amqp: zero-body basic.deliver during publish-confirm is stashed (BUG-018)" {
    // story: e13s01 — header announces body_size 0; no body frame follows.
    const broker = try BrokerPeer.init();
    defer broker.deinit();
    var client = try newLoopbackClient(broker);
    defer client.deinit(std.testing.allocator);

    const buf = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(buf);
    try broker.write(buf[0..encodeBrokerFrames(buf, &encodeConsumeOkFrame)]);
    try client.consume(.{ .queue = "q", .consumer_tag = "ctag-1", .no_ack = false });

    const Frames = struct {
        fn build(enc: *amqp.Encoder) void {
            encodeDeliverFrame(enc, 45, "result.empty");
            encodeDeliverContent(enc, "");
            encodeAckFrame(enc, 1);
        }
    };
    try broker.write(buf[0..encodeBrokerFrames(buf, &Frames.build)]);
    try client.publish(.{
        .exchange = "fpkg.test",
        .routing_key = "result.empty",
        .mandatory = false,
        .immediate = false,
        .properties = .{},
        .body = null,
    });

    const delivery = try client.consume_next();
    try std.testing.expectEqual(@as(u64, 45), delivery.delivery_tag);
    try std.testing.expectEqual(@as(usize, 0), (try client.consume_body()).len);
}
