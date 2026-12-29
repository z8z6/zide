//! A diagnostic from an editor index or a compiler output link.
const Problem = @This();
const Doc = @import("document.zig");
const Issue = @import("syntax.zig").Issue;

path: []const u8,
message: []const u8,
row: usize,
col: usize,
severity: @FieldType(Issue, "severity"),
unit: enum { visual, byte } = .visual,
uid: ?u64 = null,
revision: u64 = 0,

pub fn fromIndex(doc: *const Doc, i: usize) Problem {
    const issue = doc.index.issues.items[i];
    return .{
        .path = doc.path,
        .message = doc.index.issueMessage(i),
        .severity = issue.severity,
        .row = issue.row,
        .col = issue.col,
        .uid = doc.uid,
        .revision = doc.revision,
    };
}
