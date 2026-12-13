#!/usr/bin/env python3
"""Unit tests for the WAI Research Workflow Python engine."""
from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
WIKI_TOOLS = HERE.parent / "wiki"
for _p in (str(HERE), str(WIKI_TOOLS)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import research_ablesci_watch as rawatch  # noqa: E402
import research_board as rb  # noqa: E402
import research_literature as rl  # noqa: E402
import research_wiki as rw  # noqa: E402
import wk_common as wc  # noqa: E402


def _make_minimal_pdf(text: str) -> bytes:
    """Build a minimal valid single-page PDF readable by pdftotext."""
    safe = text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
    stream = f"BT /F1 12 Tf 72 720 Td ({safe}) Tj ET\n".encode("latin-1")
    objs = [
        b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n",
        b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n",
        (
            b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            b"/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >> endobj\n"
        ),
        b"4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n",
        (
            f"5 0 obj << /Length {len(stream)} >> stream\n".encode("latin-1")
            + stream
            + b"endstream endobj\n"
        ),
    ]
    out = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for obj in objs:
        offsets.append(len(out))
        out.extend(obj)
    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objs) + 1}\n".encode("latin-1"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("latin-1"))
    out.extend(
        f"trailer << /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode(
            "latin-1"
        )
    )
    return bytes(out)


def _sample_card(
    *,
    paper_id: str = "arxiv:2503.09142",
    title: str = "TS-RAG: Retrieval-Augmented Zero-Shot Time Series",
    year: int = 2025,
    venue: str = "NeurIPS 2025",
    code_url: str = "https://github.com/ts-rag/ts-rag",
) -> dict:
    return {
        "paper_id": paper_id,
        "title": title,
        "year": year,
        "venue": venue,
        "authors": ["Alice Chen", "Bob Li"],
        "code_url": code_url,
        "datasets": ["ETTh1", "Weather"],
        "metrics": ["MSE", "MAE"],
        "assumptions": ["Frozen backbone", "Stationary retrieval window"],
        "limitation_tags": ["boundary_jump", "freq_entanglement"],
        "raw_pdf": "raw/2026-12-09-ts-rag.pdf",
        "extracted_md": "raw/2026-12-09-ts-rag.pdf.extracted.md",
        "summary": "Retrieval-augmented forecasting over frozen foundation models.",
        "keywords": ["time-series", "rag", "zero-shot"],
        "questions": ["How does retrieval help frozen time series models?"],
        "sections": {
            "core_problem": "Augment frozen time-series foundation models with retrieved historical patches.",
            "method": "Embed context window via encoder and fuse top-k trajectories with linear attention.",
            "experiments": "Evaluated zero-shot on ETTh1 and Weather reporting MSE and MAE.",
            "limitations_raw": (
                "### L1: Boundary Jump\n"
                "- **Methodological Flaw**: Retrieved trajectories are concatenated without endpoint anchoring.\n"
                "- **Why it limits the method**: Causes step discontinuities at forecast horizon t=0.\n"
                "- **Opportunity for Improvement**: Anchor deltas to the last observed context point.\n\n"
                "### L2: Spectral Entanglement\n"
                "- **Methodological Flaw**: Trend and high-frequency noise share one fusion gate.\n"
                "- **Why it limits the method**: High-frequency spikes corrupt low-frequency trends.\n"
                "- **Opportunity for Improvement**: Decompose with rFFT and gate frequency bands separately."
            ),
            "open_questions": "Official GitHub repo runs ETTh1 subset in 4 minutes on single GPU.",
        },
    }


class ResearchEnvTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.research_root = self.root / "research"
        self.wiki_root = self.root / "wiki"
        self.run_dir = self.research_root / "20261209-ts-rag-a3f1"
        self._env_patch = mock.patch.dict(
            os.environ,
            {
                "WAI_RESEARCH_ROOT": str(self.research_root),
                "WAI_WIKI_ROOT": str(self.wiki_root),
                "WAI_RESEARCH_NOW": "2026-12-09T14:00:00+08:00",
                "WAI_WIKI_NOW": "2026-12-09T14:00:00+08:00",
            },
        )
        self._env_patch.start()

    def tearDown(self) -> None:
        self._env_patch.stop()
        self._tmp.cleanup()


