const std = @import("std");
const objc = @import("objc");
const n = @import("platform/native.zig");
const decoder = @import("decoder.zig");
const presentation = @import("presentation.zig");

fn rgba8(image: n.Ref, pixels: []u8, width: usize, height: usize) !void {
    @memset(pixels, 0);
    const color = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB).?;
    defer n.CFRelease(color);
    const context = n.CGBitmapContextCreate(pixels.ptr, width, height, 8, width * 4, color, 0x4001) orelse return error.ContextFailed;
    defer n.CFRelease(context);
    n.CGContextDrawImage(context, n.rect(0, 0, @floatFromInt(width), @floatFromInt(height)), image);
}
fn compareIdentity(path: []const u8, p3: bool) !void {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const renderer = try presentation.Renderer.init();
        defer renderer.deinit();
        const image = try decoder.loadWithAllocator(path, 0, counted.allocator());
        defer image.destroy();
        if (p3) {
            const color = n.CGColorSpaceCreateWithName(n.kCGColorSpaceDisplayP3).?;
            defer n.CFRelease(color);
            const tagged = n.CGImageCreateCopyWithColorSpace(image.raster(), color).?;
            n.CFRelease(image.raster());
            image.backing = .{ .raster = tagged };
            image.packed_color = null;
        }
        const request: presentation.Request = .{ .width = image.width, .height = image.height, .transform = .{ .a = 1, .b = 0, .c = 0, .d = 1 } };
        const surface = try renderer.render(image, request, .interaction);
        try std.testing.expect(n.CGImageGetBitsPerComponent(surface) >= image.bits_per_component);
        try std.testing.expectEqual(image.width, n.CGImageGetWidth(surface));
        try std.testing.expectEqual(image.height, n.CGImageGetHeight(surface));
        try std.testing.expectEqual(surface, try renderer.render(image, request, .interaction));
        var before: [2048]u8 = undefined;
        var after: [2048]u8 = undefined;
        const count = @as(usize, image.width) * image.height * 4;
        try rgba8(image.raster(), before[0..count], image.width, image.height);
        try rgba8(surface, after[0..count], image.width, image.height);
        for (before[0..count], after[0..count]) |a, b| try std.testing.expect(@abs(@as(i16, a) - @as(i16, b)) <= 1);
        try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);
    }
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "viewport rendering preserves oriented RGB16, alpha and P3 profiles" {
    inline for (.{
        "tests/fixtures/rgb16-orientation1.tif",
        "tests/fixtures/rgb16-orientation2.tif",
        "tests/fixtures/rgb16-orientation3.tif",
        "tests/fixtures/rgb16-orientation4.tif",
        "tests/fixtures/rgb16-orientation5.tif",
        "tests/fixtures/rgb16-orientation6.tif",
        "tests/fixtures/rgb16-orientation7.tif",
        "tests/fixtures/rgb16-orientation8.tif",
        "tests/fixtures/rgb16-tiled-big.tif",
        "tests/fixtures/alpha.content",
        "tests/fixtures/gray16.png",
        "tests/fixtures/jpeg-sequential-orientation6.jpg",
        "tests/fixtures/jpeg-profile-sequential-srgb.jpg",
    }) |file| {
        try compareIdentity(file, false);
    }
    try compareIdentity("tests/fixtures/rgb16-orientation1.tif", true);
}

test "paged TIFF viewports match full decoding through pan and fit" {
    try checkPagedViewports("tests/fixtures/rgb16-tiled-big.tif", 1);
    try checkPagedViewports("tests/fixtures/rgb8-predicted-big.tif", 3);
}

fn checkPagedViewports(path: []const u8, first_blocks: usize) !void {
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    const full = try decoder.loadWithAllocator(path, 0, std.testing.allocator);
    defer full.destroy();
    var plan = (try @import("tiff_pixels").Plan.open(path)).?;
    defer plan.deinit();
    const paged = (try plan.allocatePages(std.testing.allocator, .{ .prefix_bytes = @sizeOf(decoder.Image) })).?;
    const image = try @import("tiff_decoder.zig").fromPaged(paged, n.CGImageGetColorSpace(full.raster()).?);
    defer image.destroy();
    const first: presentation.Request = .{ .width = 5, .height = 5, .transform = .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = -6, .ty = -11 } };
    var pan = first;
    pan.transform.a = 1.25;
    pan.transform.d = 1.25;
    pan.transform.tx = -12.25;
    pan.transform.ty = -0.25;
    const fit: presentation.Request = .{ .width = 5, .height = 5, .transform = .{ .a = 0.24, .b = 0, .c = 0, .d = 0.24 } };
    for ([_]presentation.Request{ first, pan, first, fit }, 0..) |request, step| {
        const reference = try renderer.prepare(full, request);
        defer n.CFRelease(reference.native());
        var loaded: usize = 0;
        const crop = try renderer.prepareScheduled(image, request, .{ .blocks = &loaded });
        defer n.CFRelease(crop.native());
        var expected: [100]u8 = undefined;
        var actual: [100]u8 = undefined;
        try rgba8(reference.native(), &expected, 5, 5);
        try rgba8(crop.native(), &actual, 5, 5);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
        if (step == 0) try std.testing.expectEqual(first_blocks, loaded);
        if (step == 2) try std.testing.expectEqual(@as(usize, 0), loaded);
    }
}

