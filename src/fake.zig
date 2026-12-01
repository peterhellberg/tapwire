//! Software ACR122U for CI: implements the CCID/APDU/PN532 protocol behind
//! the same `Usb` pipe used by the real libusb backend. No hardware needed.

const std = @import("std");

const protocol = @import("protocol.zig");
const term = @import("term.zig");

/// A tag the demo cycle can place on the fake reader.
pub const DemoTag = struct {
    uid: []const u8,
};

/// One step of the demo cycle: a tag (or none) for `ms` milliseconds.
const DemoStep = struct {
    ms: u32,
    tag: ?DemoTag,
};

/// Repeating script for `tapwire-proxy --fake --demo`. Covers every
/// auto-read transition: arrival, removal, a 4-byte UID, and a swap from one
/// tag straight to another without a gap.
const demo_script = [_]DemoStep{
    .{ .ms = 2000, .tag = null },
    .{ .ms = 3000, .tag = .{ .uid = &.{ 0x04, 0x5c, 0x7e, 0x22, 0x91, 0x6b, 0x80 } } },
    .{ .ms = 2000, .tag = null },
    .{ .ms = 3000, .tag = .{ .uid = &.{ 0xb3, 0x71, 0x0c, 0x5e } } },
    .{ .ms = 3000, .tag = .{ .uid = &.{ 0x04, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6 } } },
};

const demo_cycle_ms: u64 = blk: {
    var total: u64 = 0;

    for (demo_script) |step| total += step.ms;

    break :blk total;
};

/// The tag present `elapsed_ms` into the demo cycle, if any.
pub fn demoTagAt(elapsed_ms: u64) ?DemoTag {
    var t = elapsed_ms % demo_cycle_ms;

    for (demo_script) |step| {
        if (t < step.ms) return step.tag;

        t -= step.ms;
    }

    unreachable;
}

/// Clock for the demo cycle; time starts when the proxy starts.
pub const Demo = struct {
    io: std.Io,
    start: std.Io.Timestamp,

    pub fn init(io: std.Io) Demo {
        return .{ .io = io, .start = std.Io.Clock.awake.now(io) };
    }

    fn elapsedMs(self: Demo) u64 {
        const now = std.Io.Clock.awake.now(self.io);

        return @intCast(@max(0, self.start.durationTo(now).toMilliseconds()));
    }
};

