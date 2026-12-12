//! Glyph emboldening: grows a filled outline outward by a fixed device-space distance, the
//! way FreeType's `FT_Outline_EmboldenXY` does (every on-curve and control point moves along
//! the bisector of its two edge normals).

use kurbo::{Affine, BezPath, PathEl, Point, Vec2};

/// Emboldening of solid-filled outline glyphs. A glyph of `ppem` device pixels per em grows
/// outward by `per_ppem × ppem` device pixels, clamped to `min..=max`. The default is off.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Embolden {
    /// Outward offset per device pixel of em size.
    pub per_ppem: f32,
    /// Smallest offset, in device pixels.
    pub min: f32,
    /// Largest offset, in device pixels.
    pub max: f32,
}

impl Embolden {
    /// The outward offset in device pixels for a glyph drawn with `transform` (glyph space,
    /// 1000 units per em, to device space); 0 when off.
    pub(crate) fn strength(&self, transform: Affine) -> f32 {
        if self.per_ppem <= 0.0 && self.max <= 0.0 {
            return 0.0;
        }
        let [a, b, c, d, _, _] = transform.as_coeffs();
        let ppem = (a * d - b * c).abs().sqrt() * 1000.0;
        let s = (f64::from(self.per_ppem) * ppem)
            .max(f64::from(self.min))
            .min(f64::from(self.max)) as f32;
        if s.is_finite() && s > 0.0 { s } else { 0.0 }
    }
}

/// `path` (device space, filled with the nonzero rule) grown outward by `strength` pixels.
pub(crate) fn embolden(path: &BezPath, strength: f64) -> BezPath {
    let elements = path.elements();
    let mut points: Vec<Point> = Vec::with_capacity(elements.len() * 3);
    // (first point index, end) of each contour in `points`.
    let mut contours: Vec<(usize, usize)> = Vec::new();
    for el in elements {
        if let PathEl::MoveTo(_) = el {
            if let Some(last) = contours.last_mut() {
                last.1 = points.len();
            }
            contours.push((points.len(), points.len()));
        }
        match *el {
            PathEl::MoveTo(p) | PathEl::LineTo(p) => points.push(p),
            PathEl::QuadTo(p1, p2) => points.extend([p1, p2]),
            PathEl::CurveTo(p1, p2, p3) => points.extend([p1, p2, p3]),
            PathEl::ClosePath => {}
        }
    }
    if let Some(last) = contours.last_mut() {
        last.1 = points.len();
    }

    // Outer contours and holes wind in opposite directions; the total area's sign says which
    // side of the travel direction is outside.
    let area: f64 = contours
        .iter()
        .map(|&(start, end)| {
            let ring = &points[start..end];
            (0..ring.len())
                .map(|i| {
                    let (p, q) = (ring[i], ring[(i + 1) % ring.len()]);
                    p.x * q.y - q.x * p.y
                })
                .sum::<f64>()
        })
        .sum();
    if area == 0.0 || !area.is_finite() {
        return path.clone();
    }
    let side = area.signum();

    let mut shifted = points.clone();
    for &(start, end) in &contours {
        let ring = &points[start..end];
        let n = ring.len();
        for i in 0..n {
            let Some((prev, next)) = distinct_neighbours(ring, i) else {
                continue;
            };
            let (din, dout) = (ring[i] - ring[prev], ring[next] - ring[i]);
            let (lin, lout) = (din.hypot(), dout.hypot());
            let (vin, vout) = (din / lin, dout / lout);
            let d = 1.0 + vin.dot(vout);
            // Hairpin turns (over ~160°) stay put, as in FreeType.
            if d <= 0.0625 {
                continue;
            }
            let bisector = Vec2::new(vin.y + vout.y, -(vin.x + vout.x)) * side;
            // Keep a reflex corner from moving past its shorter edge.
            let q = (vout.x * vin.y - vout.y * vin.x) * side;
            let l = lin.min(lout);
            let shift = if strength * q <= l * d { bisector * (strength / d) } else { bisector * (l / q) };
            shifted[start + i] = ring[i] + shift;
        }
    }

    let mut next = shifted.into_iter();
    let mut take = || next.next().unwrap_or_default();
    let mut out = BezPath::new();
    for el in elements {
        match *el {
            PathEl::MoveTo(_) => out.move_to(take()),
            PathEl::LineTo(_) => out.line_to(take()),
            PathEl::QuadTo(..) => out.quad_to(take(), take()),
            PathEl::CurveTo(..) => out.curve_to(take(), take(), take()),
            PathEl::ClosePath => out.close_path(),
        }
    }
    out
}

/// The nearest points before and after `i` (cyclically) that differ from it.
fn distinct_neighbours(ring: &[Point], i: usize) -> Option<(usize, usize)> {
    let n = ring.len();
    let p = ring[i];
    let prev = (1..n).map(|k| (i + n - k) % n).find(|&j| ring[j] != p)?;
    let next = (1..n).map(|k| (i + k) % n).find(|&j| ring[j] != p)?;
    Some((prev, next))
}

#[cfg(test)]
mod tests {
    use super::*;
    use kurbo::Shape;

    fn square(clockwise: bool) -> BezPath {
        let mut p = BezPath::new();
        p.move_to((0.0, 0.0));
        if clockwise {
            p.line_to((0.0, 10.0));
            p.line_to((10.0, 10.0));
            p.line_to((10.0, 0.0));
        } else {
            p.line_to((10.0, 0.0));
            p.line_to((10.0, 10.0));
            p.line_to((0.0, 10.0));
        }
        p.close_path();
        p
    }

    #[test]
    fn squares_grow_outward_whatever_their_winding() {
        for clockwise in [false, true] {
            let grown = embolden(&square(clockwise), 0.5);
            let bbox = grown.bounding_box();
            assert!((bbox.x0 + 0.5).abs() < 1e-9 && (bbox.x1 - 10.5).abs() < 1e-9, "{bbox:?}");
            assert!((bbox.y0 + 0.5).abs() < 1e-9 && (bbox.y1 - 10.5).abs() < 1e-9, "{bbox:?}");
        }
    }

    #[test]
    fn holes_shrink() {
        let mut ring = square(false);
        // A hole winds the other way.
        ring.move_to((3.0, 3.0));
        ring.line_to((3.0, 7.0));
        ring.line_to((7.0, 7.0));
        ring.line_to((7.0, 3.0));
        ring.close_path();
        let grown = embolden(&ring, 0.5);
        let hole: Vec<Point> = grown.elements()[5..9]
            .iter()
            .filter_map(|el| el.end_point())
            .collect();
        assert_eq!(hole, vec![Point::new(3.5, 3.5), Point::new(3.5, 6.5), Point::new(6.5, 6.5), Point::new(6.5, 3.5)]);
    }

    #[test]
    fn strength_follows_ppem_within_its_bounds() {
        let e = Embolden { per_ppem: 0.01, min: 0.1, max: 0.5 };
        assert_eq!(Embolden::default().strength(Affine::scale(0.02)), 0.0);
        assert!((e.strength(Affine::scale(0.02)) - 0.2).abs() < 1e-6);
        assert!((e.strength(Affine::scale(0.001)) - 0.1).abs() < 1e-6);
        assert!((e.strength(Affine::scale(1.0)) - 0.5).abs() < 1e-6);
    }
}