test "profiled TIFF rendering samples the original nearest grid and preserves coverage when filtered" {
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const image = try decoder.loadWithAllocator("tests/fixtures/rgb8-tiled-profile-big.tif", 0, std.testing.allocator);
    defer image.destroy();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    var request: presentation.Request = .{
        .width = 12,
        .height = 8,
        .transform = .{ .a = 0.321, .b = 0, .c = 0, .d = 0.321, .tx = 0.4, .ty = 0.2 },
    };
    const filtered = try renderer.prepare(image, request);
    defer n.CFRelease(filtered.native());
    var pixels: [12 * 8 * 4]u8 = undefined;
    try rgba8(filtered.native(), &pixels, 12, 8);
    for (2..7) |y| for (1..10) |x| {
        const at = (y * 12 + x) * 4;
        try std.testing.expectEqual(@as(u8, 255), pixels[at + 3]);
    };

    request.nearest = true;
    const nearest = try renderer.prepare(image, request);
    defer n.CFRelease(nearest.native());
    try rgba8(nearest.native(), &pixels, 12, 8);
    for (0..8) |y| for (0..12) |x| {
        const sx = (@as(f64, @floatFromInt(x)) + 0.5 - request.transform.tx) / request.transform.a;
        const sy = (7.5 - @as(f64, @floatFromInt(y)) - request.transform.ty) / request.transform.d;
        const pixel = pixels[(y * 12 + x) * 4 ..][0..4];
        if (sx < 0 or sx >= 33 or sy < 0 or sy >= 21) {
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pixel);
            continue;
        }
        const col: usize = @intFromFloat(sx);
        const row = 20 - @as(usize, @intFromFloat(sy));
        const rgb = [4]u8{ @truncate(11 * col + 7 * row + 200), @truncate(3 * col + 17 * row + 119), @truncate(19 * col + 13 * row), 255 };
        for (pixel, rgb) |value, target| try std.testing.expect(@abs(@as(i16, value) - target) <= 1);
    };
}

test "8-bit TIFF box filtering returns full-coverage pixels" {
    const image = try decoder.loadWithAllocator("tests/fixtures/rgb8-predicted-big.tif", 0, std.testing.allocator);
    defer image.destroy();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    const request: presentation.Request = .{ .width = 13, .height = 10, .transform = .{ .a = 0.5, .b = 0, .c = 0, .d = 0.5, .ty = -0.5 } };
    const surface = try renderer.prepare(image, request);
    defer n.CFRelease(surface.native());
    try std.testing.expectEqual(@as(usize, 16), n.CGImageGetBitsPerComponent(surface.native()));
    var pixels: [13 * 10 * 4]u8 = undefined;
    try rgba8(surface.native(), &pixels, 13, 10);
    for (pixels[3..], 0..) |alpha, i| if (i % 4 == 0) try std.testing.expectEqual(@as(u8, 255), alpha);
    try std.testing.expect(pixels[0] > 0 and pixels[1] > 0 and pixels[2] > 0);
}

fn comparePngEdges() !void {
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    inline for (.{ "png-0-8-0.png", "png-2-8-0.png" }) |name| {
        const image = try decoder.load("tests/fixtures/" ++ name, 0);
        defer image.destroy();
        const reference = try decoder.load("tests/fixtures/" ++ name, 1000);
        defer reference.destroy();
        image.packed_color = null;
        const request: presentation.Request = .{ .width = 96, .height = 64, .transform = .{ .a = 64.0 / 19.0, .b = 0, .c = 0, .d = 64.0 / 19.0, .tx = 19 } };
        const actual = try renderer.render(image, request, .interaction);
        const expected = try renderer.render(reference, request, .interaction);
        var ours: [96 * 64 * 4]u8 = undefined;
        var theirs: [96 * 64 * 4]u8 = undefined;
        try rgba8(actual, &ours, 96, 64);
        try rgba8(expected, &theirs, 96, 64);
        try std.testing.expectEqualSlices(u8, &theirs, &ours);
    }
}
test "PNG magnification preserves ImageIO edge color and alpha" {
    try comparePngEdges();
}

