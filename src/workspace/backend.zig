//! Local file operations return immediately. Remote work only enqueues a
//! copy; fresh documents and trees are installed by the workbench on poll.
const std = @import("std");
const Doc = @import("../editor/document.zig");
const Index = @import("../editor/file_index.zig");
const Folders = @import("../editor/folders.zig");
const path = @import("../remote/path.zig");
pub const Remote = @import("remote.zig");
const Allocator = std.mem.Allocator;

pub const Backend = union(enum) {
    local,
    remote: *Remote,

    pub fn connection(self: Backend) ?*Remote {
        return switch (self) {
            .remote => |client| client,
            .local => null,
        };
    }

    pub fn deinit(self: Backend) void {
        if (self.connection()) |r| r.destroy();
    }

    pub fn refresh(self: Backend, a: Allocator, io: std.Io, folders: *const Folders, index: *Index) !void {
        switch (self) {
            .local => try index.initial(a, io, folders),
            .remote => |r| try r.submit(.{ .index = .refresh }),
        }
    }

    pub fn read(self: Backend, a: Allocator, io: std.Io, absolute: []const u8, location: Remote.Location, origin: ?*const Doc) !?Doc {
        switch (self) {
            .local => return try Doc.openFile(a, io, absolute),
            .remote => |r| {
                const relative = try path.relative(r.connection.profile.workspace.?, absolute);
                try r.submit(.{ .open = .{
                    .path = relative,
                    .location = location,
                    .origin = if (origin) |doc| .{ .uid = doc.uid, .revision = doc.revision, .offset = doc.caret.pos } else null,
                } });
                return null;
            },
        }
    }

    pub fn save(self: Backend, io: std.Io, doc: *Doc, absolute: []const u8, force: bool) !bool {
        switch (self) {
            .local => {
                try doc.save(io, absolute, force);
                return true;
            },
            .remote => |r| {
                const relative = try path.relative(r.connection.profile.workspace.?, absolute);
                if (!doc.isText()) return error.ReadOnlyRemoteFile;
                const same = !doc.untitled and std.mem.eql(u8, doc.path, absolute);
                const encoded = try doc.encode();
                defer doc.allocator.free(encoded);
                if (encoded.len > Doc.max_bytes) return error.FileTooLarge;
                try r.submit(.{ .save = .{ .uid = doc.uid, .revision = doc.revision, .path = relative, .data = encoded, .original = if (same) doc.originalBytes() else null } });
                return false;
            },
        }
    }
};
