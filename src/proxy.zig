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
//! Run `zig build proxy`, or `zig build proxy -- --fake` to use
//! the software reader without hardware.

const std = @import("std");

const protocol = @import("protocol.zig");
const fake = @import("fake.zig");
const term = @import("term.zig");
const libusb = @import("libusb.zig");

const http = std.http;
const net = std.Io.net;

pub const default_port: u16 = 8765;
pub const exchange_path = "/exchange";
pub const health_path = "/health";

const io_timeout_ms: u32 = 1000;
const head_buffer_size = 8192;
const body_buffer_size = 256;

/// Accept only serialized HTTP(S) origins with an exact loopback hostname.
///
/// Accepted examples:
///   http://localhost
///   http://localhost:8000
///   https://127.0.0.1:8765
///   http://[::1]:8000
///
/// Paths, queries, fragments, credentials, malformed ports, and
/// lookalike hostnames are rejected.
pub fn allowedOrigin(value: []const u8) bool {
    const schemes = [_][]const u8{
        "http://",
        "https://",
    };

    var authority: ?[]const u8 = null;

    for (schemes) |scheme| {
        if (std.mem.startsWith(u8, value, scheme)) {
            authority = value[scheme.len..];

            break;
        }
    }

    const rest = authority orelse return false;

    if (rest.len == 0) return false;

    const hosts = [_][]const u8{
        "localhost",
        "127.0.0.1",
        "[::1]",
    };

    for (hosts) |host| {
        if (!std.mem.startsWith(u8, rest, host)) continue;

        const suffix = rest[host.len..];

        // An origin cannot contain a path, query, or fragment.
        if (suffix.len == 0) return true;

        // Only a valid decimal port may follow the hostname.
        if (suffix[0] != ':') continue;

        const port_text = suffix[1..];

        if (port_text.len == 0) continue;

        // parseInt rejects anything but digits, so a path cannot follow.
        const port = std.fmt.parseInt(u16, port_text, 10) catch continue;

        if (port == 0) continue;

        return true;
    }

    return false;
}

fn findHeader(
    request: *const http.Server.Request,
    name: []const u8,
) ?[]const u8 {
    var it = request.iterateHeaders();

    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) {
            return header.value;
        }
    }

    return null;
}

fn withCors(
    origin: ?[]const u8,
    storage: *[4]http.Header,
) []const http.Header {
    storage[0] = .{
        .name = "access-control-allow-origin",
        .value = origin orelse "*",
    };

    storage[1] = .{
        .name = "access-control-allow-methods",
        .value = "GET, POST, OPTIONS",
    };

    storage[2] = .{
        .name = "access-control-allow-headers",
        .value = "content-type",
    };

    storage[3] = .{
        .name = "vary",
        .value = "Origin",
    };

    return storage[0..4];
}

/// Reads a Content-Length-delimited request body.
///
/// Returns null for missing, empty, oversized, or otherwise invalid bodies.
/// The body may then be partly unread, which is fine because every
/// connection is closed after one response.
fn readBody(
    request: *http.Server.Request,
    out: []u8,
) ?[]const u8 {
    const len64 = request.head.content_length orelse return null;

    if (len64 == 0 or len64 > out.len) return null;

    const len: usize = @intCast(len64);

    var transfer: [body_buffer_size]u8 = undefined;

    const body = request.readerExpectNone(&transfer);

    var vec = [_][]u8{
        out[0..len],
    };

    body.readVecAll(&vec) catch return null;

    return out[0..len];
}

/// Send one response and tell the client the connection is done.
fn respond(
    request: *http.Server.Request,
    body: []const u8,
    status: http.Status,
    cors: []const http.Header,
) !void {
    try request.respond(body, .{
        .status = status,
        .extra_headers = cors,
        .keep_alive = false,
    });
}

