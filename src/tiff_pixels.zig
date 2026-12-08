//! Shared libtiff decoding, checked storage layout, prediction and orientation.
const std = @import("std");
const c = @import("tiff_bindings");
const system = @import("system");
const runtime = @import("runtime");
const source_file = @import("source");
const platform = @import("platform/tiff_runtime.zig");
const Extent = @import("raster").Extent;
pub const Failure = error{ OutOfMemory, UnreadableImage, InvalidDimensions, SizeOverflow, DecodeFailed, IncompleteImage, SourceChanged, Cancelled };
pub const Options = struct { overview: ?Viewport = null, workers: usize = 1, no_cache: bool = false, poison_allocation: bool = false, dynamic: bool = false, simd_predictor: bool = false, raw_retirement: bool = false, prefix_bytes: usize = 0, row_alignment: usize = 64, cancel: ?*const std.atomic.Value(bool) = null };
pub const Timings = struct {
    metadata_ms: f64 = 0,
    allocation_ms: f64 = 0,
    blocks_ms: f64 = 0,
    conversion_ms: f64 = 0,
    native_ms: f64 = 0,
    total_ms: f64 = 0,
    decode_wall_ms: f64 = 0,
    workers: usize = 1,
    blocks: usize = 0,
    lane_min_ms: f64 = std.math.inf(f64),
    lane_max_ms: f64 = 0,
    simd_predictor: bool = false,
};

pub const Region = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    fn validate(self: Region, source: Extent) Failure!void {
        if (self.width == 0 or self.height == 0 or self.x >= source.width or self.y >= source.height or
            self.width > source.width - self.x or self.height > source.height - self.y) return error.InvalidDimensions;
    }

    pub fn full(source: Extent) Region {
        return .{ .x = 0, .y = 0, .width = source.width, .height = source.height };
    }

    /// The origin places the source's top-left corner in backing pixels.
    /// Keep a sampling border around the visible source pixels.
    pub fn viewport(source: Extent, view: Viewport, x: f64, y: f64, scale: f64) ?Region {
        return if (scale < 1) null else coveringView(source, view, x, y, scale);
    }

    pub fn coveringView(source: Extent, view: Viewport, x: f64, y: f64, scale: f64) ?Region {
        if (scale <= 0 or !std.math.isFinite(scale) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        const width: f64 = @floatFromInt(source.width);
        const height: f64 = @floatFromInt(source.height);
        const minify_border: f64 = if (scale < 1) 2 else 0;
        const left: u32 = @intFromFloat(@min(width, @max(0, @floor((-x - minify_border) / scale) - 2)));
        const top: u32 = @intFromFloat(@min(height, @max(0, @floor((-y - minify_border) / scale) - 2)));
        const right: u32 = @intFromFloat(@min(width, @max(0, @ceil((@as(f64, @floatFromInt(view.width)) - x + minify_border) / scale) + 2)));
        const bottom: u32 = @intFromFloat(@min(height, @max(0, @ceil((@as(f64, @floatFromInt(view.height)) - y + minify_border) / scale) + 2)));
        if (right <= left or bottom <= top) return null;
        return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    }
};
pub const Viewport = struct { width: u32, height: u32 };
pub const InitialView = union(enum) { detail: Viewport, overview: Viewport };

const OverviewLayout = struct {
    offset: usize,
    length: usize,
    width: u32,
    height: u32,
    row_bytes: usize,
    reduction: Reduction,
    curves: ?ProfileCurves,
    inline_blocks: bool,

    fn bind(self: OverviewLayout, slab: []u8) Overview {
        return .{ .pixels = slab[self.offset..][0..self.length], .width = self.width, .height = self.height, .row_bytes = self.row_bytes, .reduction = self.reduction, .source_profile = self.curves != null };
    }
};

const Blocks = struct {
    first_column: usize,
    first_row: usize,
    end_column: usize,
    end_row: usize,

    fn intersecting(region: Region, header: Header) Blocks {
        return .{
            .first_column = region.x / header.block_w,
            .first_row = region.y / header.block_h,
            .end_column = (region.x + region.width - 1) / header.block_w + 1,
            .end_row = (region.y + region.height - 1) / header.block_h + 1,
        };
    }
};

