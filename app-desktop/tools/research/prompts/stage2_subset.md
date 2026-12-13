# Stage 2a/2b Playbook: Subset Baseline Reproduction & Mini-Validation

Deliver verifiable empirical signal on a fast representative subset before committing full compute.
Follow strict anti-cheat, reproducibility, and failure-asset archival rules.

## Subagent Brief & Board Sync Contract (All Stage 2 Roles)
- **Required Opening Line**: Every `spawn_agent` task brief MUST start with:
  `Act strictly as an autonomous scientific research specialist (<ROLE>) for run <RUN_DIR>; ignore any unrelated personal assistant memories (such as email, calendar, or daily routines).`
- **Mandatory Pre-Spawn & Completion Board Sync**: Coordinator MUST call `research_board.py upsert-worker --stage stage_2 --state working` BEFORE every `spawn_agent` call and mark `--state done` / `--state failed` immediately on completion.
- **No Empty Wait Loops**: Use `wait_agent` or end the turn cleanly to be woken on completion; never emit repeated waiting commentary messages.

## Stage 2a: BaselineCoder (Reproduce & Lock Local Subset Baseline)
**Input boundary**: Locked #1 baseline metadata + code URL + Stage 0 synthesis (including #2 fallback baseline).

Steps:
1. Register worker `baseline-coder` (`BaselineCoder`, `stage_2`, `working`) on `board.json`.
2. Clone the locked baseline repository into `<RUN_DIR>/02_subset_validation/workspace/` and create a clean git branch `baseline`.
3. Configure an isolated environment (venv/conda/uv) and verify all dependencies.
4. Select a fast, representative public subset benchmark (target runtime: a few minutes locally) using the baseline's original evaluation script and splits untouched.
5. Run the subset benchmark via a **single reproducible command**, tee stdout/stderr to `02_subset_validation/baseline.log`, and lock exact metrics.
6. **Automatic Fallback Rule**: If environment setup or baseline execution fails after **1** focused troubleshooting round, log the failure, switch to Candidate Baseline #2 from Stage 0 synthesis, update `board.json` (`status: "fallback"`), and reproduce Baseline #2 cleanly.
7. Write `02_subset_validation/baseline_report.json`:
   `{"schema_version": 1, "paper_id", "title", "repo_url", "branch": "baseline", "repro_cmd", "env_summary", "log_path", "metrics": {...}, "status": "reproduced", "updated_at"}`
8. Sync board:
   `python3 <TOOLS>/research/research_board.py set-baseline --run-dir <RUN_DIR> --file <RUN_DIR>/02_subset_validation/baseline_report.json --actor baseline-coder`
9. Mark `baseline-coder` `done`.

## Stage 2b: SubsetCoder -> SubsetCritic <-> SubsetEngineer (<= 2 Rounds) -> SpecAuditor

Execute for Top-1 ranked idea (and Top-2 if Top-1 is pruned as `Bad` or if compute allows comparative validation):

### 1. SubsetCoder (Round 0 Implementation)
- Register worker `subset-coder` (`SubsetCoder`, `stage_2`, `working`, `doc_ref: 01_ideation/ideas/<idea-id>.md`).
- Branch cleanly from `baseline`: `git checkout -b <idea-id>-r0 baseline`.
- Implement the idea incrementally in model/algorithm code ONLY.
- **HARD ANTI-CHEAT PROHIBITION**: NEVER modify evaluation scripts, metric formulas, dataset splits, random seeds (unless matched identically to baseline), or post-hoc thresholds.
- Run the exact `repro_cmd` from `baseline_report.json`, save logs to `02_subset_validation/trials/<idea-id>/round-0.log`, and write metrics/metadata to `02_subset_validation/trials/<idea-id>/round-0.json`.
- Mark `subset-coder` `done`.

