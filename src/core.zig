//! ACR122 / PN532 protocol core.
//!
//! The reader is a USB CCID device. PN532 commands travel inside short APDUs,
//! which in turn travel inside CCID XfrBlock/DataBlock messages:
//!
//!   CCID: 6F <len:le32> slot seq 00 00 00 | FF 00 00 00 Lc D4 <cmd> <params>
//!   reply: 80 <len:le32> slot seq status error 00 | D5 <cmd+1> <params> 90 00
//!
//! Nothing here does I/O: `Device` uses a synchronous `Usb` pipe (native),
//! while `OpEngine` reports each needed USB transfer to its caller (browser).

const std = @import("std");

pub const Error = error{
    Io,
    Timeout,
    Protocol,
    Status,
    NoTarget,
    Overflow,
    BadArgument,
    Unsupported,
    NoDevice,
    AccessDenied,
};

pub const VID_ACS: u16 = 0x072f;

const msg_xfr: u8 = 0x6f;
const msg_data: u8 = 0x80;
const msg_slot_status: u8 = 0x81;
const msg_power_on: u8 = 0x62;

/// Pseudo-APDUs sent during setup.
const picc_params_apdu = [_]u8{ 0xff, 0x00, 0x51, 0x00, 0x00 };
/// Turn off the reader's own beep on card detection (on by default), so tag
/// feedback is only what the host asks for via `setLed`.
const buzzer_off_apdu = [_]u8{ 0xff, 0x00, 0x52, 0x00, 0x00 };

pub const max_frame = 276; // 10-byte CCID header + 255-byte APDU + slack

fn readU32le(b: []const u8) u32 {
    return @as(u32, b[0]) | (@as(u32, b[1]) << 8) | (@as(u32, b[2]) << 16) | (@as(u32, b[3]) << 24);
}

fn writeU32le(b: []u8, v: u32) void {
    b[0] = @truncate(v);
    b[1] = @truncate(v >> 8);
    b[2] = @truncate(v >> 16);
    b[3] = @truncate(v >> 24);
}

// -- Wire helpers (pure, shared by both backends) ---------------------------

pub fn buildCcid(buf: []u8, msg_type: u8, payload: []const u8, seq: u8) Error![]const u8 {
    if (buf.len < 10 + payload.len) return error.Overflow;

    buf[0] = msg_type;

    writeU32le(buf[1..5], @intCast(payload.len));

    buf[5] = 0; // slot
    buf[6] = seq;
    buf[7] = 0; // BWI
    buf[8] = 0; // RFU
    buf[9] = 0; // RFU

    @memcpy(buf[10 .. 10 + payload.len], payload);

    return buf[0 .. 10 + payload.len];
}

pub fn buildPowerOn(buf: []u8, seq: u8) Error![]const u8 {
    if (buf.len < 10) return error.Overflow;

    const frame = try buildCcid(buf, msg_power_on, &.{}, seq);

    buf[7] = 0x01; // bPowerSelect: 5 V

    return frame;
}

pub const CcidResponse = struct {
    payload: []const u8,
    status: u8,
    err: u8,
};

pub fn parseCcid(frame: []const u8) Error!CcidResponse {
    if (frame.len < 10) return error.Protocol;

    if (frame[0] != msg_data and frame[0] != msg_slot_status) return error.Protocol;

    const len = readU32le(frame[1..5]);

    if (len > frame.len - 10) return error.Protocol;

    if (frame[8] == 0xfe) return error.Timeout; // ICC_MUTE

    // Some ACR122 firmware reports bError=0x81 on otherwise valid replies;
    // the APDU status word is the authoritative result.
    return .{ .payload = frame[10 .. 10 + len], .status = frame[7], .err = frame[8] };
}

/// A CCID command accepted by both the native device and the HTTP proxy.
pub fn validCcidCommand(frame: []const u8) bool {
    if (frame.len < 10) return false;

    if (frame[0] != msg_xfr and frame[0] != msg_power_on) return false;

    return @as(usize, readU32le(frame[1..5])) == frame.len - 10;
}

