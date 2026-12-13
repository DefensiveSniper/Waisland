"""profile_graph.py 的只读向量关系测试。"""
from __future__ import annotations

import array
import os
import sqlite3
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import profile_graph as graph


class ProfileGraphTests(unittest.TestCase):
    """验证只读加载、相似度筛选和稀疏度限制。"""

    def test_load_fact_vectors_reads_only_fact_rows(self) -> None:
        """只加载 fact 行，并保持向量维度。"""
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "index.sqlite")
            connection = sqlite3.connect(path)
            connection.execute(
                "CREATE TABLE vectors(id TEXT, kind TEXT, dim INTEGER, vec BLOB)"
            )
            connection.execute(
                "INSERT INTO vectors VALUES(?,?,?,?)",
                ("fact-a", "fact", 2, array.array("f", [1.0, 0.0]).tobytes()),
            )
            connection.execute(
                "INSERT INTO vectors VALUES(?,?,?,?)",
                ("entity-a", "entity", 2, array.array("f", [1.0, 0.0]).tobytes()),
            )
            connection.commit()
            connection.close()

            rows = graph.load_fact_vectors(path)

            self.assertEqual([row[0] for row in rows], ["fact-a"])
            self.assertEqual(list(rows[0][1]), [1.0, 0.0])

    def test_semantic_links_apply_threshold_and_degree_limit(self) -> None:
        """低相似关系被过滤，每个节点最多保留指定数量的强关系。"""
        vectors = [
            ("a", array.array("f", [1.0, 0.0])),
            ("b", array.array("f", [0.99, 0.1])),
            ("c", array.array("f", [0.98, 0.2])),
            ("d", array.array("f", [0.0, 1.0])),
        ]

        links = graph.semantic_links(vectors, min_score=0.8, max_degree=1, max_edges=10)

        self.assertEqual(len(links), 1)
        self.assertNotIn("d", {links[0]["source_id"], links[0]["target_id"]})
        self.assertGreater(links[0]["score"], 0.99)


if __name__ == "__main__":
    unittest.main()
