//! Worker-only color-managed rendering. Completed native surfaces contain
//! viewport pixels, never the entire high-resolution source.
const std = @import("std");
const n = @import("platform/native.zig");
const Image = @import("image.zig").Image;
const tiff = @import("tiff_pixels");
const Overview = @import("image.zig").TiffOverview;
const sampling = @import("viewport_sampling.zig");
const svg = @import("svg");
const Extent = @import("raster").Extent;
pub const Purpose = @import("image.zig").SurfacePurpose;
pub const Surface = @import("image.zig").Surface;
pub const Request = @import("image.zig").RenderRequest;
pub const Decode = struct {
    workers: usize = 1,
    cancel: ?*const std.atomic.Value(bool) = null,
    blocks: ?*usize = null,
};

extern "c" fn pthread_main_np() c_int;
extern "c" fn free(?*anyopaque) callconv(.c) void;

fn releaseViewport(_: ?*anyopaque, data: ?*const anyopaque, _: usize) callconv(.c) void {
    // A layer can retire the provider after the application drops its pin.
    // The provider data was allocated by the C allocator.
    if (pthread_main_np() != 0) {
        n.dispatch_async_f(n.dispatch_get_global_queue(0x11, 0), @constCast(data), free);
    } else free(@constCast(data));
}

/// Map backing-pixel centers to the original TIFF grid. Keep the source ICC
/// profile on the viewport pixels so the compositor can convert them.
fn nearestTiffViewport(image: *const Image, request: Request, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const t = request.transform;
    const det = t.a * t.d - t.b * t.c;
    if (det == 0 or !std.math.isFinite(det)) return error.InvalidViewport;
    const inverse = n.Affine{ .a = t.d / det, .b = -t.b / det, .c = -t.c / det, .d = t.a / det };
    const width: f64 = @floatFromInt(image.width);
    const height: f64 = @floatFromInt(image.height);
    const pixel_bytes = image.bits_per_component / 2;
    const source_stride = n.CGImageGetBytesPerRow(image.raster());
    const source = (image.slab orelse return error.RenderFailed)[image.pixel_offset..][0..image.decoded_bytes];
    const stride = @as(usize, request.width) * pixel_bytes;
    const pixels = try std.heap.c_allocator.alloc(u8, stride * request.height);
    var owned = true;
    errdefer if (owned) std.heap.c_allocator.free(pixels);
    for (0..request.height) |row| {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const y = @as(f64, @floatFromInt(request.height - 1 - row)) + 0.5 - t.ty;
        const start_x = inverse.a * (0.5 - t.tx) + inverse.c * y;
        const start_y = inverse.b * (0.5 - t.tx) + inverse.d * y;
        for (0..request.width) |column| {
            const x: f64 = @floatFromInt(column);
            const sx = start_x + inverse.a * x;
            const sy = start_y + inverse.b * x;
            const dest = pixels[row * stride + column * pixel_bytes ..][0..pixel_bytes];
            if (!(sx >= 0 and sx < width and sy >= 0 and sy < height)) {
                @memset(dest, 0);
                continue;
            }
            const source_row = image.height - 1 - @as(u32, @intFromFloat(sy));
            const source_column: usize = @intFromFloat(sx);
            @memcpy(dest, source[@as(usize, source_row) * source_stride + source_column * pixel_bytes ..][0..pixel_bytes]);
        }
    }
    const provider = n.CGDataProviderCreateWithData(null, pixels.ptr, pixels.len, releaseViewport) orelse return error.OutOfMemory;
    owned = false;
    defer n.CFRelease(provider);
    const color = n.CGImageGetColorSpace(image.raster()) orelse return error.RenderFailed;
    const bitmap = (n.CGImageGetBitmapInfo(image.raster()) & ~@as(u32, 0x1f)) | 1;
    return n.CGImageCreate(request.width, request.height, image.bits_per_component, pixel_bytes * 8, stride, color, bitmap, provider, null, false, 0) orelse error.RenderFailed;
}

