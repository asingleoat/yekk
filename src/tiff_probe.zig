//! A read-only decode probe plus an opt-in synthetic fixture generator.
//! This is deliberately separate from the viewer. No performance claim or
//! production format coverage follows from the existence of these APIs.
const std = @import("std");
const n = @import("platform/native.zig");
const decoder = @import("tiff_pixels");
const runtime = @import("runtime");
const system = @import("system");
const c = @import("tiff_bindings");
const now = runtime.now;
extern "c" fn CGImageSourceCreateImageAtIndex(n.Ref, usize, ?n.Ref) ?n.Ref;

const Info = struct {
    width: u32 = 0,
    height: u32 = 0,
    bits: u16 = 0,
    samples: u16 = 0,
    planar: u16 = 1,
    photometric: u16 = 0,
    compression: u16 = 1,
    orientation: u16 = 1,
    sample_format: u16 = 1,
    block_w: u32 = 0,
    block_h: u32 = 0,
    tiled: bool = false,
};

fn info(tif: *c.TIFF) !Info {
    var result: Info = .{};
    if (c.TIFFGetField(tif, 256, &result.width) == 0 or c.TIFFGetField(tif, 257, &result.height) == 0 or
        c.TIFFGetField(tif, 258, &result.bits) == 0 or c.TIFFGetField(tif, 277, &result.samples) == 0) return error.MissingTags;
    _ = c.TIFFGetField(tif, 284, &result.planar);
    _ = c.TIFFGetField(tif, 262, &result.photometric);
    _ = c.TIFFGetField(tif, 259, &result.compression);
    _ = c.TIFFGetField(tif, 274, &result.orientation);
    _ = c.TIFFGetField(tif, 339, &result.sample_format);
    result.tiled = c.TIFFIsTiled(tif) != 0;
    if (result.tiled) {
        if (c.TIFFGetField(tif, 322, &result.block_w) == 0 or c.TIFFGetField(tif, 323, &result.block_h) == 0) return error.MissingTags;
    } else {
        result.block_w = result.width;
        result.block_h = result.height;
        _ = c.TIFFGetField(tif, 278, &result.block_h);
        result.block_h = @min(result.block_h, result.height);
    }
    if (result.width == 0 or result.height == 0 or result.block_w == 0 or result.block_h == 0) return error.InvalidDimensions;
    return result;
}

fn report(comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    runtime.output(1, std.fmt.bufPrint(&buffer, format, args) catch "report overflow\n");
}

// Deterministic RGB16 pattern. An independent coordinate-based reference checks
// every requested sample after libtiff has actually decompressed the blocks.
fn sample(x: u32, y: u32, channel: usize) u16 {
    const value = switch (channel) {
        0 => x *% 17 +% y *% 31,
        1 => x *% 13 +% y *% 7,
        else => (x ^ y) *% 19,
    };
    return @truncate(value);
}

fn generate(path: [*:0]const u8, layout: []const u8) !void {
    const tiled = std.mem.eql(u8, layout, "tiles");
    const single = std.mem.eql(u8, layout, "single-strip");
    if (!tiled and !single and !std.mem.eql(u8, layout, "strips")) return error.InvalidLayout;
    // TIFFOpen would truncate. Require exclusive creation of a NEW fixture.
    const fd = system.open(path, system.O_RDWR | system.O_CREAT | system.O_EXCL, @as(system.mode_t, 0o600));
    if (fd < 0) return error.FixtureMustNotExist;
    // Transfer this exact file descriptor; do not reopen a path between the
    // exclusive creation check and writing the fixture.
    const tif = c.TIFFFdOpen(fd, path, "w") orelse {
        _ = system.close(fd);
        return error.OpenFailed;
    };
    defer c.TIFFClose(tif);
    const width = 8192;
    const height = 8192;
    const block_w: u32 = if (tiled) 256 else width;
    const block_h: u32 = if (tiled) 256 else if (single) height else 64;
    if (c.TIFFSetField(tif, 256, @as(u32, width)) == 0 or c.TIFFSetField(tif, 257, @as(u32, height)) == 0 or
        c.TIFFSetField(tif, 258, @as(c_int, 16)) == 0 or c.TIFFSetField(tif, 277, @as(c_int, 3)) == 0 or
        c.TIFFSetField(tif, 262, @as(c_int, 2)) == 0 or c.TIFFSetField(tif, 284, @as(c_int, 1)) == 0 or
        c.TIFFSetField(tif, 259, @as(c_int, 8)) == 0 or c.TIFFSetField(tif, 274, @as(c_int, 1)) == 0) return error.SetTagFailed;
    if (tiled) {
        if (c.TIFFSetField(tif, 322, block_w) == 0 or c.TIFFSetField(tif, 323, block_h) == 0) return error.SetTagFailed;
    } else if (c.TIFFSetField(tif, 278, block_h) == 0) return error.SetTagFailed;
    const pixels = try std.heap.c_allocator.alloc(u16, @as(usize, block_w) * block_h * 3);
    defer std.heap.c_allocator.free(pixels);
    var y: u32 = 0;
    while (y < height) : (y += block_h) {
        var x: u32 = 0;
        while (x < width) : (x += block_w) {
            for (0..block_h) |row| for (0..block_w) |col| {
                for (0..3) |channel| pixels[(row * block_w + col) * 3 + channel] = sample(x + @as(u32, @intCast(col)), y + @as(u32, @intCast(row)), channel);
            };
            const index = if (tiled) c.TIFFComputeTile(tif, x, y, 0, 0) else c.TIFFComputeStrip(tif, y, 0);
            const size: isize = @intCast(pixels.len * 2);
            const written = if (tiled) c.TIFFWriteEncodedTile(tif, index, pixels.ptr, size) else c.TIFFWriteEncodedStrip(tif, index, pixels.ptr, size);
            if (written < 0) return error.WriteFailed;
        }
    }
    report("generated,{s},8192,8192,RGB16,deflate\n", .{layout});
}