/// Serve exactly one request per connection.
///
/// The proxy is single-threaded, so a kept-alive connection would block
/// every other client (another tab, or a fresh pooled connection from the
/// same one) until the idle client closed it. Closing after each response
/// costs one loopback handshake per exchange and also guarantees that an
/// unread request body can never desynchronize the stream.
fn serveConnection(
    io: std.Io,
    stream: net.Stream,
    usb: protocol.Usb,
) !void {
    var recv_buf: [head_buffer_size]u8 = undefined;
    var send_buf: [head_buffer_size]u8 = undefined;

    var reader = stream.reader(io, &recv_buf);
    var writer = stream.writer(io, &send_buf);

    var server: http.Server = .init(&reader.interface, &writer.interface);

    var request = server.receiveHead() catch |e| switch (e) {
        error.HttpConnectionClosing => return,
        else => return e,
    };

    const origin = findHeader(&request, "origin");

    var cors_storage: [4]http.Header = undefined;

    const cors = withCors(origin, &cors_storage);

    // Reject non-loopback browser origins (no CORS headers on purpose).
    if (origin) |o| {
        if (!allowedOrigin(o)) {
            return respond(&request, "forbidden: not a localhost origin\n", .forbidden, &.{});
        }
    }

    if (std.mem.eql(u8, request.head.target, health_path)) {
        if (request.head.method != .GET) {
            return respond(&request, "GET required\n", .method_not_allowed, cors);
        }

        return respond(&request, "tapwire-proxy ok\n", .ok, cors);
    }

    if (!std.mem.eql(u8, request.head.target, exchange_path)) {
        return respond(&request, "not found\n", .not_found, cors);
    }

    // CORS preflight.
    if (request.head.method == .OPTIONS) {
        return respond(&request, "", .no_content, cors);
    }

    if (request.head.method != .POST) {
        return respond(&request, "POST required\n", .method_not_allowed, cors);
    }

    // Read and validate one CCID command before touching USB.
    var cmd: [protocol.max_frame]u8 = undefined;

    const frame = readBody(&request, &cmd) orelse {
        return respond(&request, "bad request body\n", .bad_request, cors);
    };

    if (!protocol.validCcidCommand(frame)) {
        return respond(&request, "invalid CCID command\n", .bad_request, cors);
    }

    var reply_buf: [protocol.max_frame]u8 = undefined;

    const reply = protocol.exchangeCcid(usb, frame, &reply_buf, io_timeout_ms) catch |e| {
        term.print(.err, "tapwire-proxy: CCID exchange failed ({s})", .{@errorName(e)});

        return respond(&request, "reader I/O failed\n", .internal_server_error, cors);
    };

    return respond(&request, reply, .ok, cors);
}

fn usage() void {
    std.debug.print(
        \\Usage: tapwire-proxy [--fake | --demo] [--port N]
        \\
        \\  --fake       use the software ACR122U instead of real hardware
        \\  --demo       software ACR122U whose tags come and go on a 13 s loop
        \\  --port N     listen on 127.0.0.1:N (default: 8765; 0 picks a free port)
        \\  --help       show this help
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;

    term.init(io, init.environ_map);

    var port: u16 = default_port;

    var isFake = false;
    var isDemo = false;

    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();

    _ = args.next(); // argv0

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--fake")) {
            isFake = true;
        } else if (std.mem.eql(u8, arg, "--demo")) {
            // Only the software reader can run the demo, so imply it.
            isFake = true;
            isDemo = true;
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
            term.print(.err, "tapwire-proxy: unknown option: {s}", .{arg});

            usage();

            return error.BadArgument;
        }
    }

    var real: libusb.Native = .{};
    // Must live at function scope: a defer inside the else-branch below
    // would close the device as soon as the branch ends, leaving a null
    // handle so every USB write fails with error.Io.
    defer real.close();

    var fake_reader: fake.Reader = .{};
    var usb: protocol.Usb = undefined;

    if (isFake) {
        if (isDemo) fake_reader.demo = .init(io);

        fake_reader.log_feedback = true;
        usb = fake_reader.usb();

        term.print(
            .muted,
            "tapwire-proxy: using software reader (no hardware){s}",
            .{if (isDemo) ", demo cycle" else ""},
        );
    } else {
        real = libusb.Native.open() catch |e| {
            libusb.reportOpenError("tapwire-proxy: ", e);

            return;
        };

        usb = real.usb();
    }

    var address = try net.IpAddress.parse("127.0.0.1", port);

    var server = try address.listen(
        io,
        .{
            .reuse_address = true,
        },
    );

    defer server.deinit(io);

    std.debug.print(
        "tapwire-proxy: listening on http://{f}{s}\n",
        .{
            server.socket.address,
            exchange_path,
        },
    );

    while (true) {
        var stream = server.accept(io) catch |e| {
            term.print(.err, "tapwire-proxy: accept failed ({s})", .{@errorName(e)});

            // An accept error is currently treated as fatal.
            return;
        };

        serveConnection(io, stream, usb) catch |e| {
            term.print(.err, "tapwire-proxy: connection closed ({s})", .{@errorName(e)});
        };

        stream.close(io);
    }
}

