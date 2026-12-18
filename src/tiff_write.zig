//! Classic little-endian TIFF framing for zlib-compressed RGBA16 strips.
const std = @import("std");

const entry_count = 13;
const directory_end = 8 + 2 + entry_count * 12 + 4;
const bits_offset = directory_end;
const strip_table_offset = bits_offset + 8;

/// Size of the header that precedes the concatenated compressed strips.
pub fn rgba16HeaderSize(strip_count: usize, profile_size: usize) ?usize {
    const table_size: u64 = if (strip_count == 1) 0 else std.math.mul(u64, strip_count, 8) catch return null;
    const profile_offset = std.math.add(u64, strip_table_offset, table_size) catch return null;
    const end = std.math.add(u64, profile_offset, profile_size) catch return null;
    return std.math.cast(u32, end);
}

/// The caller compresses each strip separately after applying predictRgba16.
/// Alpha is unassociated. The supplied profile describes the encoded RGB.
pub fn writeRgba16Header(header: []u8, width: u32, height: u32, rows: u32, strip_sizes: []const u32, profile: []const u8) !void {
    if (width == 0 or height == 0 or rows == 0 or profile.len <= 4) return error.InvalidLayout;
    if (strip_sizes.len != (height - 1) / rows + 1) return error.InvalidLayout;
    const length = rgba16HeaderSize(strip_sizes.len, profile.len) orelse return error.FileTooLarge;
    if (header.len != length) return error.InvalidLayout;

    const multiple_strips = strip_sizes.len > 1;
    const counts_offset = strip_table_offset + strip_sizes.len * 4;
    const count: u32 = @intCast(strip_sizes.len);
    const profile_offset = header.len - profile.len;
    var strip_position: u32 = @intCast(header.len);
    for (strip_sizes, 0..) |size, i| {
        if (size == 0) return error.InvalidLayout;
        if (multiple_strips) {
            put(u32, header, strip_table_offset + i * 4, strip_position);
            put(u32, header, counts_offset + i * 4, size);
        }
        strip_position = std.math.add(u32, strip_position, size) catch return error.FileTooLarge;
    }

    @memcpy(header[0..4], "II\x2a\x00");
    put(u32, header, 4, 8);
    put(u16, header, 8, entry_count);
    const fields = [_]Field{
        .{ .tag = 256, .kind = .long, .value = width },
        .{ .tag = 257, .kind = .long, .value = height },
        .{ .tag = 258, .kind = .short, .count = 4, .value = bits_offset },
        .{ .tag = 259, .kind = .short, .value = 8 }, // Deflate
        .{ .tag = 262, .kind = .short, .value = 2 }, // RGB
        .{ .tag = 273, .kind = .long, .count = count, .value = if (multiple_strips) strip_table_offset else @intCast(header.len) },
        .{ .tag = 277, .kind = .short, .value = 4 },
        .{ .tag = 278, .kind = .long, .value = rows },
        .{ .tag = 279, .kind = .long, .count = count, .value = if (multiple_strips) @intCast(counts_offset) else strip_sizes[0] },
        .{ .tag = 284, .kind = .short, .value = 1 }, // Chunky samples
        .{ .tag = 317, .kind = .short, .value = 2 }, // Horizontal predictor
        .{ .tag = 338, .kind = .short, .value = 2 }, // Unassociated alpha
        .{ .tag = 34675, .kind = .undefined_bytes, .count = @intCast(profile.len), .value = @intCast(profile_offset) },
    };
    for (fields, 0..) |field, i| {
        const offset = 10 + 12 * i;
        put(u16, header, offset, field.tag);
        put(u16, header, offset + 2, @backingInt(field.kind));
        put(u32, header, offset + 4, field.count);
        put(u32, header, offset + 8, field.value);
    }
    put(u32, header, directory_end - 4, 0);
    for (0..4) |i| put(u16, header, bits_offset + 2 * i, 16);
    @memcpy(header[profile_offset..], profile);
}

/// In-place TIFF horizontal differencing, restarting at every scanline.
pub fn predictRgba16(pixels: [][4]u16, width: usize) void {
    if (pixels.len == 0) return;
    std.debug.assert(width != 0);
    var start: usize = 0;
    while (start < pixels.len) {
        const row = pixels[start..][0..@min(width, pixels.len - start)];
        var i = row.len - 1;
        while (i != 0) : (i -= 1) {
            const current: @Vector(4, u16) = row[i];
            const previous: @Vector(4, u16) = row[i - 1];
            row[i] = current -% previous;
        }
        start += row.len;
    }
}

const Field = struct {
    tag: u16,
    kind: enum(u16) { short = 3, long = 4, undefined_bytes = 7 },
    count: u32 = 1,
    value: u32,
};

fn put(comptime T: type, buffer: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, buffer[offset..][0..@sizeOf(T)], value, .little);
}
