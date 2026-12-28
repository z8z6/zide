//! Monochrome 24-unit paths for documents, inspectors and editing actions.
//! At the smallest dock sizes identify the action by silhouette, not color.
pub fn home(c: anytype) void {
    c.path(&.{ .{ 2, 11 }, .{ 12, 2.8 }, .{ 22, 11 } });
    c.path(&.{ .{ 5, 9 }, .{ 5, 21 }, .{ 10, 21 }, .{ 10, 14 }, .{ 14, 14 }, .{ 14, 21 }, .{ 19, 21 }, .{ 19, 9 } });
}

pub fn new_project(c: anytype) void {
    c.path(&.{ .{ 9, 21 }, .{ 4, 21 }, .{ 3, 20 }, .{ 3, 4 }, .{ 4, 3 }, .{ 20, 3 }, .{ 21, 4 }, .{ 21, 10 } });
    c.stroke(3, 8, 21, 8);
    c.stroke(9, 8, 9, 21);
    c.stroke(12, 16.5, 21, 16.5);
    c.stroke(16.5, 12, 16.5, 21);
}

pub fn folder_add(c: anytype) void {
    c.path(&.{ .{ 10, 19.5 }, .{ 4, 19.5 }, .{ 2.5, 18 }, .{ 2.5, 5.5 }, .{ 4, 4 }, .{ 9, 4 }, .{ 11.5, 6.5 }, .{ 20, 6.5 }, .{ 21.5, 8 }, .{ 21.5, 11 } });
    c.stroke(12, 16.5, 21, 16.5);
    c.stroke(16.5, 12, 16.5, 21);
}

pub fn file_details(c: anytype) void {
    c.roundedBox(4, 2.5, 16, 19, 2);
    c.stroke(8, 7, 16, 7);
    c.dot(9, 12);
    c.dot(9, 17);
    c.stroke(13, 12, 16, 12);
    c.stroke(13, 17, 16, 17);
}

pub fn binary_file(c: anytype) void {
    c.path(&.{ .{ 4, 20 }, .{ 4, 4 }, .{ 5.5, 2.5 }, .{ 14, 2.5 }, .{ 20, 8.5 }, .{ 20, 20 }, .{ 18.5, 21.5 }, .{ 5.5, 21.5 }, .{ 4, 20 } });
    c.roundedBox(8, 10, 3.5, 7, 1.7);
    c.path(&.{ .{ 14.4, 11.6 }, .{ 16, 10 }, .{ 16, 17 } });
}

pub fn executable_file(c: anytype) void {
    c.frame();
    c.stroke(3, 8, 21, 8);
    c.fill(&.{ .{ 10, 10.6 }, .{ 16.4, 14.3 }, .{ 10, 18 } });
}

pub fn object_file(c: anytype) void {
    c.path(&.{ .{ 12, 2 }, .{ 20.5, 7 }, .{ 20.5, 17 }, .{ 12, 22 }, .{ 3.5, 17 }, .{ 3.5, 7 }, .{ 12, 2 } });
    c.ring(12, 12, 3.6);
}

pub fn library(c: anytype) void {
    c.roundedBox(2.5, 4, 5, 16, 1);
    c.stroke(2.5, 9, 7.5, 9);
    c.stroke(11, 4, 11, 20);
    c.path(&.{ .{ 14, 5 }, .{ 18, 4 }, .{ 22, 19 }, .{ 18, 20 }, .{ 14, 5 } });
}

pub fn archive(c: anytype) void {
    c.roundedBox(2, 4, 20, 5, 1.5);
    c.path(&.{ .{ 4, 9 }, .{ 4, 19 }, .{ 5.5, 20.5 }, .{ 18.5, 20.5 }, .{ 20, 19 }, .{ 20, 9 } });
    c.stroke(9, 13, 15, 13);
}