fn view(width: u32, height: u32, phase: u32) decoder.Region {
    const w = @min(width, 2048);
    const h = @min(height, 1536);
    return .{
        .x = @min(width - w, (width - w) / 2 + phase * 173),
        .y = @min(height - h, (height - h) / 2 + phase * 113),
        .width = w,
        .height = h,
    };
}

fn blocks(path: [*:0]const u8, verify: bool, cached: bool) !void {
    const start = now();
    // Disable mmap to make the access strategy explicit; OS file cache still
    // applies. This is not a cold-storage experiment.
    const tif = c.TIFFOpen(path, "rm") orelse return error.OpenFailed;
    defer c.TIFFClose(tif);
    const i = try info(tif);
    report("source,{d},{d},bits={d},samples={d},compression={d},orientation={d},layout={s},block={d}x{d}\n", .{ i.width, i.height, i.bits, i.samples, i.compression, i.orientation, if (i.tiled) "tiles" else "strips", i.block_w, i.block_h });
    // Research deliberately restricts the sample layout rather than silently
    // treating raw TIFF blocks as display-ready pixels. No color conversion.
    if (i.bits != 16 or i.samples != 3 or i.planar != 1 or i.photometric != 2 or i.sample_format != 1 or i.orientation != 1) return error.ProbeRequiresTopLeftContiguousRGB16;
    const bytes = if (i.tiled) c.TIFFTileSize64(tif) else c.TIFFStripSize64(tif);
    const expected = try std.math.mul(usize, try std.math.mul(usize, i.block_w, i.block_h), 6);
    if (bytes == 0 or bytes != expected) return error.InvalidDimensions;
    const first = view(i.width, i.height, 0);
    const last = view(i.width, i.height, 5);
    const first_column = first.x / i.block_w;
    const first_row = first.y / i.block_h;
    const columns = (last.x + last.width - 1) / i.block_w - first_column + 1;
    const rows = (last.y + last.height - 1) / i.block_h - first_row + 1;
    const slots = if (cached) try std.math.mul(usize, columns, rows) else 1;
    const block_samples = expected / 2;
    const decoded_bytes = try std.math.mul(usize, expected, slots);
    const total_bytes = try std.math.add(usize, decoded_bytes, slots);
    if (total_bytes > std.math.maxInt(isize)) return error.SizeOverflow;
    const slab = try std.heap.c_allocator.alignedAlloc(u8, .of(u16), total_bytes);
    defer std.heap.c_allocator.free(slab);
    const storage = std.mem.bytesAsSlice(u16, slab[0..decoded_bytes]);
    const resident = slab[decoded_bytes..];
    @memset(resident, 0);
    const viewport_w = first.width;
    const viewport_h = first.height;
    var timings: [12]f64 = undefined;
    var checksum: u64 = 0;
    var total_decoded: u64 = 0;
    var total_blocks: u64 = 0;
    var hits: u64 = 0;
    const all_start = now();
    for (&timings, 0..) |*duration, step| {
        const blocks_before = total_blocks;
        const hits_before = hits;
        // Move forward in two dimensions, then retrace the exact same views.
        const phase = if (step < 6) step else 11 - step;
        const region = view(i.width, i.height, @intCast(phase));
        const x = region.x;
        const y = region.y;
        const started = if (step == 0) start else now();
        var by = y / i.block_h * i.block_h;
        while (by < y + viewport_h) : (by += @min(i.block_h, y + viewport_h - by)) {
            var bx = x / i.block_w * i.block_w;
            while (bx < x + viewport_w) : (bx += @min(i.block_w, x + viewport_w - bx)) {
                const slot = if (cached)
                    @as(usize, by / i.block_h - first_row) * columns + (bx / i.block_w - first_column)
                else
                    0;
                const scratch = storage[slot * block_samples ..][0..block_samples];
                if (cached and resident[slot] != 0) {
                    hits += 1;
                } else {
                    const index = if (i.tiled) c.TIFFComputeTile(tif, bx, by, 0, 0) else c.TIFFComputeStrip(tif, by, 0);
                    const decoded = if (i.tiled) c.TIFFReadEncodedTile(tif, index, scratch.ptr, @intCast(bytes)) else c.TIFFReadEncodedStrip(tif, index, scratch.ptr, @intCast(bytes));
                    const block_rows = @min(i.block_h, i.height - by);
                    const block_columns = @min(i.block_w, i.width - bx);
                    const required = (@as(usize, block_rows - 1) * i.block_w + block_columns) * 6;
                    if (decoded <= 0 or @as(usize, @intCast(decoded)) < required) return error.ShortDecode;
                    resident[slot] = 1;
                    total_blocks += 1;
                    total_decoded += @intCast(decoded);
                }
                const end_y = @min(@as(u64, by) + i.block_h, y + viewport_h);
                const end_x = @min(@as(u64, bx) + i.block_w, x + viewport_w);
                var py: u32 = @max(by, y);
                while (py < end_y) : (py += 1) {
                    var px: u32 = @max(bx, x);
                    while (px < end_x) : (px += 1) {
                        const offset = (@as(usize, py - by) * i.block_w + px - bx) * 3;
                        for (0..3) |channel| {
                            const value = scratch[offset + channel];
                            checksum +%= value;
                            if (verify and value != sample(px, py, channel)) return error.PixelMismatch;
                        }
                    }
                }
            }
        }
        duration.* = (now() - started) * 1000;
        report("view,step={d},x={d},y={d},new_decodes={d},cache_hits={d},ready_ms={d:.3}\n", .{ step, x, y, total_blocks - blocks_before, hits - hits_before, duration.* });
    }
    const total_ms = (now() - all_start) * 1000 + (all_start - start) * 1000;
    const first_ms = timings[0];
    std.mem.sort(f64, &timings, {}, std.sort.asc(f64));
    report("blocks{s},viewport={d}x{d},buffer_bytes={d},blocks_decoded={d},cache_hits={d},decoded_bytes={d},first_ms={d:.3},p50_ms={d:.3},p95_ms={d:.3},total_ms={d:.3},checksum={d},verified={any}\n", .{ if (cached) "-cached" else "", viewport_w, viewport_h, bytes * slots, total_blocks, hits, total_decoded, first_ms, timings[5], timings[11], total_ms, checksum, verify });
}

