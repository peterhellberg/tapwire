//! Native transport: ACR122 USB bulk endpoints through libusb-0.1.
//! Links against `libusb` (libusb-0.1); no C headers needed at build time.

const std = @import("std");

const abi = @import("abi.zig");
const protocol = @import("protocol.zig");
const term = @import("term.zig");

pub const Native = struct {
    handle: ?*abi.usb_dev_handle = null,
    ep_in: i32 = 0,
    ep_out: i32 = 0,
    max_packet: usize = 64,

    pub fn open() protocol.Error!Native {
        abi.init();

        var self = Native{};
        var found = false;
        var bus = abi.busses();

        while (bus) |b| {
            var dev = b.devices;

            while (dev) |d| {
                const desc = d.descriptor;

                if (desc.idVendor == protocol.VID_ACS and protocol.isSupportedPid(desc.idProduct)) {
                    found = true;

                    if (self.tryOpen(d)) return self;
                }

                dev = d.next;
            }

            bus = b.next;
        }

        return if (found) error.AccessDenied else error.NoDevice;
    }

    fn tryOpen(self: *Native, dev: *abi.usb_device) bool {
        const handle = abi.open(dev) orelse return false;

        self.handle = handle;

        if (!abi.claim(handle)) {
            abi.close(handle);

            self.handle = null;

            return false;
        }

        if (!self.findEndpoints(dev)) {
            self.close();

            return false;
        }

        return true;
    }

    fn findEndpoints(self: *Native, dev: *abi.usb_device) bool {
        const cfg = dev.config orelse return false;
        const iface = if (cfg.interface) |i| i[0] else return false;
        const alt = if (iface.altsetting) |a| a[0] else return false;

        var i: usize = 0;

        while (i < alt.bNumEndpoints) : (i += 1) {
            const ep = alt.endpoint orelse break;
            const e = ep[i];

            if ((e.bmAttributes & 0x03) != 2) continue; // bulk only

            const addr = e.bEndpointAddress;

            if ((addr & 0x80) != 0) {
                self.ep_in = addr;
            } else {
                self.ep_out = addr;
                self.max_packet = @max(1, e.wMaxPacketSize);
            }
        }

        return self.ep_in != 0 and self.ep_out != 0;
    }

    fn writeFn(ctx: *anyopaque, bytes: []const u8, timeout_ms: u32) anyerror!usize {
        const self: *Native = @ptrCast(@alignCast(ctx));
        const handle = self.handle orelse return error.Io;
        const n = abi.write(handle, self.ep_out, bytes, timeout_ms);

        if (n < 0) return error.Io;

        const written: usize = @intCast(n);

        if (written != bytes.len) return error.Io;

        // Terminate a full packet with a ZLP. libusb-0.1 (including the
        // libusb-compat layer used on macOS) does not add one itself.
        if (written != 0 and written % self.max_packet == 0) {
            if (abi.write(handle, self.ep_out, &.{}, timeout_ms) < 0) return error.Io;
        }

        return written;
    }

    fn readFn(ctx: *anyopaque, buf: []u8, timeout_ms: u32) anyerror!usize {
        const self: *Native = @ptrCast(@alignCast(ctx));
        const handle = self.handle orelse return error.Io;
        // Read one USB packet at a time; callers loop until the CCID frame is complete.
        const n = abi.read(handle, self.ep_in, buf[0..@min(buf.len, self.max_packet)], timeout_ms);

        if (n < 0) return if (n == -110) error.Timeout else error.Io;

        return @intCast(n);
    }

    pub fn usb(self: *Native) protocol.Usb {
        return .{ .ctx = self, .writeFn = writeFn, .readFn = readFn };
    }

    pub fn close(self: *Native) void {
        if (self.handle) |h| {
            abi.release(h);
            abi.close(h);

            self.handle = null;
        }
    }
};

/// Explain a failed open instead of blaming the cable for a permission problem.
pub fn reportOpenError(prefix: []const u8, e: protocol.Error) void {
    switch (e) {
        error.AccessDenied => {
            term.print(.err, "{s}ACR122U PICC Interface found, but interface 0 could not be claimed.", .{prefix});
            term.print(.err, "{s}On macOS, run with sudo so libusb can detach the system CCID driver.", .{prefix});
        },
        error.NoDevice => term.print(.err, "{s}no ACR122U PICC Interface found (check the USB connection)", .{prefix}),
        else => term.print(.err, "{s}could not open ACR122U PICC Interface ({s})", .{ prefix, @errorName(e) }),
    }
}
