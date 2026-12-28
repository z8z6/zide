//! A deterministic local target for LLDB. The test never attaches to an
//! existing process, and the only observable effects are output and exit.
const std = @import("std");
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

const Track = struct {
    gain: i32,
    pan: i32,

    noinline fn level(self: Track, sample: i32) i32 {
        const scaled = sample * self.gain;
        const left = scaled - self.pan;
        const right = scaled + self.pan;
        return left + right;
    }
};

noinline fn mix(track: Track, sample: i32) i32 {
    const peak = track.level(sample);
    return peak;
}

pub fn main() u8 {
    const audio = Track{ .gain = 3, .pan = 2 };
    const level = mix(audio, 7);
    std.debug.print("mix = {d}\n", .{level});
    Sleep(1200);
    return if (level == 42) 0 else 1;
}