fn regionProbe(path: [*:0]const u8, mode: []const u8, workers: usize) !void {
    const started = now();
    var plan = (try decoder.Plan.open(std.mem.span(path))) orelse return error.UnsupportedTiff;
    defer plan.deinit();
    const extent = plan.extent();
    const region = view(extent.width, extent.height, 0);
    const verify = std.mem.eql(u8, mode, "region-verify");
    const full = std.mem.eql(u8, mode, "full");
    const options: decoder.Options = .{ .workers = workers, .simd_predictor = true };
    var timings: decoder.Timings = .{};
    const allocator = std.heap.c_allocator;
    const decoded = if (full)
        try plan.decode(true, allocator, options, &timings)
    else
        (try plan.decodeRegion(true, allocator, options, &timings, region)) orelse return error.UnsupportedOrientation;
    defer decoded.deinit();
    const elapsed = (now() - started) * 1000;
    if (verify) {
        const reference = try plan.decode(false, allocator, options, null);
        defer reference.deinit();
        for (0..region.height) |row| {
            const pixel_bytes = @as(usize, reference.bits_per_component) / 8 * 4;
            const reference_offset = (@as(usize, region.y) + row) * reference.row_bytes + @as(usize, region.x) * pixel_bytes;
            const length = @as(usize, region.width) * pixel_bytes;
            const data = decoded.pixels[row * decoded.row_bytes ..][0..length];
            if (!std.mem.eql(u8, data, reference.pixels[reference_offset..][0..length])) return error.PixelMismatch;
        }
    }
    report("{s},width={d},height={d},workers={d},blocks={d},pixel_bytes={d},allocated_bytes={d},ready_ms={d:.3},verified={any}\n", .{ mode, decoded.width, decoded.height, timings.workers, timings.blocks, decoded.pixels.len, decoded.slab.len, elapsed, verify });
}

