//! Native CLI: open the first ACR122U and report tags as they come and go,
//! like the web client's Auto-read. `--once` waits for a single tag, prints
//! its UID and exits, for use in scripts.
//!
//! Events go to stdout, one per line, so the output can be piped:
//!
//!   TAG 04:0A:40:72:8C:58:85
//!   REMOVED 04:0A:40:72:8C:58:85
//!
//! With `--json` each line is a JSON object instead (NDJSON), for scripts:
//!
//!   {"event":"ready","reader":"ACR122U","firmware":"32010607","time":"…"}
//!   {"event":"tag","uid":"04:0A:40:72:8C:58:85","sak":"08","time":"…"}
//!   {"event":"removed","uid":"04:0A:40:72:8C:58:85","time":"…"}
//!   {"event":"error","error":"Io","time":"…"}
//!
//! `time` is UTC in RFC 3339 with milliseconds. Status messages go to stderr.

const std = @import("std");

const fake = @import("fake.zig");
const identicon = @import("identicon.zig");
const libusb = @import("libusb.zig");
const protocol = @import("protocol.zig");
const term = @import("term.zig");

const poll_interval_ms = 300;

/// Set by Ctrl+C (SIGINT) or SIGTERM; the poll loop then turns the LEDs off
/// and exits, so the reader doesn't keep claiming someone is listening.
var stop_requested: std.atomic.Value(bool) = .init(false);

fn onStopSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installStopHandler() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

fn stopping() bool {
    return stop_requested.load(.acquire);
}

const Options = struct {
    once: bool = false,
    fake: bool = false,
    demo: bool = false,
    flash: bool = true,
    beep: bool = true,
    json: bool = false,
    icons: bool = true,
};

fn usage() void {
    std.debug.print(
        \\Usage: tapwire [--once] [--json] [--fake | --demo] [--no-flash] [--no-beep] [--no-icons]
        \\
        \\Reports NFC tags on an ACR122U as they arrive and leave (Ctrl+C quits).
        \\
        \\  --once       wait for one tag, print its UID and exit
        \\  --json       print events as JSON, one object per line
        \\  --fake       use the software ACR122U instead of real hardware
        \\  --demo       software ACR122U whose tags come and go on a 13 s loop
        \\  --no-flash   don't flash the green LED on a new tag
        \\  --no-beep    don't beep on a new tag
        \\  --no-icons   don't draw tag identicons (also off when piped or NO_COLOR is set)
        \\  --help       show this help
        \\
    , .{});
}

/// Writes a UID as colon-separated uppercase hex, e.g. 04:0A:40:72.
fn writeUid(w: *std.Io.Writer, uid: []const u8) !void {
    for (uid, 0..) |b, i| {
        if (i != 0) try w.writeByte(':');

        try w.print("{X:0>2}", .{b});
    }
}

/// Writes `time` as UTC RFC 3339 with milliseconds: 2026-12-01T15:04:05.123Z.
fn writeTime(w: *std.Io.Writer, io: std.Io) !void {
    const ms: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
    const secs: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year_day = secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = secs.getDaySeconds();

    try w.print("{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
        ms % 1000,
    });
}