/// Reassemble one CCID reply from a packet-oriented USB pipe.
pub fn readCcidFrame(usb: Usb, buf: []u8, timeout_ms: u32) Error![]const u8 {
    var n: usize = 0;

    while (n < 10) {
        const got = usb.read(buf[n..], timeout_ms) catch |e| return usbError(e);

        if (got == 0) return error.Io;

        n += got;
    }

    const total: usize = 10 + @as(usize, readU32le(buf[1..5]));

    if (total > buf.len) return error.Protocol;

    while (n < total) {
        const got = usb.read(buf[n..total], timeout_ms) catch |e| return usbError(e);

        if (got == 0) return error.Io;

        n += got;
    }

    return buf[0..n];
}

fn usbError(e: anyerror) Error {
    return if (e == error.Timeout) error.Timeout else error.Io;
}

/// Write a CCID frame and read its reply, retrying transient ICC_MUTE replies.
/// Shared by the native `Device` and the browser-facing HTTP proxy.
pub fn exchangeCcid(usb: Usb, frame: []const u8, buf: []u8, timeout_ms: u32) Error![]const u8 {
    var retries: u8 = 0;

    while (true) {
        _ = usb.write(frame, timeout_ms) catch return error.Io;

        const result = readCcidFrame(usb, buf, timeout_ms);

        if (result) |reply| return reply else |e| {
            if (e == error.Timeout and retries < 2) {
                retries += 1;

                continue;
            }

            return e;
        }
    }
}

pub fn buildApdu(buf: []u8, cla: u8, ins: u8, p1: u8, p2: u8, data: []const u8, le: ?u8) Error![]const u8 {
    if (data.len > 255 or buf.len < 5 + data.len) return error.Overflow;

    buf[0] = cla;
    buf[1] = ins;
    buf[2] = p1;
    buf[3] = p2;
    buf[4] = if (data.len != 0) @intCast(data.len) else (le orelse 0);

    @memcpy(buf[5 .. 5 + data.len], data);

    return buf[0 .. 5 + data.len];
}

/// FF 00 00 00 Lc D4 <cmd> <params> -- the ACR122 "direct PN532" pseudo-APDU.
pub fn buildPn532Apdu(buf: []u8, cmd: u8, params: []const u8) Error![]const u8 {
    if (params.len + 2 > 255 or buf.len < 7 + params.len) return error.Overflow;

    buf[0] = 0xff;
    buf[1] = 0x00;
    buf[2] = 0x00;
    buf[3] = 0x00;
    buf[4] = @intCast(params.len + 2);
    buf[5] = 0xd4; // host -> PN532
    buf[6] = cmd;

    @memcpy(buf[7 .. 7 + params.len], params);

    return buf[0 .. 7 + params.len];
}

/// `payload` is an APDU response with the status word already removed.
pub fn unwrapPn532(payload: []const u8, cmd: u8) Error![]const u8 {
    if (payload.len < 2) return error.Protocol;

    if (payload[0] != 0xd5 or payload[1] != cmd +% 1) return error.Protocol;

    return payload[2..];
}

pub const Target = struct {
    sens_res: [2]u8,
    sel_res: u8,
    uid: []const u8,
};

pub fn parseTarget(resp: []const u8) Error!Target {
    // InListPassiveTarget returns: NbTg, Tg, SENS_RES[2], SEL_RES, UIDlen, UID...

    if (resp.len < 6 or resp[0] == 0) return error.NoTarget;

    const uid_len = resp[5];

    if (resp.len < 6 + uid_len) return error.Protocol;

    return .{
        .sens_res = .{ resp[2], resp[3] },
        .sel_res = resp[4],
        .uid = resp[6 .. 6 + uid_len],
    };
}