fn prepareTiffRegion(image: *Image, region: tiff.Region, decode: Decode, needs_overview: bool) !void {
    const pages = image.tiff_pages orelse return;
    const missing = try pages.missing(region);
    if (missing > 0) {
        const available = n.availableMemory();
        if (available != 0 and pages.memoryNeeded(missing, decode.workers) > available) return error.OutOfMemory;
        const loaded = try pages.fill(region, decode.workers, decode.cancel);
        if (decode.blocks) |count| count.* = loaded;
    }
    if (needs_overview) try pages.prepareOverview(decode.workers, decode.cancel);
}

fn sample(image: *const Image, request: Request, viewport: sampling.View, reduced: ?Overview, color: n.Ref, decode: Decode) !n.Ref {
    const stride = @as(usize, request.width) * @sizeOf([4]u16);
    const pixels = try std.heap.c_allocator.alignedAlloc(u8, .of(u16), stride * request.height);
    var owned = true;
    errdefer if (owned) std.heap.c_allocator.free(pixels);
    var view = viewport;
    const source: sampling.Source = if (reduced) |overview| overview: {
        const factor: f64 = @floatFromInt(overview.reduction.factor());
        view.scale *= factor;
        break :overview .{
            .pixels = overview.pixels,
            .width = n.CGImageGetWidth(overview.image),
            .height = n.CGImageGetHeight(overview.image),
            .row_bytes = n.CGImageGetBytesPerRow(overview.image),
            .format = if (overview.source_profile) .srgb16 else .linear16,
            .content = .{
                .width = @as(f64, @floatFromInt(image.width)) / factor,
                .height = @as(f64, @floatFromInt(image.height)) / factor,
            },
        };
    } else .{
        .pixels = image.ownedPixels() orelse return error.RenderFailed,
        .width = image.width,
        .height = image.height,
        .row_bytes = n.CGImageGetBytesPerRow(image.raster()),
        .format = if (image.bits_per_component == 16) .srgb16 else if (n.CGImageGetBitmapInfo(image.raster()) & 0x1f == 6) .xrgb8 else .srgb8,
    };
    try sampling.render(source, view, std.mem.bytesAsSlice([4]u16, pixels), decode.workers, decode.cancel);
    const provider = n.CGDataProviderCreateWithData(null, pixels.ptr, pixels.len, releaseViewport) orelse return error.OutOfMemory;
    owned = false;
    defer n.CFRelease(provider);
    return n.CGImageCreate(request.width, request.height, 16, 64, stride, color, 0x1001, provider, null, false, 0) orelse error.RenderFailed;
}

