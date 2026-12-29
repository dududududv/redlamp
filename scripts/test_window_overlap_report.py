"""Run with python3 -B scripts/test_window_overlap_report.py."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class OverlapTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.tool = Path(__file__).with_name('window-overlap-report.py')

    def log(self, name, peak, reverse=True):
        path = self.root / name
        lines = ['sample 0 9000 9000', 'queued 5 tiff 1', f'sample 1 {peak - 10} 10', 'sample 2 10 80']
        if reverse:
            lines.extend(['back 1', 'back 2', 'back 3', 'back 4', 'settled true'])
        lines.extend(['export-finished', 'sample 3 9000 9000'])
        lines.extend('pixel SHA256 digest: ' + str(i) * 64 for i in range(5))
        lines.extend(['verified 5 cancelled 0', 'PASS window false'])
        path.write_text('\n'.join(lines))
        return path

    def test_gates_peak_between_queue_and_end_on_same_sample(self):
        old = self.log('old', 1000)
        new = self.log('new', 900)
        idle = self.log('idle', 930, False)

        def status():
            result = subprocess.run([sys.executable, str(self.tool), old, new, '--background', idle],
                                    capture_output=True, text=True)
            return result.returncode

        self.assertEqual(status(), 0)
        original = new.read_text()
        for bad in ('back 4', 'settled true', 'export-finished', 'verified 5', 'PASS', '5 tiff', '2' * 64):
            new.write_text(original.replace(bad, ''))
            self.assertNotEqual(status(), 0, bad)
        self.log('new', 901)
        self.assertNotEqual(status(), 0)
        self.log('new', 800)
        idle.write_text(idle.read_text().replace('3' * 64, 'a' * 64))
        self.assertNotEqual(status(), 0)


if __name__ == '__main__':
    unittest.main()