/// ACR122U bi-color LED and buzzer control parameters.
///
/// `state` (P2) bits: 0 final red, 1 final green, 2 red mask, 3 green mask,
/// 4 initial red blink, 5 initial green blink, 6 red blink mask,
/// 7 green blink mask. `t1`/`t2` are the initial/toggle blink durations in
/// 100 ms units. `buzzer`: 0 off, 1 during T1, 2 during T2, 3 during both.
pub const Led = struct {
    state: u8,
    t1: u8,
    t2: u8,
    repeat: u8,
    buzzer: u8,

    pub const len = 5;

    pub fn fromBytes(b: []const u8) Error!Led {
        if (b.len != len) return error.BadArgument;

        return .{ .state = b[0], .t1 = b[1], .t2 = b[2], .repeat = b[3], .buzzer = b[4] };
    }
};

/// FF 00 40 <state> 04 <t1> <t2> <repeat> <buzzer>
pub fn buildLedApdu(buf: []u8, led: Led) Error![]const u8 {
    return buildApdu(buf, 0xff, 0x00, 0x40, led.state, &.{ led.t1, led.t2, led.repeat, led.buzzer }, null);
}

pub fn isSupportedPid(pid: u16) bool {
    return switch (pid) {
        0x2200, 0x2214, 0x2234, 0x90cc => true, // ACR122U / ACR1222 / Touchatag
        else => false,
    };
}

// -- Synchronous device (native) -------------------------------------------

pub const Usb = struct {
    ctx: *anyopaque,
    writeFn: *const fn (*anyopaque, []const u8, u32) anyerror!usize,
    readFn: *const fn (*anyopaque, []u8, u32) anyerror!usize,

    pub fn write(self: Usb, bytes: []const u8, timeout_ms: u32) !usize {
        return self.writeFn(self.ctx, bytes, timeout_ms);
    }

    pub fn read(self: Usb, buf: []u8, timeout_ms: u32) !usize {
        return self.readFn(self.ctx, buf, timeout_ms);
    }
};

