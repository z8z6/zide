//! Two short, unmodified taps. Recognize on release so the second Shift
//! can still form a chord (for example, Shift + Left or a capital letter).
const std = @import("std");
const Gesture = @This();
pressed: ?u64 = null,
first: ?u64 = null,
pub fn cancel(self: *Gesture) void {
    self.* = .{};
}
pub fn down(self: *Gesture, ms: u64) void {
    if (self.pressed != null) self.cancel() else self.pressed = ms;
}
pub fn up(self: *Gesture, ms: u64) bool {
    const start = self.pressed orelse return false;
    self.pressed = null;
    if (ms -| start > 285) {
        self.cancel();
        return false;
    }
    if (self.first) |before| if (ms -| before <= 440) {
        self.cancel();
        return true;
    };
    self.first = ms;
    return false;
}
test "double Shift only on two short taps, interrupted chords and long holds cancel" {
    var gesture: Gesture = .{};
    gesture.down(100);
    try std.testing.expect(!gesture.up(155));
    gesture.down(269);
    try std.testing.expect(gesture.up(314));
    gesture.down(410);
    try std.testing.expect(!gesture.up(445));
    gesture.down(530);
    gesture.cancel();
    try std.testing.expect(!gesture.up(545));
    gesture.down(650);
    try std.testing.expect(!gesture.up(690));
    gesture.down(707);
    try std.testing.expect(!gesture.up(1010));
    gesture.down(1030);
    try std.testing.expect(!gesture.up(1060));
    gesture.down(1580);
    try std.testing.expect(!gesture.up(1600));
}
