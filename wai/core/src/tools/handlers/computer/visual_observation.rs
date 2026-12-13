use serde::Serialize;

use super::element_snapshot::Frame;
use super::screenshot_cache::RawScreenshot;

const FRAME_EPSILON: f64 = 0.5;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct VisualBinding {
    pub(crate) window_id: u32,
    pub(crate) frame: Frame,
    pub(crate) image_size: (u32, u32),
}

impl VisualBinding {
    pub(crate) fn new(
        window_id: Option<u32>,
        frame: Option<Frame>,
        image_size: Option<(u32, u32)>,
    ) -> Option<Self> {
        let binding = Self {
            window_id: window_id?,
            frame: frame?,
            image_size: image_size?,
        };
        binding.has_valid_scale().then_some(binding)
    }

    pub(crate) fn matches_live(&self, window_id: u32, frame: Frame) -> bool {
        self.window_id == window_id && frame_close(self.frame, frame) && self.has_valid_scale()
    }

    fn comparable_with(&self, other: &Self) -> bool {
        self.window_id == other.window_id
            && frame_close(self.frame, other.frame)
            && self.image_size == other.image_size
            && self.has_valid_scale()
            && other.has_valid_scale()
    }

    fn has_valid_scale(&self) -> bool {
        let (x, y, width, height) = self.frame;
        let (image_width, image_height) = self.image_size;
        x.is_finite()
            && y.is_finite()
            && width.is_finite()
            && height.is_finite()
            && width > 0.0
            && height > 0.0
            && image_width > 0
            && image_height > 0
            && (width / f64::from(image_width)).is_finite()
            && (height / f64::from(image_height)).is_finite()
    }
}

#[derive(Clone, Debug)]
pub(crate) struct VisualTargetState {
    binding: Option<VisualBinding>,
    valid: bool,
}

impl VisualTargetState {
    pub(crate) fn observed(binding: Option<VisualBinding>) -> Self {
        Self {
            binding,
            valid: true,
        }
    }

    pub(crate) fn invalidate(&mut self) {
        self.valid = false;
    }

    pub(crate) fn binding(&self) -> Option<VisualBinding> {
        self.binding
    }

    pub(crate) fn validate(&self, live: Option<(u32, Frame)>) -> Result<(), &'static str> {
        if !self.valid {
            return Err("the visual observation is stale — call get_app_state again");
        }
        let Some(binding) = self.binding else {
            return Err("the last get_app_state has no window-bound screenshot");
        };
        let Some((window_id, frame)) = live else {
            return Err("the observed window is no longer available — call get_app_state again");
        };
        if !binding.matches_live(window_id, frame) {
            return Err("the observed window geometry changed — call get_app_state again");
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum VisualEvidence {
    Changed,
    Unchanged,
    Unobserved,
}

impl VisualEvidence {
    pub(crate) fn compare(
        previous: Option<(VisualBinding, &RawScreenshot)>,
        current: Option<(VisualBinding, &RawScreenshot)>,
    ) -> Self {
        let (Some((previous_binding, previous_image)), Some((current_binding, current_image))) =
            (previous, current)
        else {
            return Self::Unobserved;
        };
        if !previous_binding.comparable_with(&current_binding) {
            return Self::Unobserved;
        }
        match same_pixels(previous_image, current_image) {
            Some(true) => Self::Unchanged,
            Some(false) => Self::Changed,
            None => Self::Unobserved,
        }
    }

    pub(crate) fn json_block(self) -> String {
        let json = serde_json::to_string(&serde_json::json!({
            "status": self,
            "scope": "since_previous_get_app_state",
            "meaning": "visual evidence only; it does not prove task success or attribute change to a specific action"
        }))
        .unwrap_or_else(|_| "{\"status\":\"unobserved\"}".to_string());
        format!("<visual_evidence>{json}</visual_evidence>")
    }
}

fn frame_close(a: Frame, b: Frame) -> bool {
    [a.0 - b.0, a.1 - b.1, a.2 - b.2, a.3 - b.3]
        .into_iter()
        .all(|delta| delta.abs() <= FRAME_EPSILON)
}

fn same_pixels(a: &RawScreenshot, b: &RawScreenshot) -> Option<bool> {
    match (a, b) {
        (RawScreenshot::Rgba(a), RawScreenshot::Rgba(b)) => {
            Some(a.dimensions() == b.dimensions() && a.as_raw().as_slice() == b.as_raw().as_slice())
        }
        _ => {
            let a = decode(a)?;
            let b = decode(b)?;
            Some(a.dimensions() == b.dimensions() && a.as_raw() == b.as_raw())
        }
    }
}

fn decode(raw: &RawScreenshot) -> Option<image::RgbaImage> {
    match raw {
        RawScreenshot::Png(bytes) => image::load_from_memory(bytes)
            .ok()
            .map(|image| image.to_rgba8()),
        RawScreenshot::Rgba(image) => Some((**image).clone()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn binding(window_id: u32, frame: Frame, image_size: (u32, u32)) -> VisualBinding {
        VisualBinding::new(Some(window_id), Some(frame), Some(image_size)).unwrap()
    }

    fn image(color: [u8; 4]) -> RawScreenshot {
        RawScreenshot::rgba(image::RgbaImage::from_pixel(2, 2, image::Rgba(color)))
    }

    #[test]
    fn stale_visual_target_is_rejected() {
        let observed = binding(7, (10.0, 20.0, 100.0, 50.0), (200, 100));
        let mut state = VisualTargetState::observed(Some(observed));
        state.invalidate();
        assert!(
            state
                .validate(Some((7, observed.frame)))
                .unwrap_err()
                .contains("stale")
        );
    }

    #[test]
    fn changed_window_geometry_is_rejected() {
        let observed = binding(7, (10.0, 20.0, 100.0, 50.0), (200, 100));
        let state = VisualTargetState::observed(Some(observed));
        assert!(
            state
                .validate(Some((7, (10.0, 20.0, 120.0, 50.0))))
                .unwrap_err()
                .contains("geometry changed")
        );
        assert!(
            state
                .validate(Some((8, observed.frame)))
                .unwrap_err()
                .contains("geometry changed")
        );
    }

    #[test]
    fn visual_evidence_distinguishes_same_changed_and_uncomparable_frames() {
        let a = image([1, 2, 3, 255]);
        let same = image([1, 2, 3, 255]);
        let changed = image([4, 5, 6, 255]);
        let observed = binding(7, (0.0, 0.0, 2.0, 2.0), (2, 2));
        assert_eq!(
            VisualEvidence::compare(Some((observed, &a)), Some((observed, &same))),
            VisualEvidence::Unchanged
        );
        assert_eq!(
            VisualEvidence::compare(Some((observed, &a)), Some((observed, &changed))),
            VisualEvidence::Changed
        );
        let moved = binding(7, (1.0, 0.0, 2.0, 2.0), (2, 2));
        assert_eq!(
            VisualEvidence::compare(Some((observed, &a)), Some((moved, &same))),
            VisualEvidence::Unobserved
        );
        assert_eq!(
            VisualEvidence::compare(Some((observed, &a)), None),
            VisualEvidence::Unobserved
        );
    }
}
