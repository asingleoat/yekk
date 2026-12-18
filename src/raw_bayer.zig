//! Develop a 2x2 Bayer mosaic into upright, linear camera RGB and a validity mask.
const std = @import("std");

pub const Layout = struct {
    width: usize,
    height: usize,
    flip: u32,
    channels: [4]u32,
    black: [4]u32,
    white: [4]u32,

    pub fn develop(layout: Layout, mosaic: []const u16, rgba: [][4]u16) !void {
        const w = layout.width;
        const h = layout.height;
        if (w < 2 or h < 2 or w % 2 != 0 or h % 2 != 0 or
            mosaic.len != w * h or rgba.len != mosaic.len)
            return error.InvalidDimensions;
        if (layout.flip > 7) return error.UnsupportedOrientation;
        const mirror_x = layout.flip & 1 != 0;
        const mirror_y = layout.flip & 2 != 0;
        const transpose = layout.flip & 4 != 0;

        var counts: [3]u32 = @splat(0);
        var headroom: u32 = 0;
        for (layout.channels, layout.black, layout.white) |channel, black, white| {
            if (channel > 2 or white <= black or white > 65535) return error.InvalidCalibration;
            counts[channel] += 1;
            headroom = @max(headroom, white - black);
        }
        if (!std.mem.eql(u32, &counts, &.{ 1, 2, 1 }) or
            (layout.channels[0] == 1) != (layout.channels[3] == 1))
            return error.UnsupportedPattern;

        const scale = 65535.0 / @as(f32, @floatFromInt(headroom));
        if (layout.channels[0] == 1) {
            layout.interpolate(true, mosaic, rgba, scale, mirror_x, mirror_y, transpose);
        } else {
            layout.interpolate(false, mosaic, rgba, scale, mirror_x, mirror_y, transpose);
        }
    }

    fn interpolate(
        layout: Layout,
        comptime first_green: bool,
        mosaic: []const u16,
        rgba: [][4]u16,
        scale: f32,
        mirror_x: bool,
        mirror_y: bool,
        transpose: bool,
    ) void {
        const w = layout.width;
        const h = layout.height;
        for (0..h / 2) |row_pair| {
            inline for (0..2) |row_phase| {
                const y = 2 * row_pair + row_phase;
                const row = mosaic[y * w ..][0..w];
                const above = mosaic[(if (y == 0) 1 else y - 1) * w ..][0..w];
                const below = mosaic[(if (y + 1 == h) h - 2 else y + 1) * w ..][0..w];
                const dy = if (mirror_y) h - 1 - y else y;
                for (0..w / 2) |column_pair| {
                    inline for (0..2) |column_phase| {
                        const x = 2 * column_pair + column_phase;
                        const left = if (x == 0) 1 else x - 1;
                        const right = if (x + 1 == w) w - 2 else x + 1;
                        const phase = 2 * row_phase + column_phase;

                        // A Bayer site's axial neighbors have fixed color
                        // phases. Only red and blue also need diagonals.
                        const center = layout.read(row[x], phase, scale);
                        const top = layout.read(above[x], phase ^ 2, scale);
                        const bottom = layout.read(below[x], phase ^ 2, scale);
                        const west = layout.read(row[left], phase ^ 1, scale);
                        const east = layout.read(row[right], phase ^ 1, scale);
                        var valid = center.valid and top.valid and bottom.valid and west.valid and east.valid;
                        var pixel: [4]u16 = undefined;
                        pixel[layout.channels[phase]] = roundToEven(center.value);
                        if ((row_phase == column_phase) == first_green) {
                            pixel[layout.channels[phase ^ 2]] = roundToEven((top.value + bottom.value) * 0.5);
                            pixel[layout.channels[phase ^ 1]] = roundToEven((west.value + east.value) * 0.5);
                        } else {
                            const nw = layout.read(above[left], phase ^ 3, scale);
                            const ne = layout.read(above[right], phase ^ 3, scale);
                            const sw = layout.read(below[left], phase ^ 3, scale);
                            const se = layout.read(below[right], phase ^ 3, scale);
                            valid = valid and nw.valid and ne.valid and sw.valid and se.valid;
                            // Preserve accumulation order at half-code ties.
                            pixel[1] = roundToEven((((top.value + west.value) + east.value) + bottom.value) * 0.25);
                            pixel[layout.channels[phase ^ 3]] = roundToEven((((nw.value + ne.value) + sw.value) + se.value) * 0.25);
                        }
                        pixel[3] = if (valid) 65535 else 0;
                        const dx = if (mirror_x) w - 1 - x else x;
                        const dest = if (transpose) dx * h + dy else dy * w + dx;
                        rgba[dest] = pixel;
                    }
                }
            }
        }
    }

    const Sample = struct { value: f32, valid: bool };

    inline fn read(layout: Layout, sample: u16, comptime phase: usize, scale: f32) Sample {
        const black = layout.black[phase];
        return .{
            .value = @min(65535, @as(f32, @floatFromInt(sample -| black)) * scale),
            .valid = sample > black and sample < layout.white[phase],
        };
    }
};

// Match the 16-bit camera transfer quantization, including halfway values.
fn roundToEven(value: f32) u16 {
    const lower = @floor(value);
    const base: u16 = @intFromFloat(lower);
    const fraction = value - lower;
    return base + @as(u16, @intFromBool(fraction > 0.5 or (fraction == 0.5 and base % 2 != 0)));
}
