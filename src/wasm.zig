//! WebAssembly ABI for the browser.
//!
//! Browser I/O is async, so the module never calls into JS. `tapwire_begin`
//! returns the CCID frame to send; JS exchanges it through the proxy and calls
//! `tapwire_feed` with the reply. Repeat until a result (>= 0) comes back.
//!
//! Return convention: -1 = error (see tapwire_last_error), <= -2 = need USB
//! I/O with `-ret - 2` bytes in `out`, >= 0 = result length in `out`.

const builtin = @import("builtin");
const std = @import("std");

const protocol = @import("protocol.zig");

const allocator = if (builtin.cpu.arch == .wasm32) std.heap.wasm_allocator else std.heap.page_allocator;

var engine: protocol.Engine = .{};

fn needIo(n: usize) i32 {
    return -@as(i32, @intCast(n)) - 2;
}

fn fail(e: protocol.Error) i32 {
    engine.last_error = e;

    return -1;
}

export fn tapwire_alloc(size: u32) ?[*]u8 {
    const bytes = allocator.alloc(u8, size) catch return null;

    return bytes.ptr;
}

export fn tapwire_free(ptr: ?[*]u8, size: u32) void {
    if (ptr) |p| allocator.free(p[0..size]);
}

export fn tapwire_begin(op: u32, data: [*]const u8, data_len: u32, out: [*]u8, cap: u32) i32 {
    if (op > @backingInt(protocol.Op.set_led)) return fail(error.BadArgument);

    const kind: protocol.Op = @fromBackingInt(@intCast(op));
    const n = engine.begin(kind, data[0..data_len], out[0..cap]) catch |e| return fail(e);

    return needIo(n);
}

export fn tapwire_feed(resp: [*]const u8, resp_len: u32, out: [*]u8, cap: u32) i32 {
    const result = engine.feed(resp[0..resp_len], out[0..cap]) catch |e| return fail(e);

    return switch (result) {
        .done => |n| @intCast(n),
        .need_io => |n| needIo(n),
    };
}

export fn tapwire_last_error() i32 {
    return engine.errorCode();
}

/// Extract the UID from an unwrapped InListPassiveTarget response.
export fn tapwire_parse_target(resp: [*]const u8, resp_len: u32, uid_out: [*]u8, cap: u32) i32 {
    const target = protocol.parseTarget(resp[0..resp_len]) catch |e| return fail(e);

    if (target.uid.len > cap) return fail(error.Overflow);

    @memcpy(uid_out[0..target.uid.len], target.uid);

    return @intCast(target.uid.len);
}

test "wasm ABI: full poll exchange" {
    var tx: [protocol.max_frame]u8 = undefined;
    var out: [protocol.max_frame]u8 = undefined;

    const code = tapwire_begin(@backingInt(protocol.Op.poll), &.{}, 0, &tx, tx.len);

    try std.testing.expect(code < -1);
    try std.testing.expectEqual(@as(usize, 19), @as(usize, @intCast(-code - 2)));

    var rbuf: [64]u8 = undefined;

    const reply = protocol.buildCcid(&rbuf, 0x80, &.{ 0xd5, 0x4b, 1, 1, 0x04, 0x00, 0x08, 4, 0xde, 0xad, 0xbe, 0xef, 0x90, 0x00 }, 0) catch unreachable;
    const done = tapwire_feed(reply.ptr, @intCast(reply.len), &out, @intCast(out.len));

    try std.testing.expect(done >= 0);

    const target = try protocol.parseTarget(out[0..@intCast(done)]);

    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, target.uid);
}
