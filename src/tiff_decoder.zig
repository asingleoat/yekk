//! Core Graphics ownership adapter for the shared libtiff decoder.
const std = @import("std");
const n = @import("platform/native.zig");
const model = @import("image.zig");
const shared = @import("tiff_pixels");
pub const Options = shared.Options;
pub const Timings = shared.Timings;
pub const Layout = shared.Layout;

pub fn load(path: []const u8, allocator: std.mem.Allocator, limits: model.Limits) model.Failure!?*model.Image {
    return loadImpl(false, path, allocator, null, .{ .workers = limits.tiff_workers, .simd_predictor = limits.simd_predictor, .raw_retirement = limits.raw_retirement, .cancel = limits.cancel }, limits.tiff_view);
}
pub fn measure(path: []const u8, allocator: std.mem.Allocator, _: model.Limits, timings: *Timings, options: Options) model.Failure!?*model.Image {
    return loadImpl(true, path, allocator, timings, options, null);
}
fn loadImpl(comptime measured: bool, path: []const u8, allocator: std.mem.Allocator, timings: ?*Timings, options: Options, view: ?shared.InitialView) model.Failure!?*model.Image {
    const started = if (measured) n.now() else 0;
    var plan = (try shared.Plan.open(path)) orelse return null;
    defer plan.deinit();
    const space = if (plan.profile.len > 0) profile: {
        const data = n.CFDataCreate(null, plan.profile.ptr, @intCast(plan.profile.len)) orelse return error.OutOfMemory;
        defer n.CFRelease(data);
        break :profile n.CGColorSpaceCreateWithICCData(data) orelse return null;
    } else n.CGColorSpaceCreateWithName(n.kCGColorSpaceSRGB) orelse return error.OutOfMemory;
    defer n.CFRelease(space);
    if (n.CGColorSpaceGetModel(space) != 1) return null;
    var selected = options;
    selected.prefix_bytes = @sizeOf(model.Image);
    selected.row_alignment = 64;
    if (selected.workers == 0) selected.workers = n.performanceCores();
    if (measured) timings.?.metadata_ms = (n.now() - started) * 1000;
    if (view) |initial| switch (initial) {
        .detail => |viewport| if (plan.canPage(viewport)) {
            selected.overview = viewport;
            const paged = (try plan.allocatePages(allocator, selected)).?;
            return try fromPaged(paged, space);
        },
        .overview => |viewport| {
            selected.overview = viewport;
            const available = n.availableMemory();
            if (available != 0 and try plan.fullStorageBytes(selected) > available) selected.overview = null;
        },
    };
    const decoded = plan.decode(measured, allocator, selected, timings) catch |err| retry: {
        if (err != error.OutOfMemory or selected.overview == null) return err;
        selected.overview = null;
        break :retry try plan.decode(measured, allocator, selected, timings);
    };
    const native_started = if (measured) n.now() else 0;
    const image = try fromDecoded(decoded, space, .libtiff);
    if (measured) {
        timings.?.native_ms = (n.now() - native_started) * 1000;
        timings.?.total_ms = (n.now() - started) * 1000;
    }
    return image;
}

fn wrapOverview(overview: shared.Overview, source: n.Ref, source_space: n.Ref) ?n.Ref {
    const color = if (overview.source_profile) n.CFRetain(source_space) else n.CGColorSpaceCreateWithName(n.kCGColorSpaceExtendedLinearSRGB) orelse return null;
    defer n.CFRelease(color);
    const owner = n.CFRetain(source);
    const provider = n.CGDataProviderCreateWithData(@constCast(owner), overview.pixels.ptr, overview.pixels.len, releaseSource) orelse {
        n.CFRelease(owner);
        return null;
    };
    defer n.CFRelease(provider);
    return n.CGImageCreate(overview.width, overview.height, 16, 64, overview.row_bytes, color, 0x1005, provider, null, true, 0);
}

fn releaseSource(info: ?*anyopaque, _: ?*const anyopaque, _: usize) callconv(.c) void {
    n.CFRelease(info.?);
}

pub fn storageLayout(width: usize, height: usize, scratch: usize, workers: usize) model.Failure!Layout {
    return shared.storageLayout(width, height, scratch, workers, @sizeOf(model.Image), 64, 0);
}

/// Takes ownership on both success and failure; the provider retains the slab.
pub fn fromDecoded(decoded: shared.Decoded, space: n.Ref, backend: model.Backend) model.Failure!*model.Image {
    return fromDecodedWithAlpha(decoded, space, backend, false);
}
pub fn fromDecodedWithAlpha(decoded: shared.Decoded, space: n.Ref, backend: model.Backend, alpha: bool) model.Failure!*model.Image {
    return fromDecodedChannels(decoded, space, backend, alpha, false);
}
pub fn fromDecodedChannels(decoded: shared.Decoded, space: n.Ref, backend: model.Backend, alpha: bool, gray: bool) model.Failure!*model.Image {
    return wrap(decoded, space, backend, alpha, gray, null);
}
pub fn fromPaged(paged: shared.Paged, space: n.Ref) model.Failure!*model.Image {
    return wrap(paged.decoded, space, .libtiff, false, false, paged.pages);
}
fn wrap(decoded: shared.Decoded, space: n.Ref, backend: model.Backend, alpha: bool, gray: bool, pages: ?*shared.Pages) model.Failure!*model.Image {
    var provider_owns = false;
    errdefer if (!provider_owns) decoded.deinit();
    const image: *model.Image = @ptrCast(decoded.slab.ptr);
    image.* = .{ .allocator = decoded.allocator, .backing = undefined, .source_width = decoded.width, .source_height = decoded.height, .width = decoded.width, .height = decoded.height, .decoded_bytes = decoded.pixels.len, .pixel_offset = @intFromPtr(decoded.pixels.ptr) - @intFromPtr(decoded.slab.ptr), .bits_per_component = decoded.bits_per_component, .backend = backend, .raw_retirement = decoded.raw_retirement, .slab = decoded.slab };
    image.tiff_pages = pages;
    if (!gray and !alpha) image.packed_color = model.PackedColor.classify(space, decoded.profile.len != 0);
    if (pages == null) image.scratch_reclaimable_bytes = decoded.reclaimScratch();
    const provider = n.CGDataProviderCreateWithData(image, decoded.pixels.ptr, decoded.pixels.len, model.Image.releasePixels) orelse return error.OutOfMemory;
    provider_owns = true;
    defer n.CFRelease(provider);
    const channels: usize = if (gray) (if (alpha) @as(usize, 2) else 1) else 4;
    const byte_order: u32 = if (decoded.bits_per_component == 16) 0x1000 else if (decoded.order == .argb) 0 else 0x4000;
    const alpha_info: u32 = if (decoded.order == .argb)
        (if (alpha) 4 else 6)
    else if (alpha)
        3
    else if (gray)
        0
    else
        5;
    const bitmap = byte_order | alpha_info;
    image.backing = .{ .raster = n.CGImageCreate(decoded.width, decoded.height, decoded.bits_per_component, @as(usize, decoded.bits_per_component) * channels, decoded.row_bytes, space, bitmap, provider, null, true, 0) orelse return error.DecodeFailed };
    if (decoded.overview) |overview| {
        if (wrapOverview(overview, image.raster(), space)) |native| image.tiff_overview = .{ .image = native, .reduction = overview.reduction, .pixels = overview.pixels, .source_profile = overview.source_profile };
    }
    return image;
}
