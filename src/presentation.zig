//! Worker-only color-managed rendering. Completed native surfaces contain
//! viewport pixels, never the entire high-resolution source.
const std = @import("std");
const objc = @import("objc");
const n = @import("platform/native.zig");
const Image = @import("image.zig").Image;
const tiff = @import("tiff_pixels");
const Extent = @import("raster").Extent;
const sampling = @import("viewport_sampling.zig");
const O = objc.Object;
extern "c" var kCIFormatRGBAh: c_int;
extern "c" var kCIFormatRGBAf: c_int;
extern "c" var kCIContextMemoryLimit: n.Ref;
extern "c" fn CGColorSpaceCopyPropertyList(n.Ref) ?n.Ref;
extern "c" fn MTLCreateSystemDefaultDevice() ?n.Ref;
extern "c" var kCIContextWorkingFormat: n.Ref;
extern "c" var kCIContextCacheIntermediates: n.Ref;
extern "c" var kCIContextWorkingColorSpace: n.Ref;
extern "c" var kCIContextUseSoftwareRenderer: n.Ref;
extern "c" var kCGColorSpaceExtendedLinearSRGB: n.Ref;
extern "c" fn dispatch_once_f(*isize, ?*anyopaque, *const fn (?*anyopaque) callconv(.c) void) void;
pub const Purpose = @import("image.zig").SurfacePurpose;
pub const Surface = @import("image.zig").Surface;
pub const Request = @import("image.zig").RenderRequest;
pub const Decode = struct {
    workers: usize = 1,
    cancel: ?*const std.atomic.Value(bool) = null,
    blocks: ?*usize = null,
};

fn releaseCropOwner(info: ?*anyopaque, _: ?*const anyopaque, _: usize) callconv(.c) void {
    n.CFRelease(info.?);
}

fn cropImage(image: *Image, region: tiff.Region) !n.Ref {
    // The cropped provider borrows initialized pixels and pins the original
    // provider, which owns the slab until the last native reader is gone.
    const row_bytes = n.CGImageGetBytesPerRow(image.native);
    const pixel_bytes = image.bits_per_component / 2;
    const offset = image.pixel_offset + @as(usize, region.y) * row_bytes + @as(usize, region.x) * pixel_bytes;
    const slab = image.slab orelse return error.RenderFailed;
    const owner = n.CFRetain(image.native);
    const provider = n.CGDataProviderCreateWithData(@constCast(owner), slab[offset..].ptr, @as(usize, region.height) * row_bytes, releaseCropOwner) orelse {
        n.CFRelease(owner);
        return error.OutOfMemory;
    };
    defer n.CFRelease(provider);
    return n.CGImageCreate(region.width, region.height, image.bits_per_component, pixel_bytes * 8, row_bytes, n.CGImageGetColorSpace(image.native) orelse return error.RenderFailed, n.CGImageGetBitmapInfo(image.native), provider, null, true, 0) orelse error.RenderFailed;
}

fn releaseViewport(_: ?*anyopaque, data: ?*const anyopaque, len: usize) callconv(.c) void {
    const pixels: [*]u8 = @ptrCast(@constCast(data.?));
    std.heap.c_allocator.free(pixels[0..len]);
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
    const source_stride = n.CGImageGetBytesPerRow(image.native);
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
    const color = n.CGImageGetColorSpace(image.native) orelse return error.RenderFailed;
    const bitmap = (n.CGImageGetBitmapInfo(image.native) & ~@as(u32, 0x1f)) | 1;
    return n.CGImageCreate(request.width, request.height, image.bits_per_component, pixel_bytes * 8, stride, color, bitmap, provider, null, false, 0) orelse error.RenderFailed;
}

