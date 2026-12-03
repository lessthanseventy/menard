const std = @import("std");

/// A point.
pub const Point = struct {
    x: i32,
    y: i32,

    pub fn add(self: Point, other: Point) Point {
        return .{ .x = self.x + other.x, .y = self.y + other.y };
    }
};

pub const Mode = enum { fast, slow };

const limit: usize = 10;

// plain comment, belongs to nothing
/// Doubles it.
pub fn double(
    n: i32,
) i32 {
    return n * 2;
}

fn helper() void {}

test "double" {
    try std.testing.expectEqual(4, double(2));
}

test "helper does nothing" {
    helper();
}
