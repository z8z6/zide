//! Small, runtime-loaded subset of the public clang-c API. No Clang headers
//! or libraries are required to build the editor or to use other views.
const std = @import("std");
const win = @import("win").api;
const Api = @This();
const Handle = ?*anyopaque;
const String = extern struct { data: ?*const anyopaque, flags: c_uint };
pub const Cursor = extern struct { kind: c_uint, xdata: c_int, data: [3]?*const anyopaque };
const Type = extern struct { kind: c_uint, data: [2]Handle };
const Location = extern struct { data: [2]?*const anyopaque, index: c_uint };
pub const Unsaved = extern struct {
    filename: [*:0]const u8,
    contents: [*]const u8,
    length: c_ulong,
};
pub const Visitor = *const fn (Cursor, Cursor, Handle) callconv(.c) c_uint;
pub const CursorKind = enum(c_uint) {
    structure = 2,
    union_type = 3,
    class = 4,
    field = 6,
    method = 21,
    namespace = 22,
    linkage = 23,
    destructor = 25,
    base = 44,
    _,
};

library: win.HMODULE,
createIndex: *const fn (c_int, c_int) callconv(.c) Handle,
disposeIndex: *const fn (Handle) callconv(.c) void,
parseTranslationUnit2: *const fn (Handle, [*:0]const u8, [*]const [*:0]const u8, c_int, [*]Unsaved, c_uint, c_uint, *Handle) callconv(.c) c_int,
disposeTranslationUnit: *const fn (Handle) callconv(.c) void,
getNumDiagnostics: *const fn (Handle) callconv(.c) c_uint,
getDiagnostic: *const fn (Handle, c_uint) callconv(.c) Handle,
getDiagnosticSpelling: *const fn (Handle) callconv(.c) String,
getDiagnosticSeverity: *const fn (Handle) callconv(.c) c_uint,
disposeDiagnostic: *const fn (Handle) callconv(.c) void,
getTranslationUnitTargetInfo: *const fn (Handle) callconv(.c) Handle,
TargetInfo_getTriple: *const fn (Handle) callconv(.c) String,
TargetInfo_getPointerWidth: *const fn (Handle) callconv(.c) c_int,
TargetInfo_dispose: *const fn (Handle) callconv(.c) void,
getFile: *const fn (Handle, [*:0]const u8) callconv(.c) Handle,
getLocationForOffset: *const fn (Handle, Handle, c_uint) callconv(.c) Location,
getTranslationUnitCursor: *const fn (Handle) callconv(.c) Cursor,
getCursor: *const fn (Handle, Location) callconv(.c) Cursor,
getCursorLocation: *const fn (Cursor) callconv(.c) Location,
getFileLocation: *const fn (Location, ?*Handle, ?*c_uint, ?*c_uint, ?*c_uint) callconv(.c) void,
getCursorSpelling: *const fn (Cursor) callconv(.c) String,
getCursorType: *const fn (Cursor) callconv(.c) Type,
getCanonicalType: *const fn (Type) callconv(.c) Type,
getArrayElementType: *const fn (Type) callconv(.c) Type,
getTypeSpelling: *const fn (Type) callconv(.c) String,
getCString: *const fn (String) callconv(.c) ?[*:0]const u8,
disposeString: *const fn (String) callconv(.c) void,
isCursorDefinition: *const fn (Cursor) callconv(.c) c_uint,
isInvalidDeclaration: *const fn (Cursor) callconv(.c) c_uint,
visitChildren: *const fn (Cursor, Visitor, Handle) callconv(.c) c_uint,
Type_getSizeOf: *const fn (Type) callconv(.c) i64,
Type_getAlignOf: *const fn (Type) callconv(.c) i64,
Cursor_getOffsetOfField: *const fn (Cursor) callconv(.c) i64,
Cursor_isBitField: *const fn (Cursor) callconv(.c) c_uint,
Cursor_isAnonymousRecordDecl: *const fn (Cursor) callconv(.c) c_uint,
getFieldDeclBitWidth: *const fn (Cursor) callconv(.c) c_int,
getOffsetOfBase: *const fn (Cursor, Cursor) callconv(.c) i64,
isVirtualBase: *const fn (Cursor) callconv(.c) c_uint,
CXXMethod_isVirtual: *const fn (Cursor) callconv(.c) c_uint,
CompilationDatabase_fromDirectory: *const fn ([*:0]const u8, *c_uint) callconv(.c) Handle,
CompilationDatabase_dispose: *const fn (Handle) callconv(.c) void,
CompilationDatabase_getCompileCommands: *const fn (Handle, [*:0]const u8) callconv(.c) Handle,
CompileCommands_dispose: *const fn (Handle) callconv(.c) void,
CompileCommands_getSize: *const fn (Handle) callconv(.c) c_uint,
CompileCommands_getCommand: *const fn (Handle, c_uint) callconv(.c) Handle,
CompileCommand_getDirectory: *const fn (Handle) callconv(.c) String,
CompileCommand_getNumArgs: *const fn (Handle) callconv(.c) c_uint,
CompileCommand_getArg: *const fn (Handle, c_uint) callconv(.c) String,

const loader = @import("../../llvm_tools/library.zig");

pub fn open(path: []const u8) !Api {
    return loader.open(Api, path, "clang_") catch |err| switch (err) {
        error.LLVMComponentMissing => error.LayoutToolMissing,
        error.LLVMComponentIncompatible => error.LayoutToolIncompatible,
        else => return err,
    };
}

pub fn close(self: *Api) void {
    loader.close(self.library);
}

pub fn copy(self: *const Api, a: std.mem.Allocator, value: String) ![]const u8 {
    defer self.disposeString(value);
    const chars = self.getCString(value) orelse return "";
    return a.dupe(u8, std.mem.span(chars));
}