pub const Renderer = struct {
    linear: n.Ref,
    linear_p3: n.Ref,
    workers: usize,

    pub fn init() !Renderer {
        const linear = n.CGColorSpaceCreateWithName(n.kCGColorSpaceExtendedLinearSRGB) orelse return error.OutOfMemory;
        errdefer n.CFRelease(linear);
        const linear_p3 = n.CGColorSpaceCreateWithName(n.kCGColorSpaceLinearDisplayP3) orelse return error.OutOfMemory;
        return .{ .linear = linear, .linear_p3 = linear_p3, .workers = n.performanceCores() };
    }

    pub fn deinit(self: *const Renderer) void {
        n.CFRelease(self.linear);
        n.CFRelease(self.linear_p3);
    }

    /// Synchronous adapter for headless callers that also own their cache.
    pub fn render(self: *const Renderer, image: *Image, request: Request, purpose: Purpose) !n.Ref {
        if (image.cachedSurface(request)) |surface| {
            if (purpose == .overview) if (image.protectOverview(surface)) |previous| n.CFRelease(previous.native());
            return surface;
        }
        const completed = try self.prepare(image, request);
        if (image.storeSurface(completed, purpose)) |previous| n.CFRelease(previous.native());
        return completed.native();
    }
    /// Returns an owned immutable surface. One worker per image; no mutation of
    /// completed caches, so the UI can publish existing hits during this work.
    pub fn prepare(self: *const Renderer, image: *Image, request: Request) !Surface {
        return self.prepareScheduled(image, request, .{ .workers = self.workers });
    }
    pub fn prepareScheduled(self: *const Renderer, image: *Image, request: Request, decode: Decode) !Surface {
        if (image.backing == .svg) {
            const document = image.backing.svg;
            const t = request.transform;
            const source_height: f64 = @floatFromInt(image.height);
            return .{ .request = request, .image = try renderSvg(document, .{ .width = request.width, .height = request.height }, .{
                .xx = t.a,
                .yx = -t.b,
                .xy = -t.c,
                .yy = t.d,
                .x = t.tx + t.c * source_height,
                .y = @as(f64, @floatFromInt(request.height)) - t.ty - t.d * source_height,
            }, decode.cancel) };
        }
        const view = try View.init(request, image.width, image.height);
        try checkCancellation(decode.cancel);

        const overview = view.overview(image, request.nearest);
        if (image.tiff_pages != null) if (view.region) |region| {
            const needed = if (overview != null) tiff.Region.full(.{ .width = image.width, .height = image.height }) else region;
            try prepareTiffRegion(image, needed, decode, overview != null);
        };
        if (view.copyRegion(image)) |region| {
            if (image.packed_color != null)
                return .{ .request = request, .image = try cropPacked(image, region, decode.cancel) };
        }
        if (image.backend == .libtiff and view.region != null and (request.nearest or view.integerAligned()))
            return .{ .request = request, .image = try nearestTiffViewport(image, request, decode.cancel) };
        if (!request.nearest and view.region != null) if (view.sample_view) |grid| {
            const color = switch (image.packed_color orelse .profile) {
                .srgb => self.linear,
                .display_p3 => self.linear_p3,
                .profile => null,
            };
            if (color) |linear| return .{ .request = request, .image = try sample(image, request, grid, overview, linear, decode) };
        };
        if (image.backend == .libtiff) {
            const context = try viewportContext(request, self.linear);
            defer n.CFRelease(context);
            if (view.region) |region| {
                if (overview) |reduced| {
                    n.CGContextClipToRect(context, imageRect(image.raster()));
                    const factor: f64 = @floatFromInt(reduced.reduction.factor());
                    const size = imageRect(reduced.image).size;
                    const height = size.height * factor;
                    n.CGContextDrawImage(context, n.rect(0, @as(f64, @floatFromInt(image.height)) - height, size.width * factor, height), reduced.image);
                } else if (region.width == image.width and region.height == image.height and image.decoded_bytes <= 64 * 1024 * 1024) {
                    // A complete, modest source needs no crop or copy.
                    n.CGContextDrawImage(context, imageRect(image.raster()), image.raster());
                } else {
                    try drawTiff(context, image, region, @min(view.scale_x, view.scale_y), decode.cancel);
                }
            }
            return .{ .request = request, .image = try finish(context, decode.cancel) };
        }
        return .{ .request = request, .image = try drawImage(image.raster(), request, self.linear, decode.cancel) };
    }
};

