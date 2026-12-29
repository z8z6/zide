pub const Size = struct {
    width: u32,
    height: u32,
};

pub const Point = struct {
    x: i32,
    y: i32,
};

pub const Modifiers = struct {
    shift: bool,
    control: bool,
    alt: bool,
};

pub const KeyEvent = struct {
    virtual_key: u16,
    scan_code: u8,
    extended: bool,
    action: enum { press, repeat, release },
    repeat_count: u16,
    modifiers: Modifiers,
};

pub const TextInput = struct {
    codepoint: u21,
    repeat_count: u16,
};

pub const MouseButton = enum { left, right, middle, x1, x2 };

pub const MouseState = struct {
    // Client-area coordinates in pixels. They can be negative.
    position: Point,
    buttons: struct {
        left: bool,
        right: bool,
        middle: bool,
        x1: bool,
        x2: bool,
    },
    modifiers: Modifiers,
};

pub const Event = union(enum) {
    redraw: Size,
    resized: Size,
    close_requested,
    focus_lost,
    focus_gained,
    pointer_left,
    capture_lost,
    timer: usize,
    key: KeyEvent,
    text_input: TextInput,
    ime_begin,
    /// UTF-8, borrowed during the synchronous handler. One undoable edit.
    ime_commit: []const u8,
    mouse_move: MouseState,
    mouse_button: struct {
        mouse: MouseState,
        button: MouseButton,
        pressed: bool,
    },
    mouse_wheel: struct {
        mouse: MouseState,
        axis: enum { vertical, horizontal },
        // Win32 wheel units, in which 120 is one detent.
        delta: i16,
    },
};

pub const Action = enum { keep_open, close };