pub const Reader = struct {
    uid: [7]u8 = .{ 0x04, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6 },
    uid_len: u8 = 7,
    has_target: bool = true,
    firmware: [4]u8 = .{ 0x32, 0x01, 0x06, 0x07 },
    reader_version: []const u8 = "ACR122U 2.04",
    chain_reader_version: bool = true, // answer 61xx, then GET RESPONSE
    packet_size: usize = 64,
    transceive_echo: bool = true,

    led: ?protocol.Led = null,
    powered_on: bool = false,
    released: bool = false,
    next_status: ?u16 = null, // one-shot APDU status injection
    mute_once: bool = false, // one-shot ICC_MUTE at the CCID layer
    demo: ?Demo = null, // when set, polls follow `demo_script` over time
    log_feedback: bool = false, // print tag changes and FLASH/BEEP/LED, standing in for the hardware
    log_prefix: []const u8 = "tapwire-proxy",
    log_tags: bool = true, // with log_feedback: also print tag changes (the CLI has its own)
    logged_uid: [7]u8 = undefined, // last tag state printed, to log changes only
    logged_uid_len: ?u8 = null, // null: nothing printed yet; 0: no tag
    log_lines: usize = 0, // lines printed so far, so callers can tell when the log moved on

    seq: u8 = 0,
    pending: [protocol.max_frame]u8 = undefined,
    pending_len: usize = 0,
    pending_off: usize = 0,

    pub fn usb(self: *Reader) protocol.Usb {
        return .{ .ctx = self, .writeFn = writeFn, .readFn = readFn };
    }

    fn reply(self: *Reader, payload: []const u8) void {
        const frame = protocol.buildCcid(&self.pending, 0x80, payload, self.seq) catch unreachable;

        self.pending_len = frame.len;
        self.pending_off = 0;
        // Real ACR122 firmware reports bError=0x81 on otherwise valid replies.
        self.pending[8] = 0x81;
    }

    fn status(self: *Reader, sw1: u8, sw2: u8) void {
        self.reply(&.{ sw1, sw2 });
    }

    fn replyMute(self: *Reader) void {
        const frame = protocol.buildCcid(&self.pending, 0x80, &.{}, self.seq) catch unreachable;

        self.pending_len = frame.len;
        self.pending_off = 0;
        self.pending[8] = 0xfe; // ICC_MUTE
    }

    fn replyData(self: *Reader, data: []const u8) void {
        var buf: [protocol.max_frame]u8 = undefined;

        @memcpy(buf[0..data.len], data);

        buf[data.len] = 0x90;
        buf[data.len + 1] = 0x00;

        self.reply(buf[0 .. data.len + 2]);
    }

    fn pn532Reply(self: *Reader, cmd: u8, params: []const u8) void {
        var buf: [protocol.max_frame]u8 = undefined;

        buf[0] = 0xd5;
        buf[1] = cmd +% 1;

        @memcpy(buf[2 .. 2 + params.len], params);

        buf[2 + params.len] = 0x90;
        buf[3 + params.len] = 0x00;

        self.reply(buf[0 .. 4 + params.len]);
    }

    fn setDemoTag(self: *Reader, tag: ?DemoTag) void {
        const t = tag orelse {
            self.has_target = false;

            return;
        };

        self.has_target = true;
        self.uid_len = @intCast(t.uid.len);

        @memcpy(self.uid[0..t.uid.len], t.uid);
    }

    fn handlePn532(self: *Reader, cmd: u8, params: []const u8) void {
        switch (cmd) {
            0x14 => self.pn532Reply(cmd, &.{0x01}), // SAMConfiguration
            0x02 => self.pn532Reply(cmd, &self.firmware),
            0x4a => { // InListPassiveTarget
                if (self.demo) |demo| self.setDemoTag(demoTagAt(demo.elapsedMs()));

                if (self.log_feedback and self.log_tags) self.logTagChange();

                if (!self.has_target) {
                    self.pn532Reply(cmd, &.{0});

                    return;
                }

                var buf: [32]u8 = undefined;

                buf[0] = 1; // NbTg
                buf[1] = 1; // Tg
                buf[2] = 0x04; // SENS_RES
                buf[3] = 0x00;
                buf[4] = 0x08; // SEL_RES
                buf[5] = self.uid_len;

                @memcpy(buf[6 .. 6 + self.uid_len], self.uid[0..self.uid_len]);
                self.pn532Reply(cmd, buf[0 .. 6 + self.uid_len]);
            },
            0x40 => { // InDataExchange: target number + data
                if (self.transceive_echo and params.len > 1) {
                    var buf: [protocol.max_frame]u8 = undefined;

                    buf[0] = 0x00; // status: OK

                    @memcpy(buf[1..params.len], params[1..]);
                    self.pn532Reply(cmd, buf[0..params.len]);
                } else {
                    self.pn532Reply(cmd, &.{0x00});
                }
            },
            0x46 => { // InRelease
                self.released = true;

                self.pn532Reply(cmd, &.{0x00});
            },
            0x32 => self.pn532Reply(cmd, &.{0x01}), // RFConfiguration
            else => self.status(0x63, 0x82), // PN532 application-level error
        }
    }

    fn handleApdu(self: *Reader, apdu: []const u8) void {
        if (apdu.len < 5 or apdu[0] != 0xff) {
            self.status(0x6e, 0x00);

            return;
        }

        if (self.next_status) |sw| {
            self.next_status = null;

            self.status(@truncate(sw >> 8), @truncate(sw));

            return;
        }

        const ins = apdu[1];
        const p1 = apdu[2];
        const data: []const u8 = if (apdu.len > 5) apdu[5 .. 5 + @min(apdu[4], apdu.len - 5)] else &.{};

        if (ins == 0xc0) { // GET RESPONSE
            self.replyData(self.reader_version);
        } else if (ins == 0x00 and p1 == 0x00) {
            if (data.len >= 2 and data[0] == 0xd4) {
                self.handlePn532(data[1], data[2..]);
            } else if (self.chain_reader_version and !(data.len == 1 and data[0] == 0)) {
                self.reply(&.{ 0x61, @intCast(self.reader_version.len) });
            } else {
                self.replyData(self.reader_version);
            }
        } else if (ins == 0x00 and p1 == 0x52) { // buzzer on card detection
            self.status(0x90, 0x00);
        } else if (ins == 0x00 and p1 == 0x51) { // PICC operating parameters
            self.status(0x90, 0x00);
        } else if (ins == 0x00 and p1 == 0x40) { // LED / buzzer: FF 00 40 P2 04
            if (data.len != 4) return self.status(0x6a, 0x80);

            const state = apdu[3];

            self.led = .{ .state = state, .t1 = data[0], .t2 = data[1], .repeat = data[2], .buzzer = data[3] };

            if (self.log_feedback) self.logFeedback(self.led.?);

            // Real readers answer 90 <current LED state>.
            self.status(0x90, state & 0x03);
        } else {
            self.status(0x6d, 0x00);
        }
    }

    /// Print the tag a poll reports, but only when it differs from the last
    /// one printed, so the log reads as a timeline next to FLASH/BEEP.
    fn logTagChange(self: *Reader) void {
        const len: u8 = if (self.has_target) self.uid_len else 0;
        const uid = self.uid[0..len];

        if (self.logged_uid_len) |prev| {
            if (prev == len and std.mem.eql(u8, self.logged_uid[0..prev], uid)) return;
        }

        if (len == 0) {
            if (self.logged_uid_len != null) {
                term.print(.muted, "{s}: fake TAG removed", .{self.log_prefix});

                self.log_lines += 1;
            }
        } else {
            var text: [3 * 7]u8 = undefined;
            var n: usize = 0;

            for (uid, 0..) |b, i| {
                n += (std.fmt.bufPrint(text[n..], "{s}{X:0>2}", .{ if (i == 0) "" else ":", b }) catch unreachable).len;
            }

            term.print(.muted, "{s}: fake TAG {s}", .{ self.log_prefix, text[0..n] });

            self.log_lines += 1;
        }

        @memcpy(self.logged_uid[0..len], uid);

        self.logged_uid_len = len;
    }

    /// The fake has no LED or buzzer, so say what the real reader would do.
    fn logFeedback(self: *Reader, led: protocol.Led) void {
        const green_blink = led.state & 0xa0 == 0xa0; // blink mask + initial on
        const red_blink = led.state & 0x50 == 0x50;

        if (green_blink or red_blink) {
            term.print(.muted, "{s}: fake FLASH {s} {d} ms x{d}", .{
                self.log_prefix,
                if (green_blink and red_blink) "green+red" else if (green_blink) "green" else "red",
                @as(u32, led.t1) * 100,
                led.repeat,
            });

            self.log_lines += 1;
        }

        if (led.buzzer != 0) {
            const ms: u32 = switch (led.buzzer) {
                1 => @as(u32, led.t1) * 100,
                2 => @as(u32, led.t2) * 100,
                else => (@as(u32, led.t1) + led.t2) * 100,
            };

            term.print(.muted, "{s}: fake BEEP {d} ms x{d}", .{ self.log_prefix, ms, led.repeat });

            self.log_lines += 1;
        }

        // Steady state each LED ends in, for the LEDs this command sets.
        const red_set = led.state & 0x04 != 0;
        const green_set = led.state & 0x08 != 0;

        if (red_set or green_set) {
            const red: []const u8 = if (!red_set) "" else if (led.state & 0x01 != 0) " red=on" else " red=off";
            const green: []const u8 = if (!green_set) "" else if (led.state & 0x02 != 0) " green=on" else " green=off";

            term.print(.muted, "{s}: fake LED{s}{s}", .{ self.log_prefix, red, green });

            self.log_lines += 1;
        }
    }

    fn writeFn(ctx: *anyopaque, bytes: []const u8, _: u32) anyerror!usize {
        const self: *Reader = @ptrCast(@alignCast(ctx));

        if (bytes.len < 10) return error.Protocol;

        self.seq = bytes[6];

        const len: usize = @as(usize, bytes[1]) | (@as(usize, bytes[2]) << 8) |
            (@as(usize, bytes[3]) << 16) | (@as(usize, bytes[4]) << 24);

        if (10 + len > bytes.len) return error.Protocol;

        switch (bytes[0]) {
            0x62 => { // PC_to_RDR_IccPowerOn
                self.powered_on = true;

                self.reply(&.{ 0x3b, 0x00 });
            },
            0x6f => self.handleApdu(bytes[10 .. 10 + len]), // PC_to_RDR_XfrBlock
            else => return error.Protocol,
        }

        return bytes.len;
    }

    fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
        const self: *Reader = @ptrCast(@alignCast(ctx));

        if (self.pending_off >= self.pending_len) return error.Timeout;

        const n = @min(@min(self.packet_size, buf.len), self.pending_len - self.pending_off);

        @memcpy(buf[0..n], self.pending[self.pending_off .. self.pending_off + n]);

        self.pending_off += n;

        return n;
    }
};