pub const Device = struct {
    usb: Usb,
    seq: u8 = 0,
    sw: u16 = 0x9000,
    tx: [max_frame]u8 = undefined,
    rx: [max_frame]u8 = undefined,

    pub fn init(usb: Usb) Device {
        return .{ .usb = usb };
    }

    fn nextSeq(self: *Device) u8 {
        self.seq +%= 1;

        return self.seq;
    }

    fn exchange(self: *Device, frame: []const u8, timeout_ms: u32) !CcidResponse {
        // The reader intermittently answers ICC_MUTE to a valid command;
        // exchangeCcid retries the whole write/read pair before giving up.
        return parseCcid(try exchangeCcid(self.usb, frame, &self.rx, timeout_ms));
    }

    /// Send an APDU and follow any 61xx GET RESPONSE chain. Returns data only.
    pub fn apdu(self: *Device, bytes: []const u8, out: []u8, timeout_ms: u32) ![]u8 {
        var current = bytes;

        while (true) {
            const ccid_frame = try buildCcid(&self.tx, msg_xfr, current, self.nextSeq());
            const p = (try self.exchange(ccid_frame, timeout_ms)).payload;

            if (p.len < 2) return error.Protocol;

            const sw1 = p[p.len - 2];
            const sw2 = p[p.len - 1];

            if (sw1 == 0x61) {
                // The 61xx frame carries no useful data; GET RESPONSE does.
                current = &.{ 0xff, 0xc0, 0x00, 0x00, sw2 };

                continue;
            }

            self.sw = (@as(u16, sw1) << 8) | sw2;

            if (sw1 != 0x90 or sw2 != 0x00) return error.Status;

            const data = p[0 .. p.len - 2];

            if (data.len > out.len) return error.Overflow;

            @memcpy(out[0..data.len], data);

            return out[0..data.len];
        }
    }

    pub fn pn532(self: *Device, cmd: u8, params: []const u8, out: []u8, timeout_ms: u32) ![]const u8 {
        var apdu_buf: [261]u8 = undefined;

        const a = try buildPn532Apdu(&apdu_buf, cmd, params);
        const resp = try self.apdu(a, out, timeout_ms);

        return unwrapPn532(resp, cmd);
    }

    /// CCID power-on, PICC operating parameters, built-in buzzer off, PN532
    /// SAM configuration.
    pub fn setup(self: *Device) !void {
        const on = try buildPowerOn(&self.tx, 0);

        _ = try self.exchange(on, 1000);

        var scratch: [max_frame]u8 = undefined;

        _ = try self.apdu(&picc_params_apdu, &scratch, 1000);
        // Best effort: readers without this command still work, just noisier.
        _ = self.apdu(&buzzer_off_apdu, &scratch, 1000) catch |e| switch (e) {
            error.Status => {},
            else => return e,
        };

        _ = try self.pn532(0x14, &.{ 0x01, 0x00 }, &scratch, 1000);
    }

    pub fn readerVersion(self: *Device, out: []u8) ![]u8 {
        return self.apdu(&.{ 0xff, 0x00, 0x00, 0x00, 0x00 }, out, 1000);
    }

    pub fn firmwareVersion(self: *Device, out: []u8) ![]const u8 {
        return self.pn532(0x02, &.{}, out, 1000);
    }

    pub fn poll(self: *Device, out: []u8) ![]const u8 {
        return self.pn532(0x4a, &.{ 1, 0x00 }, out, 1000);
    }

    /// InDataExchange with target 1. Response starts with a status byte.
    pub fn transceive(self: *Device, data: []const u8, out: []u8) ![]const u8 {
        var params: [256]u8 = undefined;

        if (data.len + 1 > params.len) return error.Overflow;

        params[0] = 1;

        @memcpy(params[1 .. 1 + data.len], data);

        return self.pn532(0x40, params[0 .. 1 + data.len], out, 1000);
    }

    pub fn release(self: *Device) !void {
        var out: [16]u8 = undefined;

        _ = self.pn532(0x46, &.{0}, &out, 1000) catch |e| switch (e) {
            error.Timeout, error.Status => return, // ACR122 firmware may mute on InRelease
            else => return e,
        };
    }

    /// Turn both LEDs off (red and green masks set, final states off), so the
    /// reader starts from a known state instead of whatever it powered up in.
    pub fn ledsOff(self: *Device) !void {
        try self.indicate(.off, false, false);
    }

    /// What the reader's LEDs say to someone standing next to it, following
    /// the ACR122U's own convention of red for idle and green for a card.
    pub const Indicator = enum {
        /// Nothing is polling.
        off,
        /// Polling, no tag in the field: red steady.
        ready,
        /// A tag is in the field: green steady, red off. `flash` blinks
        /// green first and `beep` sounds the buzzer, for a new tag.
        present,
        /// About to give up on an error: red blinks three times, then off.
        failed,
    };

    pub fn indicate(self: *Device, indicator: Indicator, flash: bool, beep: bool) !void {
        // state bits: 0 final red, 1 final green, 2 red mask, 3 green mask,
        // 4 initial red blink, 5 initial green blink, 6/7 red/green blink mask.
        const both_masks = 0x0c;

        try self.setLed(switch (indicator) {
            .off => .{ .state = both_masks, .t1 = 0, .t2 = 0, .repeat = 0, .buzzer = 0 },
            .ready => .{ .state = both_masks | 0x01, .t1 = 0, .t2 = 0, .repeat = 0, .buzzer = 0 },
            .present => .{
                .state = both_masks | 0x02 | @as(u8, if (flash) 0xa0 else 0x00),
                .t1 = 2,
                .t2 = 1,
                .repeat = 1,
                .buzzer = if (beep) 1 else 0,
            },
            .failed => .{ .state = both_masks | 0x50, .t1 = 2, .t2 = 2, .repeat = 3, .buzzer = 0 },
        });
    }

    /// Tag-read feedback, matching `signal()` in web/tapwire.js: a short
    /// green flash and/or a 200 ms beep. The red LED is never touched.
    pub fn signal(self: *Device, flash: bool, beep: bool) !void {
        if (!flash and !beep) return;

        try self.setLed(.{
            .state = if (flash) 0xa8 else 0x00, // 0x00 changes no LED, only times the buzzer
            .t1 = 2,
            .t2 = 1,
            .repeat = 1,
            .buzzer = if (beep) 1 else 0,
        });
    }

    /// ACR122U bi-color LED and buzzer control; see `buildLedApdu`.
    pub fn setLed(self: *Device, led: Led) !void {
        var apdu_buf: [9]u8 = undefined;
        var out: [16]u8 = undefined;

        _ = self.apdu(try buildLedApdu(&apdu_buf, led), &out, 1000) catch |e| {
            // The reader answers 90 <LED state>, not 90 00.
            if (e == error.Status and self.sw >> 8 == 0x90) return;

            return e;
        };
    }
};