/// Limit native color conversion and filtering to overlapping source crops.
/// The clips assign each destination pixel to one tile.
fn filteredTiffViewport(image: *Image, request: Request, region: tiff.Region, color: n.Ref, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const context = n.CGBitmapContextCreate(null, request.width, request.height, 32, 0, color, 0x2101) orelse return error.OutOfMemory;
    defer n.CFRelease(context);
    n.CGContextConcatCTM(context, request.transform);
    n.CGContextSetShouldAntialias(context, false);
    n.CGContextSetInterpolationQuality(context, 3);

    // Work on small crops so native profile conversion uses bounded scratch.
    const tile = 1024;
    const t = request.transform;
    const scale = @min(@sqrt(t.a * t.a + t.b * t.b), @sqrt(t.c * t.c + t.d * t.d));
    if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidViewport;
    const border: u32 = @intFromFloat(@min(tile, @ceil(4 / scale)));
    const right = region.x + region.width;
    const bottom = region.y + region.height;
    var y = region.y;
    while (y < bottom) {
        const height = @min(tile, bottom - y);
        var x = region.x;
        while (x < right) {
            if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
            const width = @min(tile, right - x);
            const left = @max(region.x, x -| border);
            const top = @max(region.y, y -| border);
            const crop: tiff.Region = .{
                .x = left,
                .y = top,
                .width = @min(right, (x + width) +| border) - left,
                .height = @min(bottom, (y + height) +| border) - top,
            };
            const native = try cropImage(image, crop);
            defer n.CFRelease(native);
            n.CGContextSaveGState(context);
            n.CGContextClipToRect(context, n.rect(@floatFromInt(x), @floatFromInt(image.height - y - height), @floatFromInt(width), @floatFromInt(height)));
            n.CGContextDrawImage(context, n.rect(@floatFromInt(crop.x), @floatFromInt(image.height - crop.y - crop.height), @floatFromInt(crop.width), @floatFromInt(crop.height)), native);
            n.CGContextRestoreGState(context);
            x += width;
        }
        y += height;
    }
    return n.CGBitmapContextCreateImage(context) orelse error.RenderFailed;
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

fn prepareSampledTiff(image: *Image, request: Request, decode: Decode, axis_aligned: bool) !Surface {
    const t = request.transform;
    const extent: Extent = .{ .width = image.width, .height = image.height };
    const full = tiff.Region.full(extent);
    const origin_y = @as(f64, @floatFromInt(request.height)) - t.ty - t.d * @as(f64, @floatFromInt(extent.height));
    const overview = if (image.tiff_overview) |candidate| select: {
        const factor: f64 = @floatFromInt(candidate.reduction.factor());
        if (request.nearest or t.a * factor > 1) break :select null;
        break :select candidate;
    } else null;
    const region = if (axis_aligned and overview == null)
        tiff.Region.coveringView(extent, .{ .width = request.width, .height = request.height }, t.tx, origin_y, t.a) orelse full
    else
        full;
    try prepareTiffRegion(image, region, decode, overview != null);
    const native = if (request.nearest)
        try nearestTiffViewport(image, request, decode.cancel)
    else
        try sampleTiff(image, request, origin_y, overview != null, decode.cancel);
    return .{ .request = request, .storage = .{ .bitmap = native } };
}

fn sampleTiff(image: *Image, request: Request, origin_y: f64, use_overview: bool, cancel: ?*const std.atomic.Value(bool)) !n.Ref {
    const stride = @as(usize, request.width) * @sizeOf([4]u16);
    const pixels = try std.heap.c_allocator.alignedAlloc(u8, .of(u16), stride * request.height);
    var owned = true;
    errdefer if (owned) std.heap.c_allocator.free(pixels);
    const factor: f64 = if (use_overview) @floatFromInt(image.tiff_overview.?.reduction.factor()) else 1;
    const source: sampling.Source = if (use_overview) .{
        .pixels = image.tiff_overview.?.pixels,
        .width = n.CGImageGetWidth(image.tiff_overview.?.image),
        .height = n.CGImageGetHeight(image.tiff_overview.?.image),
        .row_bytes = n.CGImageGetBytesPerRow(image.tiff_overview.?.image),
        .format = .linear16,
        .content = .{
            .width = @as(f64, @floatFromInt(image.width)) / factor,
            .height = @as(f64, @floatFromInt(image.height)) / factor,
        },
    } else .{
        .pixels = (image.slab orelse return error.RenderFailed)[image.pixel_offset..][0..image.decoded_bytes],
        .width = image.width,
        .height = image.height,
        .row_bytes = n.CGImageGetBytesPerRow(image.native),
        .format = .srgb8,
    };
    try sampling.render(source, .{
        .width = request.width,
        .height = request.height,
        .scale = request.transform.a * factor,
        .origin_x = request.transform.tx,
        .origin_y = origin_y,
    }, std.mem.bytesAsSlice([4]u16, pixels), cancel);
    const provider = n.CGDataProviderCreateWithData(null, pixels.ptr, pixels.len, releaseViewport) orelse return error.OutOfMemory;
    owned = false;
    defer n.CFRelease(provider);
    const color = n.CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB) orelse return error.OutOfMemory;
    defer n.CFRelease(color);
    return n.CGImageCreate(request.width, request.height, 16, 64, stride, color, 0x1001, provider, null, false, 0) orelse error.RenderFailed;
}

pub fn samplerRequested() bool {
    const value = @import("system").getenv("YEKK_VIEWPORT_SAMPLER") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "1");
}

