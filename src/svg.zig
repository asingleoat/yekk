//! Static SVG documents and viewport rasterization shared by both platforms.
const std = @import("std");
const c = @import("svg_bindings");
const Extent = @import("raster").Extent;
const Cancel = ?*const std.atomic.Value(bool);

pub const Error = error{ OutOfMemory, InvalidDimensions, SizeOverflow, DecodeFailed, SourceChanged, Cancelled };
pub const Transform = struct {
    xx: f64 = 1,
    yx: f64 = 0,
    xy: f64 = 0,
    yy: f64 = 1,
    x: f64 = 0,
    y: f64 = 0,

    pub fn view(size: Extent, scale: f64, x: f64, y: f64, rotation: u2, mirror: u2) Transform {
        const width: f64 = @floatFromInt(size.width);
        const height: f64 = @floatFromInt(size.height);
        var result: Transform = switch (rotation) {
            0 => .{ .xx = scale, .yy = scale },
            1 => .{ .xx = 0, .yx = scale, .xy = -scale, .yy = 0, .x = height * scale },
            2 => .{ .xx = -scale, .yy = -scale, .x = width * scale, .y = height * scale },
            3 => .{ .xx = 0, .yx = -scale, .xy = scale, .yy = 0, .y = width * scale },
        };
        if (mirror & 1 != 0) {
            result.xx = -result.xx;
            result.xy = -result.xy;
            result.x = (if (rotation & 1 == 0) width else height) * scale - result.x;
        }
        if (mirror & 2 != 0) {
            result.yx = -result.yx;
            result.yy = -result.yy;
            result.y = (if (rotation & 1 == 0) height else width) * scale - result.y;
        }
        result.x += x;
        result.y += y;
        return result;
    }
};

var options_once: c.pthread_once_t = c.yekk_svg_once_init;
var parse_options: ?*c.resvg_options = null;

fn initOptions() callconv(.c) void {
    parse_options = c.yekk_resvg_options_create();
}

pub const Document = struct {
    tree: *c.resvg_render_tree,
    extent: Extent,
    source_bytes: usize,

    pub fn open(file: @import("source").Open, cancel: Cancel) Error!Document {
        try checkCancellation(cancel);
        if (c.pthread_once(&options_once, initOptions) != 0) return error.DecodeFailed;
        try checkCancellation(cancel);
        const options = parse_options orelse return error.OutOfMemory;
        // Open the validated descriptor so a replaced path cannot redirect the
        // library to another file. resvg recognizes compressed SVG by its bytes.
        const fd_directory = if (@import("builtin").os.tag == .linux) "/proc/self/fd" else "/dev/fd";
        var buffer: [48]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/{d}", .{ fd_directory, file.fd }, 0) catch unreachable;
        var parsed: ?*c.resvg_render_tree = null;
        switch (c.resvg_parse_tree_from_file(path.ptr, options, &parsed)) {
            c.RESVG_OK => {},
            c.RESVG_ERROR_INVALID_SIZE => return error.InvalidDimensions,
            else => return error.DecodeFailed,
        }
        const tree = parsed orelse return error.DecodeFailed;
        errdefer c.resvg_tree_destroy(tree);
        try checkCancellation(cancel);
        if (!file.unchanged()) return error.SourceChanged;
        const size = c.resvg_get_image_size(tree);
        return .{
            .tree = tree,
            .extent = .{ .width = try dimension(size.width), .height = try dimension(size.height) },
            .source_bytes = std.math.cast(usize, file.stamp.bytes) orelse return error.SizeOverflow,
        };
    }

    pub fn deinit(self: Document) void {
        c.resvg_tree_destroy(self.tree);
    }

    /// Rasterize directly into a packed premultiplied RGBA viewport.
    pub fn render(self: Document, size: Extent, transform: Transform, pixels: []u8, cancel: Cancel) Error!void {
        try checkCancellation(cancel);
        const byte_count = try storageBytes(size);
        std.debug.assert(pixels.len == byte_count);
        const matrix: c.resvg_transform = .{
            .a = @floatCast(transform.xx),
            .b = @floatCast(transform.yx),
            .c = @floatCast(transform.xy),
            .d = @floatCast(transform.yy),
            .e = @floatCast(transform.x),
            .f = @floatCast(transform.y),
        };
        for ([_]f32{ matrix.a, matrix.b, matrix.c, matrix.d, matrix.e, matrix.f }) |value| {
            if (!std.math.isFinite(value)) return error.InvalidDimensions;
        }
        @memset(pixels, 0);
        c.resvg_render(self.tree, matrix, size.width, size.height, pixels.ptr);
        try checkCancellation(cancel);
    }
};

pub fn storageBytes(size: Extent) Error!usize {
    // Tiny Skia uses signed 32-bit dimensions and a signed byte stride.
    if (size.width == 0 or size.height == 0 or size.width > std.math.maxInt(i32) / 4 or size.height > std.math.maxInt(i32)) return error.InvalidDimensions;
    return size.bytes(4, 1);
}

pub fn fit(size: Extent, width: u32, height: u32) Extent {
    const scale = @min(1, @min(@as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(size.width)), @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(size.height))));
    return .{
        .width = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(size.width)) * scale)))),
        .height = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(size.height)) * scale)))),
    };
}

fn dimension(value: f64) Error!u32 {
    if (!std.math.isFinite(value) or value <= 0 or value > std.math.maxInt(u32)) return error.InvalidDimensions;
    return @intFromFloat(@ceil(value));
}

fn checkCancellation(cancel: Cancel) error{Cancelled}!void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
}

test "large SVG renders rotated, transparent viewports without an intrinsic-sized raster" {
    const file = try @import("source").open("tests/fixtures/viewport.svg", false);
    defer file.close();
    const document = try Document.open(file, null);
    defer document.deinit();
    try std.testing.expectEqual(Extent{ .width = 60000, .height = 40000 }, document.extent);

    const size = Extent{ .width = 4, .height = 6 };
    var pixels: [24][4]u8 = undefined;
    const matrix = Transform.view(document.extent, 0.0001, 0, 0, 1, 0);
    try document.render(size, matrix, std.mem.sliceAsBytes(&pixels), null);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixels[3]);
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, pixels[0]);
    try std.testing.expectEqual([4]u8{ 0, 0, 128, 128 }, pixels[5 * 4]);

    const pan = Transform.view(document.extent, 1, -29_999, -19_999, 0, 0);
    try document.render(.{ .width = 2, .height = 2 }, pan, std.mem.sliceAsBytes(pixels[0..4]), null);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 128 }, std.mem.sliceAsBytes(pixels[0..4]));
}

test "SVG permits embedded images and ignores local image references" {
    const file = try @import("source").open("tests/fixtures/embedded.svg", false);
    defer file.close();
    const document = try Document.open(file, null);
    defer document.deinit();
    var pixels: [8]u8 = undefined;
    try document.render(document.extent, .{}, &pixels, null);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 0, 0, 255 }, &pixels);
}