fn imageio(path: [*:0]const u8, full: bool) !void {
    if (!runtime.darwin) return error.UnsupportedPlatform;
    const bytes = std.mem.span(path);
    const started = now();
    const url = n.CFURLCreateFromFileSystemRepresentation(null, bytes.ptr, @intCast(bytes.len), 0) orelse return error.OpenFailed;
    defer n.CFRelease(url);
    const source = n.CGImageSourceCreateWithURL(url, null) orelse return error.OpenFailed;
    defer n.CFRelease(source);
    var edge: i64 = 2048;
    const limit = n.CFNumberCreate(null, 4, &edge) orelse return error.OutOfMemory;
    defer n.CFRelease(limit);
    const keys = [_]n.Ref{ n.kCGImageSourceShouldCacheImmediately, n.kCGImageSourceCreateThumbnailFromImageAlways, n.kCGImageSourceCreateThumbnailWithTransform, n.kCGImageSourceThumbnailMaxPixelSize };
    const values = [_]n.Ref{ n.kCFBooleanTrue, n.kCFBooleanTrue, n.kCFBooleanTrue, limit };
    const options = n.CFDictionaryCreate(null, &keys, &values, keys.len, null, null) orelse return error.OutOfMemory;
    defer n.CFRelease(options);
    const image = (if (full) CGImageSourceCreateImageAtIndex(source, 0, options) else n.CGImageSourceCreateThumbnailAtIndex(source, 0, options)) orelse return error.DecodeFailed;
    defer n.CFRelease(image);
    report("imageio-{s},width={d},height={d},bpc={d},decoded_bytes={d},decode_ms={d:.3}\n", .{ if (full) "full" else "preview", n.CGImageGetWidth(image), n.CGImageGetHeight(image), n.CGImageGetBitsPerComponent(image), n.CGImageGetBytesPerRow(image) * n.CGImageGetHeight(image), (now() - started) * 1000 });
}

fn run(argc: c_int, argv: [*][*:0]const u8) !void {
    if (argc < 3 or argc > 4) return error.Usage;
    const mode = std.mem.span(argv[1]);
    if (std.mem.eql(u8, mode, "generate") and argc == 4) return generate(argv[2], std.mem.span(argv[3]));
    if (std.mem.eql(u8, mode, "region") or std.mem.eql(u8, mode, "region-verify") or std.mem.eql(u8, mode, "full")) {
        const workers = if (argc == 4) try std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) else if (runtime.darwin) n.performanceCores() else std.Thread.getCpuCount() catch 1;
        if (workers == 0) return error.Usage;
        return regionProbe(argv[2], mode, workers);
    }
    if (std.mem.eql(u8, mode, "blocks") or std.mem.eql(u8, mode, "blocks-cached")) return blocks(argv[2], argc == 4 and std.mem.eql(u8, std.mem.span(argv[3]), "--verify-synthetic"), std.mem.eql(u8, mode, "blocks-cached"));
    if (std.mem.eql(u8, mode, "imageio-preview")) return imageio(argv[2], false);
    if (std.mem.eql(u8, mode, "imageio-full")) return imageio(argv[2], true);
    return error.Usage;
}

pub export fn main(argc: c_int, argv: [*][*:0]const u8) c_int {
    run(argc, argv) catch |err| {
        runtime.output(2, @errorName(err));
        runtime.output(2, "\nUsage: tiff-probe generate NEW_FILE tiles|strips|single-strip\n       tiff-probe blocks|blocks-cached FILE [--verify-synthetic]\n       tiff-probe full|region|region-verify FILE [WORKERS]\n       tiff-probe imageio-preview|imageio-full FILE\n");
        return 1;
    };
    return 0;
}
