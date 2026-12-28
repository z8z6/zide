//! Data for the hex editor smoke test. Only a copy of this marker is edited.
const text = "Zide preview fixture";
export const preview_label: [text.len]u8 = text.*;

export fn previewSize() usize {
    return preview_label.len;
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern fn previewOffset() u64;

export fn libraryValue() u64 {
    return if (@import("builtin").os.tag == .windows) GetTickCount64() else previewOffset();
}
