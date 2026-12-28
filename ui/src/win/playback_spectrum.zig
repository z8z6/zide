//! Read-only loopback on the default multimedia render endpoint. WASAPI
//! objects and audio packets stay on one worker. The UI sees only levels.
//! Keep this object at a stable address between start() and deinit().
const std = @import("std");
const api = @import("wasapi");
const Analyzer = @import("spectrum_analysis.zig");
const Playback = @This();
const Snapshot = struct {
    bands: ?Analyzer.Levels = null,
    time_ms: u64 = 0,
};

thread: ?std.Thread = null,
stop: api.HANDLE = null,
lock: api.SRWLOCK = .{},
shared: Snapshot = .{},
visible: Snapshot = .{},

pub fn started(self: *const Playback) bool {
    return self.thread != null;
}

/// Optional service. Resource exhaustion leaves the normal monitor available.
pub fn start(self: *Playback) void {
    if (self.started()) return;
    self.stop = api.CreateEventW(null, 1, 0, null) orelse return;
    self.thread = std.Thread.spawn(.{}, worker, .{self}) catch {
        _ = api.CloseHandle(self.stop);
        self.stop = null;
        return;
    };
}

pub fn deinit(self: *Playback) void {
    const thread = self.thread orelse return;
    _ = api.SetEvent(self.stop);
    thread.join();
    _ = api.CloseHandle(self.stop);
    self.* = .{};
}

/// Main-thread view, valid until the next read. A busy worker cannot block
/// painting. A stalled driver cannot keep a frozen spectrum visible.
pub fn read(self: *Playback) ?[]const f32 {
    if (api.TryAcquireSRWLockShared(&self.lock) != 0) {
        self.visible = self.shared;
        api.ReleaseSRWLockShared(&self.lock);
    }
    if (api.GetTickCount64() -| self.visible.time_ms > 650) return null;
    return if (self.visible.bands) |*bands| bands else null;
}

fn publish(self: *Playback, now_ms: u64, bands: ?Analyzer.Levels) void {
    api.AcquireSRWLockExclusive(&self.lock);
    self.shared = .{ .bands = bands, .time_ms = now_ms };
    api.ReleaseSRWLockExclusive(&self.lock);
}

fn stopping(self: *Playback, delay_ms: u32) bool {
    return api.WaitForSingleObject(self.stop, delay_ms) != api.WAIT_TIMEOUT;
}

fn worker(self: *Playback) void {
    if (api.CoInitializeEx(null, api.COINIT_MULTITHREADED) < 0) return;
    defer api.CoUninitialize();
    while (!self.stopping(0)) {
        self.session() catch {
            self.publish(api.GetTickCount64(), null);
            if (self.stopping(2000)) return;
            continue;
        };
        self.publish(api.GetTickCount64(), null);
    }
}

fn check(hr: api.HRESULT) !void {
    if (hr < 0) return error.PlaybackUnavailable;
}

fn release(obj: anytype) void {
    _ = obj.*.lpVtbl.*.Release.?(obj);
}

fn defaultDevice(enumerator: [*c]api.IMMDeviceEnumerator) ![*c]api.IMMDevice {
    var device: [*c]api.IMMDevice = null;
    try check(enumerator.*.lpVtbl.*.GetDefaultAudioEndpoint.?(enumerator, api.eRender, api.eMultimedia, &device));
    return device;
}

fn deviceId(device: [*c]api.IMMDevice) !api.LPWSTR {
    var id: api.LPWSTR = null;
    try check(device.*.lpVtbl.*.GetId.?(device, &id));
    return id;
}

fn stillDefault(enumerator: [*c]api.IMMDeviceEnumerator, initial: api.LPWSTR) !bool {
    const device = try defaultDevice(enumerator);
    defer release(device);
    const id = try deviceId(device);
    defer api.CoTaskMemFree(id);
    return std.mem.eql(u16, std.mem.span(id), std.mem.span(initial));
}

// Loopback may carry pre-master audio even when the output is muted.
fn muted(volume: [*c]api.IAudioEndpointVolume) !bool {
    var off: api.WINBOOL = 0;
    var level: f32 = 0;
    try check(volume.*.lpVtbl.*.GetMute.?(volume, &off));
    try check(volume.*.lpVtbl.*.GetMasterVolumeLevelScalar.?(volume, &level));
    return off != 0 or level <= 0;
}

