const std = @import("std");
const Output = @import("win").AudioOutput;

pub const Cue = enum { select, slide, confirm };
const Sound = @This();
allocator: std.mem.Allocator,
enabled: bool = true,
device: ?*Output = null,
unavailable: bool = false,
last_ms: u64 = 0,

pub fn deinit(self: *Sound) void {
    if (self.device) |out| out.deinit() catch return;
    self.device = null;
}

pub fn setEnabled(self: *Sound, enabled: bool) void {
    self.enabled = enabled;
    self.unavailable = false;
    if (!enabled) self.deinit();
}

pub fn play(self: *Sound, cue: Cue, now: u64) void {
    if (!self.enabled or self.unavailable) return;
    if (cue == .select and now -| self.last_ms < 75) return;
    self.submit(cue) catch {
        self.deinit();
        self.unavailable = true;
        return;
    };
    self.last_ms = now;
}

fn submit(self: *Sound, cue: Cue) !void {
    if (self.device == null) self.device = try Output.init(self.allocator, .{});
    const out = self.device.?;
    // Overlapping taps are dropped. A completion may interrupt a quiet tap.
    if (!try out.poll()) {
        if (cue != .confirm) return;
        try out.stop();
    }
    switch (cue) {
        inline else => |c| try out.play(samples(@tagName(c))),
    }
}

fn samples(comptime name: []const u8) []const i16 {
    const wav = struct {
        const data align(2) = @embedFile("../assets/" ++ name ++ ".wav").*;
    };
    comptime {
        const bytes = &wav.data;
        if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..16], "WAVEfmt ") or
            !std.mem.eql(u8, bytes[36..40], "data") or std.mem.readInt(u16, bytes[20..22], .little) != 1 or
            std.mem.readInt(u16, bytes[22..24], .little) != 2 or std.mem.readInt(u32, bytes[24..28], .little) != 48000 or
            std.mem.readInt(u16, bytes[34..36], .little) != 16 or std.mem.readInt(u32, bytes[40..44], .little) != bytes.len - 44 or
            (bytes.len - 44) % 4 != 0) @compileError("UI cues must be 48 kHz stereo PCM16");
    }
    return std.mem.bytesAsSlice(i16, wav.data[44..]);
}