// -- Split-phase engine (browser) ------------------------------------------
// Each begin()/feed() either asks the caller for one USB write+read pair or
// returns the finished result. No blocking, no SharedArrayBuffer needed.

pub const Op = enum(u8) {
    init = 0,
    reader_version = 1,
    pn532_version = 2,
    poll = 3,
    transceive = 4,
    release = 5,
    set_led = 6,
};

pub const FeedResult = union(enum) {
    done: usize,
    need_io: usize,
};

pub const OpEngine = struct {
    op: Op = .pn532_version,
    step: u8 = 0,
    seq: u8 = 0,
    params: [255]u8 = undefined,
    params_len: usize = 0,
    acc: [max_frame]u8 = undefined,
    acc_len: usize = 0,
    result: [max_frame]u8 = undefined,
    result_len: usize = 0,
    sw: u16 = 0x9000,
    last_error: Error = error.Protocol,

    pub fn errorCode(self: *const OpEngine) i32 {
        return switch (self.last_error) {
            error.Io => 1,
            error.Timeout => 2,
            error.Protocol => 3,
            error.Status => 4,
            error.NoTarget => 5,
            error.Overflow => 6,
            error.BadArgument => 7,
            error.Unsupported => 8,
            error.NoDevice => 9,
            error.AccessDenied => 10,
        };
    }

    fn nextSeq(self: *OpEngine) u8 {
        self.seq +%= 1;

        return self.seq;
    }

    fn expectedCmd(self: *const OpEngine) ?u8 {
        return switch (self.op) {
            .pn532_version => 0x02,
            .poll => 0x4a,
            .transceive => 0x40,
            .release => 0x46,
            .init => if (self.step == 3) 0x14 else null,
            else => null,
        };
    }

    fn hasMoreSteps(self: *const OpEngine) bool {
        return self.op == .init and self.step < 4;
    }

    fn makeStep(self: *OpEngine, buf: []u8) Error![]const u8 {
        var apdu_buf: [261]u8 = undefined;

        const seq = self.nextSeq();

        switch (self.op) {
            .init => switch (self.step) {
                0 => return buildPowerOn(buf, seq),
                1 => return buildCcid(buf, msg_xfr, &picc_params_apdu, seq),
                2 => return buildCcid(buf, msg_xfr, &buzzer_off_apdu, seq),
                3 => {
                    const a = try buildPn532Apdu(&apdu_buf, 0x14, &.{ 0x01, 0x00 });

                    return buildCcid(buf, msg_xfr, a, seq);
                },
                else => return error.Unsupported,
            },
            .reader_version => return buildCcid(buf, msg_xfr, &.{ 0xff, 0x00, 0x00, 0x00, 0x00 }, seq),
            .pn532_version => {
                const a = try buildPn532Apdu(&apdu_buf, 0x02, &.{});

                return buildCcid(buf, msg_xfr, a, seq);
            },
            .poll => {
                const a = try buildPn532Apdu(&apdu_buf, 0x4a, &.{ 1, 0x00 });

                return buildCcid(buf, msg_xfr, a, seq);
            },
            .transceive => {
                var params: [256]u8 = undefined;

                if (self.params_len + 1 > params.len) return error.Overflow;

                params[0] = 1;

                @memcpy(params[1 .. 1 + self.params_len], self.params[0..self.params_len]);

                const a = try buildPn532Apdu(&apdu_buf, 0x40, params[0 .. 1 + self.params_len]);

                return buildCcid(buf, msg_xfr, a, seq);
            },
            .release => {
                const a = try buildPn532Apdu(&apdu_buf, 0x46, &.{0});

                return buildCcid(buf, msg_xfr, a, seq);
            },
            .set_led => {
                const led = try Led.fromBytes(self.params[0..self.params_len]);
                const a = try buildLedApdu(&apdu_buf, led);

                return buildCcid(buf, msg_xfr, a, seq);
            },
        }
    }

    pub fn begin(self: *OpEngine, op: Op, data: []const u8, out: []u8) Error!usize {
        if (data.len > self.params.len) return error.BadArgument;

        if (op == .set_led and data.len != Led.len) return error.BadArgument;

        if (op == .transceive and data.len == 0) return error.BadArgument;

        self.op = op;
        self.step = 0;
        self.params_len = data.len;

        @memcpy(self.params[0..data.len], data);

        self.acc_len = 0;
        self.result_len = 0;
        self.sw = 0x9000;
        self.last_error = error.Protocol;

        const frame = try self.makeStep(out);

        return frame.len;
    }

    fn catchError(self: *OpEngine, e: Error) Error {
        self.last_error = e;

        return e;
    }

    pub fn feed(self: *OpEngine, frame: []const u8, out: []u8) Error!FeedResult {
        return self.feedStep(frame, out) catch |e| switch (e) {
            // ACR122 firmware may mute on InRelease; match Device.release.
            error.Timeout, error.Status => if (self.op == .release) .{ .done = 0 } else e,
            else => e,
        };
    }

    fn feedStep(self: *OpEngine, frame: []const u8, out: []u8) Error!FeedResult {
        const ccid = parseCcid(frame) catch |e| return self.catchError(e);

        // CCID power-on answer is a SlotStatus message, not an APDU.
        if (self.op == .init and self.step == 0) {
            self.step = 1;

            const next = try self.makeStep(out);

            return .{ .need_io = next.len };
        }

        const p = ccid.payload;

        if (p.len < 2) {
            self.last_error = error.Protocol;

            return error.Protocol;
        }

        const sw1 = p[p.len - 2];
        const sw2 = p[p.len - 1];

        self.sw = (@as(u16, sw1) << 8) | sw2;

        if (sw1 == 0x61) {
            self.acc_len = 0;

            const next = buildCcid(out, msg_xfr, &.{ 0xff, 0xc0, 0x00, 0x00, sw2 }, self.nextSeq()) catch |e| return self.catchError(e);

            return .{ .need_io = next.len };
        }

        // LED control answers 90 <LED state> rather than 90 00.
        // Setup's buzzer-off step is best effort: any status moves on.
        const optional_step = self.op == .init and self.step == 2;

        if (!optional_step and (sw1 != 0x90 or (sw2 != 0x00 and self.op != .set_led))) {
            self.last_error = error.Status;

            return error.Status;
        }

        const data = p[0 .. p.len - 2];

        if (self.acc_len + data.len > self.acc.len) {
            self.last_error = error.Overflow;

            return error.Overflow;
        }

        @memcpy(self.acc[self.acc_len..][0..data.len], data);

        self.acc_len += data.len;

        var step_result: []const u8 = self.acc[0..self.acc_len];

        if (self.op == .init and (self.step == 1 or self.step == 2)) {
            step_result = &.{}; // PICC parameters / buzzer off: no data of interest
        } else if (self.expectedCmd()) |cmd| {
            step_result = unwrapPn532(step_result, cmd) catch |e| {
                self.last_error = e;

                return e;
            };
        }

        self.acc_len = 0;
        self.step += 1;

        if (self.hasMoreSteps()) {
            const next = try self.makeStep(out);

            return .{ .need_io = next.len };
        }

        if (step_result.len > self.result.len) {
            self.last_error = error.Overflow;

            return error.Overflow;
        }

        @memcpy(self.result[0..step_result.len], step_result);

        self.result_len = step_result.len;

        if (step_result.len > out.len) {
            self.last_error = error.Overflow;

            return error.Overflow;
        }

        @memcpy(out[0..step_result.len], step_result);

        return .{ .done = step_result.len };
    }
};

