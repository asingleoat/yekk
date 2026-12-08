//! Scalar reference sampler for opaque TIFF pixels. Coordinates are measured
//! from the top-left edge. Output is premultiplied linear sRGB RGBA16.
const std = @import("std");
const builtin = @import("builtin");

pub const Format = enum {
    srgb8,
    linear16,

    fn stride(self: Format) usize {
        return if (self == .srgb8) 4 else 8;
    }
};

const Content = struct { width: f64, height: f64 };

pub const Source = struct {
    pixels: []const u8,
    width: usize,
    height: usize,
    row_bytes: usize,
    format: Format,
    // A reduced image can end partway through its last sample.
    content: ?Content = null,
};

pub const View = struct {
    width: usize,
    height: usize,
    scale: f64,
    origin_x: f64,
    origin_y: f64,
};

const RGB = @Vector(3, f32);
const table = blk: {
    @setEvalBranchQuota(200000);
    var values: [256]f32 = undefined;
    for (&values, 0..) |*v, i| {
        const encoded: f64 = @as(f64, @floatFromInt(i)) / 255;
        v.* = @floatCast(if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f64, (encoded + 0.055) / 1.055, 2.4));
    }
    break :blk values;
};

const linear16_from_srgb8 = blk: {
    var values: [256]u16 = undefined;
    for (&values, table) |*value, linear| value.* = @intFromFloat(@round(linear * 65535));
    break :blk values;
};

const CopySpan = struct {
    source: usize,
    dest: usize,
    count: usize,

    fn clipped(origin: f64, source_extent: usize, dest_extent: usize) CopySpan {
        const source: usize = @intFromFloat(@min(@as(f64, @floatFromInt(source_extent)), @max(0, -origin)));
        const dest: usize = @intFromFloat(@min(@as(f64, @floatFromInt(dest_extent)), @max(0, origin)));
        return .{ .source = source, .dest = dest, .count = @min(source_extent - source, dest_extent - dest) };
    }
};

fn actualSize(comptime format: Format, source: Source, view: View, dest: [][4]u16, cancel: ?*const std.atomic.Value(bool)) error{Cancelled}!void {
    const x = CopySpan.clipped(view.origin_x, source.width, view.width);
    const y = CopySpan.clipped(view.origin_y, source.height, view.height);
    for (0..view.height) |row| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const output = dest[row * view.width ..][0..view.width];
        if (row < y.dest or row - y.dest >= y.count) {
            @memset(output, @splat(0));
            continue;
        }
        const pixels = sourceRow(source, y.source + row - y.dest)[x.source * format.stride() ..][0 .. x.count * format.stride()];
        @memset(output[0..x.dest], @splat(0));
        @memset(output[x.dest + x.count ..], @splat(0));
        const copy = output[x.dest..][0..x.count];
        switch (format) {
            .srgb8 => for (copy, 0..) |*pixel, col| {
                const rgb = pixels[col * 4 ..][0..3];
                pixel.* = .{ linear16_from_srgb8[rgb[0]], linear16_from_srgb8[rgb[1]], linear16_from_srgb8[rgb[2]], 65535 };
            },
            .linear16 => @memcpy(std.mem.sliceAsBytes(copy), pixels),
        }
    }
}

fn linearPixel(comptime format: Format, row: []const u8, x: usize) RGB {
    const p = row[x * format.stride() ..][0..format.stride()];
    return switch (format) {
        .srgb8 => .{ table[p[0]], table[p[1]], table[p[2]] },
        .linear16 => .{
            @as(f32, @floatFromInt(std.mem.readInt(u16, p[0..2], builtin.cpu.arch.endian()))) / 65535,
            @as(f32, @floatFromInt(std.mem.readInt(u16, p[2..4], builtin.cpu.arch.endian()))) / 65535,
            @as(f32, @floatFromInt(std.mem.readInt(u16, p[4..6], builtin.cpu.arch.endian()))) / 65535,
        },
    };
}

fn sourceRow(source: Source, y: usize) []const u8 {
    return source.pixels[y * source.row_bytes ..][0 .. source.width * source.format.stride()];
}

