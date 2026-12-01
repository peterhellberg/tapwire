//! Native HTTP bridge for browsers that cannot use WebUSB.
//!
//! Chrome classifies CCID smart-card readers as a "protected class" and blocks
//! WebUSB access to them; Firefox has no WebUSB at all. This executable owns
//! the reader through libusb and exposes one CCID write/read exchange per HTTP
//! request on loopback. The browser keeps the protocol engine in WASM and only
//! replaces its USB transport (see web/tapwire.js: ProxyTransport).
//!
//!   GET  /health    -> plain-text status
//!   OPTIONS /...    -> CORS preflight
//!   POST /exchange  -> body: one CCID frame, response: the CCID reply
//!
//! Run `zig build run-proxy`, or `zig build run-proxy -- --fake` to use the
//! software reader without hardware.

const std = @import("std");
const core = @import("protocol.zig");
const native = @import("libusb.zig");
const Fake = @import("fake.zig").Fake;

const http = std.http;
const net = std.Io.net;

pub const default_port: u16 = 8765;
pub const exchange_path = "/exchange";
pub const health_path = "/health";

const io_timeout_ms: u32 = 1000;
const head_buffer_size = 8192;
const body_buffer_size = 256;

/// Only pages served from localhost may use the bridge. Anything else trying
/// to read an NFC tag through the user's browser gets a 403.
pub fn allowedOrigin(value: []const u8) bool {
    const prefixes = [_][]const u8{
        "http://localhost", "https://localhost",
        "http://127.0.0.1", "https://127.0.0.1",
        "http://[::1]",     "https://[::1]",
    };
    for (prefixes) |prefix| {
        if (!std.mem.startsWith(u8, value, prefix)) continue;
        const rest = value[prefix.len..];
        if (rest.len == 0 or rest[0] == ':' or rest[0] == '/') return true;
    }

    return false;
}

fn findHeader(request: *const http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }

    return null;
}

fn withCors(origin: ?[]const u8, storage: *[3]http.Header) []const http.Header {
    var n: usize = 0;

    storage[n] = .{ .name = "access-control-allow-origin", .value = origin orelse "*" };
    n += 1;
    storage[n] = .{ .name = "access-control-allow-methods", .value = "GET, POST, OPTIONS" };
    n += 1;
    storage[n] = .{ .name = "access-control-allow-headers", .value = "content-type" };
    n += 1;
    return storage[0..n];
}

fn readBody(request: *http.Server.Request, out: []u8) ?[]const u8 {
    const len64 = request.head.content_length orelse return null;

    if (len64 == 0 or len64 > out.len) return null;
    const len: usize = @intCast(len64);
    var transfer: [body_buffer_size]u8 = undefined;
    const body = request.readerExpectNone(&transfer);
    var vec = [_][]u8{out[0..len]};
    body.readVecAll(&vec) catch return null;

    return out[0..len];
}

fn serveConnection(io: std.Io, stream: net.Stream, usb: core.Usb) !void {
    var recv_buf: [head_buffer_size]u8 = undefined;
    var send_buf: [head_buffer_size]u8 = undefined;
    var reader = stream.reader(io, &recv_buf);
    var writer = stream.writer(io, &send_buf);
    var server: http.Server = .init(&reader.interface, &writer.interface);

    while (true) {
        var request = server.receiveHead() catch |e| switch (e) {
            error.HttpConnectionClosing => return,
            else => return e,
        };

        const origin = findHeader(&request, "origin");
        var cors_storage: [3]http.Header = undefined;
        const cors = withCors(origin, &cors_storage);

        if (origin) |o| {
            if (!allowedOrigin(o)) {
                try request.respond("forbidden: not a localhost origin\n", .{ .status = .forbidden });
                return;
            }
        }

        if (std.mem.eql(u8, request.head.target, health_path)) {
            try request.respond("tapwire-proxy ok\n", .{ .extra_headers = cors });
            continue;
        }

        if (!std.mem.eql(u8, request.head.target, exchange_path)) {
            try request.respond("not found\n", .{ .status = .not_found, .extra_headers = cors });
            continue;
        }

        if (request.head.method == .OPTIONS) {
            try request.respond("", .{ .status = .no_content, .extra_headers = cors });
            continue;
        }

        if (request.head.method != .POST) {
            try request.respond("POST required\n", .{ .status = .method_not_allowed, .extra_headers = cors });
            continue;
        }

        var cmd: [core.max_frame]u8 = undefined;
        const maybe_frame = readBody(&request, &cmd);

        if (maybe_frame == null) {
            try request.respond("bad request body\n", .{ .status = .bad_request, .extra_headers = cors });
            continue;
        }
        const frame = maybe_frame.?;

        if (!core.validCcidCommand(frame)) {
            try request.respond("invalid CCID command\n", .{ .status = .bad_request, .extra_headers = cors });
            continue;
        }

        var reply_buf: [core.max_frame]u8 = undefined;
        const reply = core.exchangeCcid(usb, frame, &reply_buf, io_timeout_ms) catch |e| {
            std.debug.print("tapwire-proxy: CCID exchange failed ({s})\n", .{@errorName(e)});
            try request.respond("reader I/O failed\n", .{
                .status = .internal_server_error,
                .extra_headers = cors,
            });
            continue;
        };

        try request.respond(reply, .{ .extra_headers = cors });
    }
}

