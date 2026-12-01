//! Native transport: ACR122 USB bulk endpoints through libusb-0.1.
//! Links against `libusb` (libusb-0.1); no C headers needed at build time.

const std = @import("std");
const core = @import("protocol.zig");
const libusb = @import("libusb_abi.zig");

pub const NativeUsb = struct {
    handle: ?*libusb.usb_dev_handle = null,
    ep_in: i32 = 0,
    ep_out: i32 = 0,
    max_packet: usize = 64,

    pub fn open() core.Error!NativeUsb {
        libusb.init();

        var self = NativeUsb{};
        var bus = libusb.busses();
        while (bus) |b| {
            var dev = b.devices;
            while (dev) |d| {
                const desc = d.descriptor;
                if (desc.idVendor == core.VID_ACS and core.isSupportedPid(desc.idProduct)) {
                    if (self.tryOpen(d)) return self;
                }
                dev = d.next;
            }
            bus = b.next;
        }
        return error.NoDevice;
    }

    fn tryOpen(self: *NativeUsb, dev: *libusb.usb_device) bool {
        const handle = libusb.open(dev) orelse return false;
        self.handle = handle;
        if (!libusb.claim(handle)) {
            libusb.close(handle);
            self.handle = null;
            return false;
        }

        const cfg = dev.config orelse return true;
        const iface = if (cfg.interface) |i| i[0] else return true;
        const alt = if (iface.altsetting) |a| a[0] else return true;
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
        const self: *NativeUsb = @ptrCast(@alignCast(ctx));
        const handle = self.handle orelse return error.Io;
        const n = libusb.write(handle, self.ep_out, bytes, timeout_ms);
        if (n < 0) return error.Io;
        const written: usize = @intCast(n);
        // libusb 0.1 bulk-write quirk: terminate a full packet with a ZLP.
        if (written % self.max_packet == 0) {
            _ = libusb.write(handle, self.ep_out, &.{}, timeout_ms);
        }
        return written;
    }

    fn readFn(ctx: *anyopaque, buf: []u8, timeout_ms: u32) anyerror!usize {
        const self: *NativeUsb = @ptrCast(@alignCast(ctx));
        const handle = self.handle orelse return error.Io;
        // Read one USB packet at a time; callers loop until the CCID frame is complete.
        const n = libusb.read(handle, self.ep_in, buf[0..@min(buf.len, self.max_packet)], timeout_ms);
        if (n < 0) return if (n == -110) error.Timeout else error.Io;
        return @intCast(n);
    }

    pub fn usb(self: *NativeUsb) core.Usb {
        return .{ .ctx = self, .writeFn = writeFn, .readFn = readFn };
    }

    pub fn close(self: *NativeUsb) void {
        if (self.handle) |h| {
            libusb.release(h);
            libusb.close(h);
            self.handle = null;
        }
    }
};
