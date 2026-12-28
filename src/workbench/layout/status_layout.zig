//! Per-view placement uses stable panel identities, independent of which
//! tab currently owns the contents or whether its native window is open.
const std = @import("std");
const Panels = @import("panel_catalog.zig");
const Item = Panels.Item;
const Layout = @This();

pub const Edge = Panels.Edge;
pub const Place = Panels.Place;
pub const Placement = struct { item: Item, place: Place };

bottom: bool = true,
left: bool = false,
right: bool = true,
items: [Panels.tools.len]Place = defaults(),

fn defaults() [Panels.tools.len]Place {
    var items: [Panels.tools.len]Place = undefined;
    for (Panels.definitions) |def| items[@backingInt(def.item)] = def.default_place;
    return items;
}
pub fn visible(self: Layout, edge: Edge) bool {
    return switch (edge) {
        .bottom => self.bottom,
        .left => self.left,
        .right => self.right,
    };
}
pub fn toggle(self: *Layout, edge: Edge) void {
    switch (edge) {
        .bottom => self.bottom = !self.bottom,
        .left => self.left = !self.left,
        .right => self.right = !self.right,
    }
}
pub fn position(self: Layout, item: Item) Place {
    if (item.document() != null) return .none;
    return self.items[@backingInt(item)];
}
pub fn place(self: *Layout, item: Item, destination: Place) void {
    if (item.document() != null) return;
    self.items[@backingInt(item)] = destination;
    switch (destination) {
        .none => {},
        .bottom => self.bottom = true,
        .left => self.left = true,
        .right => self.right = true,
    }
}
pub fn width(self: Layout, edge: Edge) f32 {
    return if (self.visible(edge)) 36 else 0;
}

test "status placement is exclusive, turns on the target and survives hiding a bar" {
    const t = std.testing;
    var state: Layout = .{};
    for (Panels.definitions) |def| try t.expectEqual(def.default_place, state.position(def.item));
    try t.expectEqual(.bottom, state.position(.performance));
    try t.expectEqual(.bottom, state.position(.output));
    try t.expectEqual(.right, state.position(.targets));
    try t.expectEqual(.none, state.position(.debugger));
    try t.expect(state.bottom and state.right and !state.left);
    try t.expectEqual(.right, state.position(.settings));
    try t.expectEqual(.right, state.position(.remote));
    state.toggle(.right);
    state.place(.performance, .left);
    try t.expect(state.left and !state.right);
    state.toggle(.left);
    try t.expect(!state.left and state.position(.performance) == .left);
    state.place(.performance, .right);
    try t.expect(state.right and state.position(.performance) == .right);
    state.place(.performance, .none);
    state.place(.doc(0), .left);
    try t.expect(!state.left and state.position(.doc(0)) == .none);
}