/// The viewer uses scale, pan and the eight axis-aligned orientations.
/// Source coverage uses image edges rather than pixel centers.
const View = struct {
    region: ?tiff.Region,
    scale_x: f64,
    scale_y: f64,
    sample_view: ?sampling.View,

    fn overview(self: View, image: *const Image, nearest: bool) ?Overview {
        if (nearest) return null;
        const candidate = image.tiff_overview orelse return null;
        const factor: f64 = @floatFromInt(candidate.reduction.factor());
        return if (@max(self.scale_x, self.scale_y) * factor <= 1) candidate else null;
    }

    fn integerAligned(self: View) bool {
        const grid = self.sample_view orelse return false;
        return grid.scale == 1 and @floor(grid.origin_x) == grid.origin_x and @floor(grid.origin_y) == grid.origin_y;
    }

    fn copyRegion(self: View, image: *const Image) ?tiff.Region {
        const grid = self.sample_view orelse return null;
        if (!self.integerAligned() or grid.swap_axes or grid.flip_x or grid.flip_y) return null;
        const col = sampling.CopySpan.clipped(grid.origin_x, image.width, grid.width);
        const row = sampling.CopySpan.clipped(grid.origin_y, image.height, grid.height);
        if (col.count != grid.width or row.count != grid.height) return null;
        return .{ .x = @intCast(col.source), .y = @intCast(row.source), .width = @intCast(col.count), .height = @intCast(row.count) };
    }

    fn init(request: Request, width: u32, height: u32) !View {
        if (request.width == 0 or request.height == 0 or request.width > 16384 or request.height > 16384) return error.InvalidViewport;
        const t = request.transform;
        const direct = t.b == 0 and t.c == 0;
        if ((!direct and (t.a != 0 or t.d != 0)) or !std.math.isFinite(t.tx) or !std.math.isFinite(t.ty)) return error.InvalidViewport;
        const x = if (direct) t.a else t.b;
        const y = if (direct) t.d else t.c;
        const scale_x = @abs(x);
        const scale_y = @abs(y);
        if (scale_x == 0 or scale_y == 0 or !std.math.isFinite(scale_x) or !std.math.isFinite(scale_y)) return error.InvalidViewport;
        const out_width: f64 = @floatFromInt(request.width);
        const out_height: f64 = @floatFromInt(request.height);
        const source_height: f64 = @floatFromInt(height);
        const source_x = if (direct) t.tx else t.ty;
        const source_y = if (direct) t.ty else t.tx;
        const grid_x = if (direct) source_x else out_height - source_x;
        const grid_y = if (direct) out_height - source_y - y * source_height else source_y + y * source_height;
        const view_width = if (direct) request.width else request.height;
        const view_height = if (direct) request.height else request.width;
        const flip_x = if (direct) x < 0 else x > 0;
        const flip_y = if (direct) y < 0 else y > 0;
        const low_x, const high_x = coveredAxis(source_x, x, if (direct) out_width else out_height, width);
        const low_y, const high_y = coveredAxis(source_y, y, if (direct) out_height else out_width, height);
        return .{
            .region = if (low_x < high_x and low_y < high_y) .{ .x = low_x, .y = height - high_y, .width = high_x - low_x, .height = high_y - low_y } else null,
            .scale_x = scale_x,
            .scale_y = scale_y,
            .sample_view = if (scale_x == scale_y) .{
                .width = view_width,
                .height = view_height,
                .scale = scale_x,
                .origin_x = if (flip_x) @as(f64, @floatFromInt(view_width)) - grid_x else grid_x,
                .origin_y = if (flip_y) @as(f64, @floatFromInt(view_height)) - grid_y else grid_y,
                .swap_axes = !direct,
                .flip_x = flip_x,
                .flip_y = flip_y,
            } else null,
        };
    }

    fn coveredAxis(origin: f64, scale: f64, view_len: f64, source_len: u32) struct { u32, u32 } {
        const len: f64 = @floatFromInt(source_len);
        const a = -origin / scale;
        const b = (view_len - origin) / scale;
        const low = @min(a, b);
        const high = @max(a, b);
        // Box samples stay within the viewport edges. The extra source pixels
        // cover bilinear taps and Core Graphics' small reconstruction filter.
        const border = if (@abs(scale) >= 1) 2 else @min(len, @ceil(2 / @abs(scale)) + 2);
        return .{
            @intFromFloat(std.math.clamp(@floor(low) - border, 0, len)),
            @intFromFloat(std.math.clamp(@ceil(high) + border, 0, len)),
        };
    }
};

/// Page decoding and sample jobs share the scheduler's CPU budget.
pub fn workerDemand(image: *const Image, request: Request, available: usize) usize {
    if (image.tiff_pages) |pages| return @min(available, pages.max_workers);
    if (image.packed_color == null or image.packed_color == .profile or request.nearest or available < 2) return 0;
    const view = View.init(request, image.width, image.height) catch return 0;
    if (view.integerAligned()) return 0;
    var grid = view.sample_view orelse return 0;
    const factor = if (view.overview(image, false)) |overview| overview.reduction.factor() else 1;
    grid.scale *= @floatFromInt(factor);
    const lanes = sampling.workerCount((image.width + factor - 1) / factor, (image.height + factor - 1) / factor, grid, available);
    return if (lanes > 1) lanes else 0;
}

fn checkCancellation(cancel: ?*const std.atomic.Value(bool)) error{Cancelled}!void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
}