class TestResearchBoard(ResearchEnvTestCase):
    def test_init_and_full_lifecycle_schema(self) -> None:
        board = rb.init_run(
            self.run_dir,
            direction="Zero-shot Time Series Forecasting with Retrieval Augmentation",
            run_id="20261209-ts-rag-a3f1",
        )
        self.assertEqual(board["schema_version"], 1)
        self.assertEqual(board["run_id"], "20261209-ts-rag-a3f1")
        self.assertEqual(board["status"], "running")
        self.assertEqual(board["current_stage"], "stage_0_literature")
        self.assertEqual(board["stages"]["stage_0"]["state"], "running")
        self.assertEqual(board["stages"]["stage_1"]["state"], "pending")
        self.assertEqual(board["stages"]["stage_2"]["state"], "pending")
        for sub in ("inbox", "00_literature/raw", "01_ideation/ideas", "02_subset_validation/trials"):
            self.assertTrue((self.run_dir / sub).is_dir())

        events = rb.read_events(self.run_dir)
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["seq"], 1)
        self.assertEqual(events[0]["kind"], "run_initialized")

        # Worker alias "running" normalizes to "working".
        rb.upsert_worker(
            self.run_dir,
            worker_id="reader-01",
            role="PaperReader",
            stage="stage_0",
            target="TS-RAG (2025)",
            state="running",
            detail="Reading extracted markdown",
            doc_ref="wiki/sources/paper-ts-rag-2025.md",
        )
        rb.upsert_worker(
            self.run_dir,
            worker_id="ablesci-watch",
            role="AbleSciWatcher",
            stage="stage_0",
            target="2 pending assists",
            state="background",
        )
        mid = rb.load_board(self.run_dir)
        self.assertEqual(mid["active_workers"][0]["state"], "working")
        self.assertEqual(mid["active_workers"][1]["state"], "background")
        rb.upsert_paper(
            self.run_dir,
            {
                "paper_id": "arxiv:2503.09142",
                "title": "TS-RAG",
                "year": 2025,
                "venue": "NeurIPS 2025",
                "channel": "L1",
                "state": "indexed_wiki",
                "wiki_path": "wiki/sources/paper-ts-rag-2025.md",
            },
            discovered_total=40,
            emit_event=True,
        )
        rb.upsert_paper(
            self.run_dir,
            {
                "paper_id": "doi:10.1109/tpami.2025.001",
                "title": "Spectral Gating",
                "channel": "L2",
                "state": "waiting_ablesci",
                "assist_id": "AS-88412",
            },
        )
        rb.set_baseline(
            self.run_dir,
            {
                "paper_id": "arxiv:2503.09142",
                "title": "TS-RAG",
                "code_url": "https://github.com/ts-rag/ts-rag",
                "status": "reproduced",
                "metrics": {"ETTh1_MSE": 0.3557},
            },
        )
        rb.set_ideas(
            self.run_dir,
            [
                {
                    "id": "idea-02",
                    "title": "Second Idea",
                    "addresses": ["L2"],
                    "novelty_score": 7.5,
                    "rank": 2,
                    "status": "ranked",
                },
                {
                    "id": "idea-01",
                    "title": "DynaSpec-RAG",
                    "addresses": ["L1", "L2"],
                    "novelty_score": 8.6,
                    "rank": 1,
                    "status": "good",
                    "doc_path": "01_ideation/ideas/idea-01.md",
                },
            ],
        )
        rb.set_validation(
            self.run_dir,
            {
                "decision": "go",
                "selected_idea_id": "idea-01",
                "baseline_metrics": {"ETTh1_MSE": 0.3557},
                "best_metrics": {"ETTh1_MSE": 0.3467},
                "delta_summary": "ETTh1 -2.5%",
                "rounds_completed": 2,
                "critic_verdict": "Good",
                "spec_audit": "pass",
                "report_path": "02_subset_validation/go_nogo_report.md",
            },
        )
        rb.set_stage(self.run_dir, "completed", state="done", summary="GO validated")

        snap = rb.get_status(self.run_dir)
        b = snap["board"]
        self.assertEqual(b["status"], "completed")
        self.assertEqual(b["current_stage"], "completed")
        self.assertEqual(b["active_workers"][0]["state"], "done")
        self.assertEqual(b["active_workers"][1]["state"], "done")
        self.assertEqual(b["literature_stats"]["discovered"], 40)
        self.assertEqual(b["literature_stats"]["shortlisted"], 2)
        self.assertEqual(b["literature_stats"]["oa_done"], 1)
        self.assertEqual(b["literature_stats"]["ablesci_pending"], 1)
        self.assertEqual(b["literature_stats"]["cards_ready"], 1)
        self.assertEqual(b["ideas_summary"][0]["id"], "idea-01")
        self.assertEqual(b["selected_baseline"]["metrics"]["ETTh1_MSE"], 0.3557)
        self.assertEqual(b["validation_summary"]["decision"], "go")

        all_events = rb.read_events(self.run_dir)
        seqs = [e["seq"] for e in all_events]
        self.assertEqual(seqs, list(range(1, len(all_events) + 1)))
        for ev in all_events:
            for key in ("ts", "seq", "stage", "actor", "kind", "title", "detail", "verdict", "artifacts"):
                self.assertIn(key, ev)

    def test_concurrent_atomic_updates(self) -> None:
        rb.init_run(self.run_dir, direction="Concurrency Test")
        errors: list[Exception] = []

        def worker(idx: int) -> None:
            try:
                rb.upsert_worker(
                    self.run_dir,
                    worker_id=f"reader-{idx:02d}",
                    role="PaperReader",
                    stage="stage_0",
                    target=f"Paper {idx}",
                    state="working",
                )
                rb.append_event(
                    self.run_dir,
                    stage="stage_0",
                    actor=f"reader-{idx:02d}",
                    kind="wiki_indexed",
                    title=f"Indexed paper {idx}",
                )
            except Exception as exc:  # noqa: BLE001
                errors.append(exc)

        threads = [threading.Thread(target=worker, args=(i,)) for i in range(12)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(errors, [])
        board = rb.load_board(self.run_dir)
        self.assertEqual(len(board["active_workers"]), 12)
        events = rb.read_events(self.run_dir)
        self.assertEqual(len(events), 1 + 24)
        self.assertEqual([e["seq"] for e in events], list(range(1, 26)))

    def test_completion_settles_workers_sanitizes_metrics_and_normalizes_go_decision(self) -> None:
        rb.init_run(self.run_dir, direction="Mixed Metrics & Completion")
        rb.upsert_worker(
            self.run_dir,
            worker_id="w-working",
            role="SubsetCoder",
            stage="stage_2",
            target="idea-01",
            state="working",
        )
        rb.upsert_worker(
            self.run_dir,
            worker_id="w-waiting",
            role="SubsetCritic",
            stage="stage_2",
            target="idea-01",
            state="waiting",
        )
        rb.upsert_worker(
            self.run_dir,
            worker_id="w-failed",
            role="PaperReader",
            stage="stage_0",
            target="broken-pdf",
            state="failed",
        )

        # Non-numeric values in metrics dicts must be stripped; branch/commit are preserved cleanly.
        rb.set_baseline(
            self.run_dir,
            {
                "paper_id": "arxiv:2503.09142",
                "title": "BaselineNet",
                "branch": "",
                "status": "reproduced",
                "metrics": {
                    "PSNR": 17.01,
                    "SSIM": "0.69",
                    "branch": "baseline-clean",
                    "commit": "abc1234",
                    "flag": True,
                    "nested": {"x": 1},
                },
            },
        )
        rb.set_ideas(
            self.run_dir,
            [
                {
                    "id": "idea-01",
                    "title": "Idea One",
                    "addresses": ["L1"],
                    "rank": 1,
                    "status": "good",
                    "metrics": {
                        "PSNR": 17.48,
                        "LPIPS": "0.18",
                        "branch": "idea-01-r2",
                        "notes": "non-numeric",
                    },
                }
            ],
        )
        rb.set_validation(
            self.run_dir,
            {
                "decision": "go_to_full_experiment",
                "selected_idea_id": "idea-01",
                "baseline_metrics": {"PSNR": 17.01, "tag": "base"},
                "best_metrics": {
                    "PSNR": 17.48,
                    "SSIM": 0.71,
                    "branch": "idea-01-r2",
                    "commit": "7732f872",
                },
                "delta_summary": "PSNR +0.47",
                "rounds_completed": 2,
                "critic_verdict": "Good",
                "spec_audit": "pass",
                "summary": "Ready for full run",
            },
        )
        rb.set_stage(self.run_dir, "stage_2", state="done", status="completed", summary="GO validated")

        board = rb.load_board(self.run_dir)
        self.assertEqual(board["selected_baseline"]["metrics"], {"PSNR": 17.01, "SSIM": 0.69})
        self.assertEqual(board["selected_baseline"]["branch"], "baseline-clean")
        self.assertIn("abc1234", board["selected_baseline"]["reason"])

        self.assertEqual(board["ideas_summary"][0]["metrics"], {"PSNR": 17.48, "LPIPS": 0.18})
        self.assertEqual(board["ideas_summary"][0]["branch"], "idea-01-r2")

        val = board["validation_summary"]
        self.assertEqual(val["decision"], "go")
        self.assertTrue(rb.is_go_decision("go_to_full_experiment"))
        self.assertTrue(rb.is_go_decision("go"))
        self.assertEqual(val["baseline_metrics"], {"PSNR": 17.01})
        self.assertEqual(val["best_metrics"], {"PSNR": 17.48, "SSIM": 0.71})
        self.assertIn("branch=idea-01-r2", val["summary"])
        self.assertIn("commit=7732f872", val["summary"])

        workers = {w["id"]: w["state"] for w in board["active_workers"]}
        self.assertEqual(workers["w-working"], "done")
        self.assertEqual(workers["w-waiting"], "done")
        self.assertEqual(workers["w-failed"], "failed")

        events = rb.read_events(self.run_dir)
        self.assertTrue(any(e["kind"] == "run_completed" and "GO" in e["title"] for e in events))


class TestResearchWiki(ResearchEnvTestCase):
    def test_write_card_lookup_and_deterministic_matrix(self) -> None:
        rb.init_run(self.run_dir, direction="TS Forecasting")
        card1 = _sample_card()
        res1 = rw.write_card(card1, submit_to_queue=True, run_dir=self.run_dir)
        self.assertTrue(res1["ok"])
        self.assertTrue(res1["wiki_path"].startswith("wiki/sources/paper-"))
        self.assertTrue(Path(res1["abs_path"]).is_file())
        self.assertTrue(res1["submitted"]["ok"])

        # Verify zero sidecar JSON files inside Wiki pages directory.
        wiki_sources_dir = Path(wc.wiki_dir()) / "sources"
        self.assertEqual(list(wiki_sources_dir.glob("*.json")), [])

        # Lookup by arXiv ID (with version suffix), paper_id, and normalized title.
        hit_arx = rw.lookup_paper(arxiv_id="https://arxiv.org/abs/2503.09142v2")
        self.assertTrue(hit_arx["hit"])
        self.assertEqual(hit_arx["match_by"], "arxiv_id")
        self.assertEqual(hit_arx["wiki_path"], res1["wiki_path"])

        hit_title = rw.lookup_paper(title="ts-rag: retrieval augmented zero shot time series!")
        self.assertTrue(hit_title["hit"])
        self.assertEqual(hit_title["match_by"], "title")

        # Write a second DOI paper card and test DOI lookup + matrix derivation.
        card2 = _sample_card(
            paper_id="doi:10.1145/3600000.12345",
            title="Frequency-Decoupled Retrieval",
            year=2026,
            venue="ICML 2026",
            code_url="",
        )
        rw.write_card(card2, run_dir=self.run_dir)
        hit_doi = rw.lookup_paper(doi="https://doi.org/10.1145/3600000.12345")
        self.assertTrue(hit_doi["hit"])
        self.assertEqual(hit_doi["match_by"], "doi")

        matrix = rw.build_matrix(self.run_dir, from_run=True)
        self.assertEqual(matrix["count"], 2)
        # Sorted by year desc (2026 before 2025).
        self.assertEqual(matrix["papers"][0]["year"], 2026)
        self.assertEqual(matrix["papers"][1]["year"], 2025)
        self.assertEqual(matrix["papers"][1]["reading_schema_version"], 1)
        self.assertEqual(len(matrix["papers"][1]["limitations"]), 2)
        self.assertIn("endpoint anchoring", matrix["papers"][1]["limitations"][0]["flaw"])
        self.assertTrue((self.run_dir / "00_literature" / "papers_matrix.json").is_file())

        # Refuses writing matrix inside Wiki directory.
        with self.assertRaises(ValueError):
            rw.build_matrix(out_path=Path(wc.wiki_dir()) / "sources" / "papers_matrix.json")

    def test_reject_incomplete_card(self) -> None:
        bad = _sample_card()
        bad["sections"]["limitations_raw"] = "Just some unstructured notes without flaw or why."
        with self.assertRaises(ValueError):
            rw.render_paper_card(bad)

    def test_write_card_preserves_existing_l2_and_l3_channels(self) -> None:
        rb.init_run(self.run_dir, direction="Channel Preservation")
        rb.upsert_paper(
            self.run_dir,
            {
                "paper_id": "doi:10.1109/l2.keep",
                "title": "AbleSci L2 Paper",
                "channel": "L2",
                "state": "archived_raw",
                "assist_id": "AS-777",
            },
        )
        rb.upsert_paper(
            self.run_dir,
            {
                "paper_id": "local:abcdef123456",
                "title": "Uploaded L3 Paper",
                "channel": "L3",
                "state": "archived_raw",
            },
        )
        # Cards omit "channel"; write_card and upsert_paper must keep L2/L3 intact.
        rw.write_card(
            _sample_card(paper_id="doi:10.1109/l2.keep", title="AbleSci L2 Paper"),
            run_dir=self.run_dir,
        )
        rw.write_card(
            _sample_card(paper_id="local:abcdef123456", title="Uploaded L3 Paper"),
            run_dir=self.run_dir,
        )
        # Updating without channel on a brand-new paper still defaults to L1.
        rb.upsert_paper(
            self.run_dir,
            {"paper_id": "arxiv:2501.00001", "title": "Default Channel Paper", "state": "shortlisted"},
        )

        board = rb.load_board(self.run_dir)
        by_id = {p["paper_id"]: p for p in board["literature_items"]}
        self.assertEqual(by_id["doi:10.1109/l2.keep"]["channel"], "L2")
        self.assertEqual(by_id["doi:10.1109/l2.keep"]["state"], "indexed_wiki")
        self.assertEqual(by_id["local:abcdef123456"]["channel"], "L3")
        self.assertEqual(by_id["local:abcdef123456"]["state"], "indexed_wiki")
        self.assertEqual(by_id["arxiv:2501.00001"]["channel"], "L1")
        self.assertEqual(board["literature_stats"]["user_upload"], 1)
        self.assertEqual(board["literature_stats"]["oa_done"], 0)
        self.assertEqual(board["literature_stats"]["cards_ready"], 2)


class TestResearchLiterature(ResearchEnvTestCase):
    def test_tiered_funnel_l0_l1_l2_and_cap(self) -> None:
        rb.init_run(self.run_dir, direction="Time Series RAG")
        # Seed one paper in Wiki for L0 hit.
        rw.write_card(_sample_card(paper_id="arxiv:2503.09142", title="TS-RAG Zero-Shot"))

        openalex_resp = json.dumps(
            {
                "results": [
                    {
                        "display_name": "TS-RAG Zero-Shot",
                        "doi": "",
                        "ids": {"openalex": "https://openalex.org/W1"},
                        "publication_year": 2025,
                        "cited_by_count": 50,
                        "open_access": {"oa_url": "https://arxiv.org/abs/2503.09142"},
                        "best_oa_location": {"pdf_url": "https://arxiv.org/pdf/2503.09142.pdf"},
                        "primary_location": {"source": {"display_name": "NeurIPS"}},
                        "authorships": [{"author": {"display_name": "Alice"}}],
                        "abstract_inverted_index": {"Code": [0], "at": [1], "https://github.com/ts-rag/ts-rag": [2]},
                    },
                    {
                        "display_name": "Paywalled Core A",
                        "doi": "https://doi.org/10.1109/core.a",
                        "ids": {},
                        "publication_year": 2025,
                        "cited_by_count": 40,
                        "open_access": {"oa_url": ""},
                        "best_oa_location": {},
                        "primary_location": {"source": {"display_name": "IEEE TPAMI"}},
                        "authorships": [{"author": {"display_name": "Bob"}}],
                        "abstract_inverted_index": {"Paywalled": [0], "core": [1]},
                    },
                    {
                        "display_name": "Paywalled Core B",
                        "doi": "https://doi.org/10.1109/core.b",
                        "ids": {},
                        "publication_year": 2025,
                        "cited_by_count": 35,
                        "open_access": {},
                        "best_oa_location": {},
                        "primary_location": {"source": {"display_name": "IEEE TPAMI"}},
                        "authorships": [],
                        "abstract_inverted_index": {},
                    },
                    {
                        "display_name": "Paywalled Core C",
                        "doi": "https://doi.org/10.1109/core.c",
                        "ids": {},
                        "publication_year": 2024,
                        "cited_by_count": 30,
                        "open_access": {},
                        "best_oa_location": {},
                        "primary_location": {"source": {"display_name": "IEEE TKDE"}},
                        "authorships": [],
                        "abstract_inverted_index": {},
                    },
                ]
            }
        ).encode("utf-8")

        arxiv_xml = b"""<?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
          <entry>
            <id>http://arxiv.org/abs/2504.11111v1</id>
            <published>2025-04-01T00:00:00Z</published>
            <title>Open HTML Forecasting Paper</title>
            <summary>We release code at https://github.com/org/open-html for zero-shot forecasting.</summary>
            <author><name>Carol</name></author>
            <link title="pdf" href="https://arxiv.org/pdf/2504.11111.pdf" rel="related" type="application/pdf"/>
          </entry>
        </feed>"""

        html_body = (
            "<html><head><title>Open HTML Forecasting Paper</title></head><body>"
            "<article><h1>Open HTML Forecasting Paper</h1>"
            "<p>" + ("Detailed formulation and zero-shot benchmark experiments. " * 12) + "</p>"
            "</article></body></html>"
        ).encode("utf-8")

        fetched_urls: list[str] = []

        def fake_fetch(url: str, headers: dict | None = None) -> tuple[bytes, str]:
            fetched_urls.append(url)
            if "api.openalex.org" in url:
                return openalex_resp, "application/json"
            if "export.arxiv.org" in url:
                return arxiv_xml, "application/atom+xml"
            if "api.semanticscholar.org" in url:
                raise RuntimeError("HTTP 429 rate limited")
            if "arxiv.org/html/2504.11111" in url:
                return html_body, "text/html"
            raise RuntimeError(f"unexpected URL: {url}")

        sres = rl.search_literature(
            self.run_dir,
            "time series rag",
            shortlist=5,
            fetch_fn=fake_fetch,
        )
        self.assertTrue(sres["ok"])
        self.assertEqual(sres["discovered"], 5)
        self.assertEqual(sres["wiki_hits"], 1)
        self.assertIn("s2", sres["errors"])

        # Acquire with L2 cap=2: L0 skips network, L1 downloads arXiv HTML, L2 queues max 2 of 3.
        fetched_urls.clear()
        ares = rl.acquire_literature(self.run_dir, ablesci_cap=2, fetch_fn=fake_fetch)
        self.assertEqual(len(ares["l0_wiki_hits"]), 1)
        self.assertEqual(len(ares["l1_downloaded"]), 1)
        self.assertEqual(len(ares["l2_queued"]), 2)
        self.assertEqual(len(ares["l2_capped"]), 1)
        # Ensure L0 paper URL was never fetched.
        self.assertFalse(any("2503.09142" in u for u in fetched_urls))

        l1_rec = ares["l1_downloaded"][0]
        self.assertTrue((self.run_dir / l1_rec["raw_path"]).is_file())
        self.assertTrue((self.run_dir / l1_rec["extracted_path"]).is_file())
        self.assertTrue((Path(wc.root()) / l1_rec["wiki_raw_rel"]).is_file())

        pending = rl.load_ablesci_pending(self.run_dir)
        self.assertEqual(len(pending["items"]), 2)
        self.assertEqual(pending["cap"], 2)

        # Register assist_id after MCP publish; verify cap blocks a 3rd new paper.
        first_l2 = pending["items"][0]
        reg = rl.register_ablesci_assist(
            self.run_dir,
            paper_id=first_l2["paper_id"],
            assist_id="AS-88412",
            title=first_l2["title"],
            doi=first_l2["doi"],
            cap=2,
        )
        self.assertTrue(reg["ok"])
        self.assertEqual(reg["item"]["state"], "waiting")
        with self.assertRaises(ValueError):
            rl.register_ablesci_assist(
                self.run_dir,
                paper_id="doi:10.1109/extra.overcap",
                assist_id="AS-99999",
                title="Over Cap",
                cap=2,
            )

    def test_l3_local_pdf_ingest_and_sha1_dedup(self) -> None:
        rb.init_run(self.run_dir, direction="Local PDF Upload")
        pdf_bytes = _make_minimal_pdf("Retrieval Augmented Time Series Benchmark Notes")
        inbox_pdf = self.run_dir / "inbox" / "user_notes.pdf"
        inbox_pdf.write_bytes(pdf_bytes)

        # Force wk_extract island endpoint unreachable to exercise pdftotext fallback.
        with mock.patch.dict(os.environ, {"WAI_EVOLVE_PORT": "1"}):
            res1 = rl.ingest_upload(self.run_dir)
        self.assertEqual(len(res1["ingested"]), 1)
        self.assertEqual(len(res1["duplicates"]), 0)
        self.assertFalse(inbox_pdf.exists())
        ext_path = self.run_dir / res1["ingested"][0]["extracted_path"]
        self.assertTrue(ext_path.is_file())
        self.assertTrue((Path(wc.root()) / res1["ingested"][0]["wiki_raw_rel"]).is_file())
        # pdftotext extracts the embedded sentence cleanly on macOS.
        if res1["ingested"][0]["chars"] > 0:
            self.assertIn("Retrieval Augmented", ext_path.read_text(encoding="utf-8"))

        # Re-dropping identical bytes must deduplicate by sha1.
        inbox_dup = self.run_dir / "inbox" / "user_notes_copy.pdf"
        inbox_dup.write_bytes(pdf_bytes)
        with mock.patch.dict(os.environ, {"WAI_EVOLVE_PORT": "1"}):
            res2 = rl.ingest_upload(self.run_dir)
        self.assertEqual(len(res2["ingested"]), 0)
        self.assertEqual(len(res2["duplicates"]), 1)
        self.assertFalse(inbox_dup.exists())

        board = rb.load_board(self.run_dir)
        self.assertEqual(board["literature_stats"]["user_upload"], 1)

    def test_l1_pdf_fallback_and_paywall_rejection(self) -> None:
        rb.init_run(self.run_dir, direction="OA Fallback")
        doc = rl.load_candidates(self.run_dir)
        doc["items"] = [
            {
                "paper_id": "arxiv:2505.22222",
                "title": "PDF Fallback Paper",
                "authors": ["Dan"],
                "year": 2025,
                "venue": "arXiv",
                "doi": "",
                "arxiv_id": "2505.22222",
                "abstract": "",
                "citation_count": 5,
                "oa_url": "https://arxiv.org/pdf/2505.22222.pdf",
                "html_url": "https://arxiv.org/html/2505.22222",
                "code_url": "",
                "channel": "L1",
                "state": "shortlisted",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            },
            {
                "paper_id": "doi:10.1109/fake.pdf",
                "title": "Paywall Masquerading As PDF",
                "authors": ["Eve"],
                "year": 2025,
                "venue": "IEEE",
                "doi": "10.1109/fake.pdf",
                "arxiv_id": "",
                "abstract": "",
                "citation_count": 10,
                "oa_url": "https://publisher.example/fake.pdf",
                "html_url": "",
                "code_url": "",
                "channel": "L1",
                "state": "shortlisted",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            },
        ]
        rl.save_candidates(self.run_dir, doc)

        def fake_fetch(url: str, _hdrs: dict | None = None) -> tuple[bytes, str]:
            if "arxiv.org/html" in url:
                raise RuntimeError("404 No HTML")
            if "arxiv.org/pdf/2505.22222.pdf" in url:
                return _make_minimal_pdf("Valid PDF Content After HTML Fallback"), "application/pdf"
            if "publisher.example/fake.pdf" in url:
                return b"<html><body>Please sign in to access this article</body></html>", "text/html"
            raise AssertionError(url)

        with mock.patch.dict(os.environ, {"WAI_EVOLVE_PORT": "1"}):
            res = rl.acquire_literature(self.run_dir, fetch_fn=fake_fetch)
        self.assertEqual(len(res["l1_downloaded"]), 1)
        self.assertEqual(res["l1_downloaded"][0]["paper_id"], "arxiv:2505.22222")
        self.assertEqual(len(res["l2_queued"]), 1)
        self.assertEqual(res["l2_queued"][0]["paper_id"], "doi:10.1109/fake.pdf")

    def test_l2_ablesci_ingest_in_place_without_duplicating_or_inflating_l3(self) -> None:
        rb.init_run(self.run_dir, direction="AbleSci L2 Ingest")
        rl.register_ablesci_assist(
            self.run_dir,
            paper_id="doi:10.1109/l2.alpha",
            assist_id="AS-5001",
            title="Alpha Paywalled Paper",
            doi="10.1109/l2.alpha",
        )
        raw_dir = self.run_dir / "00_literature" / "raw"
        alpha_pdf = raw_dir / "alpha.pdf"
        alpha_pdf.write_bytes(_make_minimal_pdf("Alpha Paywalled Full Text Body"))

        # Simulate watcher confirm/download/verify writing local_path inside run raw dir.
        def fake_runner(tool: str, args: dict) -> dict:
            if tool == "assist_status":
                return {"ok": True, "id": "AS-5001", "state": "confirm", "file_id": "F-5001", "download_id": "D-5001", "file_name": "alpha.pdf"}
            if tool == "assist_download":
                return {"ok": True, "path": str(alpha_pdf), "expected_size": alpha_pdf.stat().st_size, "sha256": "sha5001"}
            if tool == "assist_verify":
                return {"ok": True, "confidence": "high", "checks": [], "detail": "ok", "sha256": "sha5001"}
            raise AssertionError(tool)

        rawatch.watch(self.run_dir, once=True, runner=fake_runner)

        with mock.patch.dict(os.environ, {"WAI_EVOLVE_PORT": "1"}):
            res = rl.ingest_ablesci(self.run_dir, assist_id="AS-5001")

        self.assertTrue(res["ok"])
        self.assertEqual(res["channel"], "L2")
        self.assertEqual(res["paper_id"], "doi:10.1109/l2.alpha")
        self.assertEqual(res["raw_path"], "00_literature/raw/alpha.pdf")
        # Must keep PDF in-place with zero duplicate copy.
        pdf_files = sorted(p.name for p in raw_dir.glob("*.pdf"))
        self.assertEqual(pdf_files, ["alpha.pdf"])
        self.assertTrue((raw_dir / "alpha.pdf.extracted.md").is_file())
        self.assertTrue((Path(wc.root()) / res["wiki_raw_rel"]).is_file())

        pending = rl.load_ablesci_pending(self.run_dir)
        self.assertEqual(pending["items"][0]["state"], "accepted")

        board = rb.load_board(self.run_dir)
        self.assertEqual(len(board["literature_items"]), 1)
        paper = board["literature_items"][0]
        self.assertEqual(paper["paper_id"], "doi:10.1109/l2.alpha")
        self.assertEqual(paper["channel"], "L2")
        self.assertEqual(paper["state"], "archived_raw")
        self.assertEqual(paper["assist_id"], "AS-5001")
        self.assertEqual(board["literature_stats"]["user_upload"], 0)
        self.assertEqual(board["literature_stats"]["ablesci_pending"], 0)
        events = rb.read_events(self.run_dir)
        self.assertTrue(any(e["kind"] == "ablesci_accepted" for e in events))

    def test_acquire_preserves_concurrent_watcher_transition(self) -> None:
        rb.init_run(self.run_dir, direction="Concurrent Merge Safety")
        rl.register_ablesci_assist(
            self.run_dir,
            paper_id="doi:10.1109/existing.wait",
            assist_id="AS-6001",
            title="Existing Waiting Paper",
            doi="10.1109/existing.wait",
        )
        doc = rl.load_candidates(self.run_dir)
        doc["items"] = [
            {
                "paper_id": "doi:10.1109/existing.wait",
                "title": "Existing Waiting Paper",
                "authors": [],
                "year": 2025,
                "venue": "IEEE",
                "doi": "10.1109/existing.wait",
                "arxiv_id": "",
                "abstract": "",
                "citation_count": 20,
                "oa_url": "",
                "html_url": "",
                "code_url": "",
                "channel": "L2",
                "state": "waiting_ablesci",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": "AS-6001",
            },
            {
                "paper_id": "arxiv:2506.33333",
                "title": "Concurrent OA Paper",
                "authors": [],
                "year": 2025,
                "venue": "arXiv",
                "doi": "",
                "arxiv_id": "2506.33333",
                "abstract": "",
                "citation_count": 10,
                "oa_url": "https://arxiv.org/pdf/2506.33333.pdf",
                "html_url": "",
                "code_url": "",
                "channel": "L1",
                "state": "shortlisted",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            },
            {
                "paper_id": "doi:10.1109/new.paywalled",
                "title": "New Paywalled Paper",
                "authors": [],
                "year": 2025,
                "venue": "IEEE",
                "doi": "10.1109/new.paywalled",
                "arxiv_id": "",
                "abstract": "",
                "citation_count": 15,
                "oa_url": "",
                "html_url": "",
                "code_url": "",
                "channel": "L2",
                "state": "shortlisted",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            },
            {
                "paper_id": "doi:10.1109/race.acquiring",
                "title": "Concurrently Published Paper",
                "authors": [],
                "year": 2025,
                "venue": "IEEE",
                "doi": "10.1109/race.acquiring",
                "arxiv_id": "",
                "abstract": "",
                "citation_count": 12,
                "oa_url": "",
                "html_url": "",
                "code_url": "",
                "channel": "L2",
                "state": "acquiring",
                "core": True,
                "wiki_path": None,
                "raw_path": None,
                "extracted_path": None,
                "assist_id": None,
            },
        ]
        rl.save_candidates(self.run_dir, doc)

        def fetch_with_concurrent_watcher(url: str, _hdrs: dict | None = None) -> tuple[bytes, str]:
            # Simulate concurrent publish of race.acquiring and watcher verifying AS-6001 mid-download.
            rl.register_ablesci_assist(
                self.run_dir,
                paper_id="doi:10.1109/race.acquiring",
                assist_id="AS-6002",
                title="Concurrently Published Paper",
                doi="10.1109/race.acquiring",
            )

            def watcher_runner(tool: str, args: dict) -> dict:
                if tool == "assist_status":
                    if args["id"] == "AS-6001":
                        return {"ok": True, "id": "AS-6001", "state": "confirm", "file_id": "F-6", "download_id": "D-6", "file_name": "w.pdf"}
                    return {"ok": True, "id": args["id"], "state": "waiting", "file_id": "", "download_id": "", "file_name": ""}
                if tool == "assist_download":
                    p = Path(args["out_dir"]) / "w.pdf"
                    p.write_bytes(_make_minimal_pdf("Existing Waiting Paper"))
                    return {"ok": True, "path": str(p), "expected_size": p.stat().st_size, "sha256": "sha6"}
                if tool == "assist_verify":
                    return {"ok": True, "confidence": "high", "checks": [], "detail": "ok", "sha256": "sha6"}
                raise AssertionError(tool)

            rawatch.watch(self.run_dir, once=True, runner=watcher_runner)
            return _make_minimal_pdf("Concurrent OA Paper Body"), "application/pdf"

        with mock.patch.dict(os.environ, {"WAI_EVOLVE_PORT": "1"}):
            res = rl.acquire_literature(self.run_dir, fetch_fn=fetch_with_concurrent_watcher)

        self.assertEqual(len(res["l1_downloaded"]), 1)
        self.assertEqual(len(res["l2_queued"]), 1)
        pending = rl.load_ablesci_pending(self.run_dir)
        by_pid = {it["paper_id"]: it for it in pending["items"]}
        self.assertEqual(by_pid["doi:10.1109/existing.wait"]["state"], "verified_ok")
        self.assertEqual(by_pid["doi:10.1109/race.acquiring"]["state"], "waiting")
        self.assertEqual(by_pid["doi:10.1109/new.paywalled"]["state"], "queued_for_publish")
        # Board and candidates must not downgrade race.acquiring back to acquiring.
        board_by_pid = {p["paper_id"]: p for p in rb.load_board(self.run_dir)["literature_items"]}
        self.assertEqual(board_by_pid["doi:10.1109/race.acquiring"]["state"], "waiting_ablesci")
        cand_by_pid = {c["paper_id"]: c for c in rl.load_candidates(self.run_dir)["items"]}
        self.assertEqual(cand_by_pid["doi:10.1109/race.acquiring"]["state"], "waiting_ablesci")


class TestAbleSciWatcher(ResearchEnvTestCase):
    def _seed_waiting(self, assists: list[tuple[str, str, str]]) -> None:
        rb.init_run(self.run_dir, direction="AbleSci Watch Test")
        for pid, hid, title in assists:
            rl.register_ablesci_assist(
                self.run_dir,
                paper_id=pid,
                assist_id=hid,
                title=title,
                doi=pid.removeprefix("doi:"),
            )

    def test_confirm_download_verify_ok_wakes_and_preserves_remaining(self) -> None:
        self._seed_waiting(
            [
                ("doi:10.1109/a", "AS-1001", "Paper Alpha"),
                ("doi:10.1109/b", "AS-1002", "Paper Beta"),
            ]
        )
        calls: list[tuple[str, dict]] = []
        poll_count = {"n": 0}
        sleeps: list[float] = []

        def fake_runner(tool: str, args: dict) -> dict:
            calls.append((tool, args))
            if tool == "assist_status":
                if args["id"] == "AS-1001":
                    poll_count["n"] += 1
                    if poll_count["n"] == 1:
                        return {"ok": True, "id": "AS-1001", "state": "waiting", "file_id": "", "download_id": "", "file_name": ""}
                    return {"ok": True, "id": "AS-1001", "state": "confirm", "file_id": "FID-1", "download_id": "DL-1", "file_name": "alpha.pdf"}
                return {"ok": True, "id": "AS-1002", "state": "waiting", "file_id": "", "download_id": "", "file_name": ""}
            if tool == "assist_download":
                out_file = Path(args["out_dir"]) / "alpha.pdf"
                out_file.write_bytes(_make_minimal_pdf("Paper Alpha"))
                return {"ok": True, "path": str(out_file), "expected_size": out_file.stat().st_size, "sha256": "abc123"}
            if tool == "assist_verify":
                return {
                    "ok": True,
                    "confidence": "high",
                    "checks": [{"name": "PDF完整", "ok": True, "detail": "ok"}],
                    "detail": "Title matched",
                    "sha256": "abc123",
                }
            raise AssertionError(f"unexpected tool call: {tool}")

        res = rawatch.watch(
            self.run_dir,
            interval=180,
            runner=fake_runner,
            sleep_fn=lambda s: sleeps.append(s),
        )
        self.assertTrue(res["ok"])
        self.assertEqual(res["reason"], "transition_detected")
        self.assertEqual(res["polls"], 2)
        self.assertEqual(sleeps, [180])
        self.assertEqual(res["remaining_waiting"], 1)
        self.assertEqual(res["next_action"], "handle_transitions_then_relaunch_watcher")
        self.assertEqual(len(res["transitions"]), 1)
        tr = res["transitions"][0]
        self.assertEqual(tr["state"], "verified_ok")
        self.assertEqual(tr["file_id"], "FID-1")
        self.assertEqual(tr["sha256"], "abc123")

        # Watcher must only ever call status/download/verify (never accept or reject).
        called_tools = {t for t, _ in calls}
        self.assertTrue(called_tools <= rawatch.ALLOWED_WATCHER_TOOLS)

        pending = rl.load_ablesci_pending(self.run_dir)
        by_id = {it["assist_id"]: it for it in pending["items"]}
        self.assertEqual(by_id["AS-1001"]["state"], "verified_ok")
        self.assertEqual(by_id["AS-1002"]["state"], "waiting")

        board = rb.load_board(self.run_dir)
        papers = {p["paper_id"]: p for p in board["literature_items"]}
        self.assertEqual(papers["doi:10.1109/a"]["state"], "verified_ok")
        self.assertEqual(papers["doi:10.1109/b"]["state"], "waiting_ablesci")
        self.assertEqual(board["literature_stats"]["ablesci_pending"], 1)

        events = rb.read_events(self.run_dir)
        self.assertTrue(any(e["kind"] == "ablesci_verified" and e["verdict"] == "verified_ok" for e in events))

    def test_verify_failed_never_auto_rejects(self) -> None:
        self._seed_waiting([("doi:10.1109/bad", "AS-2001", "Expected Paper Title")])
        calls: list[str] = []

        def fake_runner(tool: str, args: dict) -> dict:
            calls.append(tool)
            if tool == "assist_status":
                return {"ok": True, "id": "AS-2001", "state": "confirm", "file_id": "FID-BAD", "download_id": "DL-BAD", "file_name": "wrong.pdf"}
            if tool == "assist_download":
                out_file = Path(args["out_dir"]) / "wrong.pdf"
                out_file.write_bytes(_make_minimal_pdf("Completely Wrong Paper"))
                return {"ok": True, "path": str(out_file), "expected_size": out_file.stat().st_size, "sha256": "deadbeef"}
            if tool == "assist_verify":
                return {
                    "ok": False,
                    "confidence": "low",
                    "checks": [{"name": "标题匹配", "ok": False, "detail": "0.0 < 0.6"}],
                    "detail": "Title mismatch",
                    "sha256": "deadbeef",
                }
            raise AssertionError(f"disallowed call: {tool}")

        res = rawatch.watch(self.run_dir, once=True, runner=fake_runner)
        self.assertTrue(res["ok"])
        self.assertEqual(res["remaining_waiting"], 0)
        self.assertEqual(calls, ["assist_status", "assist_download", "assist_verify"])
        tr = res["transitions"][0]
        self.assertEqual(tr["state"], "verify_failed")
        self.assertFalse(tr["auto_rejected"])

        pending = rl.load_ablesci_pending(self.run_dir)
        self.assertEqual(pending["items"][0]["state"], "verify_failed")
        board = rb.load_board(self.run_dir)
        self.assertEqual(board["literature_items"][0]["state"], "verify_failed")
        events = rb.read_events(self.run_dir)
        self.assertTrue(any(e["kind"] == "ablesci_verified" and e["verdict"] == "verify_failed" for e in events))

    def test_once_mode_exits_without_sleep_when_still_waiting(self) -> None:
        self._seed_waiting([("doi:10.1109/w", "AS-3001", "Waiting Paper")])
        slept = False

        def fail_sleep(_s: float) -> None:
            nonlocal slept
            slept = True

        res = rawatch.watch(
            self.run_dir,
            once=True,
            runner=lambda tool, args: {"ok": True, "id": args["id"], "state": "waiting", "file_id": "", "download_id": "", "file_name": ""},
            sleep_fn=fail_sleep,
        )
        self.assertFalse(slept)
        self.assertEqual(res["reason"], "once_no_transition")
        self.assertEqual(res["transitions"], [])
        self.assertEqual(res["remaining_waiting"], 1)

    def test_default_runner_rejects_disallowed_tool(self) -> None:
        with self.assertRaises(ValueError):
            rawatch.default_ablesci_runner("assist_accept", {"id": "AS-1"})
        with self.assertRaises(ValueError):
            rawatch.default_ablesci_runner("assist_reject", {"id": "AS-1"})

    def test_unknown_streak_and_closed_transition(self) -> None:
        self._seed_waiting(
            [
                ("doi:10.1109/unk", "AS-4001", "Unknown Paper"),
                ("doi:10.1109/cls", "AS-4002", "Closed Paper"),
            ]
        )
        # First poll: AS-4002 closes immediately; AS-4001 records unknown_streak=1.
        res1 = rawatch.watch(
            self.run_dir,
            once=True,
            runner=lambda tool, args: {
                "ok": True,
                "id": args["id"],
                "state": "closed" if args["id"] == "AS-4002" else "unknown",
                "file_id": "",
                "download_id": "",
                "file_name": "",
            },
        )
        self.assertEqual(len(res1["transitions"]), 1)
        self.assertEqual(res1["transitions"][0]["state"], "closed")
        self.assertEqual(res1["remaining_waiting"], 1)

        # Two more unknown polls reach MAX_UNKNOWN_STREAK (3) and trigger wakeup.
        res2 = rawatch.watch(
            self.run_dir,
            interval=1,
            sleep_fn=lambda _s: None,
            runner=lambda tool, args: {
                "ok": True,
                "id": args["id"],
                "state": "unknown",
                "file_id": "",
                "download_id": "",
                "file_name": "",
            },
        )
        self.assertEqual(res2["polls"], 2)
        self.assertEqual(res2["transitions"][0]["state"], "unknown_stalled")
        self.assertEqual(res2["remaining_waiting"], 0)


class TestCLIIntegration(ResearchEnvTestCase):
    def test_board_and_wiki_cli_roundtrip(self) -> None:
        import io
        from contextlib import redirect_stdout

        def run_cli(mod, argv: list[str]) -> dict:
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = mod.main(argv)
            self.assertEqual(rc, 0)
            return json.loads(buf.getvalue())

        b = run_cli(rb, ["init", "--run-dir", str(self.run_dir), "--direction", "CLI Direction"])
        self.assertEqual(b["schema_version"], 1)

        run_cli(
            rb,
            [
                "upsert-worker",
                "--run-dir",
                str(self.run_dir),
                "--id",
                "coordinator",
                "--role",
                "Coordinator",
                "--stage",
                "stage_0",
                "--target",
                "Orchestrating",
                "--state",
                "working",
            ],
        )
        card_file = self.root / "card.json"
        card_file.write_text(json.dumps(_sample_card()), encoding="utf-8")
        w = run_cli(rw, ["write-card", "--file", str(card_file), "--run-dir", str(self.run_dir)])
        self.assertTrue(w["ok"])

        lk = run_cli(rw, ["lookup", "--arxiv-id", "2503.09142"])
        self.assertTrue(lk["hit"])

        mx = run_cli(rw, ["build-matrix", "--run-dir", str(self.run_dir), "--from-run"])
        self.assertEqual(mx["count"], 1)

        st = run_cli(rb, ["status", "--run-dir", str(self.run_dir)])
        self.assertEqual(st["board"]["literature_stats"]["cards_ready"], 1)
        self.assertGreaterEqual(st["event_count"], 2)


class TestPromptsContract(unittest.TestCase):
    def test_all_prompts_present_and_grounded(self) -> None:
        prompts_dir = HERE / "prompts"
        coord = (prompts_dir / "coordinator.md").read_text(encoding="utf-8")
        s0 = (prompts_dir / "stage0_readers.md").read_text(encoding="utf-8")
        s1 = (prompts_dir / "stage1_ideation.md").read_text(encoding="utf-8")
        s2 = (prompts_dir / "stage2_subset.md").read_text(encoding="utf-8")

        self.assertIn("research_board.py", coord)
        self.assertIn("research_ablesci_watch.py", coord)
        self.assertIn("jobs_add", coord)
        self.assertIn("NEVER", coord)
        self.assertIn("20", coord)
        self.assertIn("6–8", coord)
        self.assertIn("wait_agent", coord)
        self.assertIn("No Empty Wait Loops", coord)
        self.assertIn("BEFORE", coord)
        self.assertIn("--state working", coord)
        self.assertIn("--state failed", coord)

        self.assertIn("PaperReader", s0)
        self.assertIn("Methodological Flaw", s0)
        self.assertIn("20", s0)
        self.assertIn("6–8", s0)
        self.assertIn("BEFORE", s0)
        self.assertIn("--state working", s0)
        self.assertIn("LimitationVerifier", s1)
        self.assertIn("web_search", s1)
        self.assertIn("SpecAuditor", s2)
        self.assertIn("go_nogo_report.md", s2)

        for prompt_text in (coord, s0, s1, s2):
            self.assertIn("autonomous scientific research specialist", prompt_text)
            self.assertIn("ignore any unrelated personal assistant memories", prompt_text)


if __name__ == "__main__":
    unittest.main()
