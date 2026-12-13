mod backend;
mod extension;
mod gemini;
mod tool;

pub use extension::install;

pub(crate) const IMAGE_GEN_NAMESPACE: &str = "image_gen";
pub(crate) const IMAGEGEN_TOOL_NAME: &str = "imagegen";
pub(crate) const CONFIGURED_TOOL_NAME: &str = "generate_image";

pub(crate) const ENV_MODEL: &str = "WAI_IMAGE_GEN_MODEL";
pub(crate) const ENV_BASE_URL: &str = "WAI_IMAGE_GEN_BASE_URL";
pub(crate) const ENV_API_KEY: &str = "WAI_IMAGE_GEN_API_KEY";
