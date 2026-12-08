//! Decode still WebP images directly into storage owned by the viewer.
const std = @import("std");
const c = @import("webp_bindings");
const source = @import("source");
const Extent = @import("raster").Extent;
const storage = @import("pixel_storage");

const Failure = source.Error || @import("raster").Error || error{ OutOfMemory, SourceChanged, Cancelled };
const Cancel = ?*const std.atomic.Value(bool);

pub const Options = struct {
    prefix_bytes: usize = 0,
    raw_retirement: bool = false,
    threaded: bool = false,
    cancel: Cancel = null,
};
pub const Result = struct { decoded: storage.Decoded, opaque_source: bool };
const Still = struct { extent: Extent, alpha: bool, lossless: bool };

pub const Plan = struct {
    file: source.Open,
    input_bytes: usize,
    still: ?Still,
    orientation: source.Orientation,
    profile: ?source.Range,
    exif: ?source.Range,

    pub fn read(file: source.Open, cancel: Cancel) Failure!Plan {
        var riff: [12]u8 = undefined;
        try readExact(file, &riff, 0);
        if (!std.mem.eql(u8, riff[0..4], "RIFF") or !std.mem.eql(u8, riff[8..12], "WEBP")) return error.DecodeFailed;
        const end = @as(usize, little32(riff[4..8])) + 8;
        if (end < riff.len or end % 2 != 0) return error.DecodeFailed;
        if (end > file.stamp.bytes) return error.IncompleteImage;

        var canvas: ?Extent = null;
        var profile: ?source.Range = null;
        var exif: ?source.Range = null;
        var payload: ?source.Range = null;
        var alpha = false;
        var lossless = false;
        var animated = false;
        var animation_header = false;
        var frames = false;
        var offset: usize = riff.len;
        while (offset < end) {
            try checkCancel(cancel);
            var chunk: [8]u8 = undefined;
            if (end - offset < chunk.len) return error.IncompleteImage;
            try readExact(file, &chunk, offset);
            const length: usize = little32(chunk[4..8]);
            const start = offset + chunk.len;
            const padded = length + (length & 1);
            if (padded > end - start) return error.IncompleteImage;
            const range: source.Range = .{ .file = file, .offset = start, .length = length };
            switch (std.mem.readInt(u32, chunk[0..4], .little)) {
                tag("VP8X") => {
                    if (offset != riff.len or length != 10) return error.DecodeFailed;
                    var header: [10]u8 = undefined;
                    try readExact(file, &header, start);
                    animated = header[0] & 2 != 0;
                    const width = @as(i64, std.mem.readInt(u24, header[4..7], .little)) + 1;
                    const height = @as(i64, std.mem.readInt(u24, header[7..10], .little)) + 1;
                    if (width * height > std.math.maxInt(u32)) return error.InvalidDimensions;
                    canvas = try Extent.init(width, height);
                },
                tag("VP8 "), tag("VP8L") => {
                    if (animated or payload != null) return error.DecodeFailed;
                    lossless = chunk[3] == 'L';
                    if (lossless and alpha) return error.DecodeFailed;
                    payload = range;
                },
                tag("ALPH") => {
                    if (canvas == null or animated or alpha or payload != null or length == 0) return error.DecodeFailed;
                    alpha = true;
                },
                tag("ICCP") => {
                    if (canvas == null or profile != null or payload != null or animation_header or length == 0) return error.DecodeFailed;
                    profile = range;
                },
                tag("EXIF") => {
                    if (exif != null) return error.DecodeFailed;
                    exif = range;
                },
                tag("ANIM") => {
                    if (!animated or animation_header or length != 6) return error.DecodeFailed;
                    animation_header = true;
                },
                tag("ANMF") => {
                    if (!animation_header or length < 16) return error.DecodeFailed;
                    frames = true;
                },
                else => {},
            }
            offset = start + padded;
        }
        const orientation = if (exif) |range| value: {
            const tiff = try exifTiff(range);
            exif = tiff;
            break :value try source.exifOrientation(tiff);
        } else .identity;
        const still: ?Still = if (animated) result: {
            if (!frames) return error.DecodeFailed;
            break :result null;
        } else result: {
            const image = payload orelse return error.DecodeFailed;
            // Include the chunk tag and length. The library can then read
            // the bitstream header without scanning earlier metadata/alpha.
            var prefix: [18]u8 = undefined;
            const header_bytes: usize = @min(10, image.length);
            const bytes = prefix[0 .. 8 + header_bytes];
            try readExact(file, bytes, image.offset - 8);
            var features: c.WebPBitstreamFeatures = undefined;
            try checkStatus(c.WebPGetFeatures(bytes.ptr, bytes.len, &features));
            const size = try Extent.init(features.width, features.height);
            if (canvas) |extent_| if (!std.meta.eql(size, extent_)) return error.InvalidDimensions;
            break :result .{ .extent = size, .alpha = alpha or features.has_alpha != 0, .lossless = lossless };
        };
        if (!file.unchanged()) return error.SourceChanged;
        return .{ .file = file, .input_bytes = end, .still = still, .orientation = orientation, .profile = profile, .exif = exif };
    }

    pub fn extent(self: Plan) ?Extent {
        const size = (self.still orelse return null).extent;
        return if (self.orientation.swapsAxes()) .{ .width = size.height, .height = size.width } else size;
    }

    pub fn load(self: Plan, allocator: std.mem.Allocator, options: Options, comptime reserve: anytype, comptime release: anytype) Failure!?Result {
        const still = self.still orelse return null;
        const size = self.extent().?;
        try checkCancel(options.cancel);
        const pixels_bytes = try size.bytes(4, 1);
        const prefix = (try add(options.prefix_bytes, 63)) & ~@as(usize, 63);
        const pixels_end = try add(prefix, pixels_bytes);
        const profile_end = try add(pixels_end, if (self.profile) |range| range.length else 0);
        const input_end = try add(profile_end, self.input_bytes);
        const total = try add(input_end, if (self.orientation == .identity) 0 else pixels_bytes);
        try reserve(total);
        defer release(total);
        const pointer = allocator.rawAlloc(total, .fromByteUnits(64), @returnAddress()) orelse return error.OutOfMemory;
        const slab = @as([*]align(64) u8, @alignCast(pointer))[0..total];
        errdefer if (options.raw_retirement) allocator.rawFree(slab, .fromByteUnits(64), @returnAddress()) else allocator.free(slab);
        const input = slab[profile_end..input_end];
        var filled: usize = 0;
        while (filled < input.len) {
            try checkCancel(options.cancel);
            const count = try self.file.readAt(input[filled..][0..@min(1024 * 1024, input.len - filled)], filled);
            if (count == 0) return error.IncompleteImage;
            filled += count;
        }
        if (!self.file.unchanged()) return error.SourceChanged;
        const pixels = slab[prefix..pixels_end];
        const target = if (self.orientation == .identity) pixels else slab[input_end..];
        try decode(input, target, still.extent, options.threaded);
        try checkCancel(options.cancel);
        if (self.orientation != .identity) try orient(self.orientation, still.extent, size.width, target, pixels, options.cancel);
        if (self.profile) |range| @memcpy(slab[pixels_end..profile_end], input[@intCast(range.offset)..][0..range.length]);
        // The lossless header's alpha bit is only a hint. Check the actual
        // alpha channel before taking the opaque renderer's shortcut.
        const opaque_source = !still.alpha and (!still.lossless or try allOpaque(pixels, options.cancel));
        if (!self.file.unchanged()) return error.SourceChanged;
        return .{
            .decoded = .{
                .allocator = allocator,
                .slab = slab,
                .pixels = pixels,
                .profile = slab[pixels_end..profile_end],
                .width = size.width,
                .height = size.height,
                .row_bytes = @as(usize, size.width) * 4,
                .bits_per_component = 8,
                .raw_retirement = options.raw_retirement,
            },
            .opaque_source = opaque_source,
        };
    }
};

