import pathlib
import plistlib
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class ReleaseOnePackagingTests(unittest.TestCase):
    def test_stable_version_and_url_dispatch(self):
        info = plistlib.loads((ROOT / 'Sources/WonderBox/Resources/Info.plist').read_bytes())
        self.assertEqual(info['CFBundleShortVersionString'], '1.2.5')
        self.assertEqual(info['CFBundleVersion'], '125')
        self.assertIn('wonderbox', info['CFBundleURLTypes'][0]['CFBundleURLSchemes'])

    def test_login_item_identity_and_background_mode(self):
        info = plistlib.loads((ROOT / 'Sources/WonderUninstallWatcher/Resources/Info.plist').read_bytes())
        app = plistlib.loads((ROOT / 'Sources/WonderBox/Resources/Info.plist').read_bytes())
        for key in ['CFBundleShortVersionString', 'CFBundleVersion']:
            self.assertEqual(info[key], app[key])
        self.assertEqual(info['CFBundleIdentifier'], 'com.wondercraft.WonderBox.UninstallWatcher')
        self.assertEqual(info['CFBundleExecutable'], 'WonderUninstallWatcher')
        self.assertTrue(info['LSUIElement'])
        source = (ROOT / 'Sources/WonderBox/Services/UninstallWatcherController.swift').read_text()
        self.assertIn(info['CFBundleIdentifier'], source)

    def test_updater_fallback_matches_release_metadata(self):
        info = plistlib.loads((ROOT / 'Sources/WonderBox/Resources/Info.plist').read_bytes())
        source = (ROOT / 'Sources/WonderBox/Services/UpdateController.swift').read_text()
        self.assertIn('?? "' + info['CFBundleShortVersionString'] + '"', source)
        self.assertIn('?? "' + info['CFBundleVersion'] + '"', source)

    def test_helper_is_embedded_and_signed_before_parent(self):
        source = (ROOT / 'scripts/package_app.sh').read_text()
        self.assertIn('Library/LoginItems/WonderUninstallWatcher.app/Contents', source)
        helper_sign = 'codesign --force "${SIGN_FLAGS[@]}" "$CONTENTS/Library/LoginItems/WonderUninstallWatcher.app"'
        parent_sign = 'codesign --force --deep "${SIGN_FLAGS[@]}" "$APP"'
        self.assertLess(source.index(helper_sign), source.index(parent_sign))
        self.assertNotIn('launchctl', source)

    def test_local_sign_script_syntax_and_default_target(self):
        script = ROOT / 'scripts/local_sign.sh'
        source = script.read_text()
        self.assertIn('APP="${APP:-/Applications/WonderBox.app}"', source)
        syntax = subprocess.run(['zsh', '-n', str(script)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)
        help_out = subprocess.run(['zsh', str(script), '--help'], capture_output=True, text=True)
        self.assertEqual(help_out.returncode, 0, help_out.stderr)
        self.assertIn('/Applications/WonderBox.app', help_out.stdout)


if __name__ == '__main__':
    unittest.main()
