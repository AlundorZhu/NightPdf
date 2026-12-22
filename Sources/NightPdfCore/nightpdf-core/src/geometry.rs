//! The plain types the core shares with Swift, where they are `CGPoint`, `CGSize`, `CGRect`,
//! `CGAffineTransform`, `NSRange` and `Int` (uniffi.toml).

pub use hayro::kurbo::{Affine, Point, Rect, Size};

uniffi::custom_type!(usize, u64, { remote, lower: |n| n as u64, try_lift: |n| Ok(n as usize) });
uniffi::custom_type!(isize, i64, { remote, lower: |n| n as i64, try_lift: |n| Ok(n as isize) });
uniffi::custom_type!(Point, Vec<f64>, { remote, lower: |p| vec![p.x, p.y], try_lift: |v| Ok(Point::new(v[0], v[1])) });
uniffi::custom_type!(Size, Vec<f64>, { remote, lower: |s| vec![s.width, s.height], try_lift: |v| Ok(Size::new(v[0], v[1])) });
uniffi::custom_type!(Rect, Vec<f64>, {
    remote,
    lower: |r| vec![r.x0, r.y0, r.x1, r.y1],
    try_lift: |v| Ok(Rect::new(v[0], v[1], v[2], v[3])),
});
uniffi::custom_type!(Affine, Vec<f64>, {
    remote,
    lower: |t| t.as_coeffs().to_vec(),
    try_lift: |v| Ok(Affine::new([v[0], v[1], v[2], v[3], v[4], v[5]])),
});
uniffi::custom_type!(TextRange, Vec<usize>, {
    lower: |r| vec![r.start, r.end],
    try_lift: |v| Ok(TextRange { start: v[0], end: v[1] }),
});

/// A UTF-16 range, `start..end`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextRange {
    pub start: usize,
    pub end: usize,
}

/// Four corners in user space: bottom left, bottom right, top right, top left along the text
/// or link direction (rotated text gives a rotated quad).
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct Quad {
    pub p0: Point,
    pub p1: Point,
    pub p2: Point,
    pub p3: Point,
}

#[uniffi::export]
impl Quad {
    pub fn bounds(&self) -> Rect {
        Rect::from_points(self.p0, self.p1).union_pt(self.p2).union_pt(self.p3)
    }

    /// Whether the point is on the same side of all four edges (on an edge counts).
    pub fn contains(&self, point: Point) -> bool {
        let corners = self.corners();
        let sides = [0, 1, 2, 3].map(|i| (corners[(i + 1) % 4] - corners[i]).cross(point - corners[i]));
        sides.iter().any(|&side| side > 0.0) != sides.iter().any(|&side| side < 0.0)
    }

    /// Whether the corners are those of `bounds()`: text along or across the page.
    pub fn is_upright(&self) -> bool {
        let b = self.bounds();
        let on = |v: f64, low: f64, high: f64| (v - low).abs() < 0.01 || (v - high).abs() < 0.01;
        self.corners().iter().all(|p| on(p.x, b.x0, b.x1) && on(p.y, b.y0, b.y1))
    }

    /// Whether the text runs up or down rather than across.
    pub fn is_vertical(&self) -> bool {
        let baseline = self.p1 - self.p0;
        baseline.y.abs() > baseline.x.abs()
    }
}

impl Quad {
    pub fn corners(&self) -> [Point; 4] {
        [self.p0, self.p1, self.p2, self.p3]
    }
}

/// A page's crop box (intersected with its media box), `/Rotate` in degrees (0, 90, 180, 270),
/// size as shown in points, and the transform from user space to display space (origin at the
/// top left of the crop box, y down, rotation applied), as hayro renders the page.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct PageBox {
    pub crop: Rect,
    pub rotation: u16,
    pub size: Size,
    pub to_display: Affine,
}

#[uniffi::export]
impl PageBox {
    /// A user-space quad in display space.
    pub fn shown(&self, quad: Quad) -> Quad {
        let [p0, p1, p2, p3] = quad.corners().map(|p| self.to_display * p);
        Quad { p0, p1, p2, p3 }
    }
}
