# Stage 0 Playbook: Tiered Literature Funnel & Map-Reduce Reading

## Subagent Brief & Board Sync Contract (All Stage 0 Roles)
- **Required Opening Line**: Every `spawn_agent` task brief MUST start with:
  `Act strictly as an autonomous scientific research specialist (<ROLE>) for run <RUN_DIR>; ignore any unrelated personal assistant memories (such as email, calendar, or daily routines).`
- **Mandatory Pre-Spawn & Completion Board Sync**: Coordinator MUST call `python3 <TOOLS>/research/research_board.py upsert-worker --run-dir <RUN_DIR> --id <ID> --role <ROLE> --stage stage_0 --target "<TARGET>" --state working` **BEFORE** every `spawn_agent` call, and immediately update the worker to `--state done` (or `--state failed`) as soon as it finishes.
- **No Empty Wait Loops**: After dispatching subagents, call `wait_agent` or end the turn cleanly to be woken on completion; never emit repeated waiting commentary messages.

## Role 1: LiteratureScout (Metadata Screening Only)
**Input boundary**: Vertical research direction and metadata API results ONLY. Never read full PDFs.

Steps:
1. Register worker on board:
   `python3 <TOOLS>/research/research_board.py upsert-worker --run-dir <RUN_DIR> --id scout --role LiteratureScout --stage stage_0 --target "文献检索与初筛" --state working`
2. Run tiered search (covers OpenAlex, arXiv, Semantic Scholar + automatic L0 Wiki hit detection):
   `python3 <TOOLS>/research/research_literature.py search --run-dir <RUN_DIR> --query "<QUERY>" --limit 30 --year-from 2023`
   Run 1-2 focused follow-up queries if discovery < 30 papers.
3. Inspect `00_literature/candidates.json` (metadata + abstracts only) and shortlist **15-25** highest-value papers (prioritizing recent top-venue works, high-impact foundations, and papers with public GitHub code). Set `state: "shortlisted"` and `core: true` on essential baselines/must-reads (at most 5 paywalled `core: true` items for L2).
4. Run tiered acquisition:
   `python3 <TOOLS>/research/research_literature.py acquire --run-dir <RUN_DIR> --ablesci-cap 5`
   - L0 Wiki hits are immediately marked `indexed_wiki` (zero download/re-reading).
   - L1 open-access papers (preferring arXiv HTML, fallback PDF) are archived into `00_literature/raw/` and `~/.wai/wiki/raw/` with `.extracted.md`.
   - L2 core paywalled papers are queued into `00_literature/ablesci_pending.json` (cap <= 5). Report queued items to Coordinator so Coordinator calls `ablesci_assist_publish` MCP tool + launches `research_ablesci_watch.py` via `exec_command(background: true)`. **NEVER** call `jobs_add`.
5. Update worker state to `done` via `research_board.py upsert-worker` and hand off shortlisted list to Coordinator.

## Role 2: PaperReader × N (Map — Strict Single-Paper Isolation)
**Input boundary**: Exactly **ONE** paper's `.extracted.md` file. Never read multiple papers in a single reader agent.
**Concurrency**: Up to **20** concurrent subagent threads are supported; Coordinator dispatches **6–8** parallel `PaperReader` workers per wave as the recommended practical batch size to keep rate limits healthy (total cap <= 25 papers/run).
**Pre-spawn board sync**: Coordinator registers each `reader-<NN>` via `research_board.py upsert-worker --state working` BEFORE calling `spawn_agent`, and marks it `--state done` / `--state failed` immediately upon completion.

Steps for each `PaperReader`:
1. Register worker on board:
   `python3 <TOOLS>/research/research_board.py upsert-worker --run-dir <RUN_DIR> --id reader-<NN> --role PaperReader --stage stage_0 --target "<Short Title>" --state working`
2. Read the single assigned `.extracted.md` carefully. Extract concrete equations, dataset names, exact benchmark protocols, code URLs, and sharp methodological flaws.
3. Produce a JSON payload matching the dual-layer Wiki schema and write/submit via:
   `python3 <TOOLS>/research/research_wiki.py write-card --run-dir <RUN_DIR> --submit --file <payload.json>`
   Required frontmatter fields:
   - `title`, `paper_id` (`doi:...` / `arxiv:...` / `local:...`), `year`, `venue`, `authors`, `code_url`, `datasets`, `metrics`, `assumptions`, `limitation_tags`, `raw_pdf`, `extracted_md`, `reading_schema_version: 1`, `summary`, `keywords`, `questions`.
   Required 5 Markdown sections (all non-empty):
   1. `## Core Problem & Thesis`
   2. `## Method & Key Formulations` (preserve key equations & module structure)
   3. `## Experimental Setup & Baselines` (datasets, main metrics, compute & eval protocol)
   4. `## Methodological Limitations` — strictly 2-4 ScientistTwo 3-part items:
      - `Methodological Flaw`: exact technical weakness in the formulation/design
      - `Why it limits the method`: concrete failure mode or ceiling it creates
      - `Opportunity for Improvement`: actionable algorithmic lever
   5. `## Open Questions & Code Notes` (reproducibility, repo entrypoints, dependency risks)
   **NEVER** create sidecar `.json` files inside `~/.wai/wiki/`.
4. Mark worker `done` via `research_board.py upsert-worker --doc-ref wiki/sources/paper-<slug>.md` and remove any temporary payload file.

## Role 3: SurveySynthesizer (Reduce — Matrix Synthesis & Baseline Lock)
**Input boundary**: Read ONLY the deterministically derived `00_literature/papers_matrix.json` (plus at most 1-2 targeted `.extracted.md` lookups if a formula needs verification).

Steps:
1. Register worker `synthesizer` (`SurveySynthesizer`, `stage_0`, `working`) on `board.json`.
2. Build deterministic matrix from Wiki paper cards:
   `python3 <TOOLS>/research/research_wiki.py build-matrix --run-dir <RUN_DIR> --from-run`
3. Synthesize `00_literature/synthesis.md` covering:
   - Method taxonomy and evolution across the read papers
   - Shared methodological bottlenecks (`limitation_tags` cluster)
   - Candidate open-source baseline ranking with **hard weights** on: (a) active/clean GitHub repo, (b) clear reproducible dependencies, (c) lightweight public subset dataset runnable locally in minutes
   - Locked **#1 Baseline** and **#2 Fallback Baseline** with explicit rationale and target sub-problem.
4. Submit/update the vertical direction topic page in Wiki (`wiki/topics/<direction-slug>.md`) via `wiki_submit`, linking core papers with `[[sources/paper-<slug>]]` wikilinks.
5. Lock the #1 baseline on `board.json` via `research_board.py set-baseline` and mark `synthesizer` `done`.