test "nearest viewport rendering duplicates pixels without another source allocation" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const renderer = try presentation.Renderer.init();
        defer renderer.deinit();
        const image = try decoder.loadWithAllocator("tests/fixtures/alpha.content", 0, counted.allocator());
        defer image.destroy();
        const zoom: @import("core.zig").View = .{ .scale = 2 };
        const rendered = try renderer.render(image, .{ .width = 6, .height = 4, .transform = .{ .a = zoom.scale, .b = 0, .c = 0, .d = zoom.scale }, .nearest = zoom.useNearest(false) }, .interaction);
        var reference: [24]u8 = undefined;
        var pixels: [96]u8 = undefined;
        try rgba8(image.raster(), &reference, 3, 2);
        try rgba8(rendered, &pixels, 6, 4);
        for (0..4) |y| for (0..6) |x| for (0..4) |channel| {
            const a = reference[((y / 2) * 3 + x / 2) * 4 + channel];
            const b = pixels[(y * 6 + x) * 4 + channel];
            try std.testing.expect(@abs(@as(i16, a) - @as(i16, b)) <= 1);
        };
        try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);
    }
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "invalid viewport does not publish pixels" {
    const image = try decoder.loadWithAllocator("tests/fixtures/alpha.content", 0, std.testing.allocator);
    defer image.destroy();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    try std.testing.expectError(error.InvalidViewport, renderer.render(image, .{ .width = 0, .height = 1, .transform = .{ .a = 1, .b = 0, .c = 0, .d = 1 } }, .interaction));
    try std.testing.expect(image.interaction == null and image.overview == null);
}

test "opaque minified image stays opaque and nearest overrides antialiasing" {
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    const image = try decoder.loadWithAllocator("tests/fixtures/checker16.png", 0, std.testing.allocator);
    defer image.destroy();
    var request: presentation.Request = .{ .width = 1, .height = 1, .transform = .{ .a = 0.125, .b = 0, .c = 0, .d = 0.125 } };
    var pixels: [4]u8 = undefined;
    try rgba8(try renderer.render(image, request, .interaction), &pixels, 1, 1);
    try std.testing.expectEqual(@as(u8, 255), pixels[3]);
    try std.testing.expect(@abs(@as(i16, pixels[0]) - 188) <= 1);
    request.nearest = true;
    try rgba8(try renderer.render(image, request, .interaction), &pixels, 1, 1);
    try std.testing.expectEqual(@as(u8, 255), pixels[3]);
    try std.testing.expect(pixels[0] < 2 or pixels[0] > 253);
}

test "fitted viewport survives partial zoom, actual-size panning and unpublished work" {
    var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        const pool = objc.AutoreleasePool.init();
        defer pool.deinit();
        const renderer = try presentation.Renderer.init();
        defer renderer.deinit();
        const image = try decoder.loadWithAllocator("tests/fixtures/checker16.png", 0, counted.allocator());
        defer image.destroy();
        const fit: presentation.Request = .{ .width = 4, .height = 4, .transform = .{ .a = 0.5, .b = 0, .c = 0, .d = 0.5 } };
        // An exact manual view can become the automatic fit without another
        // render or duplicate cache ownership.
        const manual = try renderer.render(image, fit, .interaction);
        const surface = try renderer.render(image, fit, .overview);
        try std.testing.expectEqual(manual, surface);
        try std.testing.expect(image.interaction == null);
        var before: [64]u8 = undefined;
        var after: [64]u8 = undefined;
        try rgba8(surface, &before, 4, 4);
        for ([_]f64{ 0.625, 0.875 }) |scale| {
            var zoom = fit;
            zoom.transform.a = scale;
            zoom.transform.d = scale;
            _ = try renderer.render(image, zoom, .interaction);
            try std.testing.expectEqual(surface, image.cachedSurface(fit).?);
        }
        const epoch = image.cache_epoch;
        var pending = fit;
        pending.transform.a = 0.75;
        pending.transform.d = 0.75;
        const unpublished = try renderer.prepare(image, pending);
        defer n.CFRelease(unpublished.native());
        try std.testing.expectEqual(epoch, image.cache_epoch);
        try std.testing.expect(image.cachedSurface(pending) == null);
        try std.testing.expectEqual(surface, image.cachedSurface(fit).?);
        for (0..4) |step| {
            const actual: presentation.Request = .{ .width = 4, .height = 4, .transform = .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = -@as(f64, @floatFromInt(step)) } };
            const detail = try renderer.render(image, actual, .interaction);
            try std.testing.expectEqual(detail, image.cachedSurface(actual).?);
        }
        try std.testing.expectEqual(surface, try renderer.render(image, fit, .overview));
        try rgba8(surface, &after, 4, 4);
        try std.testing.expectEqualSlices(u8, &before, &after);
        try std.testing.expectEqual(image.interaction.?.bytes() + image.overview.?.bytes(), image.presentationBytes());
        var different = fit;
        different.nearest = true;
        try std.testing.expect(image.cachedSurface(different) == null);
        different = fit;
        different.width = 3;
        try std.testing.expect(image.cachedSurface(different) == null);
        try std.testing.expectEqual(surface, try renderer.render(image, fit, .overview));
        try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);
    }
    try std.testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}

