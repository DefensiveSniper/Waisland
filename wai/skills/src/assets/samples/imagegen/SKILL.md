---
name: "imagegen"
description: "Generate, edit, segment, or upscale raster images when the task benefits from AI-created bitmap visuals such as photos, illustrations, textures, sprites, mockups, or transparent-background cutouts. Use when WAI should create a brand-new image, transform or cut out an existing image, upscale an asset, or derive visual variants from references. Do not use when the task is better handled by editing existing repo-native SVG/vector/code assets, extending an established icon or logo system, or building the visual directly in HTML/CSS/canvas."
---

# Image Generation Skill

Generates, edits, segments, and upscales images for the current project (for example website assets, game assets, UI mockups, product mockups, transparent icons/cutouts, photorealistic photography, or infographics).

## Top-level modes and model policy

This skill has two top-level modes:

- **Default built-in tool mode (preferred):** built-in `generate_image` tool (or hosted `image_generation` if active in the session). It calls **whichever image model the user configured in Settings (`设置 ▸ 模型 ▸ 按用途选择模型 ▸ 生图模型`)** — supporting modern **Google Nano Banana (`gemini-nano-banana-x`)** and **OpenAI GPT Image (`gpt-image-x`, including fast `flare` and flagship `sunburst` tiers)**. Check the `generate_image` tool description to see the active model. Does not require `OPENAI_API_KEY`.
- **Fallback CLI mode:** `scripts/image_gen.py` CLI (`gpt-image-x` family). Use only when the user explicitly asks for CLI/API/batch JSONL controls or extended CLI-only output formats (`svg` / animated `gif`). Requires `OPENAI_API_KEY`.

Model selection principle:
- **Prefer the newest generation (use new, not legacy).** Always honor the user's currently configured image model in built-in mode; when choosing a model in CLI/API mode, select the latest `gpt-image-x` tier (`gpt-image-x-flare` for speed and rapid iteration, `gpt-image-x-sunburst` for flagship fidelity, dense layouts, and precision edits).

Within CLI fallback, the CLI exposes three subcommands:
- `generate`
- `edit`
- `generate-batch`

## Rules