fn session(self: *Playback) !void {
    var enumerator: [*c]api.IMMDeviceEnumerator = null;
    try check(api.CoCreateInstance(&api.CLSID_MMDeviceEnumerator, null, api.CLSCTX_INPROC_SERVER, &api.IID_IMMDeviceEnumerator, @ptrCast(&enumerator)));
    defer release(enumerator);
    const device = try defaultDevice(enumerator);
    defer release(device);
    const id = try deviceId(device);
    defer api.CoTaskMemFree(id);
    var volume: [*c]api.IAudioEndpointVolume = null;
    try check(device.*.lpVtbl.*.Activate.?(device, &api.IID_IAudioEndpointVolume, api.CLSCTX_ALL, null, @ptrCast(&volume)));
    defer release(volume);
    var client: [*c]api.IAudioClient = null;
    try check(device.*.lpVtbl.*.Activate.?(device, &api.IID_IAudioClient, api.CLSCTX_ALL, null, @ptrCast(&client)));
    defer release(client);
    const audio = client.*.lpVtbl;
    var mix: [*c]api.WAVEFORMATEX = null;
    try check(audio.*.GetMixFormat.?(client, &mix));
    defer api.CoTaskMemFree(mix);
    const format = try Format.from(mix);
    // A 200 ms shared buffer permits slower polling while idle.
    try check(audio.*.Initialize.?(client, api.AUDCLNT_SHAREMODE_SHARED, api.AUDCLNT_STREAMFLAGS_LOOPBACK, 2_000_000, 0, mix, null));
    var capture: [*c]api.IAudioCaptureClient = null;
    try check(audio.*.GetService.?(client, &api.IID_IAudioCaptureClient, @ptrCast(&capture)));
    defer release(capture);
    var analyzer = Analyzer.init(mix.*.nSamplesPerSec);
    var silent = try muted(volume);
    try check(audio.*.Start.?(client));
    defer _ = audio.*.Stop.?(client);
    var next_device = api.GetTickCount64() + 1500;
    var next_volume = api.GetTickCount64() + 240;
    var delay: u32 = 30;
    while (!self.stopping(delay)) {
        const now = api.GetTickCount64();
        if (now >= next_device) {
            if (!try stillDefault(enumerator, id)) return;
            next_device = now + 1500;
        }
        if (now >= next_volume) {
            silent = try muted(volume);
            next_volume = now + 240;
        }
        const data = try format.drain(capture, if (silent) null else &analyzer);
        if (!data) analyzer.resetWindow();
        const levels = analyzer.analyze(now);
        self.publish(now, if (silent) null else levels);
        delay = if (data or levels != null) 25 else 100;
    }
}