const Span = struct {
    first: usize,
    end: usize,
    low: f64,
    high: f64,

    fn clipped(low: f64, high: f64, extent: f64) ?Span {
        const l = @max(0, low);
        const h = @min(extent, high);
        if (!(l < h)) return null;
        return .{ .first = @intFromFloat(@floor(l)), .end = @intFromFloat(@ceil(h)), .low = l, .high = h };
    }

    fn weight(self: Span, pixel: usize) f32 {
        const start: f64 = @floatFromInt(pixel);
        return @floatCast(@min(self.high, start + 1) - @max(self.low, start));
    }
};

const Sample = struct {
    rgb: RGB = @splat(0),
    alpha: f32 = 0,

    fn encode(self: Sample) [4]u16 {
        const source: @Vector(4, f32) = .{ self.rgb[0], self.rgb[1], self.rgb[2], self.alpha };
        const limited = @min(@as(@Vector(4, f32), @splat(1)), @max(@as(@Vector(4, f32), @splat(0)), source));
        return @as(@Vector(4, u16), @intFromFloat(@round(limited * @as(@Vector(4, f32), @splat(65535)))));
    }
};

fn box(comptime format: Format, source: Source, x: Span, y: Span, measure: f64) Sample {
    var color: RGB = @splat(0);
    for (y.first..y.end) |row| {
        const pixels = sourceRow(source, row);
        var horizontal: RGB = @splat(0);
        for (x.first..x.end) |column| horizontal += linearPixel(format, pixels, column) * @as(RGB, @splat(x.weight(column)));
        color += horizontal * @as(RGB, @splat(y.weight(row)));
    }
    return .{
        .rgb = color / @as(RGB, @splat(@floatCast(measure))),
        .alpha = @floatCast((x.high - x.low) * (y.high - y.low) / measure),
    };
}

fn magnify(comptime format: Format, source: Source, x: f64, y: f64) Sample {
    const w: f64 = @floatFromInt(source.width);
    const h: f64 = @floatFromInt(source.height);
    const content: Content = source.content orelse .{ .width = w, .height = h };
    if (!(x >= 0 and x < content.width and y >= 0 and y < content.height)) return .{};
    const sx = std.math.clamp(x - 0.5, 0, w - 1);
    const sy = std.math.clamp(y - 0.5, 0, h - 1);
    const ix: usize = @intFromFloat(sx);
    const iy: usize = @intFromFloat(sy);
    const next_x = @min(ix + 1, source.width - 1);
    const tx: RGB = @splat(@floatCast(sx - @floor(sx)));
    const ty: RGB = @splat(@floatCast(sy - @floor(sy)));
    const top = sourceRow(source, iy);
    const bottom = sourceRow(source, @min(iy + 1, source.height - 1));
    const a = linearPixel(format, top, ix);
    const b = linearPixel(format, bottom, ix);
    const upper = a + (linearPixel(format, top, next_x) - a) * tx;
    const lower = b + (linearPixel(format, bottom, next_x) - b) * tx;
    return .{ .rgb = upper + (lower - upper) * ty, .alpha = 1 };
}

pub fn render(source: Source, view: View, dest: [][4]u16, cancel: ?*const std.atomic.Value(bool)) error{ InvalidView, Cancelled }!void {
    if (source.width == 0 or source.height == 0 or view.width == 0 or view.height == 0 or
        view.scale <= 0 or !std.math.isFinite(view.scale) or !std.math.isFinite(view.origin_x) or !std.math.isFinite(view.origin_y)) return error.InvalidView;
    const row_bytes = std.math.mul(usize, source.width, source.format.stride()) catch return error.InvalidView;
    const source_bytes = std.math.mul(usize, source.row_bytes, source.height) catch return error.InvalidView;
    const output_count = std.math.mul(usize, view.width, view.height) catch return error.InvalidView;
    if (source.row_bytes < row_bytes or source.pixels.len < source_bytes or dest.len != output_count) return error.InvalidView;
    if (source.content) |size| {
        const width: f64 = @floatFromInt(source.width);
        const height: f64 = @floatFromInt(source.height);
        if (!(@ceil(size.width) == width and @ceil(size.height) == height)) return error.InvalidView;
    }
    const step = 1 / view.scale;
    if (!std.math.isFinite(step * step)) return error.InvalidView;
    const integer_copy = source.content == null and step == 1 and @floor(view.origin_x) == view.origin_x and @floor(view.origin_y) == view.origin_y;
    switch (source.format) {
        inline else => |format| if (integer_copy)
            try actualSize(format, source, view, dest, cancel)
        else
            try rasterize(format, source, view, step, dest, cancel),
    }
}

