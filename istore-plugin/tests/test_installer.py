"""Installer package-manager tests with isolated package databases and commands."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

BASE = Path(__file__).resolve().parents[1]
BASH = r'C:\Program Files\Git\bin\bash.exe' if os.name == 'nt' else '/bin/bash'
HELPER = BASE / 'package-manager.sh'
FAKE = '''#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_ROOT/calls"
case "$1" in
    --repositories-file)
        shift 2
        [ "$1 $2" = 'info -e' ] || exit 9
        grep -Fxq "$3" "$FAKE_ROOT/installed";;
    status)
        if grep -Fxq "$2" "$FAKE_ROOT/installed"; then
            printf 'Package: %s\\nStatus: install ok installed\\n' "$2"
        else printf 'Package: %s\\nStatus: deinstall ok not-installed\\n' "$2"; fi;;
    update)
        [ ! -f "$FAKE_ROOT/fail-update" ];;
    add|install)
        if [ -f "$FAKE_ROOT/fail-once" ]; then rm -f "$FAKE_ROOT/fail-once"; exit 1; fi
        shift
        for package in "$@"; do printf '%s\\n' "$package" >> "$FAKE_ROOT/installed"; done;;
    *) exit 9;;
esac
'''

class InstallerTests(unittest.TestCase):
    def run_case(self, body, apk=False, opkg=False, marker=None, installed=''):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work) / 'root'
            root.mkdir()
            for enabled, relative in ((apk, 'sbin/apk'), (opkg, 'bin/opkg')):
                if enabled:
                    program = root / relative
                    program.parent.mkdir(parents=True, exist_ok=True)
                    program.write_text(FAKE, encoding='utf-8', newline='\n')
                    program.chmod(0o755)
            if marker:
                file = root / marker
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text('x86_64\n', encoding='utf-8')
            (root / 'installed').write_text(installed, encoding='utf-8')
            script = Path(work) / 'test.sh'
            script.write_text(
                'set -eu\nPATH=/usr/bin:/bin\nexport PATH\n' +
                'FAKE_ROOT=' + shlex.quote(root.as_posix()) + '\nexport FAKE_ROOT\n' +
                '. ' + shlex.quote(HELPER.as_posix()) + '\n' + body,
                encoding='utf-8', newline='\n')
            result = subprocess.run([BASH, str(script)], capture_output=True,
                                    encoding='utf-8', timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calls = root / 'calls'
            return result.stdout, calls.read_text(encoding='utf-8').splitlines() if calls.exists() else []

    def test_apk_database_and_absolute_binary_with_restricted_path(self):
        output, calls = self.run_case('''
ns_pm_detect "$FAKE_ROOT"
[ "$NS_PM_KIND" = apk ]
[ "$NS_PM_BIN" = "$FAKE_ROOT/sbin/apk" ]
ns_pm_ensure luci-base kmod-netem
''', apk=True, opkg=True, marker='etc/apk/arch', installed='luci-base\nkmod-netem\n')
        self.assertIn('运行依赖已齐全', output)
        self.assertFalse(any(c.startswith(('add ', 'install ', 'update')) for c in calls))

    def test_opkg_database_wins_over_unrelated_apk_binary(self):
        output, calls = self.run_case('''
ns_pm_detect "$FAKE_ROOT"
[ "$NS_PM_KIND" = opkg ]
ns_pm_ensure luci-base kmod-netem
''', apk=True, opkg=True, marker='usr/lib/opkg/status', installed='luci-base\n')
        self.assertIn('opkg', output)
        self.assertIn('install kmod-netem', calls)
        self.assertNotIn('install luci-base kmod-netem', calls)

    def test_opkg_only_without_apk_is_supported(self):
        self.run_case('''
ns_pm_detect "$FAKE_ROOT"
[ "$NS_PM_KIND" = opkg ]
[ "$NS_PM_BIN" = "$FAKE_ROOT/bin/opkg" ]
''', opkg=True)

    def test_incomplete_apk_system_is_not_routed_to_opkg(self):
        output, _ = self.run_case('''
if ns_pm_detect "$FAKE_ROOT"; then exit 1; fi
[ -z "$NS_PM_KIND" ]
''', opkg=True, marker='etc/apk/arch')
        self.assertEqual(output, '')

    def test_no_package_manager_is_rejected(self):
        self.run_case('if ns_pm_detect "$FAKE_ROOT"; then exit 1; fi\n')

    def test_missing_dependencies_refresh_then_retry_on_both_managers(self):
        for kind in ('apk', 'opkg'):
            with self.subTest(kind=kind):
                _, calls = self.run_case('''
ns_pm_detect "$FAKE_ROOT"
touch "$FAKE_ROOT/fail-once"
ns_pm_ensure luci-base tc-full kmod-netem
''', apk=kind == 'apk', opkg=kind == 'opkg', installed='luci-base\n')
                action = 'add' if kind == 'apk' else 'install'
                self.assertEqual(calls.count(action + ' tc-full kmod-netem'), 2)
                self.assertEqual(calls.count('update'), 1)
                self.assertFalse(any('force' in call or 'allow-untrusted' in call for call in calls))

    def test_update_failure_stops_without_second_install(self):
        _, calls = self.run_case('''
ns_pm_detect "$FAKE_ROOT"
touch "$FAKE_ROOT/fail-once" "$FAKE_ROOT/fail-update"
if ns_pm_ensure kmod-netem; then exit 1; fi
''', opkg=True)
        self.assertEqual(calls.count('install kmod-netem'), 1)
        self.assertEqual(calls.count('update'), 1)

if __name__ == '__main__':
    unittest.main(verbosity=2)
