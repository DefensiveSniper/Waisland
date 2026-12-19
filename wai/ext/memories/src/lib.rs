mod extension;
mod prompts;

pub use extension::install;

pub(crate) const MEMORY_TOOL_DEVELOPER_INSTRUCTIONS_SUMMARY_TOKEN_LIMIT: usize = 2_500;

#[cfg(test)]
mod tests;