fn openHandle(path: [:0]const u8) ?*c.TIFF {
    const opened = source_file.open(path, false) catch return null;
    return c.TIFFFdOpen(opened.fd, path.ptr, "rm") orelse {
        opened.close();
        return null;
    };
}
const Depth = enum(u8) {
    eight = 8,
    sixteen = 16,

    fn bytes(self: Depth) usize {
        return @backingInt(self) / 8;
    }
};
const Header = struct {
    width: u32,
    height: u32,
    orientation: u16,
    block_w: u32,
    block_h: u32,
    tiled: bool,
    scratch_bytes: usize,
    predictor: bool,
    depth: Depth,

    fn extent(self: Header) Extent {
        return .{ .width = self.width, .height = self.height };
    }

    fn displayExtent(self: Header) Extent {
        return if (self.orientation >= 5) .{ .width = self.height, .height = self.width } else self.extent();
    }

    fn sourceRegion(self: Header, display_region: Region) Region {
        const display = self.displayExtent();
        var region = display_region;
        switch (self.orientation) {
            2, 3, 6, 7 => region.x = display.width - region.x - region.width,
            else => {},
        }
        switch (self.orientation) {
            3, 4, 7, 8 => region.y = display.height - region.y - region.height,
            else => {},
        }
        if (self.orientation >= 5) {
            std.mem.swap(u32, &region.x, &region.y);
            std.mem.swap(u32, &region.width, &region.height);
        }
        return region;
    }

    fn read(tif: *c.TIFF) Failure!?Header {
        var width: u32 = 0;
        var height: u32 = 0;
        var bits: u16 = 0;
        var samples: u16 = 0;
        var photo: u16 = 0;
        var planar: u16 = 1;
        var format: u16 = 1;
        var orientation: u16 = 1;
        if (c.TIFFGetField(tif, 256, &width) == 0 or c.TIFFGetField(tif, 257, &height) == 0 or c.TIFFGetField(tif, 258, &bits) == 0 or c.TIFFGetField(tif, 277, &samples) == 0) return null;
        _ = c.TIFFGetField(tif, 262, &photo);
        _ = c.TIFFGetField(tif, 284, &planar);
        _ = c.TIFFGetField(tif, 339, &format);
        _ = c.TIFFGetField(tif, 274, &orientation);
        if (samples != 3 or photo != 2 or planar != 1 or format != 1 or orientation < 1 or orientation > 8) return null;
        const depth: Depth = switch (bits) {
            8 => .eight,
            16 => .sixteen,
            else => return null,
        };
        if (width == 0 or height == 0) return error.InvalidDimensions;
        const tiled = c.TIFFIsTiled(tif) != 0;
        var block_w = width;
        var block_h = height;
        if (tiled) {
            if (c.TIFFGetField(tif, 322, &block_w) == 0 or c.TIFFGetField(tif, 323, &block_h) == 0) return error.InvalidDimensions;
        } else {
            _ = c.TIFFGetField(tif, 278, &block_h);
            block_h = @min(block_h, height);
        }
        if (block_w == 0 or block_h == 0) return error.InvalidDimensions;
        const scratch = if (tiled) c.TIFFTileSize64(tif) else c.TIFFStripSize64(tif);
        if (scratch == 0 or scratch > std.math.maxInt(isize)) return error.SizeOverflow;
        const expected = try (try @import("raster").Extent.init(block_w, block_h)).bytes(3, depth.bytes());
        if (scratch != expected) return error.InvalidDimensions;
        var compression: u16 = 1;
        var predictor: u16 = 1;
        _ = c.TIFFGetField(tif, 259, &compression);
        if (compression == 8 or compression == 32946) _ = c.TIFFGetField(tif, 317, &predictor);
        return .{ .width = width, .height = height, .orientation = orientation, .block_w = block_w, .block_h = block_h, .tiled = tiled, .scratch_bytes = @intCast(scratch), .predictor = predictor == 2, .depth = depth };
    }
};
pub const Plan = struct {
    name: [4096:0]u8,
    tif: *c.TIFF,
    header: Header,
    stamp: source_file.Stamp,
    profile: []const u8,
    primary_predictor: ?bool = null,

    pub fn open(path: []const u8) Failure!?Plan {
        var name: [4096:0]u8 = undefined;
        if (path.len == 0 or path.len >= name.len or std.mem.indexOfScalar(u8, path, 0) != null) return error.UnreadableImage;
        @memcpy(name[0..path.len], path);
        name[path.len] = 0;
        const path_z = name[0..path.len :0];
        const opened = try source_file.open(path_z, false);
        if (std.meta.activeTag(opened.format) != .tiff) {
            opened.close();
            return null;
        }
        const tif = c.TIFFFdOpen(opened.fd, path_z.ptr, "rm") orelse {
            opened.close();
            return error.DecodeFailed;
        };
        var owned = true;
        defer if (owned) c.TIFFClose(tif);
        const header = (try Header.read(tif)) orelse return null;
        var profile_len: u32 = 0;
        var profile_ptr: ?[*]const u8 = null;
        _ = c.TIFFGetField(tif, 34675, &profile_len, &profile_ptr);
        owned = false;
        return .{ .name = name, .tif = tif, .header = header, .stamp = opened.stamp, .profile = if (profile_ptr) |p| p[0..profile_len] else "" };
    }
    fn validateHandle(self: *const Plan, tif: *c.TIFF) Failure!void {
        var stat: system.struct_stat = undefined;
        if (runtime.files.fstat(c.TIFFFileno(tif), &stat) != 0) return error.UnreadableImage;
        if (!std.meta.eql(source_file.Stamp.fromStat(stat), self.stamp)) return error.SourceChanged;
        const header = (try Header.read(tif)) orelse return error.SourceChanged;
        if (!std.meta.eql(header, self.header)) return error.SourceChanged;
    }
    pub fn deinit(self: *Plan) void {
        c.TIFFClose(self.tif);
    }
    pub fn workerCount(self: Plan, requested: usize, measured: bool) usize {
        const rows = std.math.divCeil(usize, self.header.height, self.header.block_h) catch unreachable;
        return if (!measured and @as(u64, self.header.width) * self.header.height < 8 * 1024 * 1024) 1 else @max(1, @min(requested, rows));
    }
    pub fn decode(self: *Plan, comptime measured: bool, allocator: std.mem.Allocator, options: Options, timings: ?*Timings) Failure!Decoded {
        return self.decodeImpl(measured, false, allocator, options, timings, {});
    }
    /// Decode a source-coordinate rectangle into tightly bounded RGBA storage.
    /// Other orientations use the full decoder until region mapping is supported.
    pub fn decodeRegion(self: *Plan, comptime measured: bool, allocator: std.mem.Allocator, options: Options, timings: ?*Timings, region: Region) Failure!?Decoded {
        try region.validate(self.extent());
        if (self.header.orientation != 1) return null;
        return try self.decodeImpl(measured, true, allocator, options, timings, region);
    }
    pub fn extent(self: *const Plan) Extent {
        return self.header.extent();
    }
    pub fn canPage(self: *const Plan, view: Viewport) bool {
        const header = self.header;
        if (view.width == 0 or view.height == 0) return false;
        const grid = Blocks.intersecting(Region.full(self.extent()), header);
        // The viewport can start between block boundaries. Estimate the
        // maximum number of blocks it can touch including its sampling border.
        const width = if (header.orientation >= 5) view.height else view.width;
        const height = if (header.orientation >= 5) view.width else view.height;
        const rows = @min(grid.end_row, (height +| 4) / header.block_h + @as(usize, 2));
        const columns = @min(grid.end_column, (width +| 4) / header.block_w + @as(usize, 2));
        return rows * columns <= grid.end_row * grid.end_column / 2;
    }
    pub fn allocatePages(self: *const Plan, allocator: std.mem.Allocator, options: Options) Failure!?Paged {
        const header = self.header;
        const display = header.displayExtent();
        const grid = Blocks.intersecting(Region.full(self.extent()), header);
        const count = std.math.mul(usize, grid.end_row, grid.end_column) catch return error.SizeOverflow;
        if (options.cancel) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        const workers = self.workerCount(options.workers, false);
        // Allow a native strided crop at the bottom edge to include its final
        // row's padding even when it starts partway across the full image.
        const reduced = try self.overviewLayout(options);
        const prefix = try decodePrefix(options, reduced);
        const layout = try pixelStorageLayout(header.depth, display.width, @as(usize, display.height) + 1, header.scratch_bytes, workers, prefix, options.row_alignment, self.profile.len);
        const page_offset = try align64(layout.total);
        const flag_offset = std.math.add(usize, page_offset, @sizeOf(Pages)) catch return error.SizeOverflow;
        const flag_end = std.math.add(usize, flag_offset, count) catch return error.SizeOverflow;
        const curves = if (reduced) |value| value.curves else null;
        const lookup_offset = if (curves != null) try align64(flag_end) else flag_end;
        const total = std.math.add(usize, lookup_offset, if (curves != null) @sizeOf(ProfileCurves.Lookup) else 0) catch return error.SizeOverflow;
        if (total > std.math.maxInt(isize)) return error.SizeOverflow;
        const ptr = allocator.rawAlloc(total, .fromByteUnits(64), @returnAddress()) orelse return error.OutOfMemory;
        const slab = @as([*]align(64) u8, @alignCast(ptr))[0..total];
        const pixels = slab[prefix..][0..layout.pixel_bytes];
        const profile = slab[layout.profile_offset..][0..self.profile.len];
        @memcpy(profile, self.profile);
        const resident = slab[flag_offset..flag_end];
        @memset(resident, 0);
        const overview = if (reduced) |value| value.bind(slab) else null;
        const lookup: ?*ProfileCurves.Lookup = if (curves) |value| init: {
            const table: *ProfileCurves.Lookup = @ptrCast(@alignCast(slab[lookup_offset..].ptr));
            value.buildLookup(table);
            break :init table;
        } else null;
        const pages: *Pages = @ptrCast(@alignCast(slab[page_offset..].ptr));
        pages.* = .{
            .name = self.name,
            .stamp = self.stamp,
            .header = header,
            .pixels = pixels,
            .row_bytes = layout.row_bytes,
            .resident = resident,
            .columns = grid.end_column,
            .max_workers = workers,
            .scratch_stride = layout.scratch_stride,
            .scratch = @alignCast(slab[layout.profile_offset + layout.profile_stride .. layout.context_offset]),
            .work = @ptrCast(@alignCast(slab[layout.context_offset + 64 ..].ptr)),
            .simd_predictor = options.simd_predictor and header.predictor,
            .overview = overview,
            .overview_curves = lookup,
            .overview_ready = if (reduced) |value| value.inline_blocks else true,
        };
        return .{
            .pages = pages,
            .decoded = .{ .overview = overview, .allocator = allocator, .slab = slab, .pixels = pixels[0 .. pixels.len - layout.row_bytes], .profile = profile, .width = display.width, .height = display.height, .row_bytes = layout.row_bytes, .raw_retirement = options.raw_retirement, .bits_per_component = @backingInt(header.depth) },
        };
    }
    fn displayExtent(self: *const Plan) Extent {
        return self.header.displayExtent();
    }

    fn overviewLayout(self: *const Plan, options: Options) Failure!?OverviewLayout {
        const view = options.overview orelse return null;
        const header = self.header;
        if (view.width == 0 or view.height == 0) return null;
        const extent_ = header.displayExtent();
        // Keep at least two overview samples per fitted pixel. Align the
        // reduction to block boundaries so workers write disjoint pixels.
        const fit_reduction = @max(extent_.width / view.width, extent_.height / view.height);
        for ([_]Reduction{ .eight, .four, .two }) |reduction| {
            const factor = reduction.factor();
            if (fit_reduction < 2 * factor) continue;
            const inline_blocks = header.orientation == 1 and header.block_h % factor == 0 and (!header.tiled or header.block_w % factor == 0);
            const width = (@as(usize, extent_.width) + factor - 1) / factor;
            const height = (@as(usize, extent_.height) + factor - 1) / factor;
            const row_bytes = if (options.row_alignment == 64) try align64(width * 8) else width * 8;
            const length = std.math.mul(usize, height, row_bytes) catch return null;
            const curves = if (self.profile.len == 0) null else if (header.depth == .eight) ProfileCurves.read(self.profile) orelse return null else return null;
            return .{ .offset = try align64(options.prefix_bytes), .length = length, .width = @intCast(width), .height = @intCast(height), .row_bytes = row_bytes, .reduction = reduction, .curves = curves, .inline_blocks = inline_blocks };
        }
        return null;
    }

    pub fn fullStorageBytes(self: *const Plan, options: Options) Failure!usize {
        const extent_ = self.displayExtent();
        const overview = try self.overviewLayout(options);
        const prefix = try decodePrefix(options, overview);
        return (try pixelStorageLayout(self.header.depth, extent_.width, @as(usize, extent_.height) + 1, self.header.scratch_bytes, self.workerCount(options.workers, false), prefix, options.row_alignment, self.profile.len)).total;
    }

    fn decodeImpl(self: *Plan, comptime measured: bool, comptime cropped: bool, allocator: std.mem.Allocator, options: Options, timings: ?*Timings, rectangle: if (cropped) Region else void) Failure!Decoded {
        const region = if (cropped) rectangle else Region{ .x = 0, .y = 0, .width = self.header.width, .height = self.header.height };
        if (options.no_cache and !platform.noCache(self.tif)) return error.UnreadableImage;
        const extent_ = if (cropped) Extent{ .width = region.width, .height = region.height } else self.displayExtent();
        const width = extent_.width;
        const height = extent_.height;
        const top: usize = if (cropped) region.y else 0;
        const bottom: usize = if (cropped) @as(usize, region.y) + region.height else self.header.height;
        const first_block_row = top / self.header.block_h;
        const rows = (std.math.divCeil(usize, bottom, self.header.block_h) catch return error.InvalidDimensions) - first_block_row;
        const workers = if (cropped) @max(1, @min(options.workers, rows)) else self.workerCount(options.workers, measured);
        const reduced = if (cropped) null else try self.overviewLayout(options);
        const prefix = try decodePrefix(options, reduced);
        // Native viewport providers use the full row stride even when a crop
        // ends on the last row and starts partway across the image.
        const layout = try pixelStorageLayout(self.header.depth, width, @as(usize, height) + @intFromBool(!cropped), self.header.scratch_bytes, workers, prefix, options.row_alignment, self.profile.len);
        const allocation_started = if (measured) runtime.now() else 0;
        const slab: []align(64) u8 = if (options.poison_allocation) allocator.alignedAlloc(u8, .fromByteUnits(64), layout.total) catch return error.OutOfMemory else allocation: {
            const pointer = allocator.rawAlloc(layout.total, .fromByteUnits(64), @returnAddress()) orelse return error.OutOfMemory;
            break :allocation @as([*]align(64) u8, @alignCast(pointer))[0..layout.total];
        };
        errdefer if (options.raw_retirement) allocator.rawFree(slab, .fromByteUnits(64), @returnAddress()) else allocator.free(slab);
        const overview = if (reduced) |value| value.bind(slab) else null;
        const inline_blocks = if (reduced) |value| value.inline_blocks else true;
        const curves = if (reduced) |value| value.curves else null;
        var lookup: ProfileCurves.Lookup = undefined;
        if (curves) |value| value.buildLookup(&lookup);
        const pixels = slab[prefix..][0 .. layout.row_bytes * height];
        const profile = slab[layout.profile_offset..][0..self.profile.len];
        @memcpy(profile, self.profile);
        const cursor: *std.atomic.Value(usize) = @ptrCast(@alignCast(slab[layout.context_offset..].ptr));
        cursor.* = .init(first_block_row * self.header.block_h);
        const work: [*]BlockWork = @ptrCast(@alignCast(slab[layout.context_offset + 64 ..].ptr));
        const use_simd = options.simd_predictor and self.header.predictor;
        // libtiff selects the predictor callback when it starts decoding.
        // Use a fresh handle if a subsequent decode changes predictor mode.
        const use_primary = self.primary_predictor == null or self.primary_predictor.? == use_simd;
        if (use_primary) self.primary_predictor = use_simd;
        for (0..workers) |lane| work[lane] = .{
            .plan = self,
            .cancel = options.cancel,
            .path = &self.name,
            .tif = if (lane == 0 and use_primary) self.tif else null,
            .no_cache = options.no_cache,
            .first_row = @intCast((first_block_row + rows * lane / workers) * self.header.block_h),
            .end_row = @intCast(if (options.dynamic) bottom else @min(bottom, (first_block_row + rows * (lane + 1) / workers) * self.header.block_h)),
            .overview = if (inline_blocks) overview else null,
            .overview_curves = if (curves != null) &lookup else null,
            .next_row = if (options.dynamic) cursor else null,
            .simd_predictor = use_simd,
            .width = self.header.width,
            .height = self.header.height,
            .block_w = self.header.block_w,
            .block_h = self.header.block_h,
            .tiled = self.header.tiled,
            .orientation = self.header.orientation,
            .region = region,
            .row_bytes = layout.row_bytes,
            .scratch = @alignCast(slab[layout.profile_offset + layout.profile_stride + layout.scratch_stride * lane ..][0..self.header.scratch_bytes]),
            .output = pixels.ptr,
        };
        if (measured) timings.?.allocation_ms = (runtime.now() - allocation_started) * 1000;
        const decode_started = if (measured) runtime.now() else 0;
        platform.run(work[0..workers], struct {
            fn run(item: *BlockWork) void {
                runWorker(measured, cropped, false, item);
            }
        }.run);
        for (work[0..workers]) |*lane| {
            if (lane.failure) |err| return err;
            if (measured) {
                timings.?.blocks_ms += lane.timings.blocks_ms;
                timings.?.conversion_ms += lane.timings.conversion_ms;
                timings.?.blocks += lane.timings.blocks;
                timings.?.lane_min_ms = @min(timings.?.lane_min_ms, lane.elapsed_ms);
                timings.?.lane_max_ms = @max(timings.?.lane_max_ms, lane.elapsed_ms);
            }
        }
        if (!inline_blocks) try buildOverview(self.header.depth, work, workers, extent_, layout.row_bytes, pixels.ptr, overview.?, if (curves != null) &lookup else null, options.cancel);
        if (measured) {
            timings.?.workers = workers;
            timings.?.simd_predictor = use_simd;
            timings.?.decode_wall_ms = (runtime.now() - decode_started) * 1000;
        }
        try self.validateHandle(self.tif);
        return .{ .overview = overview, .allocator = allocator, .slab = slab, .pixels = pixels, .profile = profile, .width = width, .height = height, .row_bytes = layout.row_bytes, .raw_retirement = options.raw_retirement, .bits_per_component = @backingInt(self.header.depth) };
    }
};
pub const Decoded = @import("pixel_storage").Decoded;
pub const Overview = @import("pixel_storage").Overview;
pub const Reduction = @import("pixel_storage").Reduction;

