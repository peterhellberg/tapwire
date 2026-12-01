//! Minimal libusb-0.1 ABI (usb.h) declarations. Only the parts the driver uses.
//! Structs are `extern` so their C layout matches libusb-0.1 exactly.

const std = @import("std");

/// libusb-0.1 declares `char dirname[PATH_MAX + 1]` / `filename[PATH_MAX + 1]`.
/// PATH_MAX is 4096 on Linux but 1024 on macOS/BSD; getting this wrong shifts
/// every later field of `usb_bus` and `usb_device`.
const path_buf_len = std.c.PATH_MAX + 1;

pub const usb_device_descriptor = extern struct {
    bLength: u8,
    bDescriptorType: u8,
    bcdUSB: u16,
    bDeviceClass: u8,
    bDeviceSubClass: u8,
    bDeviceProtocol: u8,
    bMaxPacketSize0: u8,
    idVendor: u16,
    idProduct: u16,
    bcdDevice: u16,
    iManufacturer: u8,
    iProduct: u8,
    iSerialNumber: u8,
    bNumConfigurations: u8,
};

pub const usb_endpoint_descriptor = extern struct {
    bLength: u8,
    bDescriptorType: u8,
    bEndpointAddress: u8,
    bmAttributes: u8,
    wMaxPacketSize: u16,
    bInterval: u8,
    bRefresh: u8,
    bSynchAddress: u8,
    extra: ?[*]u8,
    extralen: i32,
};

pub const usb_interface_descriptor = extern struct {
    bLength: u8,
    bDescriptorType: u8,
    bInterfaceNumber: u8,
    bAlternateSetting: u8,
    bNumEndpoints: u8,
    bInterfaceClass: u8,
    bInterfaceSubClass: u8,
    bInterfaceProtocol: u8,
    iInterface: u8,
    endpoint: ?[*]usb_endpoint_descriptor,
    extra: ?[*]u8,
    extralen: i32,
};

pub const usb_interface = extern struct {
    altsetting: ?[*]usb_interface_descriptor,
    num_altsetting: i32,
};

pub const usb_config_descriptor = extern struct {
    bLength: u8,
    bDescriptorType: u8,
    wTotalLength: u16,
    bNumInterfaces: u8,
    bConfigurationValue: u8,
    iConfiguration: u8,
    bmAttributes: u8,
    MaxPower: u8,
    interface: ?[*]usb_interface,
    extra: ?[*]u8,
    extralen: i32,
};

pub const usb_bus = extern struct {
    next: ?*usb_bus,
    prev: ?*usb_bus,
    dirname: [path_buf_len]u8,
    devices: ?*usb_device,
    location: u32,
    root_dev: ?*usb_device,
};

pub const usb_device = extern struct {
    next: ?*usb_device,
    prev: ?*usb_device,
    filename: [path_buf_len]u8,
    bus: ?*usb_bus,
    descriptor: usb_device_descriptor,
    config: ?*usb_config_descriptor,
    dev: ?*anyopaque,
    devnum: u8,
    num_children: u8,
};

pub const usb_dev_handle = opaque {};

extern fn usb_init() void;
extern fn usb_find_busses() i32;
extern fn usb_find_devices() i32;
extern fn usb_get_busses() ?*usb_bus;
extern fn usb_open(dev: *usb_device) ?*usb_dev_handle;
extern fn usb_close(dev: *usb_dev_handle) i32;
extern fn usb_set_configuration(dev: *usb_dev_handle, configuration: i32) i32;
extern fn usb_claim_interface(dev: *usb_dev_handle, interface: i32) i32;
extern fn usb_release_interface(dev: *usb_dev_handle, interface: i32) i32;
extern fn usb_set_altinterface(dev: *usb_dev_handle, alternate: i32) i32;
extern fn usb_reset(dev: *usb_dev_handle) i32;
extern fn usb_clear_halt(dev: *usb_dev_handle, ep: i32) i32;
extern fn usb_detach_kernel_driver_np(dev: *usb_dev_handle, interface: i32) i32;
extern fn usb_bulk_write(dev: *usb_dev_handle, ep: i32, bytes: [*]const u8, size: i32, timeout: i32) i32;
extern fn usb_bulk_read(dev: *usb_dev_handle, ep: i32, bytes: [*]u8, size: i32, timeout: i32) i32;

pub fn init() void {
    usb_init();
    _ = usb_find_busses();
    _ = usb_find_devices();
}

pub fn busses() ?*usb_bus {
    return usb_get_busses();
}

pub fn open(dev: *usb_device) ?*usb_dev_handle {
    return usb_open(dev);
}

pub fn close(handle: *usb_dev_handle) void {
    _ = usb_close(handle);
}

pub fn claim(handle: *usb_dev_handle) bool {
    // The kernel already selected configuration 1; re-selecting it wedges
    // the ACR122's bulk endpoints. A system driver may own interface 0
    // (pn533_usb on Linux, the CCID driver on macOS), so detach it when the
    // first claim fails. libusb-compat exports the detach symbol on both
    // platforms; on macOS it needs root or a USB-capture entitlement.
    if (usb_claim_interface(handle, 0) >= 0) return true;

    _ = usb_detach_kernel_driver_np(handle, 0);

    return usb_claim_interface(handle, 0) >= 0;
}

pub fn release(handle: *usb_dev_handle) void {
    _ = usb_release_interface(handle, 0);
}

pub fn reset(handle: *usb_dev_handle) i32 {
    return usb_reset(handle);
}

pub fn clearHalt(handle: *usb_dev_handle, ep: i32) void {
    _ = usb_clear_halt(handle, ep);
}

pub fn write(handle: *usb_dev_handle, ep: i32, bytes: []const u8, timeout_ms: u32) i32 {
    return usb_bulk_write(handle, ep, bytes.ptr, @intCast(bytes.len), @intCast(timeout_ms));
}

pub fn read(handle: *usb_dev_handle, ep: i32, buf: []u8, timeout_ms: u32) i32 {
    return usb_bulk_read(handle, ep, buf.ptr, @intCast(buf.len), @intCast(timeout_ms));
}

test "libusb-0.1 bus/device layout follows the platform PATH_MAX" {
    // libusb-0.1 uses PATH_MAX + 1 for both path buffers. On macOS that is
    // 1025, not Linux's 4097; every field after it shifts accordingly.
    const after_path = std.mem.alignForward(usize, 16 + path_buf_len, @alignOf(?*usb_bus));
    try std.testing.expectEqual(after_path, @offsetOf(usb_bus, "devices"));
    try std.testing.expectEqual(after_path, @offsetOf(usb_device, "bus"));
}