// -- Tests: no hardware required -------------------------------------------

const fake = struct {
    const Script = struct {
        writes: std.ArrayList([]const u8),
        responses: std.ArrayList([]const u8),
    };

    fn writeFn(ctx: *anyopaque, bytes: []const u8, _: u32) anyerror!usize {
        const s: *Script = @ptrCast(@alignCast(ctx));

        try s.writes.append(std.testing.allocator, try std.testing.allocator.dupe(u8, bytes));

        return bytes.len;
    }

    fn readFn(ctx: *anyopaque, buf: []u8, _: u32) anyerror!usize {
        const s: *Script = @ptrCast(@alignCast(ctx));
        const r = s.responses.items[0];

        _ = s.responses.orderedRemove(0);

        @memcpy(buf[0..r.len], r);

        return r.len;
    }

    fn usb(s: *Script) Usb {
        return .{ .ctx = s, .writeFn = writeFn, .readFn = readFn };
    }
};

/// Build a CCID DataBlock carrying `payload`.
fn ccidReply(buf: []u8, payload: []const u8) []const u8 {
    const frame = buildCcid(buf, msg_data, payload, 0) catch unreachable;

    return frame;
}

test "CCID XfrBlock framing is little-endian" {
    var buf: [64]u8 = undefined;

    const apdu = [_]u8{ 0xff, 0x00, 0x00, 0x00, 0x00 };
    const frame = try buildCcid(&buf, msg_xfr, &apdu, 7);

    try std.testing.expectEqualSlices(u8, &.{ 0x6f, 5, 0, 0, 0, 0, 7, 0, 0, 0, 0xff, 0, 0, 0, 0 }, frame);
}

