const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const optimize = b.option(
        std.lang.Optimize,
        "optimize",
        "Optimization mode (debug, safe, fast, small)",
    ) orelse .safe;

    // Native CLI (libusb-0.1).
    const native_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const native_exe = b.addExecutable(.{
        .name = "tapwire",
        .root_module = native_mod,
    });

    native_mod.linkSystemLibrary("usb", .{});
    b.installArtifact(native_exe);

    const run = b.addRunArtifact(native_exe);

    run.addPassthruArgs(); // zig build run -- <args>
    b.step("run", "Open the reader and poll for a tag").dependOn(&run.step);

    // Native HTTP bridge: lets browsers without usable WebUSB reach the reader.
    const proxy_mod = b.createModule(.{
        .root_source_file = b.path("src/proxy.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const proxy_exe = b.addExecutable(.{
        .name = "tapwire-proxy",
        .root_module = proxy_mod,
    });

    proxy_mod.linkSystemLibrary("usb", .{});
    b.installArtifact(proxy_exe);

    const run_proxy = b.addRunArtifact(proxy_exe);

    run_proxy.addPassthruArgs(); // zig build proxy -- --fake
    b.step("proxy", "Serve the reader over loopback HTTP for the browser").dependOn(&run_proxy.step);

    // Protocol tests, including the fake reader. No hardware needed.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);

    b.step("test", "Run protocol tests").dependOn(&run_tests.step);

    // Browser module: no libc, no imports, exported ABI for the JS glue.
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_mod = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
    });

    wasm_mod.export_symbol_names = &.{
        "tapwire_alloc",
        "tapwire_free",
        "tapwire_begin",
        "tapwire_feed",
        "tapwire_last_error",
        "tapwire_parse_target",
    };

    const wasm_exe = b.addExecutable(.{
        .name = "tapwire",
        .root_module = wasm_mod,
    });

    wasm_exe.entry = .disabled;

    b.installArtifact(wasm_exe);

    // Also place the module next to the web client so it loads as
    // "./tapwire.wasm" without reaching outside web/.
    const web_wasm = b.addUpdateSourceFiles();

    web_wasm.addCopyFileToSource(wasm_exe.getEmittedBin(), "web/tapwire.wasm");
    b.getInstallStep().dependOn(&web_wasm.step);

    // Serve web/ with live reload, using `live` from PATH
    // (go install github.com/peterhellberg/live@latest). Port 8764 sits next
    // to the proxy's 8765, and loopback-only matches the proxy's origin check.
    // Extra flags pass through and win: zig build web -- -open=false
    const live = b.addSystemCommand(&.{ "live", "-addr", "127.0.0.1:8764", "-root" });

    live.addDirectoryArg(b.path("web"));
    live.addPassthruArgs();
    live.step.dependOn(b.getInstallStep()); // web/tapwire.wasm must exist
    b.step("web", "Build, then serve web/ with the live server").dependOn(&live.step);
}
