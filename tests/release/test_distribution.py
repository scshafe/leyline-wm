"""Distribution safety checks that never access the Keychain or Apple."""
import hashlib
import json
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]/'scripts/release'))
import distribution as release


class Distribution(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.repo = release.POLICY['public_repository']

    def test_full_identity_and_fingerprint_only(self):
        label = 'Developer ID Application: Sample (A123456789)'
        key = 'A'*40
        data = f'  1) {key} "{label}"\n  2) {"B"*40} "Apple Development: Sample (A123456789)"'
        for selector in [label, key.lower()]:
            self.assertEqual(release.resolve_identity(selector, data), key)
        for selector in ['-', '', 'Sample', 'B'*40, 'Apple Development: Sample (A123456789)']:
            with self.assertRaises(RuntimeError):
                release.resolve_identity(selector, data)
        with self.assertRaises(RuntimeError):
            release.resolve_identity(label, data+data)

    @patch('distribution.command')
    def test_invalid_sdk_is_never_executed(self, command):
        archive = self.root/'sdk.tar.xz'
        archive.write_bytes(b'unexpected')
        with self.assertRaises(RuntimeError):
            release.unpack_sdk(archive, self.root/'sdk')
        command.assert_not_called()

    @patch('distribution.command')
    def test_apple_rejection_stops_before_stapling(self, command):
        for status in ['Invalid', 'In Progress', None]:
            command.reset_mock()
            command.return_value = json.dumps({'id': 'test', 'status': status})
            with self.assertRaises(RuntimeError):
                release.notarize(self.root/'Leyline.dmg', 'profile')
            self.assertEqual(command.call_count, 1)

    @patch('distribution.command')
    def test_distinct_submissions_and_gatekeeper(self, command):
        command.return_value = '{"id":"test","status":"Accepted"}'
        for name in ['Leyline.app','Leyline Recovery.app','Leyline.dmg']:
            release.notarize(self.root/name, 'profile')
        uploads = [c.args[3] for c in command.call_args_list if 'submit' in c.args]
        self.assertEqual(len(set(uploads)), 3)
        self.assertTrue(all(p.parent != self.root for p in uploads if p.suffix == '.zip'))
        for flag in ['staple', 'validate', '--assess']:
            self.assertEqual(sum(flag in c.args for c in command.call_args_list), 3)

    @patch('distribution.command')
    def test_disk_image_staging_does_not_leak_into_app_zip(self, command):
        release.image(self.root/'Leyline.app', self.root/'Leyline.dmg', None)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_only_production_bundle_has_feed(self):
        sdk = self.root/'sdk'
        (sdk/'Sparkle.framework').mkdir(parents=True)
        (sdk/'LICENSE').touch()
        helper = self.root/'Recovery.app'
        helper.mkdir()
        for preview in [True, False]:
            app = self.root/str(preview)
            info = app/'Contents/Info.plist'
            (info.parent/'Resources').mkdir(parents=True)
            info.write_bytes(plistlib.dumps({'CFBundleIdentifier':'org.leyline'}))
            release.configure(app, helper, sdk, self.repo, preview)
            data = plistlib.loads(info.read_bytes())
            if preview:
                self.assertEqual(data['CFBundleIdentifier'], 'org.leyline.preview')
                self.assertNotIn('SUFeedURL', data)
            else:
                self.assertTrue(data['SURequireSignedFeed'] and data['SUVerifyUpdateBeforeExtraction'])
                self.assertTrue(data['SURequireFeedBundleIdentifier'])
                self.assertEqual(data['SUPublicEDKey'], release.POLICY['update_public_key'])
                self.assertTrue(data['SUFeedURL'].startswith(self.repo+'/'))

    def test_cask_uses_final_image_checksum(self):
        dmg = self.root/'leyline-1.3.0-macos-universal.dmg'
        dmg.write_bytes(b'stapled')
        cask = release.cask(dmg, '1.3.0', self.repo).read_text()
        self.assertIn(hashlib.sha256(dmg.read_bytes()).hexdigest(), cask)
        self.assertIn('/v#{version}/leyline-#{version}-macos-universal.dmg', cask)
        self.assertNotIn('zap ', cask)

    def test_trace_reports_counts_and_nearest_ranks_without_identifiers(self):
        from trace_summary import summarize
        events = [dict(kind='completion', origin='pointer', ok=True, source_receipt_uptime_ns=1,
                       uptime_ns=1+n*1_000_000, request_id='private') for n in range(1,101)]
        events.extend([dict(kind='completion', uptime_ns=3), dict(kind='admission')])
        result = summarize({'events': events, 'dropped_events': 2})
        self.assertEqual(result['groups'], [dict(origin='pointer', outcome='success', count=100,
                                                p50_ms=50, p95_ms=95, p99_ms=99)])
        self.assertEqual(result['invalid_timestamps'], 1)
        self.assertEqual(result['dropped_events'], 2)
        self.assertNotIn('private', json.dumps(result))

    def test_tap_origin_is_counted_as_keyboard(self):
        from trace_summary import summarize
        event = dict(kind='completion', origin='input', source_receipt_uptime_ns=1, uptime_ns=2, status='accepted')
        self.assertEqual(summarize({'events':[event]})['groups'][0]['origin'], 'keyboard')

    def test_trace_uses_terminal_status_when_ok_is_missing(self):
        from trace_summary import summarize
        events = [dict(kind='completion', source_receipt_uptime_ns=1, uptime_ns=2, status=status, ok=ok)
                  for status, ok in [('accepted', None), ('noop', None), ('failed', None),
                                     ('refused', None), ('accepted', False)]]
        groups = summarize({'events': events})['groups']
        self.assertEqual({g['outcome']:g['count'] for g in groups}, {'success':2, 'unsuccessful':3})

    def test_license_name_does_not_exempt_an_arbitrary_email(self):
        from privacy_audit import audit
        path = self.root/'Leyline.app/Contents/Resources/Sparkle-LICENSE.txt'
        path.parent.mkdir(parents=True)
        path.write_text('contact' + chr(64) + 'private.test')
        self.assertEqual(audit(self.root)[0]['code'], 'personal_email')