test "a retained viewport outlives its decoded source" {
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    const request: presentation.Request = .{ .width = 4, .height = 4, .transform = .{ .a = 0.5, .b = 0, .c = 0, .d = 0.5 } };
    var expected: [64]u8 = undefined;
    const saved = keep: {
        const image = try decoder.loadWithAllocator("tests/fixtures/rgb8-tiled-profile-big.tif", 0, std.testing.allocator);
        defer image.destroy();
        const output = try renderer.render(image, request, .interaction);
        try rgba8(output, &expected, 4, 4);
        break :keep n.CFRetain(output);
    };
    defer n.CFRelease(saved);
    var actual: [64]u8 = undefined;
    try rgba8(saved, &actual, 4, 4);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "export applies each rotation and mirror to the source pixels" {
    const source = try decoder.loadWithAllocator("tests/fixtures/alpha.content", 0, std.testing.allocator);
    defer source.destroy();
    var input: [24]u8 = undefined;
    try rgba8(source.raster(), &input, 3, 2);
    const turns: [4]@import("source").Orientation = .{ .identity, .clockwise, .half_turn, .counterclockwise };
    for (turns, 0..) |orientation, rotation| for (0..4) |mirror| {
        const image = try presentation.copyOriented(source.raster(), @intCast(rotation), @intCast(mirror), null);
        defer n.CFRelease(image);
        const width: usize = if (orientation.swapsAxes()) 2 else 3;
        const height = 6 / width;
        try std.testing.expectEqual(width, n.CGImageGetWidth(image));
        try std.testing.expectEqual(height, n.CGImageGetHeight(image));
        var output: [24]u8 = undefined;
        try rgba8(image, &output, width, height);
        for (0..2) |y| for (0..3) |x| {
            const point = orientation.point(3, 2, x, y);
            const out_x = if (mirror & 1 == 0) point.x else width - point.x - 1;
            const out_y = if (mirror & 2 == 0) point.y else height - point.y - 1;
            try std.testing.expectEqualSlices(u8, input[(y * 3 + x) * 4 ..][0..4], output[(out_y * width + out_x) * 4 ..][0..4]);
        };
    };
}

test "profiled RGB uses its own primaries during linear sampling" {
    const model = @import("image.zig");
    const color = n.CGColorSpaceCreateWithName(n.kCGColorSpaceDisplayP3).?;
    defer n.CFRelease(color);
    const source = try decoder.loadWithAllocator("tests/fixtures/rgb16-orientation1.tif", 0, std.testing.allocator);
    defer source.destroy();
    const tagged = n.CGImageCreateCopyWithColorSpace(source.raster(), color).?;
    n.CFRelease(source.raster());
    source.backing = .{ .raster = tagged };
    source.packed_color = model.PackedColor.classify(color, true);
    try std.testing.expectEqual(model.PackedColor.display_p3, source.packed_color.?);
    const renderer = try presentation.Renderer.init();
    defer renderer.deinit();
    const view: presentation.Request = .{ .width = 1, .height = 1, .transform = .{ .a = 0.5, .b = 0, .c = 0, .d = 0.5 } };
    const viewport = try renderer.prepare(source, view);
    defer n.CFRelease(viewport.native());
    try std.testing.expect(n.CFEqual(renderer.linear_p3, n.CGImageGetColorSpace(viewport.native()).?));
}

test "rotated grayscale export keeps 16-bit samples" {
    const source = try decoder.loadWithAllocator("tests/fixtures/gray16.png", 0, std.testing.allocator);
    defer source.destroy();
    const image = try presentation.copyOriented(source.raster(), 1, 0, null);
    defer n.CFRelease(image);
    try std.testing.expectEqual(@as(usize, 16), n.CGImageGetBitsPerComponent(image));
    try std.testing.expectEqual(source.height, n.CGImageGetWidth(image));
    try std.testing.expectEqual(source.width, n.CGImageGetHeight(image));
}
