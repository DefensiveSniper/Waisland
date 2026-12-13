//! zoom 用的会话内原图缓存。两种来源:
//!   - CLI `screencapture` 路径:原始整幅 PNG(历史行为,zoom 时解码);
//!   - SCK 进程内路径:已解码 RGBA(原生像素、长边 ≤2800)——zoom 直接裁剪,零解码。
//!
//! Arc 包裹:快照克隆/zoom 取用时只拷指针,不拷几十 MB 像素。缓存随所属 turn 的快照被
//! `ScopedSnapshotStore::prune_stale_turns_for` 一并回收。

use std::sync::Arc;

#[derive(Clone)]
pub(crate) enum RawScreenshot {
    Png(Arc<Vec<u8>>),
    Rgba(Arc<image::RgbaImage>),
}

impl RawScreenshot {
    /// CLI 路径:原始整幅 PNG。
    pub(crate) fn png(png: Vec<u8>) -> Self {
        Self::Png(Arc::new(png))
    }

    /// SCK 路径:已解码 RGBA。
    pub(crate) fn rgba(img: image::RgbaImage) -> Self {
        Self::Rgba(Arc::new(img))
    }

    pub(crate) fn pixel_size(&self) -> Option<(u32, u32)> {
        match self {
            Self::Rgba(image) => Some(image.dimensions()),
            Self::Png(bytes) => {
                let dimensions = bytes.get(16..24)?;
                Some((
                    u32::from_be_bytes(dimensions[0..4].try_into().ok()?),
                    u32::from_be_bytes(dimensions[4..8].try_into().ok()?),
                ))
            }
        }
    }
}
