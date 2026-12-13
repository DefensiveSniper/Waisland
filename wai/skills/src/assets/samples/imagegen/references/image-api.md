# Image API quick reference

This file covers the Image API parameter surface for modern **OpenAI GPT Image (`gpt-image-x`)** tiers and the bundled CLI fallback (`scripts/image_gen.py`). Use built-in `generate_image` by default; use CLI mode only when the user explicitly requests CLI/API/batch controls or extended CLI-only formats.

## Model tiers (use newest generation)

Always select the latest generation in the `gpt-image-x` family. Do not downgrade to legacy model generations.

| Tier pattern | Quality | Complexity | Resolutions | Recommended use |
| --- | --- | --- | --- | --- |
| `gpt-image-x-sunburst` | `auto`, `low`, `medium`, `high`, `xhigh`, `max` | `low`, `medium`, `high` | `auto` or flexible 16px-aligned `WIDTHxHEIGHT` up to 4K | Flagship fidelity, complex layouts, dense text, precision multi-turn editing, and final production assets |
| `gpt-image-x-flare` | `auto`, `low`, `medium`, `high` | `low`, `medium`, `high` | `auto` or flexible 16px-aligned `WIDTHxHEIGHT` up to 4K | High-speed drafts, rapid iteration, and everyday high-volume image generation |

## Size constraints (`gpt-image-x`)

Accepts `auto`, standard presets (`1024x1024`, `1536x1024`, `1024x1536`), or any custom `WIDTHxHEIGHT` satisfying:

- Maximum edge length `<= 3840px` (4K ceiling; resolutions above `2560x1440` may be experimental).
- Both width and height are multiples of `16px`.
- Aspect ratio stays within `1:3` to `3:1`.
- Total pixels between `655,360` and `8,294,400`.

Popular sizes:

| Label | Size | Notes |
| --- | --- | --- |
| Square | `1024x1024` | Fast default |
| Landscape | `1536x1024` | Standard 3:2 landscape |
| Portrait | `1024x1536` | Standard 2:3 portrait |
| Widescreen | `1536x864` | 16:9 standard |
| 2K square | `2048x2048` | High-res square |
| 2K widescreen | `2048x1152` | High-res 16:9 |
| 4K landscape | `3840x2160` | 4K widescreen |
| 4K portrait | `2160x3840` | 4K vertical |
| Auto | `auto` | Let the model choose |

## Endpoints

- Generate: `POST /v1/images/generations` (`client.images.generate(...)`)
- Edit: `POST /v1/images/edits` (`client.images.edit(...)`)
- Multi-turn conversational editing: Responses API with image generation tool enabled.

## Core parameters (`gpt-image-x`)

- `model`: newest tier ID (e.g., `gpt-image-x-sunburst` or `gpt-image-x-flare`).
- `prompt`: text prompt (up to 32,000 characters).
- `n`: number of variants (1–10).
- `size`: `auto` or valid `WIDTHxHEIGHT`.
- `quality`: `auto`, `low`, `medium`, `high` (plus `xhigh` / `max` on flagship `sunburst` tier).
- `complexity`: `low`, `medium`, or `high` (default `high`); controls pre-render planning effort independently of pixel `quality`.
- `background`: `auto`, `transparent`, or `opaque`. Native transparency works directly with `png` or `webp` output.
- `output_format`: raster (`png`, `jpeg`, `webp`) or extended formats on newest `gpt-image-x` (`svg`, animated `gif` with `frame_count` / `frame_duration_ms`).
- `output_compression`: `0`–`100` (`jpeg`/`webp` only).
- `moderation`: `auto` (default) or `low`.

## Edit-specific parameters

- `image`: up to 16 input images (order is meaningful; reference each by index in the prompt).
- `mask` / `markup`: optional mask or transparent PNG markup guiding regional changes (must match base image dimensions, under 50 MB).

## Companion family: Google Nano Banana (`gemini-nano-banana-x`)

When the user configures a `gemini-nano-banana-x` model in Settings, built-in `generate_image` routes directly to Google's `v1beta` Interactions API (`generateContent` fallback on third-party gateways) and supports:
- Native RGBA transparency via `response_format.background: "transparent"` (`image/png`).
- Resolutions `1K`, `2K`, `4K`, and **`8K`** across 14 aspect ratios (`1:1`, `1:4`, `1:8`, `2:3`, `3:2`, `3:4`, `4:1`, `4:3`, `4:5`, `5:4`, `8:1`, `9:16`, `16:9`, `21:9`).
- Direct composition-preserving upsampling via `task: "upscale"` (`2K` / `4K` / `8K`; preserves the input aspect ratio — omit `aspect_ratio`).
- Hard mask-based editing via `base_image` + binary `mask` annotations.
- Planning effort via `generation_config.thinking_level` (mapped from explicit `complexity` only; `"low"` maps to `"minimal"`, omit `complexity` for model default) and up to 14 reference images.
