// Test root: pulls in every module's tests.
comptime {
    _ = @import("src/fake.zig");
    _ = @import("src/wasm.zig");
}