fn decodePrefix(options: Options, overview: ?OverviewLayout) Failure!usize {
    if (overview) |value| return align64(std.math.add(usize, value.offset, value.length) catch return error.SizeOverflow);
    return align64(options.prefix_bytes);
}
pub const Paged = struct { decoded: Decoded, pages: *Pages };

/// The image's render worker owns this state. Each block is written at most
/// once, so native views of previously decoded pixels remain immutable.
pub const Pages = struct {
    name: [4096:0]u8,
    stamp: source_file.Stamp,
    header: Header,
    pixels: []u8,
    row_bytes: usize,
    resident: []u8,
    columns: usize,
    max_workers: usize,
    scratch_stride: usize,
    scratch: []align(64) u8,
    work: [*]BlockWork,
    simd_predictor: bool,
    overview: ?Overview,
    overview_curves: ?*const ProfileCurves.Lookup,
    overview_ready: bool,
    invalid: bool = false,
    filled: usize = 0,

    pub fn extent(self: *const Pages) Extent {
        return self.header.displayExtent();
    }
    pub fn prepareOverview(self: *Pages, workers: usize, cancel: ?*const std.atomic.Value(bool)) Failure!void {
        if (self.invalid) return error.SourceChanged;
        const overview = self.overview orelse return;
        if (self.filled != self.resident.len) return error.IncompleteImage;
        if (self.overview_ready) return;
        try buildOverview(self.header.depth, self.work, @max(1, @min(workers, self.max_workers)), self.extent(), self.row_bytes, self.pixels.ptr, overview, self.overview_curves, cancel);
        self.overview_ready = true;
    }
    pub fn missing(self: *const Pages, region: Region) Failure!usize {
        if (self.invalid) return error.SourceChanged;
        try region.validate(self.extent());
        if (self.filled == self.resident.len) return 0;
        const blocks = Blocks.intersecting(self.header.sourceRegion(region), self.header);
        var count: usize = 0;
        for (blocks.first_row..blocks.end_row) |row| {
            for (self.resident[row * self.columns + blocks.first_column .. row * self.columns + blocks.end_column]) |flag| count += @intFromBool(flag == 0);
        }
        return count;
    }
    pub fn memoryNeeded(self: *const Pages, missing_blocks: usize, workers: usize) u64 {
        // Bound both resident pixels and any scratch touched by these lanes.
        const pixels_per_block: u64 = if (self.header.tiled or self.header.orientation >= 5) self.header.scratch_bytes / 3 * 4 else @as(u64, self.row_bytes) *| self.header.block_h;
        const overview_per_block: u64 = if (self.overview) |overview| block: {
            const factor = overview.reduction.factor();
            const row_bytes = if (self.header.tiled) @as(u64, self.header.block_w / factor) * 8 + 63 else overview.row_bytes;
            break :block row_bytes *| (self.header.block_h / factor);
        } else 0;
        return (pixels_per_block +| overview_per_block) *| missing_blocks +|
            @as(u64, self.header.scratch_bytes) *| @min(workers, self.max_workers);
    }
    pub fn fill(self: *Pages, region: Region, workers: usize, cancel: ?*const std.atomic.Value(bool)) Failure!usize {
        const needed = try self.missing(region);
        if (needed == 0) return 0;
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        const path = std.mem.span(@as([*:0]const u8, &self.name));
        var plan = (try Plan.open(path)) orelse return error.SourceChanged;
        defer plan.deinit();
        if (!std.meta.eql(plan.stamp, self.stamp) or !std.meta.eql(plan.header, self.header)) {
            self.invalid = true;
            return error.SourceChanged;
        }
        const blocks = Blocks.intersecting(self.header.sourceRegion(region), self.header);
        const rows = blocks.end_row - blocks.first_row;
        const lanes = @max(1, @min(workers, self.max_workers, rows));
        for (self.work[0..lanes], 0..) |*work, lane| {
            work.* = .{
                .plan = &plan,
                .cancel = cancel,
                .path = &plan.name,
                .tif = if (lane == 0) plan.tif else null,
                .no_cache = false,
                .simd_predictor = self.simd_predictor,
                .overview = if (self.overview_ready) self.overview else null,
                .overview_curves = self.overview_curves,
                .first_row = @intCast((blocks.first_row + rows * lane / lanes) * self.header.block_h),
                .end_row = @intCast(@min(self.header.height, (blocks.first_row + rows * (lane + 1) / lanes) * self.header.block_h)),
                .width = self.header.width,
                .height = self.header.height,
                .block_w = self.header.block_w,
                .block_h = self.header.block_h,
                .tiled = self.header.tiled,
                .orientation = self.header.orientation,
                .region = Region.full(self.header.extent()),
                .row_bytes = self.row_bytes,
                .scratch = @alignCast(self.scratch[lane * self.scratch_stride ..][0..self.header.scratch_bytes]),
                .output = self.pixels.ptr,
                .page_columns = .{ .first = blocks.first_column, .end = blocks.end_column, .stride = self.columns },
                .resident = self.resident,
            };
        }
        platform.run(self.work[0..lanes], struct {
            fn run(work: *BlockWork) void {
                runWorker(false, false, true, work);
            }
        }.run);
        if (!std.meta.eql(source_file.Stamp.read(path), @as(?source_file.Stamp, self.stamp))) {
            self.invalid = true;
            return error.SourceChanged;
        }
        // A cancelled fill may already have completed valid blocks. Retain
        // those blocks and count only the pixels a retry would still need.
        const loaded = needed - try self.missing(region);
        self.filled += loaded;
        for (self.work[0..lanes]) |work| if (work.failure) |err| return err;
        return loaded;
    }
};