fn renderSvg(document: svg.Document, size: Extent, transform: svg.Transform, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const bytes = try svg.storageBytes(size);
    const available = n.availableMemory();
    if (available != 0 and bytes > available) return error.OutOfMemory;
    const pixels = try std.heap.c_allocator.alloc(u8, bytes);
    var provider_owns = false;
    errdefer if (!provider_owns) std.heap.c_allocator.free(pixels);
    try document.render(size, transform, pixels, cancel);
    const color = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
    defer n.CFRelease(color);
    const provider = n.CGDataProviderCreateWithData(null, pixels.ptr, pixels.len, releaseViewport) orelse return error.OutOfMemory;
    provider_owns = true;
    defer n.CFRelease(provider);
    return n.CGImageCreate(size.width, size.height, 8, 32, @as(usize, size.width) * 4, color, 0x4001, provider, null, false, 0) orelse error.RenderFailed;
}

/// Raster exports use the intrinsic size. Thumbnails use their output extent.
pub fn rasterize(image: *const Image, width: u32, height: u32, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    return switch (image.backing) {
        .raster => |native| n.CFRetain(native),
        .svg => |document| blk: {
            const size = svg.fit(document.extent, width, height);
            break :blk try renderSvg(document, size, .{
                .xx = @as(f64, @floatFromInt(size.width)) / @as(f64, @floatFromInt(document.extent.width)),
                .yy = @as(f64, @floatFromInt(size.height)) / @as(f64, @floatFromInt(document.extent.height)),
            }, cancel);
        },
    };
}

fn imageRect(image: n.Ref) n.Rect {
    return n.rect(0, 0, @floatFromInt(n.CGImageGetWidth(image)), @floatFromInt(n.CGImageGetHeight(image)));
}

fn viewportContext(request: Request, color: n.Ref) !n.Ref {
    const context = n.CGBitmapContextCreate(null, request.width, request.height, 16, 0, color, 0x1101) orelse
        n.CGBitmapContextCreate(null, request.width, request.height, 32, 0, color, 0x2101) orelse return error.OutOfMemory;
    n.CGContextSetInterpolationQuality(context, if (request.nearest) 1 else 3);
    n.CGContextSetShouldAntialias(context, !request.nearest);
    n.CGContextConcatCTM(context, request.transform);
    return context;
}

fn finish(context: n.Ref, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    try checkCancellation(cancel);
    return n.CGBitmapContextCreateImage(context) orelse error.RenderFailed;
}

fn drawImage(image: n.Ref, request: Request, color: n.Ref, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const context = try viewportContext(request, color);
    defer n.CFRelease(context);
    n.CGContextDrawImage(context, imageRect(image), image);
    return finish(context, cancel);
}

/// A compact crop keeps native reads inside decoded blocks and bounds the
/// working memory even when the source spans tens of thousands of pixels.
fn cropPacked(image: *const Image, region: tiff.Region, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const source = image.ownedPixels() orelse return error.RenderFailed;
    const source_stride = n.CGImageGetBytesPerRow(image.raster());
    const pixel_bytes = image.bits_per_component / 2;
    const stride = @as(usize, region.width) * pixel_bytes;
    const pixels = try std.heap.c_allocator.alloc(u8, stride * region.height);
    var owned = true;
    errdefer if (owned) std.heap.c_allocator.free(pixels);
    const first = @as(usize, region.y) * source_stride + @as(usize, region.x) * pixel_bytes;
    for (0..region.height) |row| {
        try checkCancellation(cancel);
        @memcpy(pixels[row * stride ..][0..stride], source[first + row * source_stride ..][0..stride]);
    }
    const provider = n.CGDataProviderCreateWithData(null, pixels.ptr, pixels.len, releaseViewport) orelse return error.OutOfMemory;
    owned = false;
    defer n.CFRelease(provider);
    return n.CGImageCreate(region.width, region.height, image.bits_per_component, pixel_bytes * 8, stride, n.CGImageGetColorSpace(image.raster()).?, n.CGImageGetBitmapInfo(image.raster()), provider, null, true, 0) orelse error.RenderFailed;
}