// -- Tests: the whole driver against the fake, no hardware -----------------

fn readFrame(usb: protocol.Usb, buf: []u8) ![]const u8 {
    var n: usize = 0;

    while (n < 10) n += try usb.read(buf[n..], 1000);

    const total = 10 + @as(usize, buf[1]) + (@as(usize, buf[2]) << 8) +
        (@as(usize, buf[3]) << 16) + (@as(usize, buf[4]) << 24);

    while (n < total) n += try usb.read(buf[n..total], 1000);

    return buf[0..n];
}

fn runOp(fake: *Reader, engine: *protocol.Engine, op: protocol.Op, data: []const u8, result: []u8) ![]const u8 {
    var tx: [protocol.max_frame]u8 = undefined;
    var scratch: [protocol.max_frame]u8 = undefined;
    var frame_len = try engine.begin(op, data, &tx);

    while (true) {
        const usb = fake.usb();

        _ = try usb.write(tx[0..frame_len], 1000);

        var rx: [protocol.max_frame]u8 = undefined;

        const frame = try readFrame(usb, &rx);
        const step = try engine.feed(frame, &scratch);

        switch (step) {
            .need_io => |n| {
                @memcpy(tx[0..n], scratch[0..n]);

                frame_len = n;
            },
            .done => |n| {
                @memcpy(result[0..n], scratch[0..n]);

                return result[0..n];
            },
        }
    }
}