const BlockWork = struct {
    overview: ?Overview = null,
    overview_curves: ?*const ProfileCurves.Lookup = null,
    plan: *const Plan,
    cancel: ?*const std.atomic.Value(bool) = null,
    simd_predictor: bool = false,
    next_row: ?*std.atomic.Value(usize) = null,
    elapsed_ms: f64 = 0,
    path: [*:0]const u8,
    tif: ?*c.TIFF,
    no_cache: bool,
    first_row: u32,
    end_row: u32,
    width: u32,
    height: u32,
    block_w: u32,
    block_h: u32,
    tiled: bool,
    orientation: u16,
    region: Region,
    row_bytes: usize,
    scratch: []align(64) u8,
    output: [*]u8,
    page_columns: struct { first: usize, end: usize, stride: usize } = undefined,
    resident: []u8 = &.{},
    timings: Timings = .{},
    failure: ?Failure = null,
    thread: ?std.Thread = null,
};
fn runWorker(comptime measured: bool, comptime cropped: bool, comptime paged: bool, work: *BlockWork) void {
    const started = if (measured) runtime.now() else 0;
    defer if (measured) {
        work.elapsed_ms = (runtime.now() - started) * 1000;
    };
    const own_handle = work.tif == null;
    const tif = work.tif orelse openHandle(std.mem.span(work.path)) orelse {
        work.failure = error.DecodeFailed;
        return;
    };
    defer if (own_handle) c.TIFFClose(tif);
    work.plan.validateHandle(tif) catch |err| {
        work.failure = err;
        return;
    };
    if (work.no_cache and !platform.noCache(tif)) {
        work.failure = error.UnreadableImage;
        return;
    }
    if (work.simd_predictor and c.TIFFSetField(tif, 317, @as(c_int, 1)) == 0) {
        work.failure = error.DecodeFailed;
        return;
    }
    defer if (!own_handle and work.simd_predictor) {
        _ = c.TIFFSetField(tif, 317, @as(c_int, 2));
    };
    const decoded = switch (work.plan.header.depth) {
        .eight => decodeBlocks(u8, measured, cropped, paged, work, tif),
        .sixteen => decodeBlocks(u16, measured, cropped, paged, work, tif),
    };
    decoded catch |err| {
        work.failure = err;
    };
}
fn decodeBlocks(comptime Sample: type, comptime measured: bool, comptime cropped: bool, comptime paged: bool, work: *BlockWork, tif: *c.TIFF) Failure!void {
    const width = work.width;
    const height = work.height;
    const block_w = work.block_w;
    const block_h = work.block_h;
    const tiled = work.tiled;
    const orientation = work.orientation;
    const row_bytes = work.row_bytes;
    const scratch = work.scratch;
    const output: [*]Sample = @ptrCast(@alignCast(work.output));
    const stride = row_bytes / @sizeOf(Sample);
    const source_row = @as(usize, block_w) * 3;
    var by: u32 = if (work.next_row) |cursor| @intCast(@min(height, cursor.fetchAdd(block_h, .monotonic))) else work.first_row;
    while (by < work.end_row) : (by = if (work.next_row) |cursor| @intCast(@min(height, cursor.fetchAdd(block_h, .monotonic))) else by + @min(block_h, height - by)) {
        if (work.cancel) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        var bx: u32 = if (paged) @intCast(work.page_columns.first * block_w) else if (cropped) work.region.x / block_w * block_w else 0;
        const right: u32 = if (paged) @intCast(@min(width, work.page_columns.end * block_w)) else if (cropped) work.region.x + work.region.width else width;
        while (bx < right) : (bx += @min(block_w, right - bx)) {
            const slot = if (paged) (by / block_h) * work.page_columns.stride + bx / block_w else 0;
            if (paged and work.resident[slot] != 0) continue;
            const index = if (tiled) c.TIFFComputeTile(tif, bx, by, 0, 0) else c.TIFFComputeStrip(tif, by, 0);
            const block_started = if (measured) runtime.now() else 0;
            const decoded = if (tiled) c.TIFFReadEncodedTile(tif, index, scratch.ptr, @intCast(scratch.len)) else c.TIFFReadEncodedStrip(tif, index, scratch.ptr, @intCast(scratch.len));
            const conversion_started = if (measured) runtime.now() else 0;
            if (measured) {
                work.timings.blocks_ms += (conversion_started - block_started) * 1000;
                work.timings.blocks += 1;
            }
            if (decoded <= 0 or @as(usize, @intCast(decoded)) > scratch.len) return error.DecodeFailed;
            const raw: [*]Sample = @ptrCast(@alignCast(scratch.ptr));
            const rows = @min(block_h, height - by);
            const columns = @min(block_w, width - bx);
            const required = (@as(usize, rows - 1) * source_row + @as(usize, columns) * 3) * @sizeOf(Sample);
            if (required > @as(usize, @intCast(decoded))) return error.IncompleteImage;
            if (work.simd_predictor) {
                for (0..rows) |row| @import("predictor.zig").rgb(Sample, raw[row * source_row ..][0 .. @as(usize, columns) * 3]);
            }
            if (!cropped) if (work.overview) |overview| {
                const block: Region = .{ .x = bx, .y = by, .width = columns, .height = rows };
                switch (overview.reduction) {
                    inline else => |reduction| {
                        if (Sample == u8 and work.overview_curves != null) {
                            downsampleBlock(Sample, 3, reduction.factor(), overview, block, source_row, raw, work.overview_curves.?);
                        } else downsampleBlock(Sample, 3, reduction.factor(), overview, block, source_row, raw, {});
                    },
                }
            };
            if (cropped or orientation == 1) {
                const region = if (cropped) work.region else Region{ .x = 0, .y = 0, .width = width, .height = height };
                const x = @max(bx, region.x);
                const y = @max(by, region.y);
                const end_x = @min(bx + columns, right);
                const end_y = @min(by + rows, region.y + region.height);
                const input_offset = @as(usize, y - by) * source_row + @as(usize, x - bx) * 3;
                const out_row = @as(usize, y - region.y);
                const out_column = @as(usize, x - region.x);
                platform.insert(Sample, raw + input_offset, output + out_row * stride + out_column * 4, end_x - x, end_y - y, source_row * @sizeOf(Sample), row_bytes) catch return error.DecodeFailed;
                // Initialize padding with the worker's newly written rows,
                // avoiding a serial first-touch pass across the entire image.
                if (end_x == region.x + region.width) for (0..end_y - y) |row| {
                    const samples = @as(usize, region.width) * 4;
                    @memset(output[(out_row + row) * stride + samples ..][0 .. stride - samples], 0);
                };
                if (paged) work.resident[slot] = 1;
                if (measured) work.timings.conversion_ms += (runtime.now() - conversion_started) * 1000;
                continue;
            }
            switch (orientation) {
                inline 2, 3, 4, 5, 6, 7, 8 => |value| orientBlock(Sample, value, work, raw, output, bx, by, rows, columns),
                else => unreachable,
            }
            if (paged) work.resident[slot] = 1;
            if (measured) work.timings.conversion_ms += (runtime.now() - conversion_started) * 1000;
        }
    }
}

