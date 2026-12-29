"""Run with python3 -B scripts/test_window_memory_report.py."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class WindowReportTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.script = Path(__file__).with_name('window-memory-report.py')

    def report(self, *args):
        return subprocess.run([sys.executable, str(self.script), *args], capture_output=True, text=True)

    def timing(self, name, times, *, warm=1, complete=True):
        path = self.root / name
        with path.open('w') as stream:
            for index, lap in enumerate([[warm] * 99, times[:99], times[99:198], times[198:]]):
                # Deliberately bogus printed percentiles. Compare the underlying samples.
                print('timed', index, 0, 0, json.dumps(lap), file=stream)
            if complete:
                print('PASS test', file=stream)
        return path

    def test_latency_pools_samples_excludes_warmup_and_accepts_boundary(self):
        old = self.timing('old', [100] * 297)
        current = self.timing('current', [110] * 283 + [400] * 14, warm=1000)
        result = self.report('--speed', old, current)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('+10.00%', result.stdout)
        slow = self.timing('slow', [100] * 282 + [111] * 15)
        result = self.report('--speed', old, slow)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('over budget', result.stderr)

    def test_incomplete_and_invalid_measurements_fail(self):
        old = self.timing('old', [100] * 297)
        for times, done in [([1] * 296, True), ([1] * 297, False), ([1] * 296 + [float('nan')], True)]:
            current = self.timing('current', times, complete=done)
            self.assertNotEqual(self.report('--speed', old, current).returncode, 0)

    def test_grid_limit_combines_processes_at_the_same_instant(self):
        path = self.root / 'grid'
        for decoder, expected in [(19, 0), (20, 1), (21, 1)]:
            path.write_text(f'sample 0 {100 << 20} {100 << 20}\nidle finalgrid 30\n'
                            f'sample 1 {480 << 20} {decoder << 20}\nPASS test\n')
            self.assertEqual(self.report(path).returncode, expected)


if __name__ == '__main__':
    unittest.main()