pub fn file_start(c: anytype) void {
    c.stroke(4, 4, 4, 20);
    c.stroke(8, 12, 21, 12);
    c.path(&.{ .{ 14, 6 }, .{ 8, 12 }, .{ 14, 18 } });
}

pub fn entry_point(c: anytype) void {
    c.path(&.{ .{ 12, 3 }, .{ 20, 3 }, .{ 20, 21 }, .{ 12, 21 } });
    c.stroke(2.5, 12, 15, 12);
    c.path(&.{ .{ 10, 7 }, .{ 15, 12 }, .{ 10, 17 } });
}

pub fn machine_code(c: anytype) void {
    c.roundedBox(2.5, 5, 7.5, 14, 3.75);
    c.path(&.{ .{ 14, 8 }, .{ 18, 5 }, .{ 18, 19 } });
    c.stroke(14.5, 19, 21.5, 19);
}

pub fn visualization(c: anytype) void {
    c.ring(5.5, 16.5, 3);
    c.ring(12, 5.5, 3);
    c.ring(19, 16.5, 3);
    c.stroke(7, 13.8, 10.5, 8.2);
    c.stroke(13.6, 8, 17.3, 14);
    c.stroke(8.5, 16.5, 16, 16.5);
}

pub fn inheritance(c: anytype) void {
    c.path(&.{ .{ 12, 2 }, .{ 17, 9 }, .{ 7, 9 }, .{ 12, 2 } });
    c.stroke(12, 9, 12, 13);
    c.path(&.{ .{ 5.5, 16 }, .{ 5.5, 13 }, .{ 18.5, 13 }, .{ 18.5, 16 } });
    c.roundedBox(2.5, 16, 6, 5, 1);
    c.roundedBox(15.5, 16, 6, 5, 1);
}

pub fn record_layout(c: anytype) void {
    c.roundedBox(2.5, 4, 19, 16, 1.5);
    c.stroke(2.5, 12, 21.5, 12);
    c.stroke(9, 4, 9, 12);
    c.stroke(14, 12, 14, 20);
    c.stroke(18, 12, 18, 20);
}

pub fn flow_graph(c: anytype) void {
    c.path(&.{ .{ 8, 2 }, .{ 14, 8 }, .{ 8, 14 }, .{ 2, 8 }, .{ 8, 2 } });
    c.path(&.{ .{ 14, 8 }, .{ 20, 8 }, .{ 20, 19 }, .{ 13, 19 } });
    c.stroke(8, 14, 8, 16.5);
    c.roundedBox(3, 16.5, 10, 5, 1);
}

pub fn section_layout(c: anytype) void {
    c.roundedBox(2, 6, 20, 12, 1.75);
    c.stroke(7, 6, 7, 18);
    c.stroke(15.5, 6, 15.5, 18);
    c.stroke(10.5, 15, 12.5, 9);
}

pub fn program_segments(c: anytype) void {
    c.roundedBox(2.5, 3, 12, 4, 1);
    c.roundedBox(7, 10, 14.5, 4, 1);
    c.roundedBox(4, 17, 7.5, 4, 1);
}

pub fn data_directories(c: anytype) void {
    c.roundedBox(3, 3, 18, 18, 1.8);
    c.stroke(9, 3, 9, 21);
    c.stroke(3, 9, 21, 9);
    c.stroke(3, 15, 21, 15);
}

pub fn symbol_table(c: anytype) void {
    c.ring(5.5, 5, 2.3);
    c.fill(&.{ .{ 5.5, 9 }, .{ 8.5, 14 }, .{ 2.5, 14 } });
    c.box(3.5, 17, 4, 4);
    c.stroke(12, 5, 21, 5);
    c.stroke(12, 12, 18, 12);
    c.stroke(12, 19, 21, 19);
}

pub fn histogram(c: anytype) void {
    c.path(&.{ .{ 3, 4 }, .{ 3, 20 }, .{ 22, 20 } });
    var bar = c;
    bar.weight = 2.8;
    bar.stroke(8, 13, 8, 19);
    bar.stroke(13.5, 4.5, 13.5, 19);
    bar.stroke(19, 9, 19, 19);
}