// Rotated output traverses distant rows in the naïve pixel loop. Small
// transpose blocks keep source and destination cache lines useful together.
// Specialize orientation once per stored block, not once per source pixel.
// The table fits in L1. Quantize source samples before conversion to keep
// the same table hot on every worker. The overview stores linear RGB16.
const srgb_to_linear = blk: {
    @setEvalBranchQuota(8000000);
    var table: [4096]u16 = undefined;
    for (&table, 0..) |*value, i| {
        const encoded = @as(f64, @floatFromInt(i)) / 4095;
        const linear = if (encoded <= 0.04045) encoded / 12.92 else std.math.pow(f64, (encoded + 0.055) / 1.055, 2.4);
        value.* = @intFromFloat(@round(linear * 65535));
    }
    break :blk table;
};

const srgb8_to_linear = blk: {
    var table: [256]u16 = undefined;
    for (&table, 0..) |*value, i| value.* = srgb_to_linear[(i * 4095 + 127) / 255];
    break :blk table;
};

/// A matrix RGB profile can be filtered in its linear component values.
/// Convert the result back to the source profile before presentation.
const ProfileCurves = struct {
    curves: [3]Curve,

    const Curve = union(enum) {
        table: []const u8,
        parametric: Parametric,

        fn read(payload: []const u8) ?Curve {
            if (payload.len < 12) return null;
            if (std.mem.eql(u8, payload[0..4], "para")) return .{ .parametric = Parametric.read(payload) orelse return null };
            if (!std.mem.eql(u8, payload[0..4], "curv")) return null;
            const samples = std.mem.readInt(u32, payload[8..12], .big);
            if (samples > (payload.len - 12) / 2) return null;
            const table = payload[12..][0 .. @as(usize, samples) * 2];
            if (samples == 1 and level(table, 0) == 0) return null;
            for (1..@max(1, samples)) |index| if (level(table, index) < level(table, index - 1)) return null;
            return .{ .table = table };
        }

        fn sample(self: Curve, i: usize) u16 {
            if (self == .parametric) return self.parametric.sample(i).?;
            const table = self.table;
            const count = table.len / 2;
            return switch (count) {
                0 => @intCast(i * 257),
                1 => @intFromFloat(@round(65535 * std.math.pow(f64, @as(f64, @floatFromInt(i)) / 255, @as(f64, @floatFromInt(level(table, 0))) / 256))),
                else => interp: {
                    const x = i * (count - 1);
                    const index = x / 255;
                    const f = x % 255;
                    break :interp @intCast((@as(u32, level(table, index)) * (255 - f) + @as(u32, level(table, @min(index + 1, count - 1))) * f + 127) / 255);
                },
            };
        }
    };

    // ICC.1:2022 Table 68. Normalize all five function types to one
    // power branch and one linear branch before sampling.
    const Parametric = struct {
        gamma: f64,
        gain: f64 = 1,
        bias: f64 = 0,
        offset: f64 = 0,
        slope: f64 = 0,
        intercept: f64 = 0,
        threshold: f64 = 0,

        fn read(payload: []const u8) ?Parametric {
            const kind = std.mem.readInt(u16, payload[8..10], .big);
            const counts = [_]usize{ 1, 3, 4, 5, 7 };
            if (kind >= counts.len or payload.len < 12 + 4 * counts[kind]) return null;
            var params: [7]f64 = @splat(0);
            for (params[0..counts[kind]], 0..) |*value, i| {
                value.* = @as(f64, @floatFromInt(std.mem.readInt(i32, payload[12 + 4 * i ..][0..4], .big))) / 65536;
            }
            if (params[0] <= 0 or (kind != 0 and params[1] <= 0)) return null;
            const curve: Parametric = switch (kind) {
                0 => .{ .gamma = params[0] },
                1, 2 => .{ .gamma = params[0], .gain = params[1], .bias = params[2], .offset = params[3], .intercept = params[3], .threshold = -params[2] / params[1] },
                3, 4 => .{ .gamma = params[0], .gain = params[1], .bias = params[2], .offset = params[5], .slope = params[3], .intercept = params[6], .threshold = params[4] },
                else => unreachable,
            };
            var previous: u16 = 0;
            for (0..256) |i| {
                const value = curve.sample(i) orelse return null;
                if (value < previous) return null;
                previous = value;
            }
            return curve;
        }

        fn sample(self: Parametric, i: usize) ?u16 {
            const x = @as(f64, @floatFromInt(i)) / 255;
            const value = if (x < self.threshold)
                self.slope * x + self.intercept
            else
                std.math.pow(f64, @max(0, self.gain * x + self.bias), self.gamma) + self.offset;
            if (!std.math.isFinite(value) or value < -0x1p-10 or value > 1 + 0x1p-10) return null;
            return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 65535));
        }
    };

    const Lookup = struct {
        linear: [3][256]u16,
        encoded: [3][1025]u16,

        fn encode(self: *const Lookup, comptime channel: usize, linear: u32) u16 {
            const i = linear >> 6;
            const f = linear & 63;
            return @intCast((@as(u32, self.encoded[channel][i]) * (64 - f) + @as(u32, self.encoded[channel][i + 1]) * f + 32) >> 6);
        }
    };

    fn read(profile: []const u8) ?ProfileCurves {
        if (profile.len < 132 or !std.mem.eql(u8, profile[16..20], "RGB ")) return null;
        const count = std.mem.readInt(u32, profile[128..132], .big);
        if (count > (profile.len - 132) / 12) return null;
        var curves: [3]?Curve = @splat(null);
        var matrix: u3 = 0;
        for (0..count) |i| {
            const entry = profile[132 + i * 12 ..][0..12];
            const tag = entry[0..4].*;
            for ([_][3]u8{ "A2B".*, "D2B".* }) |prefix| if (std.mem.startsWith(u8, &tag, &prefix)) return null;
            const channel: usize = switch (tag[0]) {
                'r' => 0,
                'g' => 1,
                'b' => 2,
                else => continue,
            };
            if (std.mem.eql(u8, tag[1..], "XYZ")) matrix |= @as(u3, 1) << @intCast(channel);
            if (!std.mem.eql(u8, tag[1..], "TRC")) continue;
            if (curves[channel] != null) return null;
            const offset = std.mem.readInt(u32, entry[4..8], .big);
            const size = std.mem.readInt(u32, entry[8..12], .big);
            if (offset > profile.len or size > profile.len - offset or size < 12) return null;
            curves[channel] = Curve.read(profile[offset..][0..size]) orelse return null;
        }
        if (matrix != 7) return null;
        return .{ .curves = .{ curves[0] orelse return null, curves[1] orelse return null, curves[2] orelse return null } };
    }

    fn level(table: []const u8, index: usize) u16 {
        return std.mem.readInt(u16, table[index * 2 ..][0..2], .big);
    }

    fn buildLookup(self: ProfileCurves, lut: *Lookup) void {
        for (self.curves, &lut.linear, &lut.encoded) |curve, *linear, *encoded| {
            for (linear, 0..) |*value, i| value.* = curve.sample(i);
            var upper: usize = 0;
            for (encoded, 0..) |*value, i| {
                const target: u32 = @intCast(@min(65535, i * 64));
                while (upper < 256 and linear[upper] < target) upper += 1;
                value.* = if (upper == 0) 0 else if (upper == 256) 65535 else inverse: {
                    const low = linear[upper - 1];
                    const range = @as(u32, linear[upper]) - low;
                    break :inverse @intCast((upper - 1) * 257 + (257 * (target - low) + range / 2) / range);
                };
            }
        }
    }
};

