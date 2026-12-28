//! The public llvm-c/Disassembler.h interface accepts a bounded in-memory
//! byte range. No temporary object, process launch or debugger session.
const std = @import("std");
const win = @import("win").api;
const loader = @import("library.zig");
const Decoder = @This();
const Context = *anyopaque;
const Api = struct {
    library: win.HMODULE,
    CreateDisasm: *const fn ([*:0]const u8, ?*anyopaque, c_int, ?*const anyopaque, ?*const anyopaque) callconv(.c) ?Context,
    DisasmDispose: *const fn (Context) callconv(.c) void,
    SetDisasmOptions: *const fn (Context, u64) callconv(.c) c_int,
    DisasmInstruction: *const fn (Context, [*]const u8, u64, u64, [*]u8, usize) callconv(.c) usize,
};

pub const Target = enum {
    x86,
    x64,
    arm,
    thumb,
    arm64,
    arm64_be,
    rv32,
    rv64,
    bpf_le,
    bpf_be,

    fn triple(self: Target) [*:0]const u8 {
        return switch (self) {
            .x86 => "i386",
            .x64 => "x86_64",
            .arm => "armv7",
            .thumb => "thumbv7",
            .arm64 => "aarch64",
            .arm64_be => "aarch64_be",
            .rv32 => "riscv32",
            .rv64 => "riscv64",
            .bpf_le => "bpfel",
            .bpf_be => "bpfeb",
        };
    }

    fn register(self: Target, lib: win.HMODULE) !void {
        switch (self) {
            .x86, .x64 => try initialize(lib, "X86"),
            .arm, .thumb => try initialize(lib, "ARM"),
            .arm64, .arm64_be => try initialize(lib, "AArch64"),
            .rv32, .rv64 => try initialize(lib, "RISCV"),
            .bpf_le, .bpf_be => try initialize(lib, "BPF"),
        }
    }

    fn initialize(lib: win.HMODULE, comptime name: []const u8) !void {
        inline for (.{ "TargetInfo", "TargetMC", "Disassembler", "AsmPrinter" }) |suffix| {
            const initFn: *const fn () callconv(.c) void =
                @ptrCast(win.GetProcAddress(lib, "LLVMInitialize" ++ name ++ suffix) orelse return error.UnsupportedArchitecture);
            initFn();
        }
    }
};

api: Api,
ctx: Context,
target: Target,

pub fn init(path: []const u8, target: Target) !Decoder {
    const api = try loader.open(Api, path, "LLVM");
    errdefer loader.close(api.library);
    try target.register(api.library);
    const ctx = api.CreateDisasm(target.triple(), null, 0, null, null) orelse return error.UnsupportedArchitecture;
    // Match the debugger's Intel syntax and hexadecimal immediate operands.
    if (target == .x86 or target == .x64) _ = api.SetDisasmOptions(ctx, 4);
    _ = api.SetDisasmOptions(ctx, 2);
    return .{ .target = target, .api = api, .ctx = ctx };
}

pub fn deinit(self: *Decoder) void {
    self.api.DisasmDispose(self.ctx);
    loader.close(self.api.library);
}

pub const Instruction = struct { size: usize, text: []const u8 };

pub fn decode(self: *const Decoder, data: []const u8, pc: u64, output: *[512]u8) Instruction {
    output[0] = 0;
    const n = self.api.DisasmInstruction(self.ctx, data.ptr, @min(32, data.len), pc, output, output.len);
    // Invalid instructions still consume a byte. A truncated final opcode
    // must never borrow bytes from the next section.
    if (n == 0 or n > data.len or n > 32)
        return .{ .size = 1, .text = std.fmt.bufPrint(output, ".byte 0x{X:0>2}", .{data[0]}) catch unreachable };
    output[output.len - 1] = 0;
    const line = std.mem.sliceTo(output[0..], 0);
    std.mem.replaceScalar(u8, line, '\t', ' ');
    const text = std.mem.trim(u8, line, " \t\n\r");
    return .{ .size = n, .text = text };
}