pub fn import_symbol(c: anytype) void {
    c.path(&.{ .{ 3, 15 }, .{ 3, 20 }, .{ 21, 20 }, .{ 21, 15 } });
    c.path(&.{ .{ 6.5, 9 }, .{ 12, 14.5 }, .{ 17.5, 9 } });
    c.stroke(12, 3, 12, 14);
}

pub fn export_symbol(c: anytype) void {
    c.path(&.{ .{ 3, 15 }, .{ 3, 20 }, .{ 21, 20 }, .{ 21, 15 } });
    c.path(&.{ .{ 6.5, 9 }, .{ 12, 3.5 }, .{ 17.5, 9 } });
    c.stroke(12, 4, 12, 15);
}

pub fn global_symbol(c: anytype) void {
    c.ring(12, 12, 9);
    c.stroke(3, 12, 21, 12);
    c.arc(.{ 21, 12 }, 12.7, 135, 225);
    c.arc(.{ 3, 12 }, 12.7, -45, 45);
}

pub fn local_symbol(c: anytype) void {
    c.path(&.{ .{ 7, 4 }, .{ 3, 4 }, .{ 3, 20 }, .{ 7, 20 } });
    c.path(&.{ .{ 17, 4 }, .{ 21, 4 }, .{ 21, 20 }, .{ 17, 20 } });
    c.ring(12, 12, 2.8);
}

pub fn call_stack(c: anytype) void {
    c.roundedBox(3, 3, 18, 5, 1.25);
    c.path(&.{ .{ 3, 11 }, .{ 3, 13.5 }, .{ 21, 13.5 }, .{ 21, 11 } });
    c.path(&.{ .{ 3, 17 }, .{ 3, 19.5 }, .{ 21, 19.5 }, .{ 21, 17 } });
}

pub fn registers(c: anytype) void {
    c.roundedBox(3, 3.5, 18, 6, 1.4);
    c.roundedBox(3, 14.5, 18, 6, 1.4);
    for ([_]f32{ 7, 11 }) |x| {
        c.stroke(x, 4, x, 9);
        c.stroke(x, 15, x, 20);
    }
}

pub fn cut(c: anytype) void {
    c.ring(5.5, 6, 3);
    c.ring(5.5, 18, 3);
    c.stroke(8, 8, 21, 20);
    c.stroke(8, 16, 21, 4);
}

pub fn paste(c: anytype) void {
    c.roundedBox(8, 2.5, 8, 5, 1.5);
    c.path(&.{ .{ 8, 5 }, .{ 5, 5 }, .{ 4, 6 }, .{ 4, 20 }, .{ 5, 21 }, .{ 19, 21 }, .{ 20, 20 }, .{ 20, 6 }, .{ 19, 5 }, .{ 16, 5 } });
    c.stroke(8, 12, 16, 12);
    c.stroke(8, 16, 13, 16);
}

pub fn rename(c: anytype) void {
    c.path(&.{ .{ 3, 21 }, .{ 4, 16 }, .{ 17.5, 2.5 }, .{ 21.5, 6.5 }, .{ 8, 20 }, .{ 3, 21 } });
    c.stroke(14.5, 5.5, 18.5, 9.5);
    c.stroke(13, 21, 21, 21);
}

pub fn trash(c: anytype) void {
    c.stroke(3, 6, 21, 6);
    c.stroke(9, 2.5, 15, 2.5);
    c.path(&.{ .{ 5, 6 }, .{ 6, 20 }, .{ 7, 21 }, .{ 17, 21 }, .{ 18, 20 }, .{ 19, 6 } });
    c.stroke(10, 10, 10, 17);
    c.stroke(14, 10, 14, 17);
}