fn downsampleBlock(comptime Sample: type, comptime channels: usize, comptime factor: usize, overview: Overview, block: Region, source_stride: usize, raw: [*]const Sample, curves: anytype) void {
    const stride = overview.row_bytes / 2;
    const destination: [*]u16 = @ptrCast(@alignCast(overview.pixels.ptr));
    var y: usize = 0;
    while (y < block.height) : (y += factor) {
        const dest = destination + ((block.y + y) / factor) * stride;
        const sample_rows: usize = @min(factor, block.height - y);
        var x: usize = 0;
        while (x < block.width) : (x += factor) {
            const sample_columns: usize = @min(factor, block.width - x);
            var sums: @Vector(3, u32) = @splat(0);
            for (0..sample_rows) |dy| {
                const row = raw + (y + dy) * source_stride + x * channels;
                for (0..sample_columns) |dx| {
                    const pixel = row + dx * channels;
                    sums += if (@TypeOf(curves) != void)
                        @Vector(3, u32){ curves.linear[0][pixel[0]], curves.linear[1][pixel[1]], curves.linear[2][pixel[2]] }
                    else if (Sample == u8)
                        @Vector(3, u32){ srgb8_to_linear[pixel[0]], srgb8_to_linear[pixel[1]], srgb8_to_linear[pixel[2]] }
                    else
                        @Vector(3, u32){ srgb_to_linear[pixel[0] >> 4], srgb_to_linear[pixel[1] >> 4], srgb_to_linear[pixel[2] >> 4] };
                }
            }
            const count: u32 = @intCast(sample_rows * sample_columns);
            const target = dest[((block.x + x) / factor) * 4 ..][0..4];
            inline for (0..3) |channel| {
                const average = sums[channel] / count;
                target[channel] = if (@TypeOf(curves) != void) curves.encode(channel, average) else @intCast(average);
            }
            target[3] = 65535;
        }
        const end = (@as(usize, block.x) + block.width + factor - 1) / factor;
        if (end == overview.width) @memset(dest[end * 4 .. stride], 0);
    }
}

const OverviewWork = struct {
    depth: Depth,
    overview: Overview,
    curves: ?*const ProfileCurves.Lookup,
    pixels: [*]const u8,
    row_bytes: usize,
    width: u32,
    first: usize,
    last: usize,
    height: usize,
    cancel: ?*const std.atomic.Value(bool),
    cancelled: bool = false,
    thread: ?std.Thread = null,

    fn run(self: *OverviewWork) void {
        switch (self.depth) {
            .eight => self.reduce(u8),
            .sixteen => self.reduce(u16),
        }
    }

    fn reduce(self: *OverviewWork, comptime Sample: type) void {
        switch (self.overview.reduction) {
            inline else => |reduction| {
                const factor = comptime reduction.factor();
                for (self.first..self.last) |row| {
                    if (self.cancel) |flag| if (flag.load(.acquire)) {
                        self.cancelled = true;
                        return;
                    };
                    const y = row * factor;
                    const block: Region = .{ .x = 0, .y = @intCast(y), .width = self.width, .height = @intCast(@min(factor, self.height - y)) };
                    const pixels: [*]const Sample = @ptrCast(@alignCast(self.pixels + y * self.row_bytes));
                    if (Sample == u8 and self.curves != null) {
                        downsampleBlock(Sample, 4, factor, self.overview, block, self.row_bytes / @sizeOf(Sample), pixels, self.curves.?);
                    } else downsampleBlock(Sample, 4, factor, self.overview, block, self.row_bytes / @sizeOf(Sample), pixels, {});
                }
            },
        }
    }
};

fn buildOverview(depth: Depth, work: [*]BlockWork, workers: usize, extent_: Extent, row_bytes: usize, pixels: [*]const u8, overview: Overview, curves: ?*const ProfileCurves.Lookup, cancel: ?*const std.atomic.Value(bool)) Failure!void {
    comptime std.debug.assert(@sizeOf(OverviewWork) <= @sizeOf(BlockWork) and @alignOf(OverviewWork) <= @alignOf(BlockWork));
    // Strip/tile workers have joined. Reuse their storage for the overview pass.
    const size: usize = overview.height;
    const count = @min(workers, size);
    const jobs: [*]OverviewWork = @ptrCast(work);
    for (jobs[0..count], 0..) |*job, index| job.* = .{
        .depth = depth,
        .overview = overview,
        .curves = curves,
        .pixels = pixels,
        .row_bytes = row_bytes,
        .width = extent_.width,
        .first = index * size / count,
        .last = (index + 1) * size / count,
        .height = extent_.height,
        .cancel = cancel,
    };
    platform.run(jobs[0..count], OverviewWork.run);
    for (jobs[0..count]) |job| if (job.cancelled) return error.Cancelled;
}

