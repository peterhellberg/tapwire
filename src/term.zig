//! Colored stderr for the CLI and the proxy: routine status in grey, errors
//! in red (Apollo colors, as on the web page), so the lines that matter
//! stand out. Plain unless stderr is a terminal and NO_COLOR is unset.

const std = @import("std");

pub const Style = enum {
    /// Status and the fake reader's simulated hardware.
    muted,
    /// Something went wrong.
    err,

    fn sgr(style: Style) []const u8 {
        return switch (style) {
            .muted => "\x1b[38;2;129;151;150m", // Apollo grey 6, the page's --muted
            .err => "\x1b[38;2;207;87;60m", // Apollo red 4, the page's --err
        };
    }
};

var color: bool = false;

/// Decide once, at start-up, whether stderr gets colors.
pub fn init(io: std.Io, environ: *const std.process.Environ.Map) void {
    color = (std.Io.File.stderr().isTty(io) catch false) and environ.get("NO_COLOR") == null;
}

/// Print one styled line to stderr. `fmt` has no trailing newline.
///
/// The whole line, color codes and newline included, goes out in a single
/// write: stderr shares the terminal with stdout (and with whatever stdout
/// is piped into), and a line written in pieces can be split by their
/// output. Each line also gets its own color and reset, since a color left
/// on across a line break is dropped by some terminals.
pub fn print(style: Style, comptime fmt: []const u8, args: anytype) void {
    comptime if (std.mem.indexOfScalar(u8, fmt, '\n') != null) @compileError("one line per call, without the newline");
    var buf: [512]u8 = undefined;

    const line = if (color)
        std.fmt.bufPrint(&buf, "{s}" ++ fmt ++ "\x1b[0m\n", .{style.sgr()} ++ args)
    else
        std.fmt.bufPrint(&buf, fmt ++ "\n", args);

    std.debug.print("{s}", .{line catch "(log line too long)\n"});
}