### 2. SubsetCritic (Component-Level Diagnosis & Verdict)
- Register worker `subset-critic` (`SubsetCritic`, `stage_2`, `working`).
- Compare `round-<k>.json` + log diagnostics against `baseline_report.json`.
- Output one of three strict verdicts:
  - **`Good`**: consistent improvement over locked baseline with sound dynamics and no anomalies -> advance to `SpecAuditor`.
  - **`Engineer`**: promising mechanism, identifiable implementation/hyperparameter/numerical bottleneck -> write concrete component-level diagnosis (`findings`) and pass to `SubsetEngineer` (ONLY if round `k < 2`).
  - **`Bad`**: core hypothesis fails or degrades with no credible fix, OR round `k == 2` still not `Good` -> **force-prune to `Bad`** (retain all logs & diagnosis as permanent failure assets!).
- Record verdict and diagnosis inside `02_subset_validation/trials/<idea-id>/round-<k>.json` and emit board event:
  `python3 <TOOLS>/research/research_board.py append-event --run-dir <RUN_DIR> --stage stage_2 --actor subset-critic --kind critic_verdict --title "<idea-id> Round <k> 裁决：<verdict>" --detail "<diagnosis>" --verdict <Good|Engineer|Bad> --artifact 02_subset_validation/trials/<idea-id>/round-<k>.json`
- Mark `subset-critic` `done`.

### 3. SubsetEngineer (Refinement — Hard Cap <= 2 Rounds per Idea)
- Triggered ONLY when `SubsetCritic` returns `Engineer` and `round < 2`.
- Register worker `subset-engineer` (`SubsetEngineer`, `stage_2`, `working`).
- Create branch `<idea-id>-r<k+1>` from `<idea-id>-r<k>`.
- Build an explicit **`Finding -> Redesign`** mapping addressing every critic diagnostic item (no blind hyperparameter spraying).
- Apply focused code edits (still zero edits to eval/metrics/splits), re-run the exact `repro_cmd`, save `round-<k+1>.log` and `round-<k+1>.json` (including `finding_redesign_table`).
- Emit event via `research_board.py append-event --kind engineer_refined` and pass back to `SubsetCritic`. Mark `subset-engineer` `done`.

### 4. SpecAuditor (Mandatory Anti-Cheat Audit on Every `Good` Verdict)
- Register worker `spec-auditor` (`SpecAuditor`, `stage_2`, `working`).
- Run `git diff --stat baseline..<winning-branch>` and inspect the full diff + log files.
- Verify ALL four checks:
  1. Evaluation scripts and metric computation files have **0 edits**.
  2. Test/validation dataset split definitions and preprocessing targets are **unmodified**.
  3. Reported metrics in `round-<k>.json` match raw stdout in `round-<k>.log` verbatim.
  4. Single `repro_cmd` reproduces the candidate result cleanly without undocumented manual steps.
- Write `02_subset_validation/spec_audit.json` (`{"schema_version": 1, "branch", "verdict": "PASS"|"FAIL", "eval_files_modified": [], "checks": [...], "summary", "updated_at"}`).
- Emit event via `research_board.py append-event --kind spec_audited --verdict <PASS|FAIL> --artifact 02_subset_validation/spec_audit.json`.
- If `FAIL`, invalidate the `Good` verdict and either fix strictly without eval tampering or mark `NO_GO`. Mark `spec-auditor` `done`.

## Final Deliverable: `02_subset_validation/go_nogo_report.md`
Coordinator writes `02_subset_validation/go_nogo_report.md` containing:
- **Decision**: `GO_TO_FULL_EXPERIMENT` or `NO_GO` (with clear rationale)
- **Metric Comparison Table**: locked baseline vs. every round of every evaluated idea (including pruned `Bad` negative results and `Finding -> Redesign` lessons)
- **Reproducibility Box**: git branch name, exact `repro_cmd`, environment summary, and log paths
- **Spec Audit Result**: `PASS`/`FAIL` summary from `spec_audit.json`
- **Wiki Assets Deposited**: list of `wiki/sources/paper-*.md` pages and `wiki/topics/<direction>.md`

Finally update `board.json`:
1. `python3 <TOOLS>/research/research_board.py set-ideas --run-dir <RUN_DIR> --file <final_ideas.json>`
2. `python3 <TOOLS>/research/research_board.py set-validation --run-dir <RUN_DIR> --file <validation_summary.json>`
3. `python3 <TOOLS>/research/research_board.py set-stage --run-dir <RUN_DIR> --stage completed --state done --summary "<concise final decision>"`