const Format = struct {
    encoding: enum { float, pcm16, pcm24, pcm32 },
    channels: usize,
    bytes: usize,

    fn from(mix: *const api.WAVEFORMATEX) !Format {
        var tag: u32 = mix.wFormatTag;
        if (tag == api.WAVE_FORMAT_EXTENSIBLE) {
            if (mix.cbSize < @sizeOf(api.WAVEFORMATEXTENSIBLE) - @sizeOf(api.WAVEFORMATEX)) return error.InvalidMixFormat;
            const ext: *const api.WAVEFORMATEXTENSIBLE = @ptrCast(mix);
            const sub = ext.SubFormat;
            if (sub.Data2 != 0 or sub.Data3 != 0x10 or !std.mem.eql(u8, &sub.Data4, &.{ 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 })) return error.InvalidMixFormat;
            tag = sub.Data1;
        }
        const bits = mix.wBitsPerSample;
        const channels: usize = mix.nChannels;
        const bytes: usize = bits / 8;
        if (channels == 0 or channels > 32 or mix.nBlockAlign != channels * bytes or
            mix.nSamplesPerSec < 8000 or mix.nSamplesPerSec > 384_000) return error.InvalidMixFormat;
        return .{
            .channels = channels,
            .bytes = bytes,
            .encoding = if (tag == api.WAVE_FORMAT_IEEE_FLOAT and bits == 32) .float else if (tag == api.WAVE_FORMAT_PCM) switch (bits) {
                16 => .pcm16,
                24 => .pcm24,
                32 => .pcm32,
                else => return error.InvalidMixFormat,
            } else return error.InvalidMixFormat,
        };
    }

    fn decode(self: Format, p: [*]const u8) f32 {
        return switch (self.encoding) {
            .float => blk: {
                const v: f32 = @bitCast(std.mem.readInt(u32, p[0..4], .little));
                break :blk if (std.math.isFinite(v)) std.math.clamp(v, -1, 1) else 0;
            },
            .pcm16 => @as(f32, @floatFromInt(std.mem.readInt(i16, p[0..2], .little))) / 32768,
            .pcm24 => @as(f32, @floatFromInt(std.mem.readInt(i24, p[0..3], .little))) / 8388608,
            .pcm32 => @as(f32, @floatFromInt(std.mem.readInt(i32, p[0..4], .little))) / 2147483648,
        };
    }

    fn feed(self: Format, analyzer: *Analyzer, data: [*]const u8, frames: u32) void {
        var p = data;
        for (0..frames) |_| {
            var pair: [2]f32 = .{ 0, 0 };
            for (0..self.channels) |index| {
                pair[index % 2] += self.decode(p);
                p += self.bytes;
            }
            analyzer.sample(pair[0], pair[1]);
        }
    }

    fn packet(self: Format, analyzer: *Analyzer, data: [*c]const u8, frames: u32, flags: api.DWORD) bool {
        // Some drivers submit zero-filled packets without the silent flag.
        // Stay on the idle cadence and skip the FFT for those.
        if (data == null or flags & api.AUDCLNT_BUFFERFLAGS_SILENT != 0 or
            std.mem.allEqual(u8, data[0 .. frames * self.channels * self.bytes], 0))
        {
            analyzer.resetWindow();
            return false;
        }
        if (flags & api.AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY != 0) analyzer.resetWindow();
        self.feed(analyzer, data, frames);
        return true;
    }

    fn drain(self: Format, capture: [*c]api.IAudioCaptureClient, analyzer: ?*Analyzer) !bool {
        var received = false;
        // Bound a single pass even if a driver never reports an empty queue.
        for (0..64) |_| {
            var data: [*c]u8 = null;
            var flags: api.DWORD = 0;
            var frames: u32 = 0;
            try check(capture.*.lpVtbl.*.GetBuffer.?(capture, &data, &frames, &flags, null, null));
            if (frames == 0) break;
            if (analyzer) |a| received = self.packet(a, data, frames, flags);
            try check(capture.*.lpVtbl.*.ReleaseBuffer.?(capture, frames));
        }
        return received;
    }
};

test "ten millisecond stereo packets span FFT windows, discontinuities and silent gaps" {
    const t = std.testing;
    const format = Format{ .encoding = .float, .channels = 2, .bytes = 4 };
    var a = Analyzer.init(48_000);
    // Four complete cycles, confined to the test buffer.
    var packet: [480][2]f32 = undefined;
    for (&packet, 0..) |*pair, i| {
        const v = 0.15 * @sin(2 * std.math.pi * @as(f32, @floatFromInt(i)) / 120);
        pair.* = .{ v, -v };
    }
    const bytes: [*]const u8 = @ptrCast(&packet);
    var bands: ?Analyzer.Levels = null;
    for (1..121) |i| {
        try t.expect(format.packet(&a, bytes, packet.len, 0));
        if (i % 3 == 0) bands = a.analyze(i * 10);
        if (i < 90) try t.expect(bands == null);
    }
    var playback: Playback = .{};
    playback.publish(api.GetTickCount64(), bands);
    const levels = playback.read().?;
    try t.expect(std.mem.max(f32, levels) > 0.95);
    try t.expect(format.packet(&a, bytes, packet.len, api.AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY));
    try t.expectEqual(packet.len, a.filled);
    try t.expect(!format.packet(&a, bytes, packet.len, api.AUDCLNT_BUFFERFLAGS_SILENT));
    try t.expectEqual(0, a.filled);
    try t.expect(!format.packet(&a, null, packet.len, api.AUDCLNT_BUFFERFLAGS_SILENT));
    @memset(&packet, .{ 0, 0 });
    try t.expect(!format.packet(&a, bytes, packet.len, 0));
    playback.publish(api.GetTickCount64(), a.analyze(2200));
    try t.expect(playback.read() == null);
}

