// Test root: pulls in every module's tests.
comptime {
    _ = @import("src/fake.zig");
    _ = @import("src/identicon.zig");
    _ = @import("src/wasm.zig");
    _ = @import("src/proxy.zig");
    _ = @import("src/libusb_abi.zig");
}