fn tag(comptime name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .little);
}
fn little32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}
fn add(a: usize, b: usize) Failure!usize {
    const total = std.math.add(usize, a, b) catch return error.SizeOverflow;
    if (total > std.math.maxInt(isize)) return error.SizeOverflow;
    return total;
}
fn readExact(file: source.Open, output: []u8, offset: u64) Failure!void {
    if (try file.readAt(output, offset) != output.len) return error.IncompleteImage;
}
fn checkCancel(cancel: Cancel) Failure!void {
    if (cancel) |value| if (value.load(.acquire)) return error.Cancelled;
}
fn checkStatus(status: c.VP8StatusCode) Failure!void {
    return switch (status) {
        c.VP8_STATUS_OK => {},
        c.VP8_STATUS_OUT_OF_MEMORY => error.OutOfMemory,
        c.VP8_STATUS_NOT_ENOUGH_DATA, c.VP8_STATUS_SUSPENDED => error.IncompleteImage,
        else => error.DecodeFailed,
    };
}
fn exifTiff(range: source.Range) Failure!source.Range {
    var prefix: [6]u8 = undefined;
    if (try range.readAt(&prefix, 0) == prefix.len and std.mem.eql(u8, &prefix, "Exif\x00\x00"))
        return .{ .file = range.file, .offset = range.offset + prefix.len, .length = range.length - prefix.len };
    return range;
}
fn decode(input: []const u8, pixels: []u8, size: Extent, threaded: bool) Failure!void {
    var config: c.WebPDecoderConfig = undefined;
    if (c.WebPInitDecoderConfig(&config) == 0) return error.DecodeFailed;
    defer c.WebPFreeDecBuffer(&config.output);
    try checkStatus(c.WebPGetFeatures(input.ptr, input.len, &config.input));
    if (config.input.has_animation != 0 or config.input.width != size.width or config.input.height != size.height)
        return error.InvalidDimensions;
    config.output.colorspace = c.MODE_RGBA;
    config.output.is_external_memory = 1;
    config.output.u.RGBA.rgba = pixels.ptr;
    config.output.u.RGBA.stride = @intCast(size.width * 4);
    config.output.u.RGBA.size = pixels.len;
    config.options.use_threads = @intFromBool(threaded);
    try checkStatus(c.WebPDecode(input.ptr, input.len, &config));
}
fn orient(orientation: source.Orientation, size: Extent, width: usize, input: []const u8, pixels: []u8, cancel: Cancel) Failure!void {
    for (0..size.height) |y| {
        try checkCancel(cancel);
        for (0..size.width) |x| {
            const point = orientation.point(size.width, size.height, x, y);
            @memcpy(pixels[(point.y * width + point.x) * 4 ..][0..4], input[(y * size.width + x) * 4 ..][0..4]);
        }
    }
}
fn allOpaque(pixels: []const u8, cancel: Cancel) Failure!bool {
    const lanes = 16;
    const Vector = @Vector(lanes, u32);
    const alpha: u32 = if (@import("builtin").cpu.arch.endian() == .little) 0xff000000 else 0xff;
    var offset: usize = 0;
    while (offset < pixels.len) {
        try checkCancel(cancel);
        const end = @min(offset + 1024 * 1024, pixels.len);
        while (end - offset >= @sizeOf(Vector)) : (offset += @sizeOf(Vector)) {
            const group: *align(1) const Vector = @ptrCast(pixels.ptr + offset);
            if (@reduce(.And, group.*) & alpha != alpha) return false;
        }
        while (offset < end) : (offset += 4) {
            if (pixels[offset + 3] != 255) return false;
        }
    }
    return true;
}