// -----------------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------------

test "allowedOrigin accepts localhost origins" {
    try std.testing.expect(
        allowedOrigin("http://localhost"),
    );

    try std.testing.expect(
        allowedOrigin("http://localhost:8000"),
    );

    try std.testing.expect(
        allowedOrigin("https://localhost"),
    );

    try std.testing.expect(
        allowedOrigin("https://localhost:443"),
    );

    try std.testing.expect(
        allowedOrigin("http://127.0.0.1:8000"),
    );

    try std.testing.expect(
        allowedOrigin("https://127.0.0.1"),
    );

    try std.testing.expect(
        allowedOrigin("http://[::1]:8000"),
    );
}

test "allowedOrigin rejects non-loopback and malformed origins" {
    try std.testing.expect(
        !allowedOrigin("http://localhost.evil.example"),
    );

    try std.testing.expect(
        !allowedOrigin("https://evil.example"),
    );

    try std.testing.expect(
        !allowedOrigin("http://127.0.0.1.evil.example"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost:"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost:abc"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost:99999"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost:0"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost/path"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost?query"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost#fragment"),
    );

    try std.testing.expect(
        !allowedOrigin("http://localhost@evil.example"),
    );

    try std.testing.expect(
        !allowedOrigin("ftp://localhost"),
    );
}

test "validCcidCommand checks the header length" {
    const frame = [_]u8{
        0x6f, 5, 0, 0, 0, 0, 1, 0, 0, 0, 0xff, 0, 0, 0, 0,
    };

    try std.testing.expect(
        protocol.validCcidCommand(&frame),
    );

    try std.testing.expect(
        !protocol.validCcidCommand(frame[0..14]),
    );

    var bad = frame;

    bad[1] = 6;

    try std.testing.expect(
        !protocol.validCcidCommand(&bad),
    );
}

test "exchangeCcid reassembles a split CCID reply" {
    const FakeUsb = struct {
        writes: usize = 0,

        chunks: [2][]const u8 = .{
            &.{
                0x80, 6, 0, 0, 0, 0, 1, 0, 0x81, 0,
            },
            &.{
                0xd5, 0x03, 1, 2, 0x90, 0,
            },
        },

        next: usize = 0,

        fn writeFn(
            ctx: *anyopaque,
            data: []const u8,
            _: u32,
        ) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));

            self.writes += 1;

            return data.len;
        }

        fn readFn(
            ctx: *anyopaque,
            buf: []u8,
            _: u32,
        ) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));

            if (self.next >= self.chunks.len) {
                return error.UnexpectedRead;
            }

            const chunk = self.chunks[self.next];

            self.next += 1;

            if (chunk.len > buf.len) {
                return error.BufferTooSmall;
            }

            @memcpy(buf[0..chunk.len], chunk);

            return chunk.len;
        }

        fn usb(self: *@This()) protocol.Usb {
            return .{
                .ctx = self,
                .writeFn = writeFn,
                .readFn = readFn,
            };
        }
    };

    var fakeUSB = FakeUsb{};

    var buf: [protocol.max_frame]u8 = undefined;

    const cmd = [_]u8{
        0x6f, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0xff,
    };

    const reply = try protocol.exchangeCcid(
        fakeUSB.usb(),
        &cmd,
        &buf,
        100,
    );

    try std.testing.expectEqual(
        @as(usize, 1),
        fakeUSB.writes,
    );

    try std.testing.expectEqualSlices(
        u8,
        &.{
            0x80, 6, 0,    0,    0, 0, 1,    0,
            0x81, 0, 0xd5, 0x03, 1, 2, 0x90, 0,
        },
        reply,
    );
}
