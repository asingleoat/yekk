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
        if (scale < 1 or !std.math.isFinite(scale) or !std.math.isFinite(x) or !std.math.isFinite(y)) return null;
        const width: f64 = @floatFromInt(source.width);
        const height: f64 = @floatFromInt(source.height);
        const left: u32 = @intFromFloat(@min(width, @max(0, @floor(-x / scale) - 2)));
        const top: u32 = @intFromFloat(@min(height, @max(0, @floor(-y / scale) - 2)));
        const right: u32 = @intFromFloat(@min(width, @max(0, @ceil((@as(f64, @floatFromInt(view.width)) - x) / scale) + 2)));
        const bottom: u32 = @intFromFloat(@min(height, @max(0, @ceil((@as(f64, @floatFromInt(view.height)) - y) / scale) + 2)));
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

    fn bind(self: OverviewLayout, slab: []u8) Overview {
        return .{ .pixels = slab[self.offset..][0..self.length], .width = self.width, .height = self.height, .row_bytes = self.row_bytes, .reduction = self.reduction };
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
const Header = struct {
    width: u32,
    height: u32,
    orientation: u16,
    block_w: u32,
    block_h: u32,
    tiled: bool,
    scratch_bytes: usize,
    predictor: bool,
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
        if (bits != 16 or samples != 3 or photo != 2 or planar != 1 or format != 1 or orientation < 1 or orientation > 8) return null;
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
        if (scratch == 0 or scratch > std.math.maxInt(isize) or scratch % 2 != 0) return error.SizeOverflow;
        const expected = try (try @import("raster").Extent.init(block_w, block_h)).bytes(3, 2);
        if (scratch != expected) return error.InvalidDimensions;
        var compression: u16 = 1;
        var predictor: u16 = 1;
        _ = c.TIFFGetField(tif, 259, &compression);
        if (compression == 8 or compression == 32946) _ = c.TIFFGetField(tif, 317, &predictor);
        return .{ .width = width, .height = height, .orientation = orientation, .block_w = block_w, .block_h = block_h, .tiled = tiled, .scratch_bytes = @intCast(scratch), .predictor = predictor == 2 };
    }
};
pub const Plan = struct {
    name: [4096:0]u8,
    tif: *c.TIFF,
    header: Header,
    stamp: source_file.Stamp,
    profile: []const u8,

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
    /// Decode a source-coordinate rectangle into tightly bounded RGBA16 storage.
    /// Other orientations use the full decoder until region mapping is supported.
    pub fn decodeRegion(self: *Plan, comptime measured: bool, allocator: std.mem.Allocator, options: Options, timings: ?*Timings, region: Region) Failure!?Decoded {
        try region.validate(self.extent());
        if (self.header.orientation != 1) return null;
        return try self.decodeImpl(measured, true, allocator, options, timings, region);
    }
    pub fn extent(self: *const Plan) Extent {
        return .{ .width = self.header.width, .height = self.header.height };
    }
    pub fn canPage(self: *const Plan, view: Viewport) bool {
        const header = self.header;
        if (header.orientation != 1 or view.width == 0 or view.height == 0) return false;
        const grid = Blocks.intersecting(Region.full(self.extent()), header);
        // The viewport can start between block boundaries. Estimate the
        // maximum number of blocks it can touch including its sampling border.
        const rows = @min(grid.end_row, (view.height +| 4) / header.block_h + @as(usize, 2));
        const columns = @min(grid.end_column, (view.width +| 4) / header.block_w + @as(usize, 2));
        return rows * columns <= grid.end_row * grid.end_column / 2;
    }
    pub fn allocatePages(self: *const Plan, allocator: std.mem.Allocator, options: Options) Failure!?Paged {
        const header = self.header;
        if (header.orientation != 1) return null;
        const grid = Blocks.intersecting(Region.full(self.extent()), header);
        const count = std.math.mul(usize, grid.end_row, grid.end_column) catch return error.SizeOverflow;
        if (options.cancel) |cancel| if (cancel.load(.acquire)) return error.Cancelled;
        const workers = self.workerCount(options.workers, false);
        // Allow a native strided crop at the bottom edge to include its final
        // row's padding even when it starts partway across the full image.
        const layout = try storageLayout(header.width, @as(usize, header.height) + 1, header.scratch_bytes, workers, options.prefix_bytes, options.row_alignment, self.profile.len);
        const page_offset = try align64(layout.total);
        const flag_offset = std.math.add(usize, page_offset, @sizeOf(Pages)) catch return error.SizeOverflow;
        const total = std.math.add(usize, flag_offset, count) catch return error.SizeOverflow;
        if (total > std.math.maxInt(isize)) return error.SizeOverflow;
        const prefix = try align64(options.prefix_bytes);
        const ptr = allocator.rawAlloc(total, .fromByteUnits(64), @returnAddress()) orelse return error.OutOfMemory;
        const slab = @as([*]align(64) u8, @alignCast(ptr))[0..total];
        const pixels = slab[prefix..][0..layout.pixel_bytes];
        const profile = slab[prefix + layout.pixel_bytes ..][0..self.profile.len];
        @memcpy(profile, self.profile);
        const resident = slab[flag_offset..];
        @memset(resident, 0);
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
        };
        return .{
            .pages = pages,
            .decoded = .{ .allocator = allocator, .slab = slab, .pixels = pixels[0 .. pixels.len - layout.row_bytes], .profile = profile, .width = header.width, .height = header.height, .row_bytes = layout.row_bytes, .raw_retirement = options.raw_retirement },
        };
    }
    fn displayExtent(self: *const Plan) Extent {
        return if (self.header.orientation >= 5) .{ .width = self.header.height, .height = self.header.width } else self.extent();
    }

    fn overviewLayout(self: *const Plan, options: Options) Failure!?OverviewLayout {
        const view = options.overview orelse return null;
        const header = self.header;
        if (header.tiled or header.orientation != 1 or self.profile.len != 0 or view.width == 0 or view.height == 0) return null;
        // Keep at least two overview samples per fitted pixel. Align the
        // reduction to strip boundaries so workers write disjoint rows.
        const fit_reduction = @max(header.width / view.width, header.height / view.height);
        for ([_]Reduction{ .eight, .four, .two }) |reduction| {
            const factor = reduction.factor();
            if (fit_reduction < 2 * factor or header.block_h % factor != 0) continue;
            const width = (@as(usize, header.width) + factor - 1) / factor;
            const height = (@as(usize, header.height) + factor - 1) / factor;
            const row_bytes = if (options.row_alignment == 64) try align64(width * 8) else width * 8;
            const length = std.math.mul(usize, height, row_bytes) catch return null;
            return .{ .offset = try align64(options.prefix_bytes), .length = length, .width = @intCast(width), .height = @intCast(height), .row_bytes = row_bytes, .reduction = reduction };
        }
        return null;
    }

    pub fn fullStorageBytes(self: *const Plan, options: Options) Failure!usize {
        const extent_ = self.displayExtent();
        const overview = try self.overviewLayout(options);
        const prefix = try decodePrefix(options, overview);
        return (try storageLayout(extent_.width, extent_.height, self.header.scratch_bytes, self.workerCount(options.workers, false), prefix, options.row_alignment, self.profile.len)).total;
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
        const layout = try storageLayout(width, height, self.header.scratch_bytes, workers, prefix, options.row_alignment, self.profile.len);
        const allocation_started = if (measured) runtime.now() else 0;
        const slab: []align(64) u8 = if (options.poison_allocation) allocator.alignedAlloc(u8, .fromByteUnits(64), layout.total) catch return error.OutOfMemory else allocation: {
            const pointer = allocator.rawAlloc(layout.total, .fromByteUnits(64), @returnAddress()) orelse return error.OutOfMemory;
            break :allocation @as([*]align(64) u8, @alignCast(pointer))[0..layout.total];
        };
        errdefer if (options.raw_retirement) allocator.rawFree(slab, .fromByteUnits(64), @returnAddress()) else allocator.free(slab);
        const overview = if (reduced) |value| value.bind(slab) else null;
        const pixels = slab[prefix..][0..layout.pixel_bytes];
        const profile = slab[layout.profile_offset..][0..self.profile.len];
        @memcpy(profile, self.profile);
        const cursor: *std.atomic.Value(usize) = @ptrCast(@alignCast(slab[layout.context_offset..].ptr));
        cursor.* = .init(first_block_row * self.header.block_h);
        const work: [*]BlockWork = @ptrCast(@alignCast(slab[layout.context_offset + 64 ..].ptr));
        const use_simd = options.simd_predictor and self.header.predictor;
        for (0..workers) |lane| work[lane] = .{
            .plan = self,
            .cancel = options.cancel,
            .path = &self.name,
            .tif = if (lane == 0) self.tif else null,
            .no_cache = options.no_cache,
            .first_row = @intCast((first_block_row + rows * lane / workers) * self.header.block_h),
            .end_row = @intCast(if (options.dynamic) bottom else @min(bottom, (first_block_row + rows * (lane + 1) / workers) * self.header.block_h)),
            .overview = overview,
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
            .output = @ptrCast(@alignCast(pixels.ptr)),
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
        if (measured) {
            timings.?.workers = workers;
            timings.?.simd_predictor = use_simd;
            timings.?.decode_wall_ms = (runtime.now() - decode_started) * 1000;
        }
        try self.validateHandle(self.tif);
        return .{ .overview = overview, .allocator = allocator, .slab = slab, .pixels = pixels, .profile = profile, .width = width, .height = height, .row_bytes = layout.row_bytes, .raw_retirement = options.raw_retirement };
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
    invalid: bool = false,
    filled: usize = 0,

    pub fn extent(self: *const Pages) Extent {
        return .{ .width = self.header.width, .height = self.header.height };
    }
    pub fn missing(self: *const Pages, region: Region) Failure!usize {
        if (self.invalid) return error.SourceChanged;
        try region.validate(self.extent());
        if (self.filled == self.resident.len) return 0;
        const blocks = Blocks.intersecting(region, self.header);
        var count: usize = 0;
        for (blocks.first_row..blocks.end_row) |row| {
            for (self.resident[row * self.columns + blocks.first_column .. row * self.columns + blocks.end_column]) |flag| count += @intFromBool(flag == 0);
        }
        return count;
    }
    pub fn memoryNeeded(self: *const Pages, missing_blocks: usize, workers: usize) u64 {
        // Bound both resident pixels and any scratch touched by these lanes.
        return @as(u64, self.header.scratch_bytes / 3 * 4) *| missing_blocks +|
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
        const blocks = Blocks.intersecting(region, self.header);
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
                .first_row = @intCast((blocks.first_row + rows * lane / lanes) * self.header.block_h),
                .end_row = @intCast(@min(self.header.height, (blocks.first_row + rows * (lane + 1) / lanes) * self.header.block_h)),
                .width = self.header.width,
                .height = self.header.height,
                .block_w = self.header.block_w,
                .block_h = self.header.block_h,
                .tiled = self.header.tiled,
                .orientation = 1,
                .region = Region.full(self.extent()),
                .row_bytes = self.row_bytes,
                .scratch = @alignCast(self.scratch[lane * self.scratch_stride ..][0..self.header.scratch_bytes]),
                .output = @ptrCast(@alignCast(self.pixels.ptr)),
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
    output: [*]u16,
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
    decodeBlocks(measured, cropped, paged, work, tif) catch |err| {
        work.failure = err;
    };
}
fn decodeBlocks(comptime measured: bool, comptime cropped: bool, comptime paged: bool, work: *BlockWork, tif: *c.TIFF) Failure!void {
    const width = work.width;
    const height = work.height;
    const block_w = work.block_w;
    const block_h = work.block_h;
    const tiled = work.tiled;
    const orientation = work.orientation;
    const row_bytes = work.row_bytes;
    const scratch = work.scratch;
    const output = work.output;
    const stride = row_bytes / 2;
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
            const raw: [*]const u16 = @ptrCast(@alignCast(scratch.ptr));
            const rows = @min(block_h, height - by);
            const columns = @min(block_w, width - bx);
            const required = (@as(usize, rows - 1) * block_w + columns) * 6;
            if (required > @as(usize, @intCast(decoded))) return error.IncompleteImage;
            if (work.simd_predictor) {
                const values: [*]u16 = @ptrCast(@alignCast(scratch.ptr));
                for (0..rows) |row| @import("predictor.zig").rgb16(values[row * @as(usize, block_w) * 3 ..][0 .. @as(usize, columns) * 3]);
            }
            if (!cropped and !paged) if (work.overview) |overview| {
                switch (overview.reduction) {
                    inline else => |reduction| downsampleStrip(reduction.factor(), overview, by, rows, width, raw),
                }
            };
            if (cropped or orientation == 1) {
                const region = if (cropped) work.region else Region{ .x = 0, .y = 0, .width = width, .height = height };
                const x = @max(bx, region.x);
                const y = @max(by, region.y);
                const end_x = @min(bx + columns, right);
                const end_y = @min(by + rows, region.y + region.height);
                const input_offset = (@as(usize, y - by) * block_w + x - bx) * 6;
                const out_row = @as(usize, y - region.y);
                const out_column = @as(usize, x - region.x);
                platform.insert(scratch.ptr + input_offset, output + out_row * stride + out_column * 4, end_x - x, end_y - y, @as(usize, block_w) * 6, row_bytes) catch return error.DecodeFailed;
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
                inline 2, 3, 4, 5, 6, 7, 8 => |value| orientBlock(value, work, raw, bx, by, rows, columns),
                else => unreachable,
            }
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

fn downsampleStrip(comptime factor: usize, overview: Overview, top: usize, rows: usize, width: usize, raw: [*]const u16) void {
    const stride = overview.row_bytes / 2;
    const destination: [*]u16 = @ptrCast(@alignCast(overview.pixels.ptr));
    var y: usize = 0;
    while (y < rows) : (y += factor) {
        const dest = destination + ((top + y) / factor) * stride;
        const sample_rows: usize = @min(factor, rows - y);
        var x: usize = 0;
        while (x < width) : (x += factor) {
            const sample_columns: usize = @min(factor, width - x);
            var sums: @Vector(3, u32) = @splat(0);
            for (0..sample_rows) |dy| {
                const row = raw + ((y + dy) * width + x) * 3;
                for (0..sample_columns) |dx| {
                    const pixel = row + dx * 3;
                    sums += @Vector(3, u32){ srgb_to_linear[pixel[0] >> 4], srgb_to_linear[pixel[1] >> 4], srgb_to_linear[pixel[2] >> 4] };
                }
            }
            const count: u32 = @intCast(sample_rows * sample_columns);
            dest[(x / factor) * 4 ..][0..4].* = .{ @intCast(sums[0] / count), @intCast(sums[1] / count), @intCast(sums[2] / count), 65535 };
        }
        @memset(dest[@as(usize, overview.width) * 4 .. stride], 0);
    }
}

fn orientBlock(comptime orientation: u16, work: *const BlockWork, raw: [*]const u16, bx: usize, by: usize, rows: usize, columns: usize) void {
    const stride = work.row_bytes / 2;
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
                work.output[target] = raw[source];
                work.output[target + 1] = raw[source + 1];
                work.output[target + 2] = raw[source + 2];
                work.output[target + 3] = 65535;
                if (dx + 1 == out_width) @memset(work.output[target + 4 ..][0 .. stride - out_width * 4], 0);
            };
        }
    }
}

fn align64(value: usize) Failure!usize {
    return (std.math.add(usize, value, 63) catch return error.SizeOverflow) & ~@as(usize, 63);
}
pub const Layout = struct { row_bytes: usize, pixel_bytes: usize, profile_offset: usize, profile_stride: usize, scratch_stride: usize, context_offset: usize, total: usize };
pub fn storageLayout(width: usize, height: usize, scratch: usize, workers: usize, prefix_bytes: usize, row_alignment: usize, profile_bytes: usize) Failure!Layout {
    const raw_row = std.math.mul(usize, width, 8) catch return error.SizeOverflow;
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