/// Writes one event line, as text or as a JSON object.
const Events = struct {
    w: *std.Io.Writer,
    io: std.Io,
    json: bool,
    /// Draw each tag's identicon next to text events (terminal only).
    icons: bool,
    /// The last icon was followed by a blank line, which doubles as the
    /// space above the next one, unless other output came in between.
    spaced: bool = false,
    /// Line count of other output on the terminal (the fake reader's log on
    /// stderr), and its value when the last icon was drawn.
    other_lines: ?*const usize = null,
    other_lines_seen: usize = 0,

    /// A text event: `LABEL uid`, or with icons the tag's identicon with the
    /// label beside its middle and a blank line above and below.
    /// `dim` marks a tag that has left: faded icon and faint text, like the
    /// grey "Tag removed" entries on the web page.
    fn line(self: *Events, label: []const u8, uid: []const u8, dim: bool) !void {
        if (!self.icons) {
            try self.w.print("{s} ", .{label});
            try writeUid(self.w, uid);
            try self.w.writeByte('\n');

            return self.w.flush();
        }

        const m = identicon.model(uid);
        const other = if (self.other_lines) |n| n.* else 0;

        if (!self.spaced or other != self.other_lines_seen) try self.w.writeByte('\n');

        for (0..identicon.lines) |i| {
            try identicon.writeRow(self.w, m, i, dim);

            if (i == identicon.lines / 2) { // beside the tile's middle
                try self.w.print("  {s}{s} ", .{ if (dim) "\x1b[2m" else "", label });
                try writeUid(self.w, uid);

                if (dim) try self.w.writeAll("\x1b[0m");
            }

            try self.w.writeByte('\n');
        }

        try self.w.writeByte('\n');

        self.spaced = true;
        self.other_lines_seen = if (self.other_lines) |n| n.* else 0;

        try self.w.flush();
    }

    fn ready(self: Events, reader: []const u8, firmware: []const u8) !void {
        if (!self.json) return; // text mode reports this on stderr

        try self.w.print("{{\"event\":\"ready\",\"reader\":\"{s}\",\"firmware\":\"", .{reader});

        for (firmware) |b| try self.w.print("{x:0>2}", .{b});

        try self.end();
    }

    fn tag(self: *Events, uid: []const u8, sak: u8) !void {
        if (self.json) {
            try self.w.writeAll("{\"event\":\"tag\",\"uid\":\"");
            try writeUid(self.w, uid);
            try self.w.print("\",\"sak\":\"{x:0>2}", .{sak});

            return self.end();
        }

        try self.line("TAG", uid, false);
    }

    fn removed(self: *Events, uid: []const u8) !void {
        if (self.json) {
            try self.w.writeAll("{\"event\":\"removed\",\"uid\":\"");
            try writeUid(self.w, uid);

            return self.end();
        }

        try self.line("REMOVED", uid, true);
    }

    fn failed(self: Events, err: anyerror) !void {
        if (!self.json) return; // text mode reports this on stderr

        try self.w.print("{{\"event\":\"error\",\"error\":\"{s}", .{@errorName(err)});
        try self.end();
    }

    /// Closes the current string field, adds the time and ends the line.
    fn end(self: Events) !void {
        try self.w.writeAll("\",\"time\":\"");
        try writeTime(self.w, self.io);
        try self.w.writeAll("\"}\n");
        try self.w.flush();
    }
};

const Read = struct {
    uid: []const u8,
    sak: u8,
};

