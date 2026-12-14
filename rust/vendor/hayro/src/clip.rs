use crate::{CoverClip, Renderer, convert_fill_rule};
use hayro_interpret::{ClipPath, FillRule};
use kurbo::{Affine, BezPath, Rect};

impl Renderer<'_> {
    pub(super) fn push_clip_path_inner(&mut self, clip_path: &BezPath, fill: FillRule) {
        let old_transform = *self.ctx.transform();

        self.ctx.set_fill_rule(convert_fill_rule(fill));
        self.ctx.set_transform(Affine::IDENTITY);
        self.ctx.push_clip_path(clip_path);

        self.ctx.set_transform(old_transform);
    }

    pub(super) fn push_clip_path(&mut self, clip_path: &ClipPath) {
        if let Some(coverage) = self.coverage.as_mut() {
            let fill = convert_fill_rule(clip_path.fill);
            coverage.clips.push(CoverClip::Path(clip_path.path.clone(), fill));
        }
        self.push_clip_path_inner(&clip_path.path, clip_path.fill);
    }

    pub(super) fn push_clip_rect(&mut self, rect: &Rect) {
        if let Some(coverage) = self.coverage.as_mut() {
            coverage.clips.push(CoverClip::Rect(*rect, Affine::IDENTITY));
        }
        self.ctx.set_fill_rule(convert_fill_rule(FillRule::NonZero));
        self.ctx.set_transform(Affine::IDENTITY);
        self.ctx.push_clip_rect(rect);
    }

    pub(super) fn pop_clip(&mut self) {
        if let Some(coverage) = self.coverage.as_mut() {
            coverage.clips.pop();
        }
        self.ctx.pop_clip();
    }
}
