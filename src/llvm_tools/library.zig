//! Resolve only explicitly installed LLVM tools. The inspected program,
//! its import paths and the project directory do not participate in DLL lookup.
const std = @import("std");
const win = @import("win").api;

pub fn open(comptime Api: type, path: []const u8, comptime prefix: []const u8) !Api {
    if (!std.fs.path.isAbsolute(path)) return error.LLVMComponentMissing;
    const a = @import("zide_ui").Memory.temporary();
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    defer a.free(wide);
    var api: Api = undefined;
    api.library = win.LoadLibraryExW(wide, null, win.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | win.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse return error.LLVMComponentMissing;
    errdefer close(api.library);
    inline for (@typeInfo(Api).@"struct".field_names) |field| {
        if (comptime !std.mem.eql(u8, field, "library")) {
            @field(api, field) = @ptrCast(win.GetProcAddress(api.library, prefix ++ field) orelse return error.LLVMComponentIncompatible);
        }
    }
    return api;
}

pub fn close(library: win.HMODULE) void {
    _ = win.FreeLibrary(library);
}
