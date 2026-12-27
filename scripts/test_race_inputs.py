import struct
import tempfile
import unittest
from pathlib import Path

from race_inputs import scan, status


class RaceInputsTests(unittest.TestCase):
    def test_truncated_tiled_image_and_link(self):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            f = root / "sample.ARW"
            f.touch()
            self.assertEqual(status(f), "empty")
            f.write_bytes(b"II*\0")
            self.assertEqual(status(f), "unreadable directory")
            tags = {256: 512, 257: 512, 258: 14, 322: 512, 323: 512, 324: 128, 325: 8}
            data = struct.pack("<2sHIH", b"II", 42, 8, len(tags))
            for tag, value in tags.items():
                data += struct.pack("<HHII", tag, 4, 1, value)
            data = data.ljust(136, b"\0")
            f.write_bytes(data[:-1])
            self.assertEqual(status(f), "tile past end")
            f.write_bytes(data)
            (root / "link.ARW").symlink_to(f)
            self.assertEqual(scan(root), [(f, "ok")])


if __name__ == "__main__":
    unittest.main()
