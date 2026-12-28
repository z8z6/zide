//! Soft strip light reflected by node headers and the shorter, curved faces
//! of controls. Heights are logical pixels, distances are framebuffer pixels.
fn sq(x: f32) f32 {
    return x * x;
}

pub fn reflection(u: f32, height_fraction: f32) f32 {
    return @exp2(-sq((u + 0.13 * height_fraction - 0.35) * 3.1));
}

pub fn gloss(y: f32) f32 {
    return @exp2(-@max(0, y - 1.7) * 0.36);
}

/// Highlight just inside a rounded silhouette, including its corners.
pub fn ridge(distance: f32, width: f32) f32 {
    return @exp2(-sq((distance + 1.84 * width) / (0.64 * width)));
}