fn orientBlock(comptime Sample: type, comptime orientation: u16, work: *const BlockWork, raw: [*]const Sample, output: [*]Sample, bx: usize, by: usize, rows: usize, columns: usize) void {
    const stride = work.row_bytes / @sizeOf(Sample);
    const out_width: usize = if (orientation >= 5) work.height else work.width;
    const tile: usize = if (orientation >= 5) 32 else @max(rows, columns);
    var row_start: usize = 0;
    while (row_start < rows) : (row_start += @min(tile, rows - row_start)) {
        var col_start: usize = 0;
        while (col_start < columns) : (col_start += @min(tile, columns - col_start)) {
            for (row_start..@min(rows, row_start + tile)) |row| for (col_start..@min(columns, col_start + tile)) |column| {
                const source = (row * work.block_w + column) * 3;
                const x = bx + column;
                const y = by + row;
                const dx = switch (orientation) {
                    2, 3 => work.width - 1 - x,
                    5, 8 => y,
                    6, 7 => work.height - 1 - y,
                    else => x,
                };
                const dy = switch (orientation) {
                    3, 4 => work.height - 1 - y,
                    5, 6 => x,
                    7, 8 => work.width - 1 - x,
                    else => y,
                };
                const target = dy * stride + dx * 4;
                output[target..][0..4].* = .{ raw[source], raw[source + 1], raw[source + 2], std.math.maxInt(Sample) };
                if (dx + 1 == out_width) @memset(output[target + 4 ..][0 .. stride - out_width * 4], 0);
            };
        }
    }
}

fn align64(value: usize) Failure!usize {
    return (std.math.add(usize, value, 63) catch return error.SizeOverflow) & ~@as(usize, 63);
}
pub const Layout = struct { row_bytes: usize, pixel_bytes: usize, profile_offset: usize, profile_stride: usize, scratch_stride: usize, context_offset: usize, total: usize };
pub fn storageLayout(width: usize, height: usize, scratch: usize, workers: usize, prefix_bytes: usize, row_alignment: usize, profile_bytes: usize) Failure!Layout {
    return pixelStorageLayout(.sixteen, width, height, scratch, workers, prefix_bytes, row_alignment, profile_bytes);
}
fn pixelStorageLayout(depth: Depth, width: usize, height: usize, scratch: usize, workers: usize, prefix_bytes: usize, row_alignment: usize, profile_bytes: usize) Failure!Layout {
    const raw_row = std.math.mul(usize, width, 4 * depth.bytes()) catch return error.SizeOverflow;
    const row = if (row_alignment == 64) try align64(raw_row) else raw_row;
    const pixels = std.math.mul(usize, row, height) catch return error.SizeOverflow;
    if (pixels > std.math.maxInt(isize)) return error.SizeOverflow;
    const stride = try align64(scratch);
    const prefix = try align64(prefix_bytes);
    const profile = try align64(profile_bytes);
    const profile_offset = try align64(std.math.add(usize, prefix, pixels) catch return error.SizeOverflow);
    const base = std.math.add(usize, profile_offset, profile) catch return error.SizeOverflow;
    const context = std.math.add(usize, base, std.math.mul(usize, stride, workers) catch return error.SizeOverflow) catch return error.SizeOverflow;
    const contexts = std.math.mul(usize, @sizeOf(BlockWork), workers) catch return error.SizeOverflow;
    const total = std.math.add(usize, std.math.add(usize, context, 64) catch return error.SizeOverflow, contexts) catch return error.SizeOverflow;
    if (total > std.math.maxInt(isize)) return error.SizeOverflow;
    return .{ .row_bytes = row, .pixel_bytes = pixels, .profile_offset = profile_offset, .profile_stride = profile, .scratch_stride = stride, .context_offset = context, .total = total };
}

test "TIFF helpers reject path replacement and header drift before conversion" {
    var path: ["/tmp/yekk-tiff-XXXXXX".len:0]u8 = "/tmp/yekk-tiff-XXXXXX".*;
    const fd = system.mkstemp(&path);
    try std.testing.expect(fd >= 0);
    _ = system.close(fd);
    _ = system.unlink(&path);
    defer _ = system.unlink(&path);
    var first: [4096]u8 = undefined;
    var second: [4096]u8 = undefined;
    try std.testing.expect(system.realpath("tests/fixtures/rgb16-orientation1.tif", &first) != null);
    try std.testing.expect(system.realpath("tests/fixtures/rgb16-orientation6.tif", &second) != null);
    try std.testing.expectEqual(@as(c_int, 0), system.symlink(@ptrCast(&first), &path));
    var plan = (try Plan.open(std.mem.span(@as([*:0]const u8, &path)))).?;
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 2), plan.workerCount(2, true));
    _ = system.unlink(&path);
    try std.testing.expectEqual(@as(c_int, 0), system.symlink(@ptrCast(&second), &path));
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var timing: Timings = .{};
    try std.testing.expectError(error.SourceChanged, plan.decode(true, allocator.allocator(), .{ .workers = 2, .poison_allocation = true }, &timing));
    try std.testing.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
    try std.testing.expect(c.TIFFSetField(plan.tif, 256, @as(u32, plan.header.width + 1)) != 0);
    try std.testing.expectError(error.SourceChanged, plan.decode(true, allocator.allocator(), .{ .workers = 1, .poison_allocation = true }, &timing));
    try std.testing.expectEqual(allocator.allocated_bytes, allocator.freed_bytes);
}

test "TIFF regions match the same full-image pixels across strip and tile boundaries" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "tests/fixtures/rgb16-orientation1.tif",
        "tests/fixtures/rgb16-tiled-big.tif",
    }, [_]u32{ 0, 1 }) |path, top| {
        var plan = (try Plan.open(path)).?;
        defer plan.deinit();
        const full = try plan.decode(false, allocator, .{}, null);
        defer full.deinit();
        const region: Region = .{ .x = 1, .y = top, .width = full.width - 1, .height = full.height - top };
        for ([_]bool{ false, true }) |dynamic| {
            var counted = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
            const crop = (try plan.decodeRegion(false, counted.allocator(), .{ .workers = 3, .simd_predictor = true, .dynamic = dynamic }, null, region)).?;
            defer crop.deinit();
            try std.testing.expectEqual(region.width, crop.width);
            try std.testing.expectEqual(region.height, crop.height);
            const bytes = @as(usize, region.width) * 8;
            for (0..region.height) |row| {
                const start = row * crop.row_bytes;
                try std.testing.expectEqualSlices(u8, full.pixels[(row + top) * full.row_bytes + 8 ..][0..bytes], crop.pixels[start..][0..bytes]);
                try std.testing.expect(std.mem.allEqual(u8, crop.pixels[start + bytes .. start + crop.row_bytes], 0));
            }
        }

        try std.testing.expectError(error.InvalidDimensions, plan.decodeRegion(false, allocator, .{}, null, .{ .x = 1, .y = 0, .width = full.width, .height = 1 }));
        const cancel: std.atomic.Value(bool) = .init(true);
        try std.testing.expectError(error.Cancelled, plan.decodeRegion(false, allocator, .{ .cancel = &cancel }, null, region));
    }
}

test "paged TIFF fills only missing tiles and completes in the original allocation" {
    var plan = (try Plan.open("tests/fixtures/rgb16-tiled-big.tif")).?;
    defer plan.deinit();
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const paged = (try plan.allocatePages(allocator.allocator(), .{ .workers = 2, .simd_predictor = true })).?;
    const pages = paged.pages;
    defer paged.decoded.deinit();
    const first: Region = .{ .x = 12, .y = 4, .width = 7, .height = 2 };
    const down: Region = .{ .x = 12, .y = 15, .width = 7, .height = 3 };
    try std.testing.expectEqual(@as(usize, 4), try pages.missing(Region.full(pages.extent())));
    try std.testing.expectEqual(@as(usize, 2), try pages.fill(first, 2, null));
    try std.testing.expectEqual(@as(usize, 2), try pages.fill(down, 2, null));
    try std.testing.expectEqual(@as(usize, 0), try pages.fill(first, 2, null));
    try std.testing.expectEqual(@as(usize, 0), try pages.fill(Region.full(pages.extent()), 2, null));
    const reference = try plan.decode(false, std.testing.allocator, .{}, null);
    defer reference.deinit();
    try std.testing.expectEqualSlices(u8, reference.pixels, paged.decoded.pixels);
    try std.testing.expectEqual(@as(usize, 1), allocator.alloc_index);
}

