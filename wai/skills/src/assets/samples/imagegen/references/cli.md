# CLI reference (`scripts/image_gen.py`)

This file is for explicit CLI fallback mode only. Read it only when the user explicitly requests `scripts/image_gen.py` or CLI/JSONL batch controls.

`generate-batch` is a CLI subcommand in this mode, not a top-level mode of the skill. The word `batch` in a user request is not CLI opt-in by itself.

## What this CLI does

- `generate`: generate a new image from a prompt
- `edit`: edit one or more existing images
- `generate-batch`: run many generation jobs concurrently from a JSONL file

Real API calls require network access + `OPENAI_API_KEY`. `--dry-run` does not.

## Quick start

```bash
export WAI_HOME="${WAI_HOME:-$HOME/.wai}"
export IMAGE_GEN="$WAI_HOME/evolve/skills/.system/imagegen/scripts/image_gen.py"
```

Dry-run (prints payload and output paths without API calls):

```bash
python "$IMAGE_GEN" generate \
  --model <latest-gpt-image-x-tier> \
  --prompt "Test" \
  --out output/imagegen/test.png \
  --dry-run
```

Generate (replace `<latest-gpt-image-x-tier>` with the newest `gpt-image-x-flare` or `gpt-image-x-sunburst` model available on the user's endpoint):

```bash
python "$IMAGE_GEN" generate \
  --model <latest-gpt-image-x-tier> \
  --prompt "A cozy alpine cabin at dawn" \
  --size 1024x1024 \
  --out output/imagegen/alpine-cabin.png
```

Transparent RGBA asset:

```bash
python "$IMAGE_GEN" generate \
  --model <latest-gpt-image-x-tier> \
  --prompt "A clean product icon on a transparent background, crisp edges, no white halo" \
  --background transparent \
  --output-format png \
  --out output/imagegen/product-icon.png
```

Edit with optional mask:

```bash
python "$IMAGE_GEN" edit \
  --model <latest-gpt-image-x-tier> \
  --image input.png \
  --mask mask.png \
  --prompt "Replace only the masked region with a matte terracotta mug; keep everything else unchanged" \
  --quality high \
  --out output/imagegen/mug-edit.png
```

## Guardrails

- Use the bundled CLI directly (`python "$IMAGE_GEN" ...`); do not create one-off SDK runners unless explicitly requested.
- Never modify `scripts/image_gen.py`.
- Always pass the newest `gpt-image-x` tier (`gpt-image-x-flare` for fast drafts, `gpt-image-x-sunburst` for flagship fidelity and complex edits); never downgrade to legacy generations.

## Model tier & size guidance (`gpt-image-x`)

- **Speed / drafts:** `gpt-image-x-flare` with `--quality low` and `--size 1024x1024`.
- **Final production / dense text / precision edits:** `gpt-image-x-sunburst` with `--quality high` (or `xhigh` / `max`).
- **4K outputs:** `--size 3840x2160` (landscape) or `--size 2160x3840` (portrait).
- **Size constraints:** max edge `<= 3840px`, both edges multiples of `16px`, aspect ratio `1:3..3:1`, total pixels `655,360..8,294,400`.
- **Native transparency:** `--background transparent --output-format png` (or `webp`).

## Mask & multi-image edit notes

- Pass repeated `--image` flags for multi-image edits (up to 16 images); order is meaningful, so reference each image by index and role in the prompt.
- Image and `--mask` must match dimensions and stay under 50 MB each; use a PNG mask.
- Repeat explicit invariants (`change only X; keep Y unchanged`) in edit prompts.

## Batch generation (JSONL)

```bash
mkdir -p tmp/imagegen output/imagegen/batch
cat > tmp/imagegen/prompts.jsonl << 'EOF'
{"prompt":"Cavernous hangar interior with a compact shuttle parked near the center","use_case":"stylized-concept","composition":"wide-angle, low-angle","lighting":"volumetric light rays through drifting fog","constraints":"no logos or trademarks; no watermark","size":"1536x1024"}
{"prompt":"Gray wolf in profile in a snowy forest","use_case":"photorealistic-natural","composition":"eye-level","constraints":"no logos or trademarks; no watermark","size":"1024x1024"}
EOF

python "$IMAGE_GEN" generate-batch \
  --model <latest-gpt-image-x-tier> \
  --input tmp/imagegen/prompts.jsonl \
  --out-dir output/imagegen/batch \
  --concurrency 5

rm -f tmp/imagegen/prompts.jsonl
```

Notes:
- `generate-batch` requires `--out-dir`; per-job JSONL lines can override `size`, `quality`, `background`, `output_format`, `output_compression`, `moderation`, `n`, `model`, `out`, and prompt-augmentation fields.
- `--n` generates variants for one prompt; `generate-batch` is for distinct prompts.
- Delete temporary files under `tmp/imagegen/` once finished; keep deliverables in `output/imagegen/`.

## See also

- Parameter reference: `references/image-api.md`
- Prompt examples: `references/sample-prompts.md`
- Network/sandbox notes: `references/wai-network.md`