fn rasterize(comptime format: Format, source: Source, view: View, step: f64, dest: [][4]u16, cancel: ?*const std.atomic.Value(bool)) error{Cancelled}!void {
    const content: Content = source.content orelse .{ .width = @floatFromInt(source.width), .height = @floatFromInt(source.height) };
    for (0..view.height) |row| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const y = (@as(f64, @floatFromInt(row)) - view.origin_y) * step;
        const output = dest[row * view.width ..][0..view.width];
        if (step < 1 or (step == 1 and source.content == null)) {
            for (output, 0..) |*pixel, col| {
                const x = (@as(f64, @floatFromInt(col)) - view.origin_x) * step;
                pixel.* = magnify(format, source, x + 0.5 * step, y + 0.5 * step).encode();
            }
        } else if (Span.clipped(y, y + step, content.height)) |span_y| {
            for (output, 0..) |*pixel, col| {
                const x = (@as(f64, @floatFromInt(col)) - view.origin_x) * step;
                const result = if (Span.clipped(x, x + step, content.width)) |span_x| box(format, source, span_x, span_y, step * step) else Sample{};
                pixel.* = result.encode();
            }
        } else {
            @memset(output, @splat(0));
        }
    }
}

test "box filtration mixes sRGB in linear light and tracks coverage" {
    const pixels = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255 };
    const source: Source = .{ .pixels = &pixels, .width = 2, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [1][4]u16 = undefined;
    try render(source, .{ .width = 1, .height = 1, .scale = 0.5, .origin_x = 0, .origin_y = 0 }, &output, null);
    try std.testing.expectEqual([4]u16{ 32768, 32768, 32768, 65535 }, output[0]);
    try render(source, .{ .width = 1, .height = 1, .scale = 0.5, .origin_x = 0.5, .origin_y = 0 }, &output, null);
    try std.testing.expectEqual([4]u16{ 0, 0, 0, 32768 }, output[0]);
}

test "actual size respects padded rows" {
    const pixels = [_]u8{ 255, 0, 0, 255, 1, 2, 255, 0, 0, 255, 0, 255, 8, 9, 10, 11 };
    const source: Source = .{ .pixels = &pixels, .width = 1, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [2][4]u16 = undefined;
    try render(source, .{ .width = 1, .height = 2, .scale = 1, .origin_x = 0, .origin_y = 0 }, &output, null);
    try std.testing.expectEqual([4]u16{ 65535, 0, 0, 65535 }, output[0]);
    try std.testing.expectEqual([4]u16{ 0, 65535, 0, 65535 }, output[1]);
}

test "actual-size pans clip whole pixels and leave transparent margins" {
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
    const source: Source = .{ .pixels = &pixels, .width = 2, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [6][4]u16 = undefined;
    try render(source, .{ .width = 3, .height = 2, .scale = 1, .origin_x = 1, .origin_y = -1 }, &output, null);
    try std.testing.expectEqualSlices([4]u16, &.{
        .{ 0, 0, 0, 0 }, .{ 0, 0, 65535, 65535 }, .{ 65535, 65535, 65535, 65535 },
        .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 },         .{ 0, 0, 0, 0 },
    }, &output);
}

test "a partial last overview sample clips to the original image bounds" {
    const samples = [_]u16{ 65535, 65535, 65535, 65535, 65535, 65535, 65535, 65535 };
    const source: Source = .{
        .pixels = std.mem.asBytes(&samples),
        .width = 2,
        .height = 1,
        .row_bytes = 16,
        .format = .linear16,
        .content = .{ .width = 1.5, .height = 1 },
    };
    var output: [2][4]u16 = undefined;
    try render(source, .{ .width = 2, .height = 1, .scale = 1, .origin_x = 0, .origin_y = 0 }, &output, null);
    try std.testing.expectEqual([4]u16{ 65535, 65535, 65535, 65535 }, output[0]);
    try std.testing.expectEqual([4]u16{ 32768, 32768, 32768, 32768 }, output[1]);
}
