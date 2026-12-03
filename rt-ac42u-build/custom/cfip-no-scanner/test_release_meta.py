#!/usr/bin/env python3
"""Release names must follow version metadata and build date, never a UI literal."""
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

HERE = Path(__file__).resolve().parent


class ReleaseMetadataTests(unittest.TestCase):
    def metadata(self, **overrides):
        env = {k: v for k, v in os.environ.items() if k not in ('CFIP_VERSION', 'CFIP_BUILD_DATE', 'SOURCE_DATE_EPOCH')}
        env.update(overrides)
        code = 'import json,release_meta as m;print(json.dumps([m.VERSION,m.DISPLAY_NAME,m.ARCHIVE_NAME,m.ZIP_DATE]))'
        return subprocess.run([sys.executable, '-c', code], cwd=HERE, env=env, text=True, capture_output=True)

    def test_default_date_follows_build_clock(self):
        before = datetime.now(timezone.utc).strftime('%Y.%m.%d')
        r = self.metadata()
        after = datetime.now(timezone.utc).strftime('%Y.%m.%d')
        self.assertEqual(r.returncode, 0, r.stderr)
        version, title, name, stamp = json.loads(r.stdout)
        self.assertIn(version.split('-', 1)[1], [before, after])
        self.assertEqual(title, 'CF 优选 IP [' + version + ']')
        self.assertEqual(name, 'CFIP-' + version + '-no-scanner.zip')

    def test_version_and_date_are_single_source(self):
        r = self.metadata(CFIP_VERSION='12.3.4', CFIP_BUILD_DATE='2027-01-05')
        self.assertEqual(r.returncode, 0, r.stderr)
        version, title, name, stamp = json.loads(r.stdout)
        self.assertEqual(version, 'v12.3.4-2027.01.05')
        self.assertEqual(title, 'CF 优选 IP [v12.3.4-2027.01.05]')
        self.assertEqual(stamp, [2027, 1, 5, 0, 0, 0])

    def test_source_date_epoch_is_reproducible(self):
        r = self.metadata(SOURCE_DATE_EPOCH='1796169600')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(json.loads(r.stdout)[0].endswith('-2026.12.02'))

    def test_bad_version_or_date_fails_before_build(self):
        for env in [dict(CFIP_VERSION='bad'), dict(CFIP_BUILD_DATE='2027-02-30')]:
            self.assertNotEqual(self.metadata(**env).returncode, 0)


if __name__ == '__main__':
    unittest.main(verbosity=2)
