const std = @import("std");
const win = @import("bindings");

const AudioOutput = @This();
const header_size = @sizeOf(win.WAVEHDR);

pub const Format = struct {
    sample_rate: u32 = 48_000,
    channels: enum(u16) { mono = 1, stereo = 2 } = .stereo,
};

allocator: std.mem.Allocator,
handle: win.HWAVEOUT,
channels: u16,
header: win.WAVEHDR align(@alignOf(usize)) = .{},
samples: ?[]i16 = null,
queued: bool = false,

/// Opens the system's default output device. Use the instance from one thread.
pub fn init(allocator: std.mem.Allocator, format: Format) !*AudioOutput {
    const channels = @backingInt(format.channels);
    const block_size = channels * @sizeOf(i16);
    if (format.sample_rate == 0) return error.InvalidAudioFormat;
    const bytes_per_second = std.math.mul(u32, format.sample_rate, block_size) catch return error.InvalidAudioFormat;
    const native_format: win.WAVEFORMATEX = .{
        .wFormatTag = win.WAVE_FORMAT_PCM,
        .nChannels = channels,
        .nSamplesPerSec = format.sample_rate,
        .nAvgBytesPerSec = bytes_per_second,
        .nBlockAlign = block_size,
        .wBitsPerSample = 16,
        .cbSize = 0,
    };

    // The driver retains the header address while playback is pending.
    const self = try allocator.create(AudioOutput);
    errdefer allocator.destroy(self);
    var handle: win.HWAVEOUT = null;
    try check(win.waveOutOpen(&handle, win.WAVE_MAPPER, &native_format, 0, 0, win.CALLBACK_NULL), "waveOutOpen");
    self.* = .{ .allocator = allocator, .handle = handle, .channels = channels };
    return self;
}

/// Queues one block of signed 16-bit PCM and returns immediately.
/// Stereo samples are interleaved left and right. The caller can reuse the slice after this call.
pub fn play(self: *AudioOutput, samples: []const i16) !void {
    if (samples.len == 0 or samples.len % self.channels != 0) return error.InvalidAudioSamples;
    const sample_count = std.math.cast(u32, samples.len) orelse return error.AudioBlockTooLarge;
    const byte_count = std.math.mul(u32, sample_count, @sizeOf(i16)) catch return error.AudioBlockTooLarge;
    if (!try self.poll()) return error.AudioBusy;

    const owned = try self.allocator.dupe(i16, samples);
    self.header = .{ .lpData = @ptrCast(owned.ptr), .dwBufferLength = byte_count };
    check(win.waveOutPrepareHeader(self.handle, &self.header, header_size), "waveOutPrepareHeader") catch |err| {
        self.allocator.free(owned);
        return err;
    };
    self.samples = owned;

    check(win.waveOutWrite(self.handle, &self.header, header_size), "waveOutWrite") catch |err| {
        // Keep the allocation if the driver refuses to unprepare it so cleanup can be retried.
        self.releaseBuffer() catch {};
        return err;
    };
    self.queued = true;
}

/// Returns true when the device can accept another block.
pub fn poll(self: *AudioOutput) !bool {
    const flags: *const volatile win.DWORD = @alignCast(&self.header.dwFlags);
    if (self.queued and flags.* & win.WHDR_DONE == 0) return false;
    self.queued = false;
    try self.releaseBuffer();
    return true;
}

pub fn stop(self: *AudioOutput) !void {
    if (self.queued) {
        try check(win.waveOutReset(self.handle), "waveOutReset");
        self.queued = false;
    }
    try self.releaseBuffer();
}

/// Stops playback and releases the handle. If cleanup fails, the instance remains valid for a retry.
pub fn deinit(self: *AudioOutput) !void {
    try self.stop();
    try check(win.waveOutClose(self.handle), "waveOutClose");
    self.allocator.destroy(self);
}

fn releaseBuffer(self: *AudioOutput) !void {
    const samples = self.samples orelse return;
    try check(win.waveOutUnprepareHeader(self.handle, &self.header, header_size), "waveOutUnprepareHeader");
    self.allocator.free(samples);
    self.samples = null;
    self.header = .{};
}

fn check(result: win.MMRESULT, operation: []const u8) !void {
    if (result == win.MMSYSERR_NOERROR) return;
    var buffer: [128]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&buffer, "{s} failed (MMRESULT {d}).", .{ operation, result }, 0)) |message| {
        win.OutputDebugStringA(message.ptr);
    } else |_| {}
    return switch (result) {
        win.MMSYSERR_NODRIVER, win.MMSYSERR_BADDEVICEID => error.NoAudioDevice,
        win.WAVERR_BADFORMAT => error.UnsupportedAudioFormat,
        win.MMSYSERR_ALLOCATED => error.AudioDeviceBusy,
        win.MMSYSERR_NOMEM => error.OutOfMemory,
        else => error.AudioOutputFailed,
    };
}
