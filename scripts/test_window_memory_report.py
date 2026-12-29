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

    def test_qualify_checks_each_camera_cache_hit_and_combined_peak(self):
        self.script = Path(__file__).resolve().with_name('window-performance-report.py')
        path = self.root / 'window'
        cameras = ('ILCE-7CR', 'ILCE-7M5')
        visits = [i * 17 % 64 for i in range(64)] + [48] + [47, 48] * 32 + [0, 1]
        lines = [f'sample 0 {3000 << 20} {71 << 20}']
        for i, index in enumerate(visits):
            mode = 'warm' if 65 <= i < 129 else 'cold'
            m = cameras[index % 2]
            suffix = 'true 40 40' if mode == 'warm' else 'false 130 400'
            lines.append(f'visit {mode} {index} {m} {suffix}')
            if i < 64:
                lines.append(f'provisional {index} 956 637 1.2')
        for m in cameras:
            lines.append(f'interact {m}')
            for drag in ['exposure', 'shadows', 'mask']:
                lines.append(f'drag {drag} rendered 900 observed 890 updates 1200 fps 89 '
                             'p95ms 13 missed60 2 energy_nj 125000000')
            lines.extend([f'idle single-{m} 30', 'sample 2 1000 5000', f'native {m} 72',
                          f'exporting {m}', f'sample 3 {3500 << 20} 5000', f'exported {m} 602'])
        data = '\n'.join(lines + ['idle finalgrid 30', 'sample 5 1000 5000', 'PASS test'])
        path.write_text(data)
        result = self.report(path)
        self.assertEqual(result.returncode, 0, result.stderr)
        for bad in [data.replace('true', 'false', 1),
                    data.replace('ILCE-7M5 false 130', 'ILCE-7M5 false 150', 2),
                    data.replace(f'{71 << 20}', f'{72 << 20}'),
                    data.replace('637 1.2', '637 3.0', 1),
                    data.replace('fps 89', 'fps 59', 1), data.replace('fps 89', 'fps nan', 1)]:
            path.write_text(bad)
            self.assertNotEqual(self.report(path).returncode, 0)

    def test_cycle_requires_all_frames_and_three_idle_readings(self):
        path = self.root / 'cycle'
        lines = []
        for r in (1, 2, 3):
            lines.extend(f'frame {r} {n} arw 200 1' for n in range(1, 101))
            lines.extend([f'group {r} 100 230', f'idle round{r} 30', 'sample 1 99000 1000'])
        data = '\n'.join(lines + ['idle finalgrid 30', 'sample 2 99000 1000', 'PASS test'])
        path.write_text(data)
        self.assertEqual(self.report('--cycle', path).returncode, 0)
        for bad in [data.replace('frame 2 100', 'frame 2 99'), data.replace('idle round2 30', ''),
                    data.replace('round3 30\nsample 1 99000', 'round3 30\nsample 1 105000')]:
            path.write_text(bad)
            self.assertNotEqual(self.report('--cycle', path).returncode, 0)

    def test_thousand_requires_every_save_export_and_undo_and_recomputes_probe(self):
        path = self.root / 'edit'
        probe = json.dumps([100] * 25)
        lines = [f'probe begin 100 100 {probe}']
        for n in range(1, 1001):
            lines.append(f'frame 1 {n} arw 200 1')
            if n % 50 == 0:
                lines.append(f'export {n} {int(n % 100 == 50)} 2048 1365')
            if n % 100 == 0:
                lines.extend([f'group 1 {n} 230', 'sample 0 123456 65432', f'saved {n}',
                              'settled 95', 'sample 0 123456 123', 'detail drawn'])
        lines.extend(['idle undo 30', 'sample 1 500000 60000', 'sync', 'undo', 'verified 1000',
                      f'probe end 100 100 {probe}', 'idle finalgrid 30', 'sample 2 500000 60000', 'PASS'])
        data = '\n'.join(lines)
        path.write_text(data)
        self.assertEqual(self.report('--thousand', path).returncode, 0)
        for bad in [data.replace('saved 100', 'saved 90', 1), data.replace('export 50 1', 'export 50 0'),
                    data.replace('sample 0 123456 123', '', 1),
                    data.replace('123456 123', f'{3072 << 20} 123', 1),
                    data.replace('verified 1000', ''), data.replace('undo', 'skip'),
                    data.replace('probe end 100 100 [100, 100,', 'probe end 100 100 [111, 111,')]:
            path.write_text(bad)
            self.assertNotEqual(self.report('--thousand', path).returncode, 0)

    def test_grid_limit_combines_processes_at_the_same_instant(self):
        path = self.root / 'grid'
        for decoder, expected in [(19, 0), (20, 1), (21, 1)]:
            path.write_text(f'sample 0 {100 << 20} {100 << 20}\nidle finalgrid 30\n'
                            f'sample 1 {480 << 20} {decoder << 20}\nPASS test\n')
            self.assertEqual(self.report(path).returncode, expected)


if __name__ == '__main__':
    unittest.main()