test "interleaved PCM and float mix formats, unaligned samples and malformed data" {
    const t = std.testing;
    var mix: api.WAVEFORMATEXTENSIBLE = .{
        .Format = .{ .nSamplesPerSec = 48_000, .nChannels = 2, .nBlockAlign = 8, .wFormatTag = api.WAVE_FORMAT_EXTENSIBLE, .wBitsPerSample = 32, .cbSize = 22 },
        .SubFormat = .{ .Data1 = api.WAVE_FORMAT_IEEE_FLOAT, .Data3 = 0x10, .Data4 = .{ 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 } },
    };
    const float = try Format.from(&mix.Format);
    try t.expectEqual(@as(f32, -0.5), float.decode("\x00\x00\x00\xbf"));
    try t.expectEqual(@as(f32, 0), float.decode("\x00\x00\xc0\x7f"));
    mix.SubFormat.Data1 = api.WAVE_FORMAT_PCM;
    const pcm = try Format.from(&mix.Format);
    try t.expectEqual(@as(f32, 0.5), pcm.decode("\x00\x00\x00\x40"));
    mix.Format.cbSize = 0;
    try t.expectError(error.InvalidMixFormat, Format.from(&mix.Format));
    mix.Format.wFormatTag = api.WAVE_FORMAT_PCM;
    mix.Format.wBitsPerSample = 24;
    try t.expectError(error.InvalidMixFormat, Format.from(&mix.Format));
    mix.Format.nBlockAlign = 6;
    var a = Analyzer.init(48_000);
    const packed24 = try Format.from(&mix.Format);
    packed24.feed(&a, "\x00\x00\x40\x00\x00\x80", 1);
    try t.expectEqual(@as(f32, 0.5), a.window[0].re);
    try t.expectEqual(@as(f32, -1), a.window[0].im);
    mix.Format.wBitsPerSample = 16;
    mix.Format.nBlockAlign = 4;
    const short = try Format.from(&mix.Format);
    try t.expectEqual(@as(f32, -0.5), short.decode("\x00\xc0"));
}

test "UI reads a stable snapshot and lost devices revert to null" {
    const t = std.testing;
    var playback: Playback = .{};
    defer playback.deinit();
    try t.expect(!playback.started() and playback.read() == null);
    const now = api.GetTickCount64();
    playback.publish(now, @as(Analyzer.Levels, @splat(0.75)));
    const borrowed = playback.read().?;
    playback.publish(now, null);
    try t.expectEqual(@as(f32, 0.75), borrowed[0]);
    try t.expect(playback.read() == null);
    if (now >= 1000) {
        playback.publish(now - 1000, @as(Analyzer.Levels, @splat(0.5)));
        try t.expect(playback.read() == null);
    }
}

test "shutdown wakes and joins a worker even before audio initialization" {
    const t = std.testing;
    var playback: Playback = .{};
    for (0..2) |_| {
        playback.stop = api.CreateEventW(null, 1, 1, null) orelse return error.EventCreation;
        errdefer _ = api.CloseHandle(playback.stop);
        playback.thread = try std.Thread.spawn(.{}, worker, .{&playback});
        playback.start();
        playback.deinit();
        try t.expect(!playback.started() and playback.stop == null);
        playback.deinit();
    }
}

test "optional WASAPI endpoint opens, starts and closes without reading a packet" {
    if (!try std.testing.environ.containsUnempty(std.testing.allocator, "ZIDE_TEST_WASAPI")) return error.SkipZigTest;
    try check(api.CoInitializeEx(null, api.COINIT_MULTITHREADED));
    defer api.CoUninitialize();
    var playback: Playback = .{ .stop = api.CreateEventW(null, 1, 1, null) orelse return error.EventCreation };
    defer _ = api.CloseHandle(playback.stop);
    try playback.session();
}
