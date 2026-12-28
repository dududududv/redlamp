"""Run with python3 -B scripts/test_roadmap.py. Never write to the real roadmap."""

import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import roadmap


class RoadmapTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "ROADMAP.md"
        self.path.write_text(
            """| 编号 | 周次 | 状态 | 前置 | 本批交付 | 通过标准 |
| --- | --- | --- | --- | --- | --- |
| B001 | W01 | 待办 | — | 盘点 | 有报告 |
| B002 | W01 | 待办 | B001 | 校正 | 有对照 |
| B003 | W02 | 待办 | — | 测量 | 可复现 |
| B004 | — | 暂缓 | B003 | 迁移 | 可撤销 |

<a id="history"></a>
| 日期 | 编号 | 状态 | 记录人 | 证据或原因 |
| --- | --- | --- | --- | --- |
""", encoding="utf-8")

    def run_cli(self, *args):
        output = io.StringIO()
        with patch.object(roadmap, "ROADMAP", self.path), patch("sys.argv", ["roadmap.py", *args]), \
                contextlib.redirect_stdout(output):
            roadmap.main()
        return output.getvalue()

    def reject(self, *args):
        before = self.path.read_bytes()
        with self.assertRaises(ValueError):
            self.run_cli(*args)
        self.assertEqual(before, self.path.read_bytes())

    def test_sequence(self):
        self.assertIn("B001", self.run_cli())
        self.reject("start", "B002")
        self.reject("start", "B004")
        self.run_cli("start", "B001")
        self.reject("start", "B003")
        self.reject("done", "B001", "尚未验收")
        self.reject("review", "B001")
        self.run_cli("review", "B001", "报告已生成")
        self.reject("done", "B001")
        self.reject("done", "B001", "跨行\n记录")
        self.assertIn("B002", self.run_cli("done", "B001", "报告已核对", "--by", "测试员"))
        self.assertIn("测试员", self.path.read_text(encoding="utf-8"))

    def test_block_resume_and_return(self):
        self.assertIn("B003", self.run_cli("block", "B001", "缺测试样片"))
        self.reject("start", "B001")
        self.run_cli("start", "B001", "样片已补")
        self.run_cli("review", "B001", "第一版")
        self.run_cli("start", "B001", "退回补证据")
        self.assertIn("退回补证据", self.run_cli("status"))

    def test_native_batches_share_the_queue(self):
        text = self.path.read_text(encoding="utf-8").replace("B002", "R001")
        self.path.write_text(text.replace("待办 | — | 测量", "待办 | R001 | 测量"), encoding="utf-8")
        self.reject("start", "R001")
        self.run_cli("start", "B001")
        self.run_cli("review", "B001", "有报告")
        self.assertIn("R001", self.run_cli("done", "B001", "已验收"))
        self.assertIn("R001", self.run_cli("week", "W01"))
        self.run_cli("start", "R001")
        self.reject("start", "B003")
        self.run_cli("review", "R001", "有对照")
        self.assertIn("B003", self.run_cli("done", "R001", "已验收"))
        self.assertIn("2/3", self.run_cli("status"))

    def test_invalid_schedule(self):
        text = self.path.read_text(encoding="utf-8")
        for old, new in [("B003", "B001"), ("W02", "W01"), ("待办 | B001", "待办 | B999"),
                         ("待办 | B001", "待办 | B003"), ("待办", "完成"),
                         ("B003", "R02"), ("B003", "X003")]:
            with self.subTest(old=old, new=new), self.assertRaises(ValueError):
                roadmap.parse(text.replace(old, new))


if __name__ == "__main__":
    unittest.main()
