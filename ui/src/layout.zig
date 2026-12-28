pub const Point = struct { x: f32, y: f32 };
pub const Axis = enum { horizontal, vertical };
pub const Length = union(enum) { fixed: f32, fill };

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    pub fn empty(self: Rect) bool {
        return self.width <= 0 or self.height <= 0;
    }

    pub fn contains(self: Rect, point: Point) bool {
        return point.x >= self.x and point.x < self.x + self.width and
            point.y >= self.y and point.y < self.y + self.height;
    }

    pub fn cornerRadius(self: Rect, radius: f32) f32 {
        return @min(radius, @min(self.width, self.height) * 0.5);
    }

    pub fn containsRounded(self: Rect, point: Point, radius: f32) bool {
        if (!self.contains(point)) return false;
        const r = self.cornerRadius(radius);
        const dx = @max(0, r - @min(point.x - self.x, self.x + self.width - point.x));
        const dy = @max(0, r - @min(point.y - self.y, self.y + self.height - point.y));
        return dx * dx + dy * dy <= r * r;
    }

    pub fn intersect(self: Rect, other: Rect) Rect {
        const x = @max(self.x, other.x);
        const y = @max(self.y, other.y);
        return .{
            .x = x,
            .y = y,
            .width = @max(0, @min(self.x + self.width, other.x + other.width) - x),
            .height = @max(0, @min(self.y + self.height, other.y + other.height) - y),
        };
    }

    pub fn inset(self: Rect, amount: f32) Rect {
        return .{
            .x = self.x + amount,
            .y = self.y + amount,
            .width = @max(0, self.width - 2 * amount),
            .height = @max(0, self.height - 2 * amount),
        };
    }
};

pub const Stack = struct {
    axis: Axis,
    remaining: Rect,
    fill_length: f32,
    gap: f32,

    pub fn init(axis: Axis, bounds: Rect, gap: f32, fixed_length: f32, fill_count: usize, child_count: usize) Stack {
        const available = if (axis == .horizontal) bounds.width else bounds.height;
        const gaps = gap * @as(f32, @floatFromInt(child_count -| 1));
        return .{
            .axis = axis,
            .remaining = bounds,
            .gap = gap,
            .fill_length = if (fill_count == 0) 0 else @max(0, available - fixed_length - gaps) / @as(f32, @floatFromInt(fill_count)),
        };
    }

    pub fn place(self: *Stack, length: Length) Rect {
        const requested = switch (length) {
            .fixed => |value| value,
            .fill => self.fill_length,
        };
        var bounds = self.remaining;
        switch (self.axis) {
            .horizontal => {
                bounds.width = @min(requested, bounds.width);
                self.remaining.x += bounds.width + self.gap;
                self.remaining.width = @max(0, self.remaining.width - bounds.width - self.gap);
            },
            .vertical => {
                bounds.height = @min(requested, bounds.height);
                self.remaining.y += bounds.height + self.gap;
                self.remaining.height = @max(0, self.remaining.height - bounds.height - self.gap);
            },
        }
        return bounds;
    }
};