fn drawTiff(context: n.Ref, image: *Image, region: tiff.Region, scale: f64, cancel: ?*const std.atomic.Value(bool)) !void {
    const tile = 1024;
    const border: u32 = @intFromFloat(@min(tile, @ceil(4 / scale)));
    const right = region.x + region.width;
    const bottom = region.y + region.height;
    var y = region.y;
    while (y < bottom) {
        const height = @min(tile, bottom - y);
        var x = region.x;
        while (x < right) {
            try checkCancellation(cancel);
            const width = @min(tile, right - x);
            const left = @max(region.x, x -| border);
            const top = @max(region.y, y -| border);
            const crop: tiff.Region = .{
                .x = left,
                .y = top,
                .width = @min(right, (x + width) +| border) - left,
                .height = @min(bottom, (y + height) +| border) - top,
            };
            const native = try cropPacked(image, crop, cancel);
            defer n.CFRelease(native);
            n.CGContextSaveGState(context);
            // Clip only where two tiles meet. Leave the image's outer
            // coverage to the antialiased image draw itself.
            if (x != region.x or y != region.y or x + width != right or y + height != bottom) {
                const pad = @as(f64, @floatFromInt(tile)) + 1;
                const left_clip = @as(f64, @floatFromInt(x)) - if (x == region.x) pad else @as(f64, 0);
                const right_clip = @as(f64, @floatFromInt(x + width)) + if (x + width == right) pad else @as(f64, 0);
                const top_clip = @as(f64, @floatFromInt(y)) - if (y == region.y) pad else @as(f64, 0);
                const bottom_clip = @as(f64, @floatFromInt(y + height)) + if (y + height == bottom) pad else @as(f64, 0);
                n.CGContextSetShouldAntialias(context, false);
                n.CGContextClipToRect(context, n.rect(left_clip, @as(f64, @floatFromInt(image.height)) - bottom_clip, right_clip - left_clip, bottom_clip - top_clip));
                n.CGContextSetShouldAntialias(context, true);
            }
            n.CGContextDrawImage(context, n.rect(@floatFromInt(crop.x), @floatFromInt(image.height - crop.y - crop.height), @floatFromInt(crop.width), @floatFromInt(crop.height)), native);
            n.CGContextRestoreGState(context);
            x += width;
        }
        y += height;
    }
}

/// Apply a quarter-turn or reflection before passing the pixels to ImageIO.
pub fn copyOriented(image: n.Ref, rotation: u2, mirror: u2, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    try checkCancellation(cancel);
    const width = n.CGImageGetWidth(image);
    const height = n.CGImageGetHeight(image);
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const swapped = rotation & 1 != 0;
    const output_width = if (swapped) height else width;
    const output_height = if (swapped) width else height;
    var transform: n.Affine = switch (rotation) {
        0 => .{ .a = 1, .b = 0, .c = 0, .d = 1 },
        1 => .{ .a = 0, .b = -1, .c = 1, .d = 0, .ty = w },
        2 => .{ .a = -1, .b = 0, .c = 0, .d = -1, .tx = w, .ty = h },
        3 => .{ .a = 0, .b = 1, .c = -1, .d = 0, .tx = h },
    };
    if (mirror & 1 != 0) {
        transform.a = -transform.a;
        transform.c = -transform.c;
        transform.tx = @as(f64, @floatFromInt(output_width)) - transform.tx;
    }
    if (mirror & 2 != 0) {
        transform.b = -transform.b;
        transform.d = -transform.d;
        transform.ty = @as(f64, @floatFromInt(output_height)) - transform.ty;
    }
    const source = n.CGImageGetColorSpace(image) orelse return error.RenderFailed;
    const model = n.CGColorSpaceGetModel(source);
    const bits: usize = if (n.CGImageGetBitsPerComponent(image) > 8) 16 else 8;
    const order: u32 = if (bits == 16) 0x1000 else 0x4000;
    const context = if (model == 0 or model == 1)
        n.CGBitmapContextCreate(null, output_width, output_height, bits, 0, source, order | 1)
    else context: {
        const color = n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
        defer n.CFRelease(color);
        break :context n.CGBitmapContextCreate(null, output_width, output_height, bits, 0, color, order | 1);
    };
    const target = context orelse return error.OutOfMemory;
    defer n.CFRelease(target);
    n.CGContextSetInterpolationQuality(target, 1);
    n.CGContextSetShouldAntialias(target, false);
    n.CGContextConcatCTM(target, transform);
    n.CGContextDrawImage(target, n.rect(0, 0, w, h), image);
    return finish(target, cancel);
}