fn usage() void {
    std.debug.print(
        \\Usage: tapwire-proxy [--fake] [--port N]
        \\
        \\  --fake       use the software ACR122U instead of real hardware
        \\  --port N     listen on 127.0.0.1:N (default: 8765; 0 picks a free port)
        \\  --help       show this help
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    var port: u16 = default_port;
    var fake = false;

    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();

    _ = args.next(); // argv0
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--fake")) {
            fake = true;
        } else if (std.mem.eql(u8, arg, "--port")) {
            const value = args.next() orelse {
                usage();
                return error.BadArgument;
            };

            port = std.fmt.parseInt(u16, value, 10) catch {
                usage();
                return error.BadArgument;
            };
        } else if (std.mem.eql(u8, arg, "--help")) {
            usage();
            return;
        } else {
            std.debug.print("tapwire-proxy: unknown option: {s}\n", .{arg});
            usage();
            return error.BadArgument;
        }
    }

    var real: native.NativeUsb = undefined;
    var fake_reader: Fake = .{};
    var usb: core.Usb = undefined;

    if (fake) {
        usb = fake_reader.usb();
        std.debug.print("tapwire-proxy: using software reader (no hardware)\n", .{});
    } else {
        real = native.NativeUsb.open() catch |e| {
            native.reportOpenError("tapwire-proxy: ", e);
            return;
        };
        defer real.close();

        usb = real.usb();
    }

    var address = try net.IpAddress.parse("127.0.0.1", port);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    std.debug.print("tapwire-proxy: listening on http://{f}{s}\n", .{ server.socket.address, exchange_path });

    while (true) {
        var stream = server.accept(io) catch |e| {
            std.debug.print("tapwire-proxy: accept failed ({s})\n", .{@errorName(e)});
            return;
        };
        serveConnection(io, stream, usb) catch |e| {
            std.debug.print("tapwire-proxy: connection closed ({s})\n", .{@errorName(e)});
        };
        stream.close(io);
    }
}

test "allowedOrigin accepts only browser origins on loopback" {
    try std.testing.expect(allowedOrigin("http://localhost:8000"));
    try std.testing.expect(allowedOrigin("http://127.0.0.1:8000"));
    try std.testing.expect(allowedOrigin("https://localhost"));
    try std.testing.expect(!allowedOrigin("http://localhost.evil.example"));
    try std.testing.expect(!allowedOrigin("https://evil.example"));
    try std.testing.expect(!allowedOrigin("http://127.0.0.1.evil.example"));
}

test "validCcidCommand checks the header length" {
    const frame = [_]u8{ 0x6f, 5, 0, 0, 0, 0, 1, 0, 0, 0, 0xff, 0, 0, 0, 0 };
    try std.testing.expect(core.validCcidCommand(&frame));
    try std.testing.expect(!core.validCcidCommand(frame[0..14]));
    var bad = frame;

    bad[1] = 6;
    try std.testing.expect(!core.validCcidCommand(&bad));
}

test "exchangeCcid reassembles a split CCID reply" {
    const FakeUsb = struct {
        writes: usize = 0,
        chunks: [2][]const u8 = .{ &.{ 0x80, 6, 0, 0, 0, 0, 1, 0, 0x81, 0 }, &.{ 0xd5, 0x03, 1, 2, 0x90, 0 } },
        next: usize = 0,

        fn writeFn(ctx: *anyopaque, _: []const u8, _: u32) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));

            self.writes += 1;
            return 15;
        }

        fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const chunk = self.chunks[self.next];

            self.next += 1;
            @memcpy(buf[0..chunk.len], chunk);
            return chunk.len;
        }

        fn usb(self: *@This()) core.Usb {
            return .{ .ctx = self, .writeFn = writeFn, .readFn = readFn };
        }
    };

    var fake = FakeUsb{};
    var buf: [core.max_frame]u8 = undefined;
    const cmd = [_]u8{ 0x6f, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0xff };
    const reply = try core.exchangeCcid(fake.usb(), &cmd, &buf, 100);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 6, 0, 0, 0, 0, 1, 0, 0x81, 0, 0xd5, 0x03, 1, 2, 0x90, 0 }, reply);
}