pub fn comment(c: anytype) void {
    c.path(&.{ .{ 4, 3.5 }, .{ 20, 3.5 }, .{ 21.5, 5 }, .{ 21.5, 15 }, .{ 20, 16.5 }, .{ 10, 16.5 }, .{ 5.5, 21 }, .{ 5.5, 16.5 }, .{ 4, 16.5 }, .{ 2.5, 15 }, .{ 2.5, 5 }, .{ 4, 3.5 } });
    c.stroke(9, 12.5, 11, 7.5);
    c.stroke(13, 12.5, 15, 7.5);
}

pub fn format_document(c: anytype) void {
    c.stroke(3, 4, 21, 4);
    c.stroke(11, 9, 20, 9);
    c.stroke(11, 14.5, 17, 14.5);
    c.stroke(3, 20, 21, 20);
    c.path(&.{ .{ 4, 8.5 }, .{ 7, 12 }, .{ 4, 15.5 } });
}

pub fn word_wrap(c: anytype) void {
    c.stroke(3, 5, 21, 5);
    c.stroke(3, 11, 17, 11);
    c.arc(.{ 17, 15 }, 4, -90, 90);
    c.stroke(11, 19, 17, 19);
    c.path(&.{ .{ 14, 16 }, .{ 11, 19 }, .{ 14, 22 } });
    c.stroke(3, 19, 6.5, 19);
}

pub fn save_as(c: anytype) void {
    c.path(&.{ .{ 10, 20 }, .{ 4, 20 }, .{ 3, 19 }, .{ 3, 4 }, .{ 4, 3 }, .{ 16, 3 }, .{ 20, 7 }, .{ 20, 9 } });
    c.path(&.{ .{ 7, 3 }, .{ 7, 9 }, .{ 14, 9 }, .{ 14, 3 } });
    c.path(&.{ .{ 12, 21.5 }, .{ 13, 18 }, .{ 19.5, 11.5 }, .{ 22, 14 }, .{ 15.5, 20.5 }, .{ 12, 21.5 } });
}

pub fn multi_row_tabs(c: anytype) void {
    c.roundedBox(2.5, 3, 19, 18, 1.8);
    c.stroke(3, 8, 21, 8);
    c.stroke(3, 13, 21, 13);
    c.stroke(10, 3, 10, 8);
    c.stroke(15, 8, 15, 13);
}

pub fn file_list(c: anytype) void {
    for ([_]f32{ 5, 12, 19 }) |y| {
        c.dot(4, y);
        c.stroke(9, y, 21, y);
    }
}

pub fn workspace(c: anytype) void {
    c.path(&.{ .{ 3, 15 }, .{ 3, 4 }, .{ 9, 4 }, .{ 11, 6 }, .{ 19, 6 } });
    c.path(&.{ .{ 3, 19.5 }, .{ 6, 10 }, .{ 22, 10 }, .{ 19, 19.5 }, .{ 3, 19.5 } });
    c.stroke(10, 14, 16, 14);
}

pub fn tabs(c: anytype) void {
    c.roundedBox(2.5, 4, 19, 16, 2);
    c.stroke(3, 10, 21, 10);
    c.stroke(10, 4, 10, 10);
    c.stroke(16, 4, 16, 10);
}

pub fn clear_list(c: anytype) void {
    c.stroke(3, 5, 20, 5);
    c.stroke(3, 11.5, 11, 11.5);
    c.stroke(3, 18, 8.5, 18);
    c.stroke(13.5, 12.5, 21, 20);
    c.stroke(13.5, 20, 21, 12.5);
}

pub fn duplicate_line(c: anytype) void {
    c.stroke(3, 4.5, 20.5, 4.5);
    c.stroke(3, 11.5, 11.5, 11.5);
    c.stroke(3, 19, 11.5, 19);
    c.stroke(18.5, 9, 18.5, 20);
    c.path(&.{ .{ 15, 16.5 }, .{ 18.5, 20 }, .{ 22, 16.5 } });
}

