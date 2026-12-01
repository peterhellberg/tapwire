//! Terminal identicons for tag UIDs: the same pattern and Apollo colors as
//! web/identicon.js, drawn with half-block characters in 24-bit color so a
//! card looks the same in the CLI as on the page.
//!
//! Keep `model` in step with `identiconModel` in web/identicon.js; the test
//! vectors below were generated from the JavaScript version.

const std = @import("std");

pub const grid = 5;
const half = (grid + 1) / 2;

/// Apollo's six chromatic ramps, darkest to lightest (see web/identicon.js).
pub const ramps = [6][6]u24{
    .{ 0x172038, 0x253a5e, 0x3c5e8b, 0x4f8fba, 0x73bed3, 0xa4dddb }, // blue
    .{ 0x19332d, 0x25562e, 0x468232, 0x75a743, 0xa8ca58, 0xd0da91 }, // green
    .{ 0x4d2b32, 0x7a4841, 0xad7757, 0xc09473, 0xd7b594, 0xe7d5b3 }, // tan
    .{ 0x341c27, 0x602c2c, 0x884b2b, 0xbe772b, 0xde9e41, 0xe8c170 }, // amber
    .{ 0x241527, 0x411d31, 0x752438, 0xa53030, 0xcf573c, 0xda863e }, // red
    .{ 0x1e1d39, 0x402751, 0x7a367b, 0xa23e8c, 0xc65197, 0xdf84a5 }, // magenta
};

pub const Cell = enum(u2) { empty = 0, body = 1, accent = 2 };

const min_body = 5; // of the 15 free cells, so no silhouette is a few dots

pub const Model = struct {
    ramp: u8,
    accent_ramp: u8,
    accent_row: u8,
    cells: [grid * grid]Cell,

    pub fn color(m: Model, cell: Cell) u24 {
        return switch (cell) {
            .empty => ramps[m.ramp][0],
            .body => ramps[m.ramp][4],
            .accent => ramps[m.accent_ramp][4],
        };
    }
};

/// 32-bit FNV-1a with a final avalanche, as in web/identicon.js.
fn fnv1a(bytes: []const u8, seed: u32) u32 {
    var h = seed;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x01000193;
    }
    h ^= h >> 16;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    h *%= 0xc2b2ae35;
    h ^= h >> 16;
    return h;
}

pub fn model(uid: []const u8) Model {
    const a = fnv1a(uid, 0x811c9dc5);
    const b = fnv1a(uid, 0x9e3779b9);
    const c = fnv1a(uid, 0x7f4a7c15);
    const n_ramps: u32 = ramps.len;
    const ramp: u8 = @intCast(a % n_ramps);
    const accent_ramp: u8 = @intCast((ramp + 1 + ((a >> 8) % (n_ramps - 1))) % n_ramps);

    // Silhouette: one bit per free cell (about half filled), mirrored. Too
    // sparse: add a center column, then a center cross.
    var shape: u15 = @truncate(b);
    if (@popCount(shape) < min_body) shape |= 0b100_100_100_100_100;
    if (@popCount(shape) < min_body) shape |= 0b000_000_111_000_000;

    var cells: [grid * grid]Cell = @splat(.empty);
    for (0..grid) |y| {
        for (0..half) |x| {
            // Three bits per row, the center column (x = 2) highest.
            const bit: u4 = @intCast(y * half + (half - 1 - x));
            if (shape & (@as(u15, 1) << bit) == 0) continue;
            cells[y * grid + x] = .body;
            cells[y * grid + (grid - 1 - x)] = .body;
        }
    }

    // Accent band: the filled cells of one row, starting from a hashed row
    // and moving down to the first row that has any.
    var accent_row: u8 = @intCast(c % grid);
    for (0..grid) |i| {
        const y = (accent_row + i) % grid;
        const row = cells[y * grid ..][0..grid];
        if (std.mem.indexOfNone(Cell, row, &.{.empty}) != null) {
            accent_row = @intCast(y);
            break;
        }
    }
    for (cells[@as(usize, accent_row) * grid ..][0..grid]) |*cell| {
        if (cell.* == .body) cell.* = .accent;
    }

    return .{ .ramp = ramp, .accent_ramp = accent_ramp, .accent_row = accent_row, .cells = cells };
}

/// Number of terminal lines `writeRow` covers: two pixel rows per line.
pub const lines = (grid + 1) / 2;

/// Writes line `line` (0..lines) of the icon: `grid` cells of "▀", the
/// foreground the upper pixel and the background the lower one, then resets
/// the colors. Rows past the grid use the tile color.
pub fn writeRow(w: *std.Io.Writer, m: Model, line: usize) !void {
    for (0..grid) |x| {
        const top = m.color(m.cells[(line * 2) * grid + x]);
        const bottom_y = line * 2 + 1;
        const bottom = if (bottom_y < grid) m.color(m.cells[bottom_y * grid + x]) else m.color(.empty);
        try w.print("\x1b[38;2;{d};{d};{d};48;2;{d};{d};{d}m\u{2580}", .{
            top >> 16,    (top >> 8) & 0xff,    top & 0xff,
            bottom >> 16, (bottom >> 8) & 0xff, bottom & 0xff,
        });
    }
    try w.writeAll("\x1b[0m");
}

test "model matches web/identicon.js" {
    const Vector = struct { uid: []const u8, ramp: u8, accent: u8, row: u8, cells: []const u8 };
    // Generated with identiconModel() from web/identicon.js.
    const vectors = [_]Vector{
        .{ .uid = &.{ 0x93, 0x1a, 0x12, 0x24 }, .ramp = 2, .accent = 0, .row = 2, .cells = "0000000000222220111001010" },
        .{ .uid = &.{ 0x04, 0x0a, 0x40, 0x72, 0x8c, 0x58, 0x85 }, .ramp = 4, .accent = 2, .row = 2, .cells = "0000010101200020000011111" },
        .{ .uid = &.{ 0xb3, 0x71, 0x0c, 0x5e }, .ramp = 4, .accent = 5, .row = 4, .cells = "1111111111000000000000200" },
        .{ .uid = &.{ 0x00, 0x00, 0x00, 0x00 }, .ramp = 3, .accent = 2, .row = 0, .cells = "0020011111010101111100000" },
        .{ .uid = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .ramp = 4, .accent = 5, .row = 3, .cells = "0111011011101012020211111" },
    };
    for (vectors) |v| {
        const m = model(v.uid);
        try std.testing.expectEqual(v.ramp, m.ramp);
        try std.testing.expectEqual(v.accent, m.accent_ramp);
        try std.testing.expectEqual(v.row, m.accent_row);
        for (v.cells, m.cells) |want, got| {
            try std.testing.expectEqual(want - '0', @backingInt(got));
        }
    }
}