- Use the built-in `generate_image` tool by default for all image generation, editing, transparent-background cutout, segmentation, mask-guided inpainting, and upscaling requests. When `tool_search` is present and `generate_image` is not yet loaded, call `tool_search` with `"image"` or `"generate_image"` first.
- Supported `generate_image` arguments:
  - `prompt`: detailed description of the image to create or edit (optional only when `task: "upscale"`).
  - `action`: `"generate"` (default) or `"edit"`.
  - `aspect_ratio`: optional `"1:1"`, `"16:9"`, `"9:16"`, `"4:3"`, `"3:4"`, `"3:2"`, `"2:3"`, `"4:5"`, `"5:4"`, `"21:9"`, `"1:4"`, `"4:1"`, `"1:8"`, `"8:1"`. Omit when `task: "upscale"` (upsampling preserves the input image's aspect ratio).
  - `size`: optional resolution — `"1K"`, `"2K"`, `"4K"`, `"8K"` (`gemini-nano-banana-x`), or `"auto"` / 16px-aligned `"WIDTHxHEIGHT"` up to 4K (`gpt-image-x`, e.g., `"1024x1024"`, `"1536x1024"`, `"2048x2048"`, `"3840x2160"`).
  - `background`: optional `"auto"` (default), `"transparent"` (native RGBA PNG), or `"opaque"`.
  - `quality`: optional `"auto"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`.
  - `complexity`: optional `"low"`, `"medium"`, `"high"` (planning/thinking effort only; omit to use the model's default; maps to `complexity` on `gpt-image-x` and `thinking_level` on `gemini-nano-banana-x`).
  - `reference_images`: optional local file paths or data URIs (up to 14 on `gemini-nano-banana-x`; up to 16 on `gpt-image-x`).
  - `mask`: optional binary PNG mask path (or data URI) constraining edits to the masked region while preserving unmasked pixels.
  - `task`: optional `"upscale"` for composition-preserving direct upsampling (`2K` / `4K` / `8K` on `gemini-nano-banana-x`); automatically keeps the input image's aspect ratio (omit `aspect_ratio`).
- **Code Mode (`exec`) output rule:** pass the object returned by `await tools.generate_image(...)` directly to `generatedImage(result)`. Never call `JSON.stringify(result)` or `.slice(...)` on it (the returned `image_url` is a compressed preview for inspection while the full lossless image is saved to disk; pass the saved path in `reference_images` when doing lossless follow-up edits).
- For transparent backgrounds, stickers, icons, or cutouts (including fine edges like hair, fur, foliage, glass, smoke, and translucent materials), call built-in `generate_image` directly with `background: "transparent"`.
- The word `batch` by itself does not mean CLI fallback. If the user asks for many assets without explicitly asking for CLI/API controls, stay on built-in `generate_image` and issue one call per requested asset or variant.
- If no built-in image tool is available after calling `tool_search`, **do not scan `config.toml`, shell rc files, or local proxy configs for API keys**. Tell the user plainly to pick an image model (`gemini-nano-banana-x` or `gpt-image-x`) in **设置 ▸ 模型 ▸ 按用途选择模型 ▸ 生图模型**, or ask whether they want to use the `OPENAI_API_KEY` CLI fallback.
- If the user explicitly asks for CLI mode, use the bundled `scripts/image_gen.py` workflow directly and do not create one-off SDK runners or modify `scripts/image_gen.py`.

## Built-in save-path policy

- WAI saves lossless generated images under `$WAI_HOME/generated_images/...` by default.
- Do not rely on OS temp or invent a destination-path parameter on `generate_image`. When a specific location is needed, generate first and then copy or move the saved output from `$WAI_HOME/generated_images/...`.
- Save-path precedence:
  1. If the user names a destination, copy or move the selected output there.
  2. If the image is meant for the current project, copy or move the final selected image into the workspace before finishing.
  3. If the image is only for preview or brainstorming, render it inline; the underlying file can remain at `$WAI_HOME/generated_images/...`.
- Never leave a project-referenced asset only under `$WAI_HOME/*`.
- Do not overwrite an existing asset unless the user explicitly asked for replacement; otherwise create a sibling versioned filename such as `hero-v2.png` or `item-icon-edited.png`.

Shared prompt guidance lives in `references/prompting.md` and `references/sample-prompts.md`.
Fallback-only docs for explicit CLI mode live in `references/cli.md`, `references/image-api.md`, and `references/wai-network.md`.

## When to use

- Generate a new image (photography, illustration, concept art, product shot, UI mockup, infographic, transparent icon/sticker)
- Generate with multiple reference images for character, product, or style consistency
- Edit an existing image (inpainting, hard-mask regional replacement, lighting/weather shifts, background replacement, object removal, compositing, text localization)
- Segment and extract objects onto native transparent RGBA PNGs (canvas-aligned for re-compositing or centered standalone cutouts)
- Directly upscale existing images (`task: "upscale"`) while preserving composition
- Generate pixel-aligned perception maps (instance segmentation, metric depth, 3D surface normals) on `gemini-nano-banana-x` with `complexity: "high"`

## When not to use

- Extending or matching an existing SVG/vector icon set, logo system, or illustration library inside the repo
- Creating simple diagrams, wireframes, or UI chrome better built directly in repo-native SVG, HTML/CSS, or canvas
- Making a small local edit to an editable vector/code asset that already exists in the repo

## Decision tree

Think about two separate questions:
1. **Intent:** new `generate`, targeted `edit` / `segment`, or direct `upscale`?
2. **Execution strategy:** single asset or repeated calls for distinct assets/variants?

Intent rules:
- Modifying, cutting out, or masking an existing image while preserving invariants → `action: "edit"` (add `background: "transparent"` for cutouts, `mask` for strict regional edits).
- Increasing resolution without altering composition → `task: "upscale"` with target `size` (`"2K"`, `"4K"`, or `"8K"`); omit `aspect_ratio` because upsampling preserves the input image's aspect ratio.
- Heavy `8K` deliverables → prefer drafting and finalizing composition at `2K`/`4K` first, then running `task: "upscale"` with `size: "8K"` (faster and more reliable than direct `8K` with high thinking).
- Using images only as style, character, product, or layout references for a new scene → `action: "generate"` with `reference_images`.
- No input images → `action: "generate"`.

Built-in edit & precision semantics:
- `generate_image` (`action: "edit"`) accepts both local paths in `reference_images` and images already visible in conversation history (attached images, `view_image` outputs, or prior generated images). For lossless follow-up edits, pass the saved path from `$WAI_HOME/generated_images/...` in `reference_images`.
- Specify exact brand colors using hex codes (`#RRGGBB`) and name exact fonts when typography precision matters.
- For object segmentation (`action: "edit"` + `background: "transparent"`), explicitly state whether the cutout should stay at its **exact original canvas coordinates and scale** (for re-compositing) or be a **centered standalone asset** (for icons/stickers/catalogs).
- For hard-mask edits (`mask`), supply a matching-size binary PNG mask where white pixels mark the editable region and black pixels remain untouched.
- For complex layouts, dense text, or fine segmentation, set `complexity: "high"` (and `quality: "high"` or `"xhigh"` when fine pixel detail matters).

## Workflow

1. Choose mode: built-in `generate_image` by default; CLI only when explicitly requested by the user.
2. Decide intent (`generate`, `edit`, or `upscale`) and whether outputs are preview-only or workspace-bound.
3. Collect inputs up front: prompt(s), verbatim text, hex colors/fonts, invariants/avoid list, `background`, `aspect_ratio`, `size`, `quality`, `complexity`, and any `reference_images` / `mask`.
4. Label every input image explicitly by role (`Image 1: edit target`, `Image 2: style reference`).
5. Apply the specificity policy: normalize detailed prompts cleanly; add only tasteful, material detail to generic prompts.
6. Call `generate_image` (in Code Mode `exec`, pass the returned object directly to `generatedImage(result)`).
7. Inspect the preview for subject accuracy, edges/alpha cleanliness, text verbatim accuracy, and invariants.
8. Iterate with single targeted edits rather than rewriting everything.
9. Copy or move workspace-bound deliverables out of `$WAI_HOME/generated_images/...` into the project and report final saved paths and prompts.

## Native transparent images

Modern `gemini-nano-banana-x` and `gpt-image-x` models support native RGBA alpha transparency directly in `generate_image`.

- Set `background: "transparent"` on `generate_image` for both new transparent assets (`action: "generate"`) and object cutouts (`action: "edit"`).
- Specify crisp silhouette edges, zero unintended white halo/outline, and whether soft contact shadows should be omitted or preserved.
- Fine edges — hair, fur, foliage, glass, smoke, translucent materials, reflections — work directly with native transparency.

## Prompt augmentation

Reformat user prompts into a structured, production-oriented spec. Make the goal clearer and more actionable without inventing unrequested elements.

### Specificity policy

- **Detailed prompt:** preserve specificity; normalize and structure only.
- **Generic prompt:** add tasteful framing, lighting, composition, or practical layout cues only when they materially improve quality.
- **Never invent** unrequested characters, brand names, slogans, palettes, or narrative beats.

### Use-case taxonomy (exact slugs)

Generate:
- `photorealistic-natural` — candid/editorial scenes with real texture and natural lighting.
- `product-mockup` — product/packaging shots, catalog imagery, transparent cutouts.
- `ui-mockup` — app/web interface mockups and wireframes; state target fidelity.
- `infographic-diagram` — structured diagrams/infographics with clear labels and hierarchy.
- `scientific-educational` — classroom explainers and technical diagrams with accuracy constraints.
- `ads-marketing` — campaign creatives with brand positioning, audience, and verbatim tagline.
- `productivity-visual` — slides, charts, workflows, data-heavy business visuals.
- `logo-brand` — logos/marks/icons with clean silhouettes and exact hex palettes.
- `illustration-story` — comics, narrative scenes, editorial artwork.
- `stylized-concept` — 3D, clay, cel-shaded, or style-driven concept art.
- `historical-scene` — period-accurate scenes and environments.

Edit:
- `text-localization` — translate/replace in-image text while preserving layout and typography.
- `identity-preserve` — lock face/body/pose/product identity while changing environment or wardrobe.
- `precise-object-edit` — add/remove/replace specific elements (optionally constrained with `mask`).
- `lighting-weather` — change lighting, time of day, or atmosphere only.
- `background-extraction` — isolate subject onto native transparent RGBA background (`background: "transparent"`).
- `style-transfer` — apply reference style while preserving subject or changing scene.
- `compositing` — multi-image merge with matched lighting, perspective, and scale.
- `sketch-to-render` — transform line art/sketch into finished render while preserving layout.
- `upscale` — direct composition-preserving upsampling (`task: "upscale"`).

### Shared prompt schema

```text
Use case: <taxonomy slug>
Asset type: <where the asset will be used>
Primary request: <user's main prompt>
Input images: <Image 1: role; Image 2: role> (optional)
Scene/backdrop: <environment or transparent background note>
Subject: <main subject>
Style/medium: <photo/illustration/3D/etc>
Composition/framing: <wide/close/top-down; placement>
Lighting/mood: <lighting + mood>
Color palette: <palette notes and exact #RRGGBB hex codes if specified>
Materials/textures: <surface details>
Text (verbatim): "<exact text>" (and font name if specified)
Constraints: <must keep/must avoid>
Avoid: <negative constraints>
```

## Prompting best practices

- Structure prompts as scene/backdrop -> subject -> details -> constraints.
- Quote exact text verbatim and specify typography, placement, and font name when needed.
- Specify exact colors using `#RRGGBB` hex codes for brand consistency.
- For tricky spellings, spell words letter-by-letter and require verbatim rendering.
- For multi-image inputs, reference images by index and explicitly assign each role.
- For edits, repeat invariants (`change only X; keep Y unchanged`) every iteration.
- Use `quality: "low"` for rapid drafts/thumbnails and `quality: "medium"` / `"high"` / `"xhigh"` with `complexity: "high"` for final production assets, dense text, or complex layouts.

## Fallback CLI mode only

Read `references/cli.md`, `references/image-api.md`, and `references/wai-network.md` only when the user explicitly requests CLI/API mode.

- Requires `OPENAI_API_KEY` (never ask for it when using built-in `generate_image`).
- Prefer `uv` (`uv pip install openai pillow`) if dependencies are missing.
- Always select the newest `gpt-image-x` tier (`gpt-image-x-flare` for fast iteration, `gpt-image-x-sunburst` for flagship fidelity and complex edits); never downgrade to legacy generations.
- Temp files go in `tmp/imagegen/` (delete when done); final CLI artifacts go in `output/imagegen/`.

## Reference map

- `references/prompting.md`: shared prompting principles, transparency, masking, and iteration patterns.
- `references/sample-prompts.md`: copy/paste prompt recipes across use cases.
- `references/cli.md`: fallback-only CLI usage via `scripts/image_gen.py`.
- `references/image-api.md`: fallback-only API parameter reference for modern `gpt-image-x` tiers.
- `references/wai-network.md`: fallback-only network/sandbox notes for CLI mode.