test "8-bit BigTIFF retains exact samples and caches predicted strips in one allocation" {
    var plan = (try Plan.open("tests/fixtures/rgb8-predicted-big.tif")).?;
    defer plan.deinit();
    const allocator = std.testing.allocator;
    const reference = try plan.decode(false, allocator, .{ .row_alignment = 1 }, null);
    defer reference.deinit();
    try std.testing.expectEqual(@as(u8, 8), reference.bits_per_component);
    try std.testing.expectEqual(@as(usize, 26 * 4), reference.row_bytes);
    for (0..21) |y| for (0..26) |x| {
        const expected = [4]u8{ @truncate(11 * x + 7 * y + 200), @truncate(3 * x + 17 * y + 119), @truncate(19 * x + 13 * y), 255 };
        try std.testing.expectEqualSlices(u8, &expected, reference.pixels[y * reference.row_bytes + x * 4 ..][0..4]);
    };

    var counted = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    const view: Viewport = .{ .width = 2, .height = 2 };
    const paged = (try plan.allocatePages(counted.allocator(), .{ .row_alignment = 1, .simd_predictor = true, .overview = view })).?;
    defer paged.decoded.deinit();
    const region: Region = .{ .x = 3, .y = 7, .width = 9, .height = 2 };
    try std.testing.expectEqual(@as(usize, 2), try paged.pages.fill(region, 1, null));
    try std.testing.expectEqual(@as(usize, 0), try paged.pages.fill(region, 1, null));
    try std.testing.expectEqual(@as(usize, 4), try paged.pages.fill(Region.full(plan.extent()), 1, null));
    try std.testing.expectEqualSlices(u8, reference.pixels, paged.decoded.pixels);
    try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);

    const overview = try plan.decode(false, allocator, .{ .simd_predictor = true, .row_alignment = 1, .overview = view }, null);
    defer overview.deinit();
    try std.testing.expectEqualSlices(u8, reference.pixels, overview.pixels);
    const reduced = overview.overview orelse return error.MissingOverview;
    const paged_reduced = paged.decoded.overview orelse return error.MissingOverview;
    try std.testing.expectEqualSlices(u8, reduced.pixels, paged_reduced.pixels);
    const line: []const u16 = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(reduced.pixels)));
    var sum: u32 = 0;
    for (0..4) |y| for (0..4) |x| {
        sum += srgb8_to_linear[reference.pixels[y * reference.row_bytes + x * 4]];
    };
    try std.testing.expectEqual(@as(u16, @intCast(sum / 16)), line[0]);
}

test "8-bit TIFF overviews match across strips, tiled blocks, and display orientations" {
    const allocator = std.testing.allocator;
    const view: Viewport = .{ .width = 3, .height = 3 };
    const cases = .{
        .{ "tests/fixtures/rgb8-tiled-profile-big.tif", false, false },
        .{ "tests/fixtures/rgb8-tiled-profile-rotate-big.tif", true, true },
        .{ "tests/fixtures/rgb8-one-row-profile-big.tif", false, true },
    };
    inline for (cases) |entry| {
        const path, const rotated, const deferred = entry;
        var plan = (try Plan.open(path)).?;
        defer plan.deinit();
        const output = try plan.decode(false, allocator, .{ .overview = view }, null);
        defer output.deinit();
        const overview = output.overview orelse return error.MissingOverview;
        try std.testing.expect(overview.source_profile);
        try std.testing.expectEqual(Reduction.four, overview.reduction);
        try std.testing.expectEqual(@as(u32, if (rotated) 21 else 33), output.width);
        try std.testing.expectEqual(@as(u32, if (rotated) 33 else 21), output.height);
        for (0..output.height) |y| for (0..output.width) |x| {
            const sx = if (rotated) y else x;
            const sy = if (rotated) 20 - x else y;
            const rgb = [4]u8{ @truncate(11 * sx + 7 * sy + 200), @truncate(3 * sx + 17 * sy + 119), @truncate(19 * sx + 13 * sy), 255 };
            try std.testing.expectEqualSlices(u8, &rgb, output.pixels[y * output.row_bytes + x * 4 ..][0..4]);
        };

        var counted = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
        const paged = (try plan.allocatePages(counted.allocator(), .{ .overview = view, .simd_predictor = true })).?;
        defer paged.decoded.deinit();
        const region: Region = .{ .x = 1, .y = 2, .width = 2, .height = 3 };
        const first_count = try paged.pages.fill(region, 1, null);
        try std.testing.expect(first_count > 0);
        try std.testing.expectEqual(@as(usize, 0), try paged.pages.fill(region, 1, null));
        for (region.y..region.y + region.height) |y| {
            const offset = y * output.row_bytes + region.x * 4;
            try std.testing.expectEqualSlices(u8, output.pixels[offset..][0 .. region.width * 4], paged.decoded.pixels[offset..][0 .. region.width * 4]);
        }
        try std.testing.expectError(error.IncompleteImage, paged.pages.prepareOverview(1, null));
        _ = try paged.pages.fill(Region.full(paged.pages.extent()), 1, null);
        try std.testing.expectEqual(!deferred, paged.pages.overview_ready);
        if (deferred) {
            const cancelled: std.atomic.Value(bool) = .init(true);
            try std.testing.expectError(error.Cancelled, paged.pages.prepareOverview(1, &cancelled));
        }
        try paged.pages.prepareOverview(1, null);
        try std.testing.expectEqualSlices(u8, output.pixels, paged.decoded.pixels);
        try std.testing.expectEqualSlices(u8, overview.pixels, paged.decoded.overview.?.pixels);
        try std.testing.expectEqual(@as(usize, 1), counted.alloc_index);
    }
}

test "TIFF overview averages partial blocks without changing the full pixels or allocation count" {
    var path: ["/tmp/yekk-tiff-XXXXXX".len:0]u8 = "/tmp/yekk-tiff-XXXXXX".*;
    const fd = system.mkstemp(&path);
    try std.testing.expect(fd >= 0);
    defer _ = system.unlink(&path);
    const width = 17;
    const height = 9;
    {
        const writer = c.TIFFFdOpen(fd, &path, "w") orelse {
            _ = system.close(fd);
            return error.DecodeFailed;
        };
        defer c.TIFFClose(writer);
        try std.testing.expect(c.TIFFSetField(writer, 256, @as(u32, width)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 257, @as(u32, height)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 258, @as(c_int, 16)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 262, @as(c_int, 2)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 277, @as(c_int, 3)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 278, @as(u32, 4)) == 1);
        try std.testing.expect(c.TIFFSetField(writer, 284, @as(c_int, 1)) == 1);
        for (0..height) |y| {
            var row: [width * 3]u16 = undefined;
            for (0..width) |x| row[x * 3 ..][0..3].* = .{ if ((x + y) % 2 == 0) 65535 else 0, 65535, 0 };
            try std.testing.expect(c.TIFFWriteScanline(writer, &row, @intCast(y), 0) == 1);
        }
    }
    var plan = (try Plan.open(std.mem.span(@as([*:0]const u8, &path)))).?;
    defer plan.deinit();
    const base = try plan.decode(false, std.testing.allocator, .{}, null);
    defer base.deinit();
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var timings: Timings = .{};
    const decoded = try plan.decode(true, allocator.allocator(), .{ .overview = .{ .width = 2, .height = 2 }, .workers = 2 }, &timings);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, base.pixels, decoded.pixels);
    try std.testing.expectEqual(@as(usize, 1), allocator.alloc_index);
    const overview = decoded.overview orelse return error.MissingOverview;
    try std.testing.expectEqual(Reduction.four, overview.reduction);
    try std.testing.expectEqual(@as(u32, 5), overview.width);
    try std.testing.expectEqual(@as(u32, 3), overview.height);
    const samples: [*]const u16 = @ptrCast(@alignCast(overview.pixels.ptr));
    for (0..overview.height) |y| {
        const line = samples[y * overview.row_bytes / 2 ..][0 .. overview.row_bytes / 2];
        for (0..overview.width) |x| {
            const red: u16 = if (x == 4 and y == 2) 65535 else 32767;
            try std.testing.expectEqualSlices(u16, &.{ red, 65535, 0, 65535 }, line[x * 4 ..][0..4]);
        }
        try std.testing.expect(std.mem.allEqual(u16, line[@as(usize, overview.width) * 4 ..], 0));
    }
}
