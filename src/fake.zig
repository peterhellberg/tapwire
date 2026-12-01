//! Software ACR122U for CI: implements the CCID/APDU/PN532 protocol behind
//! the same `Usb` pipe used by the real libusb backend. No hardware needed.

const std = @import("std");
const core = @import("protocol.zig");

pub const Fake = struct {
    uid: [7]u8 = .{ 0x04, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6 },
    uid_len: u8 = 7,
    has_target: bool = true,
    firmware: [4]u8 = .{ 0x32, 0x01, 0x06, 0x07 },
    reader_version: []const u8 = "ACR122U 2.04",
    chain_reader_version: bool = true, // answer 61xx, then GET RESPONSE
    packet_size: usize = 64,
    transceive_echo: bool = true,

    led: ?core.Led = null,
    powered_on: bool = false,
    released: bool = false,
    next_status: ?u16 = null, // one-shot APDU status injection
    mute_once: bool = false, // one-shot ICC_MUTE at the CCID layer

    seq: u8 = 0,
    pending: [core.max_frame]u8 = undefined,
    pending_len: usize = 0,
    pending_off: usize = 0,

    pub fn usb(self: *Fake) core.Usb {
        return .{ .ctx = self, .writeFn = writeFn, .readFn = readFn };
    }

    fn reply(self: *Fake, payload: []const u8) void {
        const frame = core.buildCcid(&self.pending, 0x80, payload, self.seq) catch unreachable;

        self.pending_len = frame.len;
        self.pending_off = 0;
        // Real ACR122 firmware reports bError=0x81 on otherwise valid replies.
        self.pending[8] = 0x81;
    }

    fn status(self: *Fake, sw1: u8, sw2: u8) void {
        self.reply(&.{ sw1, sw2 });
    }

    fn replyMute(self: *Fake) void {
        const frame = core.buildCcid(&self.pending, 0x80, &.{}, self.seq) catch unreachable;

        self.pending_len = frame.len;
        self.pending_off = 0;
        self.pending[8] = 0xfe; // ICC_MUTE
    }

    fn replyData(self: *Fake, data: []const u8) void {
        var buf: [core.max_frame]u8 = undefined;
        @memcpy(buf[0..data.len], data);
        buf[data.len] = 0x90;
        buf[data.len + 1] = 0x00;
        self.reply(buf[0 .. data.len + 2]);
    }

    fn pn532Reply(self: *Fake, cmd: u8, params: []const u8) void {
        var buf: [core.max_frame]u8 = undefined;

        buf[0] = 0xd5;
        buf[1] = cmd +% 1;
        @memcpy(buf[2 .. 2 + params.len], params);
        buf[2 + params.len] = 0x90;
        buf[3 + params.len] = 0x00;
        self.reply(buf[0 .. 4 + params.len]);
    }

    fn handlePn532(self: *Fake, cmd: u8, params: []const u8) void {
        switch (cmd) {
            0x14 => self.pn532Reply(cmd, &.{0x01}), // SAMConfiguration
            0x02 => self.pn532Reply(cmd, &self.firmware),
            0x4a => { // InListPassiveTarget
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
                    var buf: [core.max_frame]u8 = undefined;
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

    fn handleApdu(self: *Fake, apdu: []const u8) void {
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
            // Real readers answer 90 <current LED state>.
            self.status(0x90, state & 0x03);
        } else {
            self.status(0x6d, 0x00);
        }
    }

    fn writeFn(ctx: *anyopaque, bytes: []const u8, _: u32) anyerror!usize {
        const self: *Fake = @ptrCast(@alignCast(ctx));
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
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (self.pending_off >= self.pending_len) return error.Timeout;
        const n = @min(@min(self.packet_size, buf.len), self.pending_len - self.pending_off);
        @memcpy(buf[0..n], self.pending[self.pending_off .. self.pending_off + n]);
        self.pending_off += n;
        return n;
    }
};

// -- Tests: the whole driver against the fake, no hardware -----------------

fn readFrame(usb: core.Usb, buf: []u8) ![]const u8 {
    var n: usize = 0;
    while (n < 10) n += try usb.read(buf[n..], 1000);
    const total = 10 + @as(usize, buf[1]) + (@as(usize, buf[2]) << 8) +
        (@as(usize, buf[3]) << 16) + (@as(usize, buf[4]) << 24);
    while (n < total) n += try usb.read(buf[n..total], 1000);

    return buf[0..n];
}

fn runOp(fake: *Fake, engine: *core.OpEngine, op: core.Op, data: []const u8, result: []u8) ![]const u8 {
    var tx: [core.max_frame]u8 = undefined;
    var scratch: [core.max_frame]u8 = undefined;
    var frame_len = try engine.begin(op, data, &tx);

    while (true) {
        const usb = fake.usb();

        _ = try usb.write(tx[0..frame_len], 1000);
        var rx: [core.max_frame]u8 = undefined;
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
    var fake = Fake{};
    var dev = core.Device.init(fake.usb());
    try dev.setup();
    try std.testing.expect(fake.powered_on);

    var out: [core.max_frame]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try dev.firmwareVersion(&out));
    const target = try core.parseTarget(try dev.poll(&out));
    try std.testing.expectEqualSlices(u8, &fake.uid, target.uid);
    try dev.release();
    try std.testing.expect(fake.released);
}

test "fake reader: no target reports NoTarget" {
    var fake = Fake{ .has_target = false };
    var dev = core.Device.init(fake.usb());
    try dev.setup();
    var out: [core.max_frame]u8 = undefined;
    const resp = try dev.poll(&out);
    try std.testing.expectError(error.NoTarget, core.parseTarget(resp));
}

test "fake reader: 61xx GET RESPONSE chain" {
    var fake = Fake{};
    var dev = core.Device.init(fake.usb());
    try dev.setup();
    var out: [core.max_frame]u8 = undefined;
    try std.testing.expectEqualStrings(fake.reader_version, try dev.readerVersion(&out));
}

test "fake reader: transceive and LED control" {
    var fake = Fake{};
    var dev = core.Device.init(fake.usb());
    try dev.setup();
    var out: [core.max_frame]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xaa, 0xbb }, try dev.transceive(&.{ 0xaa, 0xbb }, &out));
    const led: core.Led = .{ .state = 0xab, .t1 = 2, .t2 = 1, .repeat = 1, .buzzer = 1 };
    try dev.setLed(led);
    try std.testing.expectEqual(led, fake.led.?);
}

test "fake reader: injected error status" {
    var fake = Fake{ .next_status = 0x6382 };
    var dev = core.Device.init(fake.usb());
    var out: [core.max_frame]u8 = undefined;
    const result = dev.firmwareVersion(&out);
    try std.testing.expectError(error.Status, result);
}

test "fake reader: short USB packets are reassembled" {
    var fake = Fake{ .packet_size = 7 };
    var dev = core.Device.init(fake.usb());
    try dev.setup();
    var out: [core.max_frame]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try dev.firmwareVersion(&out));
}

test "fake reader: drives the WASM op engine too" {
    var fake = Fake{};
    var engine = core.OpEngine{};
    var out: [core.max_frame]u8 = undefined;

    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x06, 0x07 }, try runOp(&fake, &engine, .pn532_version, &.{}, &out));
    const target = try core.parseTarget(try runOp(&fake, &engine, .poll, &.{}, &out));
    try std.testing.expectEqualSlices(u8, &fake.uid, target.uid);

    engine = .{};
    _ = try runOp(&fake, &engine, .init, &.{}, &out);
    try std.testing.expect(fake.powered_on);
}
