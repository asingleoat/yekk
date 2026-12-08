//! TIFF Predictor 2 for native-order chunky RGB rows. No allocation.
const std = @import("std");
pub fn rgb16(row: []u16) void {
    rgb(u16, row);
}
pub fn rgb(comptime Sample: type, row: []Sample) void {
    const lanes = 128 / @bitSizeOf(Sample);
    const V = @Vector(lanes, Sample);
    const Indices = @Vector(lanes, i32);
    const Masks = struct {
        fn shift(comptime distance: usize) Indices {
            return comptime blk: {
                var indices: [lanes]i32 = undefined;
                for (&indices, 0..) |*index, i| index.* = if (i < distance) -1 else i - distance;
                break :blk indices;
            };
        }
        const carry = blk: {
            var indices: [lanes]i32 = undefined;
            for (&indices, 0..) |*index, i| index.* = lanes - 3 + i % 3;
            break :blk @as(Indices, indices);
        };
    };
    const zero: V = @splat(0);
    var carry: V = zero;
    var i: usize = 0;
    while (i + lanes <= row.len) : (i += lanes) {
        const block: *align(@alignOf(Sample)) V = @ptrCast(row.ptr + i);
        var value = block.*;
        inline for (.{ 3, 6, 12 }) |distance| {
            if (distance < lanes) value +%= @shuffle(Sample, value, zero, Masks.shift(distance));
        }
        value +%= @shuffle(Sample, carry, zero, Masks.carry);
        block.* = value;
        carry = value;
    }
    while (i < row.len) : (i += 1) if (i >= 3) {
        row[i] +%= row[i - 3];
    };
}
test "SIMD predictor matches scalar wrapping and all row tail lengths" {
    var actual: [513]u16 = undefined;
    var expected: [513]u16 = undefined;
    for (0..171) |pixels| {
        const count = pixels * 3;
        for (0..count) |i| {
            actual[i] = @truncate(i *% 59341 +% pixels *% 513);
            expected[i] = actual[i];
        }
        for (3..@max(3, count)) |i| expected[i] +%= expected[i - 3];
        rgb16(actual[0..count]);
        try std.testing.expectEqualSlices(u16, expected[0..count], actual[0..count]);
    }
}