pub fn select_all(c: anytype) void {
    for ([_]f32{ 3, 11, 18 }) |i| {
        const n = i + (if (i == 11) @as(f32, 2) else 3);
        c.stroke(i, 3, n, 3);
        c.stroke(i, 21, n, 21);
        c.stroke(3, i, 3, n);
        c.stroke(21, i, 21, n);
    }
    c.roundedBox(8, 8, 8, 8, 1);
}

pub fn definition(c: anytype) void {
    c.path(&.{ .{ 4, 9 }, .{ 4, 6 }, .{ 7, 3 }, .{ 18, 3 }, .{ 20, 5 }, .{ 20, 19 }, .{ 18, 21 }, .{ 7, 21 }, .{ 4, 18 }, .{ 4, 15 } });
    c.stroke(2, 12, 14, 12);
    c.path(&.{ .{ 10, 8 }, .{ 14, 12 }, .{ 10, 16 } });
}

pub fn references(c: anytype) void {
    c.ring(15, 14.5, 5);
    c.stroke(18.5, 18, 22, 21.5);
    c.path(&.{ .{ 7, 16 }, .{ 3, 16 }, .{ 3, 6 }, .{ 11, 6 } });
    c.path(&.{ .{ 8, 3 }, .{ 11, 6 }, .{ 8, 9 } });
}

pub fn thread(c: anytype) void {
    c.path(&.{ .{ 3, 6 }, .{ 11, 6 }, .{ 16, 11 }, .{ 21, 11 } });
    c.path(&.{ .{ 3, 13 }, .{ 8, 13 }, .{ 13, 18 }, .{ 21, 18 } });
    c.dot(4, 6);
    c.dot(20, 18);
}

pub fn type_symbol(c: anytype) void {
    c.ring(12, 12, 9.5);
    c.stroke(8, 8, 16, 8);
    c.stroke(12, 8, 12, 16.5);
}

pub fn class_type(c: anytype) void {
    c.ring(12, 12, 9.5);
    c.arc(.{ 12.5, 12 }, 4.5, 48, 312);
}

pub fn interface_type(c: anytype) void {
    c.ring(12, 12, 9.5);
    c.stroke(9, 7.5, 15, 7.5);
    c.stroke(12, 7.5, 12, 16.5);
    c.stroke(9, 16.5, 15, 16.5);
}

pub fn basic_block(c: anytype) void {
    c.roundedBox(3, 3.5, 18, 17, 2);
    c.stroke(7.5, 9, 16.5, 9);
    c.stroke(7.5, 14.5, 13, 14.5);
}

pub fn flow_branch(c: anytype) void {
    c.path(&.{ .{ 12, 2 }, .{ 18, 8 }, .{ 12, 14 }, .{ 6, 8 }, .{ 12, 2 } });
    c.path(&.{ .{ 6, 8 }, .{ 3, 8 }, .{ 3, 19 }, .{ 7, 19 } });
    c.path(&.{ .{ 18, 8 }, .{ 21, 8 }, .{ 21, 19 }, .{ 17, 19 } });
}

pub fn return_flow(c: anytype) void {
    c.path(&.{ .{ 21, 5 }, .{ 21, 14 }, .{ 19, 16 }, .{ 3, 16 } });
    c.path(&.{ .{ 8.5, 10.5 }, .{ 3, 16 }, .{ 8.5, 21.5 } });
}

pub fn fold_all(c: anytype) void {
    c.path(&.{ .{ 6, 3 }, .{ 12, 8 }, .{ 18, 3 } });
    c.stroke(4, 12, 20, 12);
    c.path(&.{ .{ 6, 21 }, .{ 12, 16 }, .{ 18, 21 } });
}

pub fn unfold_all(c: anytype) void {
    c.path(&.{ .{ 6, 8 }, .{ 12, 3 }, .{ 18, 8 } });
    c.stroke(4, 12, 20, 12);
    c.path(&.{ .{ 6, 16 }, .{ 12, 21 }, .{ 18, 16 } });
}