test "PN532 APDU wraps D4 command" {
    var buf: [64]u8 = undefined;

    const a = try buildPn532Apdu(&buf, 0x4a, &.{ 1, 0 });

    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 0, 0, 4, 0xd4, 0x4a, 1, 0 }, a);
}

test "Device unwraps PN532 response and status word" {
    var script = fake.Script{
        .writes = .empty,
        .responses = .empty,
    };
    defer {
        for (script.writes.items) |w| std.testing.allocator.free(w);

        script.writes.deinit(std.testing.allocator);
        script.responses.deinit(std.testing.allocator);
    }

    var rbuf: [64]u8 = undefined;

    const reply = ccidReply(&rbuf, &.{ 0xd5, 0x03, 0x00, 0x00, 0xff, 0x01, 0x90, 0x00 });

    try script.responses.append(std.testing.allocator, reply);

    var dev = Device.init(fake.usb(&script));
    var out: [32]u8 = undefined;

    const fw = try dev.firmwareVersion(&out);

    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0xff, 0x01 }, fw);
}

test "Device follows 61xx GET RESPONSE chain" {
    var script = fake.Script{ .writes = .empty, .responses = .empty };
    defer {
        for (script.writes.items) |w| std.testing.allocator.free(w);

        script.writes.deinit(std.testing.allocator);
        script.responses.deinit(std.testing.allocator);
    }

    var r1: [64]u8 = undefined;
    var r2: [64]u8 = undefined;

    const first = ccidReply(&r1, &.{ 0x61, 0x02 });
    const second = ccidReply(&r2, &.{ 0xd5, 0x03, 0x01, 0x02, 0x90, 0x00 });

    try script.responses.append(std.testing.allocator, first);
    try script.responses.append(std.testing.allocator, second);

    var dev = Device.init(fake.usb(&script));
    var out: [32]u8 = undefined;

    const fw = try dev.firmwareVersion(&out);

    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, fw);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xc0, 0x00, 0x00, 0x02 }, script.writes.items[1][10..15]);
}

