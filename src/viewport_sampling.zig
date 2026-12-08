//! Linear-light resampling of opaque packed RGB pixels. Coordinates are measured
//! from the top-left edge. Output is premultiplied linear sRGB RGBA16.
const std = @import("std");
const builtin = @import("builtin");

pub const Format = enum {
    srgb8,
    xrgb8,
    srgb16,
    linear16,

    pub fn stride(self: Format) usize {
        return switch (self) {
            .srgb8, .xrgb8 => 4,
            .srgb16, .linear16 => 8,
        };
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
    swap_axes: bool = false,
    flip_x: bool = false,
    flip_y: bool = false,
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

const srgb16_linear = blk: {
    // Interpolate between 12-bit knots when building the table. This keeps
    // the interpolation error below one 16-bit linear code value and removes
    // multiplies and interpolation from the inner loop.
    @setEvalBranchQuota(5_000_000);
    var knots: [4097]f64 = undefined;
    for (&knots, 0..) |*knot, i| {
        const encoded = @as(f64, @floatFromInt(i * 16)) / 65535;
        knot.* = if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f64, (encoded + 0.055) / 1.055, 2.4);
    }
    var values: [65536]f32 = undefined;
    for (&values, 0..) |*value, i| {
        const knot = i >> 4;
        const f = @as(f64, @floatFromInt(i & 15)) / 16;
        value.* = @floatCast(@min(1, knots[knot] + f * (knots[knot + 1] - knots[knot])));
    }
    break :blk values;
};

pub const CopySpan = struct {
    source: usize,
    dest: usize,
    count: usize,

    pub fn clipped(origin: f64, source_extent: usize, dest_extent: usize) CopySpan {
        const source: usize = @intFromFloat(@min(@as(f64, @floatFromInt(source_extent)), @max(0, -origin)));
        const dest: usize = @intFromFloat(@min(@as(f64, @floatFromInt(dest_extent)), @max(0, origin)));
        return .{ .source = source, .dest = dest, .count = @min(source_extent - source, dest_extent - dest) };
    }
};

fn linearPixel(comptime format: Format, row: []const u8, x: usize) RGB {
    const p = row[x * format.stride() ..][0..format.stride()];
    return switch (format) {
        .srgb8 => .{ table[p[0]], table[p[1]], table[p[2]] },
        .xrgb8 => .{ table[p[1]], table[p[2]], table[p[3]] },
        .srgb16, .linear16 => blk: {
            const endian = builtin.cpu.arch.endian();
            const r = std.mem.readInt(u16, p[0..2], endian);
            const g = std.mem.readInt(u16, p[2..4], endian);
            const b = std.mem.readInt(u16, p[4..6], endian);
            break :blk if (format == .srgb16)
                .{ srgb16_linear[r], srgb16_linear[g], srgb16_linear[b] }
            else
                @as(RGB, @floatFromInt(@as(@Vector(3, u16), .{ r, g, b }))) / @as(RGB, @splat(65535));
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

fn horizontal(comptime format: Format, pixels: []const u8, x: Span) RGB {
    const first = linearPixel(format, pixels, x.first);
    const last = x.end - 1;
    if (last == x.first) return first * @as(RGB, @splat(@floatCast(x.high - x.low)));
    const start_weight: RGB = @splat(@floatCast(@as(f64, @floatFromInt(x.first + 1)) - x.low));
    const end_weight: RGB = @splat(@floatCast(x.high - @as(f64, @floatFromInt(last))));
    var sum = first * start_weight + linearPixel(format, pixels, last) * end_weight;
    for (x.first + 1..last) |column| sum += linearPixel(format, pixels, column);
    return sum;
}

fn box(comptime format: Format, source: Source, x: Span, y: Span, measure: f64) Sample {
    const last = y.end - 1;
    const first = horizontal(format, sourceRow(source, y.first), x);
    const color: RGB = if (last == y.first)
        first * @as(RGB, @splat(@floatCast(y.high - y.low)))
    else block: {
        const start_weight: RGB = @splat(@floatCast(@as(f64, @floatFromInt(y.first + 1)) - y.low));
        const end_weight: RGB = @splat(@floatCast(y.high - @as(f64, @floatFromInt(last))));
        var sum = first * start_weight + horizontal(format, sourceRow(source, last), x) * end_weight;
        for (y.first + 1..last) |row| sum += horizontal(format, sourceRow(source, row), x);
        break :block sum;
    };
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

pub fn render(source: Source, view: View, dest: [][4]u16, workers: usize, cancel: ?*const std.atomic.Value(bool)) error{ InvalidView, Cancelled }!void {
    if (source.width == 0 or source.height == 0 or view.width == 0 or view.height == 0 or
        view.scale <= 0 or !std.math.isFinite(view.scale) or !std.math.isFinite(view.origin_x) or !std.math.isFinite(view.origin_y)) return error.InvalidView;
    const row_bytes = std.math.mul(usize, source.width, source.format.stride()) catch return error.InvalidView;
    const source_bytes = std.math.mul(usize, source.row_bytes, source.height) catch return error.InvalidView;
    const output_count = std.math.mul(usize, view.width, view.height) catch return error.InvalidView;
    if (source.row_bytes < row_bytes or source.pixels.len < source_bytes or dest.len != output_count or output_count > std.math.maxInt(isize)) return error.InvalidView;
    const width: f64 = @floatFromInt(source.width);
    const height: f64 = @floatFromInt(source.height);
    const content = source.content orelse Content{ .width = width, .height = height };
    if (!(@ceil(content.width) == width and @ceil(content.height) == height)) return error.InvalidView;
    const step = 1 / view.scale;
    if (!std.math.isFinite(step * step)) return error.InvalidView;
    const lanes = workerCount(source.width, source.height, view, workers);
    switch (source.format) {
        inline else => |format| if (view.swap_axes or view.flip_x or view.flip_y)
            try distribute(format, true, source, view, dest, content, step, lanes, cancel)
        else
            try distribute(format, false, source, view, dest, content, step, lanes, cancel),
    }
}

/// Allocate more lanes only when enough source pixels contribute to each job.
pub fn workerCount(width: usize, height: usize, view: View, available: usize) usize {
    const columns = @min(@as(f64, @floatFromInt(width)), @as(f64, @floatFromInt(view.width)) / view.scale);
    const rows = @min(@as(f64, @floatFromInt(height)), @as(f64, @floatFromInt(view.height)) / view.scale);
    const lanes = @min(@min(available, view.height), 32);
    return @intFromFloat(@max(1, @min(@as(f64, @floatFromInt(lanes)), @ceil(columns * rows / 2_000_000))));
}

fn distribute(comptime format: Format, comptime mapped: bool, source: Source, view: View, dest: [][4]u16, content: Content, step: f64, lanes: usize, cancel: ?*const std.atomic.Value(bool)) error{Cancelled}!void {
    const Work = struct {
        source: Source,
        view: View,
        output: Output,
        content: Content,
        step: f64,
        start: usize,
        end: usize,
        cancel: ?*const std.atomic.Value(bool),
        thread: ?std.Thread = null,
        cancelled: bool = false,

        fn run(self: *@This()) void {
            rasterize(format, mapped, self.source, self.view, self.output, self.content, self.step, self.start, self.end, self.cancel) catch {
                self.cancelled = true;
            };
        }
    };
    const output = Output.init(dest, view);
    var work: [32]Work = undefined;
    for (work[0..lanes], 0..) |*job, lane| job.* = .{
        .source = source,
        .view = view,
        .output = output,
        .content = content,
        .step = step,
        .start = view.height * lane / lanes,
        .end = view.height * (lane + 1) / lanes,
        .cancel = cancel,
    };
    @import("parallel").run(work[0..lanes], Work.run);
    for (work[0..lanes]) |job| if (job.cancelled) return error.Cancelled;
}

const Output = struct {
    pixels: [][4]u16,
    start: isize,
    column_step: isize,
    row_step: isize,

    fn init(pixels: [][4]u16, view: View) Output {
        const width: isize = @intCast(view.width);
        const height: isize = @intCast(view.height);
        const x: isize = if (view.swap_axes) height else 1;
        const y: isize = if (view.swap_axes) 1 else width;
        return .{
            .pixels = pixels,
            .start = (if (view.flip_x) (width - 1) * x else 0) + (if (view.flip_y) (height - 1) * y else 0),
            .column_step = if (view.flip_x) -x else x,
            .row_step = if (view.flip_y) -y else y,
        };
    }

    fn at(self: Output, comptime mapped: bool, row: usize, column: usize) *[4]u16 {
        const index = self.start + self.row_step * @as(isize, @intCast(row)) +
            (if (mapped) self.column_step else 1) * @as(isize, @intCast(column));
        return &self.pixels[@intCast(index)];
    }
};

fn rasterize(comptime format: Format, comptime mapped: bool, source: Source, view: View, output: Output, content: Content, step: f64, start: usize, end: usize, cancel: ?*const std.atomic.Value(bool)) error{Cancelled}!void {
    for (start..end) |row| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const y = (@as(f64, @floatFromInt(row)) - view.origin_y) * step;
        if (step < 1 or (step == 1 and source.content == null)) {
            for (0..view.width) |col| {
                const x = (@as(f64, @floatFromInt(col)) - view.origin_x) * step;
                output.at(mapped, row, col).* = magnify(format, source, x + 0.5 * step, y + 0.5 * step).encode();
            }
        } else if (Span.clipped(y, y + step, content.height)) |span_y| {
            for (0..view.width) |col| {
                const x = (@as(f64, @floatFromInt(col)) - view.origin_x) * step;
                const result = if (Span.clipped(x, x + step, content.width)) |span_x| box(format, source, span_x, span_y, step * step) else Sample{};
                output.at(mapped, row, col).* = result.encode();
            }
        } else if (mapped) {
            for (0..view.width) |col| output.at(true, row, col).* = @splat(0);
        } else {
            const pixels = output.pixels[row * view.width ..][0..view.width];
            @memset(pixels, @splat(0));
        }
    }
}

test "box filtration mixes sRGB in linear light and tracks coverage" {
    const pixels = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255 };
    const source: Source = .{ .pixels = &pixels, .width = 2, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [1][4]u16 = undefined;
    try render(source, .{ .width = 1, .height = 1, .scale = 0.5, .origin_x = 0, .origin_y = 0 }, &output, 1, null);
    try std.testing.expectEqual([4]u16{ 32768, 32768, 32768, 65535 }, output[0]);
    try render(source, .{ .width = 1, .height = 1, .scale = 0.5, .origin_x = 0.5, .origin_y = 0 }, &output, 1, null);
    try std.testing.expectEqual([4]u16{ 0, 0, 0, 32768 }, output[0]);
}

test "actual size respects padded rows" {
    const pixels = [_]u8{ 255, 0, 0, 255, 1, 2, 255, 0, 0, 255, 0, 255, 8, 9, 10, 11 };
    const source: Source = .{ .pixels = &pixels, .width = 1, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [2][4]u16 = undefined;
    try render(source, .{ .width = 1, .height = 2, .scale = 1, .origin_x = 0, .origin_y = 0 }, &output, 1, null);
    try std.testing.expectEqual([4]u16{ 65535, 0, 0, 65535 }, output[0]);
    try std.testing.expectEqual([4]u16{ 0, 65535, 0, 65535 }, output[1]);
}

test "actual-size pans clip whole pixels and leave transparent margins" {
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
    const source: Source = .{ .pixels = &pixels, .width = 2, .height = 2, .row_bytes = 8, .format = .srgb8 };
    var output: [6][4]u16 = undefined;
    try render(source, .{ .width = 3, .height = 2, .scale = 1, .origin_x = 1, .origin_y = -1 }, &output, 1, null);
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
    try render(source, .{ .width = 2, .height = 1, .scale = 1, .origin_x = 0, .origin_y = 0 }, &output, 1, null);
    try std.testing.expectEqual([4]u16{ 65535, 65535, 65535, 65535 }, output[0]);
    try std.testing.expectEqual([4]u16{ 32768, 32768, 32768, 32768 }, output[1]);
}

test "a quarter turn permutes filtered pixels after reduction" {
    const pixels = [_]u8{
        255, 0, 0,   255, 255, 0, 0,   255, 0, 255, 0, 255, 0, 255, 0, 255,
        0,   0, 255, 255, 0,   0, 255, 255, 0, 0,   0, 255, 0, 0,   0, 255,
    };
    const source: Source = .{ .pixels = &pixels, .width = 4, .height = 2, .row_bytes = 16, .format = .srgb8 };
    const reference: View = .{ .width = 2, .height = 1, .scale = 0.5, .origin_x = 0, .origin_y = 0 };
    var turned = reference;
    turned.swap_axes = true;
    turned.flip_x = true;
    var pixels_before: [2][4]u16 = undefined;
    var pixels_after: [2][4]u16 = undefined;
    try render(source, reference, &pixels_before, 1, null);
    try render(source, turned, &pixels_after, 4, null);
    try std.testing.expectEqualSlices([4]u16, &.{ pixels_before[1], pixels_before[0] }, &pixels_after);
}