pub const Renderer = struct {
    once: isize = 0,
    context: O = .{ .value = null },
    color: ?n.Ref = null,
    surface_color: ?n.Ref = null,
    software: bool = false,
    viewport_sampler: bool = false,
    input_limit: n.Size = .{ .width = 0, .height = 0 },
    device_budget_bytes: u64 = 0,
    shared_frames: std.atomic.Value(usize) = .init(0),
    shared_enabled: std.atomic.Value(bool) = .init(true),
    ready: std.atomic.Value(bool) = .init(false),
    pub fn deinit(self: *Renderer) void {
        self.context.release();
        if (self.surface_color) |color| n.CFRelease(color);
        if (self.color) |color| n.CFRelease(color);
    }
    fn initialize(context: ?*anyopaque) callconv(.c) void {
        const self: *Renderer = @ptrCast(@alignCast(context.?));
        self.color = n.CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
        const color = self.color orelse return;
        self.surface_color = CGColorSpaceCopyPropertyList(color);
        var format: c_int = kCIFormatRGBAf;
        const number = n.CFNumberCreate(null, 3, &format) orelse return;
        defer n.CFRelease(number);
        // Let the system choose the GPU. Use that same device's reported
        // working-set guidance for Core Image, rather than a fixed MB quota or
        // a fraction of host RAM (which is inappropriate for discrete GPUs).
        const device_ref = if (self.software) null else MTLCreateSystemDefaultDevice();
        const device: O = .{ .value = if (device_ref) |ref| @ptrCast(@alignCast(@constCast(ref))) else null };
        defer device.release();
        const budget = if (device.value != null) device.msgSend(u64, "recommendedMaxWorkingSetSize", .{}) else 0;
        var megabytes: i64 = @intCast(budget / (1024 * 1024));
        const memory = if (megabytes > 0) n.CFNumberCreate(null, 4, &megabytes) else null;
        defer if (memory) |value| n.CFRelease(value);
        if (memory != null) self.device_budget_bytes = budget;
        const keys = [_]n.Ref{ kCIContextWorkingFormat, kCIContextCacheIntermediates, kCIContextWorkingColorSpace, kCIContextUseSoftwareRenderer, kCIContextMemoryLimit };
        const values = [_]n.Ref{ number, n.kCFBooleanTrue, color, if (self.software) n.kCFBooleanTrue else n.kCFBooleanFalse, memory orelse number };
        const options = n.CFDictionaryCreate(null, &keys, &values, if (memory != null) keys.len else keys.len - 1, &n.kCFTypeDictionaryKeyCallBacks, &n.kCFTypeDictionaryValueCallBacks) orelse return;
        defer n.CFRelease(options);
        const allocated = objc.getClass("CIContext").?.msgSend(O, "alloc", .{});
        self.context = if (device.value != null) allocated.msgSend(O, "initWithMTLDevice:options:", .{ device, options }) else allocated.msgSend(O, "initWithOptions:", .{options});
        if (self.context.value != null) {
            self.input_limit = self.context.msgSend(n.Size, "inputImageMaximumSize", .{});
            self.ready.store(true, .release);
        }
    }
    /// Synchronous adapter for headless callers that also own their cache.
    pub fn render(self: *Renderer, image: *Image, request: Request, purpose: Purpose) !n.Ref {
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
    pub fn prepare(self: *Renderer, image: *Image, request: Request) !Surface {
        return self.prepareScheduled(image, request, .{});
    }
    pub fn prepareScheduled(self: *Renderer, image: *Image, request: Request, decode: Decode) !Surface {
        if (request.width == 0 or request.height == 0 or request.width > 16384 or request.height > 16384) return error.InvalidViewport;
        const t = request.transform;
        const axis_aligned = t.a == t.d and t.b == 0 and t.c == 0 and t.a > 0 and std.math.isFinite(t.a);
        if (self.viewport_sampler and image.backend == .libtiff and
            (request.nearest or (image.tiff_srgb and image.bits_per_component == 8 and axis_aligned)))
            return prepareSampledTiff(image, request, decode, axis_aligned);

        dispatch_once_f(&self.once, self, initialize);
        if (self.context.value == null) return error.RendererUnavailable;
        var transform = t;
        var crop: ?n.Ref = null;
        defer if (crop) |value| n.CFRelease(value);
        const overview = if (image.tiff_overview) |value| select: {
            const factor: f64 = @floatFromInt(value.reduction.factor());
            break :select if (axis_aligned and !request.nearest and transform.a * factor <= 1 and
                self.acceptsInput(n.CGImageGetWidth(value.image), n.CGImageGetHeight(value.image))) value else null;
        } else null;
        if (image.backend == .libtiff) {
            const extent: Extent = .{ .width = image.width, .height = image.height };
            const full = tiff.Region.full(extent);
            const region = if (axis_aligned and overview == null)
                tiff.Region.coveringView(extent, .{ .width = request.width, .height = request.height }, transform.tx, @as(f64, @floatFromInt(request.height)) - transform.ty - transform.d * @as(f64, @floatFromInt(extent.height)), transform.a) orelse full
            else
                full;
            try prepareTiffRegion(image, region, decode, overview != null);
            if (overview == null and !self.acceptsInput(region.width, region.height)) {
                const native = if (request.nearest)
                    try nearestTiffViewport(image, request, decode.cancel)
                else
                    try filteredTiffViewport(image, request, region, self.color.?, decode.cancel);
                return .{ .request = request, .storage = .{ .bitmap = native } };
            }
            if (!std.meta.eql(region, full)) {
                crop = try cropImage(image, region);
                transform.tx += transform.a * @as(f64, @floatFromInt(region.x));
                transform.ty += transform.d * @as(f64, @floatFromInt(extent.height - region.y - region.height));
            }
        }
        var alternate = crop;
        var image_bounds: ?n.Rect = null;
        if (overview) |value| {
            const factor: f64 = @floatFromInt(value.reduction.factor());
            const width: f64 = @floatFromInt(image.width);
            const height: f64 = @floatFromInt(image.height);
            const reduced_height: f64 = @floatFromInt(n.CGImageGetHeight(value.image));
            // Keep the original grid from the top-left corner. Clip the
            // partial blocks at the right and bottom to the source extent.
            image_bounds = n.rect(transform.tx, transform.ty, transform.a * width, transform.d * height);
            transform.ty -= transform.d * (factor * reduced_height - height);
            transform.a *= factor;
            transform.d *= factor;
            alternate = value.image;
        }
        const input: O = if (alternate) |native| cropped: {
            break :cropped objc.getClass("CIImage").?.msgSend(O, "alloc", .{}).msgSend(O, "initWithCGImage:", .{native});
        } else original: {
            if (image.ci_source) |source| break :original .{ .value = @ptrCast(@alignCast(@constCast(source))) };
            const created = objc.getClass("CIImage").?.msgSend(O, "alloc", .{}).msgSend(O, "initWithCGImage:", .{image.native});
            if (created.value == null) return error.RenderFailed;
            image.ci_source = @ptrCast(created.value.?);
            break :original created;
        };
        defer if (alternate != null) input.release();
        if (input.value == null) return error.RenderFailed;
        const sampled = if (request.nearest) input.msgSend(O, "imageBySamplingNearest", .{}) else input;
        var transformed = sampled.msgSend(O, "imageByApplyingTransform:highQualityDownsample:", .{ transform, !request.nearest });
        if (image_bounds) |rect| transformed = transformed.msgSend(O, "imageByCroppingToRect:", .{rect});
        const bounds = n.rect(0, 0, @floatFromInt(request.width), @floatFromInt(request.height));
        const clear_color = objc.getClass("CIColor").?.msgSend(O, "colorWithRed:green:blue:alpha:", .{ @as(f64, 0), @as(f64, 0), @as(f64, 0), @as(f64, 0) });
        const clear = objc.getClass("CIImage").?.msgSend(O, "imageWithColor:", .{clear_color}).msgSend(O, "imageByCroppingToRect:", .{bounds});
        const composite = transformed.msgSend(O, "imageByCompositingOverImage:", .{clear}).msgSend(O, "imageByCroppingToRect:", .{bounds});
        const shared = if (!self.software and self.surface_color != null and self.shared_enabled.load(.acquire)) @import("platform/render_surface.zig").render(self.context, composite, bounds, self.color.?, self.surface_color.?) else null;
        if (!self.software) {
            if (shared != null) {
                _ = self.shared_frames.fetchAdd(1, .monotonic);
            } else self.shared_enabled.store(false, .release);
        }
        const completed: Surface = .{ .request = request, .storage = if (shared) |value| .{ .shared = .{ .image = value.image, .display = value.display } } else .{ .bitmap = self.context.msgSend(?n.Ref, "createCGImage:fromRect:format:colorSpace:deferred:", .{ composite, bounds, kCIFormatRGBAh, self.color.?, false }) orelse return error.RenderFailed } };
        return completed;
    }

    fn acceptsInput(self: *const Renderer, width: usize, height: usize) bool {
        return (self.input_limit.width <= 0 or @as(f64, @floatFromInt(width)) <= self.input_limit.width) and
            (self.input_limit.height <= 0 or @as(f64, @floatFromInt(height)) <= self.input_limit.height);
    }

    pub fn clearCaches(self: *Renderer) void {
        // Pressure before the first render must not allocate a GPU context.
        if (!self.ready.load(.acquire)) return;
        self.context.msgSend(void, "clearCaches", .{});
        // A transient failure must not permanently disable the shared path.
        self.shared_enabled.store(true, .release);
    }
};