test "parseTarget extracts UID" {
    const resp = [_]u8{ 1, 1, 0x04, 0x00, 0x08, 4, 0xde, 0xad, 0xbe, 0xef };
    const t = try parseTarget(&resp);

    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, t.uid);
    try std.testing.expectEqual(@as(u8, 0x08), t.sel_res);
}

test "OpEngine drives a single PN532 operation" {
    var e = OpEngine{};
    var tx: [max_frame]u8 = undefined;
    var out: [max_frame]u8 = undefined;

    const n = try e.begin(.pn532_version, &.{}, &tx);

    try std.testing.expectEqual(@as(usize, 17), n);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 0, 0, 2, 0xd4, 0x02 }, tx[10..17]);

    var rbuf: [64]u8 = undefined;

    const reply = ccidReply(&rbuf, &.{ 0xd5, 0x03, 0x32, 0x01, 0x07, 0xff, 0x90, 0x00 });
    const res = try e.feed(reply, &out);

    try std.testing.expect(res == .done);
    try std.testing.expectEqualSlices(u8, &.{ 0x32, 0x01, 0x07, 0xff }, out[0..res.done]);
}

test "OpEngine set_led builds the ACR122U LED APDU" {
    var e = OpEngine{};
    var tx: [max_frame]u8 = undefined;
    var out: [max_frame]u8 = undefined;

    try std.testing.expectError(error.BadArgument, e.begin(.set_led, &.{ 1, 2, 3 }, &tx));

    const n = try e.begin(.set_led, &.{ 0xa8, 2, 1, 1, 1 }, &tx);

    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x00, 0x40, 0xa8, 0x04, 2, 1, 1, 1 }, tx[10..n]);

    var rbuf: [64]u8 = undefined;

    const res = try e.feed(ccidReply(&rbuf, &.{ 0x90, 0x02 }), &out);

    try std.testing.expectEqual(@as(usize, 0), res.done);
}

test "OpEngine release tolerates a muted reply" {
    var e = OpEngine{};
    var tx: [max_frame]u8 = undefined;
    var out: [max_frame]u8 = undefined;

    _ = try e.begin(.release, &.{}, &tx);

    var rbuf: [64]u8 = undefined;
    var mute = buildCcid(&rbuf, msg_slot_status, &.{}, 0) catch unreachable;

    rbuf[8] = 0xfe; // ICC_MUTE
    mute = rbuf[0..mute.len];

    const res = try e.feed(mute, &out);

    try std.testing.expectEqual(@as(usize, 0), res.done);
}

test "OpEngine init runs four CCID steps" {
    var e = OpEngine{};
    var tx: [max_frame]u8 = undefined;
    var out: [max_frame]u8 = undefined;

    var n = try e.begin(.init, &.{}, &tx);

    try std.testing.expectEqual(@as(usize, 10), n);

    var rbuf: [64]u8 = undefined;

    const power = ccidReply(&rbuf, &.{});

    n = (try e.feed(power, &tx)).need_io;

    try std.testing.expectEqual(@as(usize, 15), n);

    const ok = ccidReply(&rbuf, &.{ 0x90, 0x00 });

    n = (try e.feed(ok, &tx)).need_io;

    try std.testing.expectEqual(@as(usize, 15), n);
    try std.testing.expectEqualSlices(u8, &buzzer_off_apdu, tx[10..15]);

    // Buzzer-off is best effort: an error status still continues.
    const unsupported = ccidReply(&rbuf, &.{ 0x6a, 0x81 });

    n = (try e.feed(unsupported, &tx)).need_io;

    try std.testing.expectEqual(@as(usize, 19), n);

    const sam = ccidReply(&rbuf, &.{ 0xd5, 0x15, 0x01, 0x90, 0x00 });
    const res = try e.feed(sam, &out);

    try std.testing.expect(res == .done);
    try std.testing.expectEqualSlices(u8, &.{0x01}, out[0..res.done]);
}