fn testReserve(_: u64) Failure!void {}
fn testRelease(_: u64) void {}

test "direct WebP retains ICC, orientation and straight alpha in one allocation" {
    const file = try source.open("tests/fixtures/webp-profile-orientation.webp", true);
    defer file.close();
    try std.testing.expect(file.format == .webp);
    const plan = try Plan.read(file, null);
    try std.testing.expectEqual(source.Orientation.clockwise, plan.orientation);
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const result = (try plan.load(counted.allocator(), .{ .prefix_bytes = 73 }, testReserve, testRelease)).?;
    defer result.decoded.deinit();
    try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);
    try std.testing.expectEqual(@as(u32, 2), result.decoded.width);
    try std.testing.expectEqual(@as(u32, 3), result.decoded.height);
    try std.testing.expect(!result.opaque_source);
    var icc: [588]u8 = undefined;
    const profile = try source.open("tests/fixtures/decoder-srgb.icc", false);
    defer profile.close();
    try readExact(profile, &icc, 0);
    try std.testing.expectEqualSlices(u8, &icc, result.decoded.profile);
    try std.testing.expectEqualSlices(u8, &.{
        80,  90,  100, 0,   240, 10,  20,  255,
        110, 120, 130, 64,  30,  210, 50,  128,
        140, 150, 160, 255, 60,  70,  210, 255,
    }, result.decoded.pixels);
}

test "WebP preserves lossy alpha and leaves animated files to the native reader" {
    const file = try source.open("tests/fixtures/webp-lossy-alpha.webp", true);
    defer file.close();
    const plan = try Plan.read(file, null);
    const result = (try plan.load(std.testing.allocator, .{}, testReserve, testRelease)).?;
    defer result.decoded.deinit();
    try std.testing.expect(!result.opaque_source);
    for ([_]u8{ 255, 128, 255, 0, 64, 255 }, 0..) |alpha, i|
        try std.testing.expectEqual(alpha, result.decoded.pixels[4 * i + 3]);

    const animated_file = try source.open("tests/fixtures/webp-animated.webp", true);
    defer animated_file.close();
    const animation = try Plan.read(animated_file, null);
    try std.testing.expect(animation.still == null);
    try std.testing.expect(try animation.load(std.testing.allocator, .{}, testReserve, testRelease) == null);
}

test "WebP validates container bounds and checks cancellation before allocating" {
    const truncated = try source.open("tests/fixtures/webp-incomplete.webp", true);
    defer truncated.close();
    try std.testing.expectError(error.IncompleteImage, Plan.read(truncated, null));

    const file = try source.open("tests/fixtures/webp-opaque.webp", true);
    defer file.close();
    const cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, Plan.read(file, &cancel));
    const plan = try Plan.read(file, null);
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.Cancelled, plan.load(counted.allocator(), .{ .cancel = &cancel }, testReserve, testRelease));
    try std.testing.expectError(error.OutOfMemory, plan.load(counted.allocator(), .{}, testReserve, testRelease));
    const result = (try plan.load(std.testing.allocator, .{}, testReserve, testRelease)).?;
    defer result.decoded.deinit();
    try std.testing.expect(result.opaque_source);
}

test "WebP opaque detection includes complete vectors and the final pixel" {
    var pixels: [68]u8 = @splat(255);
    try std.testing.expect(try allOpaque(&pixels, null));
    pixels[63] = 254;
    try std.testing.expect(!try allOpaque(&pixels, null));
    pixels[63] = 255;
    pixels[67] = 254;
    try std.testing.expect(!try allOpaque(&pixels, null));
}
