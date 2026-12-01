//! Native demo: open the first ACR122, print versions, poll for a tag.
//! Build: zig build run  (or: zig build -Dtarget=native)

const std = @import("std");
const core = @import("protocol.zig");
const native = @import("libusb.zig");

const Timespec = extern struct { tv_sec: i64, tv_nsec: i64 };
extern fn nanosleep(req: *const Timespec, rem: ?*Timespec) i32;

fn sleepMs(ms: u64) void {
    const ts = Timespec{
        .tv_sec = @intCast(ms / 1000),
        .tv_nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = nanosleep(&ts, null);
}

fn hex(prefix: []const u8, bytes: []const u8) void {
    const digits = "0123456789abcdef";
    var buf: [512]u8 = undefined;
    const n = @min(bytes.len, buf.len / 2);
    for (bytes[0..n], 0..) |b, i| {
        buf[i * 2] = digits[b >> 4];
        buf[i * 2 + 1] = digits[b & 0xf];
    }
    std.debug.print("{s} {s}\n", .{ prefix, buf[0 .. n * 2] });
}

pub fn main() !void {
    var usb = native.NativeUsb.open() catch |e| {
        std.debug.print("no ACR122 found ({s})\n", .{@errorName(e)});
        return;
    };
    defer usb.close();

    var dev = core.Device.init(usb.usb());
    try dev.setup();

    var out: [core.max_frame]u8 = undefined;
    hex("PN532 firmware:", try dev.firmwareVersion(&out));

    var tries: usize = 5;
    while (tries > 0) : (tries -= 1) {
        const target: ?core.Target = blk: {
            const resp = dev.poll(&out) catch |e| {
                if (e == error.Status or e == error.Timeout) break :blk null;
                return e;
            };
            break :blk core.parseTarget(resp) catch |e| {
                std.debug.print("unparsed poll reply ({s}):", .{@errorName(e)});
                for (resp) |b| std.debug.print(" {x:0>2}", .{b});
                std.debug.print("\n", .{});
                break :blk null;
            };
        };
        if (target) |t| {
            hex("UID:", t.uid);
            try dev.release();
            return;
        }
        std.debug.print("no tag, retrying\n", .{});
        sleepMs(400);
    }
    std.debug.print("no tag detected\n", .{});
}