/// One poll: the tag in the field, or null. Copies the UID into `uid_buf`.
fn readTag(dev: *protocol.Device, uid_buf: *[10]u8) !?Read {
    var out: [protocol.max_frame]u8 = undefined;

    const resp = dev.poll(&out) catch |e| switch (e) {
        // The reader answers a quiet field with a mute or bad status.
        error.Status, error.Timeout => return null,
        else => return e,
    };
    const target = protocol.parseTarget(resp) catch |e| switch (e) {
        error.NoTarget => return null,
        else => return e,
    };

    if (target.uid.len > uid_buf.len) return error.Protocol;

    @memcpy(uid_buf[0..target.uid.len], target.uid);
    dev.release() catch {};

    return .{ .uid = uid_buf[0..target.uid.len], .sak = target.sel_res };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var opts: Options = .{};

    term.init(io, init.environ_map);

    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();

    _ = args.next(); // argv0

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--once")) {
            opts.once = true;
        } else if (std.mem.eql(u8, arg, "--no-icons")) {
            opts.icons = false;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, arg, "--fake")) {
            opts.fake = true;
        } else if (std.mem.eql(u8, arg, "--demo")) {
            opts.fake = true;
            opts.demo = true;
        } else if (std.mem.eql(u8, arg, "--no-flash")) {
            opts.flash = false;
        } else if (std.mem.eql(u8, arg, "--no-beep")) {
            opts.beep = false;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            usage();

            return;
        } else {
            term.print(.err, "tapwire: unknown option: {s}", .{arg});
            usage();
            std.process.exit(2);
        }
    }

    var real: libusb.Native = .{};
    defer real.close();

    var fake_reader: fake.Reader = .{};
    var usb: protocol.Usb = undefined;

    if (opts.fake) {
        if (opts.demo) fake_reader.demo = .init(io);

        fake_reader.log_feedback = true; // stand-in for the LEDs and buzzer, on stderr
        fake_reader.log_prefix = "tapwire";
        fake_reader.log_tags = false; // the TAG/REMOVED events already show them
        usb = fake_reader.usb();
    } else {
        real = libusb.Native.open() catch |e| {
            libusb.reportOpenError("tapwire: ", e);
            std.process.exit(1);
        };
        usb = real.usb();
    }

    var stdout_buf: [256]u8 = undefined;
    // Streaming, not positional: with `>log 2>&1` stdout and stderr share one
    // file, and positional writes would overwrite the stderr lines.
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);

    // Identicons only for a person at a color terminal: not in JSON, not
    // when piped, and not with NO_COLOR (https://no-color.org) set.
    const icons = !opts.json and opts.icons and
        (std.Io.File.stdout().isTty(io) catch false) and
        init.environ_map.get("NO_COLOR") == null;

    var events: Events = .{
        .w = &stdout.interface,
        .io = io,
        .json = opts.json,
        .icons = icons,
        .other_lines = if (opts.fake) &fake_reader.log_lines else null,
    };

    var dev = protocol.Device.init(usb);
    var fw_buf: [protocol.max_frame]u8 = undefined;

    const fw = blk: {
        dev.setup() catch |e| break :blk e;

        break :blk dev.firmwareVersion(&fw_buf);
    } catch |e| {
        term.print(.err, "tapwire: reader setup failed ({s})", .{@errorName(e)});
        try events.failed(e);
        std.process.exit(1);
    };
    const reader_name = if (opts.fake) "software ACR122U" else "ACR122U";

    // LEDs show state at the reader: red while polling, green while a tag is
    // present, off once nothing is listening. Cosmetic, so best effort.
    installStopHandler();

    var fw_text: [3 * 8]u8 = undefined;
    var fw_len: usize = 0;

    for (fw[0..@min(fw.len, 8)]) |b| {
        fw_len += (std.fmt.bufPrint(fw_text[fw_len..], " {x:0>2}", .{b}) catch unreachable).len;
    }

    term.print(.muted, "tapwire: {s}, PN532 firmware{s}", .{ reader_name, fw_text[0..fw_len] });
    term.print(.muted, "tapwire: {s}", .{if (opts.once) "waiting for a tag" else "waiting for tags (Ctrl+C to quit)"});
    try events.ready(reader_name, fw);
    dev.indicate(.ready, false, false) catch {};

    // The tag currently in the field, to report only changes.
    var present_buf: [10]u8 = undefined;
    var present: ?[]const u8 = null;

    while (true) {
        var uid_buf: [10]u8 = undefined;

        if (stopping()) break;

        const read = readTag(&dev, &uid_buf) catch |e| {
            if (stopping()) break; // Ctrl+C interrupted the transfer

            term.print(.err, "tapwire: reader error ({s})", .{@errorName(e)});
            dev.indicate(.failed, false, false) catch {};
            try events.failed(e);
            std.process.exit(1);
        };
        const uid: ?[]const u8 = if (read) |r| r.uid else null;

        const changed = if (uid) |u|
            present == null or !std.mem.eql(u8, present.?, u)
        else
            present != null;

        if (changed) {
            if (uid) |u| {
                try events.tag(u, read.?.sak);

                dev.indicate(.present, opts.flash, opts.beep) catch |e| {
                    term.print(.err, "tapwire: LED/buzzer failed ({s})", .{@errorName(e)});
                };

                if (opts.once) {
                    // Let the flash and beep finish before going dark.
                    io.sleep(.fromMilliseconds(poll_interval_ms), .awake) catch {};

                    break;
                }

                @memcpy(present_buf[0..u.len], u);

                present = present_buf[0..u.len];
            } else {
                try events.removed(present.?);

                present = null;

                dev.indicate(.ready, false, false) catch {};
            }
        }

        io.sleep(.fromMilliseconds(poll_interval_ms), .awake) catch {};
    }

    // Print nothing after Ctrl+C: it also stops the rest of a pipeline (or
    // the `zig build run` runner), and the shell shows its prompt before we
    // finish, so any output would land after it. That includes the fake
    // reader's narration of the LEDs going off.
    if (stopping()) fake_reader.log_feedback = false;

    dev.ledsOff() catch {};
}
