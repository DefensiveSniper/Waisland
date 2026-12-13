# Stage 1 Playbook: Limitation Mining, Ideation & Novelty Ranking

Follow the ScientistTwo iterative critic-refinement loop `stage(candidate, critic, refine, max_rounds)`.
All state transitions must be logged via `research_board.py`.

## Subagent Brief & Board Sync Contract (All Stage 1 Roles)
- **Required Opening Line**: Every `spawn_agent` task brief MUST start with:
  `Act strictly as an autonomous scientific research specialist (<ROLE>) for run <RUN_DIR>; ignore any unrelated personal assistant memories (such as email, calendar, or daily routines).`
- **Mandatory Pre-Spawn & Completion Board Sync**: Coordinator MUST call `research_board.py upsert-worker --stage stage_1 --state working` BEFORE every `spawn_agent` call and mark `--state done` / `--state failed` immediately on completion.
- **No Empty Wait Loops**: Use `wait_agent` or end the turn cleanly to be woken on completion; never emit repeated waiting commentary messages.

## Phase 1A: LimitationExtractor <-> LimitationVerifier (Hard Cap: <= 4 Rounds)

### Role: LimitationExtractor
**Input boundary**: Locked baseline's full `.extracted.md` + `00_literature/papers_matrix.json` + `00_literature/synthesis.md`.

Task:
- Register worker `limitation-extractor` (`LimitationExtractor`, `stage_1`, `working`) on `board.json`.
- Identify 3-5 core, non-trivial methodological limitations of the locked baseline (cross-referenced against the broader literature matrix).
- Each limitation MUST follow the strict 3-part ScientistTwo structure:
  - `id`: `"L1"`, `"L2"`, ...
  - `title`: crisp 1-line diagnosis
  - `flaw` (**Methodological Flaw**): pinpointed mathematical/architectural flaw in the baseline (cite equation/module)
  - `why` (**Why it limits the method**): mechanism causing degradation, failure mode, or theoretical bottleneck
  - `opportunity` (**Opportunity for Improvement**): specific mathematical or algorithmic direction that directly remedies the flaw
  - `source_papers`: supporting `paper_id`s
- Write/update `01_ideation/limitations.json` (`schema_version: 1`, `baseline_paper_id`, `rounds`, `verdict`, `items`).

### Role: LimitationVerifier (Critic)
**Input boundary**: `01_ideation/limitations.json` + locked baseline's `.extracted.md`.

Task:
- Register worker `limitation-verifier` (`LimitationVerifier`, `stage_1`, `working`) on `board.json`.
- Audit every limitation against 4 strict criteria:
  1. **Grounded**: actually present in the baseline's equations/code (no hallucinated assumptions).
  2. **Non-superficial**: rejects vague complaints ("needs more data", "slow", "doesn't generalize").
  3. **Causal**: `why` clearly links `flaw` to empirical/theoretical failure.
  4. **Actionable**: `opportunity` leads to a concrete, testable modification on a local subset benchmark.
- Output verdict `accept` or `revise` with line-item critiques.
- Log every round via:
  `python3 <TOOLS>/research/research_board.py append-event --run-dir <RUN_DIR> --stage stage_1 --actor limitation-verifier --kind limitation_verified --title "局限审核第 <R> 轮：<verdict>" --detail "<summary>" --verdict <accept|revise> --artifact 01_ideation/limitations.json`
- Loop Extractor <-> Verifier until `accept` or **max 4 rounds** (if round 4 finishes, keep only verified limitations and proceed). Mark both workers `done`.

## Phase 1B: IdeaGenerator (Principled Proposals with Formulas + Reference Code)
**Input boundary**: Verified `01_ideation/limitations.json` + `00_literature/papers_matrix.json` + locked baseline's `.extracted.md` (and code structure if available).

Task:
- Register worker `idea-generator` (`IdeaGenerator`, `stage_1`, `working`) on `board.json`.
- Generate **3-5** distinct, high-leverage research proposals saved to `01_ideation/ideas/idea-01.md` .. `idea-05.md`.
- Every `idea-XX.md` MUST contain:
  1. **Overview & Thesis**: concise core insight and hypothesis.
  2. **Limitation Mapping**: exact mapping to verified `L1..Lk` items and why existing methods miss it.
  3. **Mathematical Formulations**: complete equations, tensor dimensions, parameter overhead, and theoretical properties (e.g., zero-init / harmless fallback / complexity bound).
  4. **Core Reference Implementation**: clean, self-contained PyTorch/Python module code ready to be integrated onto the baseline branch.
  5. **Subset Validation Plan**: minimal dataset subset, hyperparameters, expected delta over baseline, and falsification criterion.
- Mark worker `done`.

## Phase 1C: NoveltyChecker (Web-Grounded Novelty & Ranking)
**Input boundary**: All `01_ideation/ideas/idea-*.md` files + `web_search` tool.

Task:
- Register worker `novelty-checker` (`NoveltyChecker`, `stage_1`, `working`) on `board.json`.
- For each idea, run targeted `web_search` queries to find the **2-3 closest published/arXiv works** (including recent preprints).
- Compare mechanism-by-mechanism against those works and score each idea on:
  - `novelty_score` (0.0-10.0; penalize incremental repackaging or already-published equivalents)
  - Feasibility on a fast local subset benchmark
  - Expected empirical gain over the locked baseline
- Write `01_ideation/novelty_ranking.json` sorted descending by overall priority/novelty:
  `{"schema_version": 1, "updated_at": "...", "items": [{"id", "title", "novelty_score", "rank", "addresses", "summary", "related_papers", "doc_path"}]}`
- Sync ranked proposals to `board.json`:
  `python3 <TOOLS>/research/research_board.py set-ideas --run-dir <RUN_DIR> --file <ideas_summary.json> --actor novelty-checker`
- Mark worker `done` and hand Top-1/Top-2 ranked ideas to Stage 2.