test "fake reader: setup, firmware and target UID" {
    var fake = Reader{};
    var dev = protocol.Device.init(fake.usb());

    try dev.setup();
    try std.testing.expect(fake.powered_on);

    var out: [protocol.max_frame]u8 = undefined;

    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try dev.firmwareVersion(&out));

    const target = try protocol.parseTarget(try dev.poll(&out));

    try std.testing.expectEqualSlices(u8, &fake.uid, target.uid);
    try dev.release();
    try std.testing.expect(fake.released);
}

test "fake reader: no target reports NoTarget" {
    var fake = Reader{ .has_target = false };
    var dev = protocol.Device.init(fake.usb());

    try dev.setup();

    var out: [protocol.max_frame]u8 = undefined;

    const resp = try dev.poll(&out);

    try std.testing.expectError(error.NoTarget, protocol.parseTarget(resp));
}

test "fake reader: 61xx GET RESPONSE chain" {
    var fake = Reader{};
    var dev = protocol.Device.init(fake.usb());

    try dev.setup();

    var out: [protocol.max_frame]u8 = undefined;

    try std.testing.expectEqualStrings(fake.reader_version, try dev.readerVersion(&out));
}

test "fake reader: transceive and LED control" {
    var fake = Reader{};
    var dev = protocol.Device.init(fake.usb());

    try dev.setup();

    var out: [protocol.max_frame]u8 = undefined;

    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xaa, 0xbb }, try dev.transceive(&.{ 0xaa, 0xbb }, &out));

    const led: protocol.Led = .{ .state = 0xab, .t1 = 2, .t2 = 1, .repeat = 1, .buzzer = 1 };

    try dev.setLed(led);
    try std.testing.expectEqual(led, fake.led.?);
}

test "fake reader: injected error status" {
    var fake = Reader{ .next_status = 0x6382 };
    var dev = protocol.Device.init(fake.usb());
    var out: [protocol.max_frame]u8 = undefined;

    const result = dev.firmwareVersion(&out);

    try std.testing.expectError(error.Status, result);
}

test "fake reader: short USB packets are reassembled" {
    var fake = Reader{ .packet_size = 7 };
    var dev = protocol.Device.init(fake.usb());

    try dev.setup();

    var out: [protocol.max_frame]u8 = undefined;

    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try dev.firmwareVersion(&out));
}

test "fake reader: drives the WASM op engine too" {
    var fake = Reader{};
    var engine = protocol.Engine{};
    var out: [protocol.max_frame]u8 = undefined;

    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try runOp(&fake, &engine, .pn532_version, &.{}, &out));

    const target = try protocol.parseTarget(try runOp(&fake, &engine, .poll, &.{}, &out));

    try std.testing.expectEqualSlices(u8, &fake.uid, target.uid);

    engine = .{};
    _ = try runOp(&fake, &engine, .init, &.{}, &out);

    try std.testing.expect(fake.powered_on);
}

test "demo cycle: empty, tags, removal and a direct swap, then repeat" {
    try std.testing.expectEqual(@as(?DemoTag, null), demoTagAt(0));
    try std.testing.expectEqual(@as(usize, 7), demoTagAt(2000).?.uid.len);
    try std.testing.expectEqual(@as(?DemoTag, null), demoTagAt(5500));
    try std.testing.expectEqual(@as(usize, 4), demoTagAt(7000).?.uid.len);
    // Swap: tag C follows tag B with no empty step in between.
    try std.testing.expectEqual(@as(u8, 0xb3), demoTagAt(9999).?.uid[0]);
    try std.testing.expectEqual(@as(u8, 0xa1), demoTagAt(10000).?.uid[1]);
    try std.testing.expectEqual(@as(?DemoTag, null), demoTagAt(demo_cycle_ms));
}

test "fake reader: demo tag changes what a poll returns" {
    var fake = Reader{};
    var dev = protocol.Device.init(fake.usb());
    var out: [protocol.max_frame]u8 = undefined;

    fake.setDemoTag(demoTagAt(7000));
    try std.testing.expectEqualSlices(u8, &.{ 0xb3, 0x71, 0x0c, 0x5e }, (try protocol.parseTarget(try dev.poll(&out))).uid);

    fake.setDemoTag(null);
    try std.testing.expectError(error.NoTarget, protocol.parseTarget(try dev.poll(&out)));
}
