"""Exercise the DSM installer offline, without root, systemd or a real volume."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


INSTALLER = Path(__file__).with_name('install-dsm.sh')
SERVICE = 'nezha-agent.service'
UUID = '12345678-1234-4567-89ab-123456789abc'
CONFIG = f'server: dashboard.example:443\nclient_secret: example\nuuid: {UUID}\n'

# Fail one operation only: the rollback should be able to use the same command.
SYSTEMCTL = '''echo "$1" >> "$DSM/log"
if [ "$1" = "${ROLLBACK_FAILURE:-}" ] && [ -f "$DSM/injected" ]; then exit 1; fi
if [ "$1" = "${FAIL_ON:-}" ] && [ ! -e "$DSM/injected" ]; then
    touch "$DSM/injected"
    exit 1
fi
case "$1" in
    is-active) test -f "$DSM/active" ;;
    is-enabled) test -f "$DSM/enabled" ;;
    enable) touch "$DSM/enabled" ;;
    disable) rm -f "$DSM/enabled" ;;
    stop) rm -f "$DSM/active" ;;
    start|restart)
        test -s "$DSM/etc/systemd/system/nezha-agent.service"
        touch "$DSM/active" ;;
    daemon-reload) : ;;
    *) exit 2 ;;
esac
'''


class DSMInstaller(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.bin = self.root / 'bin'
        self.volume = self.root / 'volume1'
        self.base = self.volume / '@nezha-agent'
        self.unit = self.root / 'etc/systemd/system' / SERVICE
        self.source = self.root / 'source.yml'
        self.config = self.base / 'config.yml'
        self.agent = self.base / 'nezha-agent'
        for directory in [self.bin, self.volume, self.unit.parent, self.root / 'run']:
            directory.mkdir(parents=True)
        self.source.write_text(CONFIG)
        (self.root / 'synoinfo.conf').touch()
        (self.root / 'mounts').write_text('/dev/disk /volume1 btrfs rw 0 0\n')
        # Only rewrite fixed OS paths, never add a test override to the root installer.
        script = INSTALLER.read_text().replace('/etc.defaults/synoinfo.conf', str(self.root / 'synoinfo.conf'))
        script = script.replace('/proc/mounts', str(self.root / 'mounts'))
        script = script.replace('/etc/systemd/system/', str(self.unit.parent) + '/')
        script = script.replace('/run/', str(self.root / 'run') + '/')
        script = script.replace('[ -d "$volume" ]', '[ -d "${DSM}$volume" ]')
        script = script.replace('base="$volume/', 'base="${DSM}$volume/')
        self.script = self.root / INSTALLER.name
        self.script.write_text(script)
        self.command('id', 'echo 0')
        self.command('uname', 'echo "${ARCH:-aarch64}"')
        self.command('systemctl', SYSTEMCTL)
        self.command('curl', 'echo "$*" > "$DSM/download"; touch "$last"')
        self.command('unzip', '''printf '#!/bin/sh\\ntest "$1" = --version\\n' > "$last/nezha-agent"''')
        self.command('7z', '''printf '#!/bin/sh\\ntest "$1" = --version\\n' > "${last#-o}/nezha-agent"''')
        self.command('sleep', '''case "${FAIL_ON:-}" in
            health) rm -f "$DSM/active" ;;
            signal) kill -TERM "$PPID" ;;
        esac''')
        for tool in ('awk', 'grep', 'mkdir', 'chmod', 'cp', 'mv', 'rm', 'mktemp', 'cat', 'touch', 'rmdir'):
            (self.bin / tool).symlink_to(shutil.which(tool))

    def command(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\nset -eu\nfor last do :; done\n' + body + '\n')
        path.chmod(0o755)

    def install(self, *args, success=True, **env):
        result = subprocess.run(['/bin/sh', self.script, *args], text=True, capture_output=True,
                                env={'DSM': str(self.root), 'PATH': str(self.bin), **env}, timeout=5)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def test_first_install_and_repeat_preserve_identity(self):
        self.install('/volume1', self.source)
        self.assertIn('linux_arm64.zip', (self.root / 'download').read_text())
        self.assertIn(f'ExecStart={self.agent} -c {self.config}', self.unit.read_text())
        self.assertIn(f'RequiresMountsFor={self.base}', self.unit.read_text())
        self.assertEqual((self.base / SERVICE).read_bytes(), self.unit.read_bytes())
        self.assertEqual(self.config.read_text(), CONFIG)
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.agent.stat().st_mode & 0o777, 0o700)
        self.assertTrue((self.root / 'active').exists())
        self.assertTrue((self.root / 'enabled').exists())
        self.source.write_text('uuid: invalid\n')
        (self.bin / 'unzip').unlink()
        self.install('/volume1', self.source, ARCH='x86_64')
        self.assertIn('linux_amd64.zip', (self.root / 'download').read_text())
        self.assertEqual(self.config.read_text(), CONFIG)

    def test_reject_missing_invalid_or_ambiguous_identity_before_download(self):
        for identity in ('', 'uuid:', 'uuid: invalid', '  uuid: ' + UUID, f'uuid: {UUID}\nuuid: {UUID}'):
            with self.subTest(identity=identity):
                self.source.write_text('server: example:443\n' + identity + '\n')
                self.install('/volume1', self.source, success=False)
                self.assertFalse(self.config.exists())
                self.assertFalse((self.root / 'download').exists())

    def test_invalid_volume_or_missing_input(self):
        for args in [(), ('/volume1',), ('/volume1/..', self.source), ('/volume0', self.source), ('/volume2', self.source)]:
            self.install(*args, success=False)
        (self.root / 'mounts').write_text('/volume1 /other btrfs rw 0 0\n')
        self.install('/volume1', self.source, success=False)
        self.assertFalse((self.root / 'download').exists())

    def test_migration_failure_restores_external_unit_without_local_binary(self):
        self.unit.write_text('ExecStart=/opt/nezha/nezha-agent\n')
        (self.root / 'active').touch()
        self.install('/volume1', self.source, FAIL_ON='restart', success=False)
        self.assertEqual(self.unit.read_text(), 'ExecStart=/opt/nezha/nezha-agent\n')
        self.assertTrue((self.root / 'active').exists())
        self.assertFalse((self.root / 'enabled').exists())
        self.assertFalse(self.agent.exists())
        self.assertFalse(self.config.exists())
        self.assertFalse((self.base / SERVICE).exists())

    def test_first_install_failure_removes_new_files_and_service_state(self):
        for stage in ('daemon-reload', 'enable', 'restart', 'health', 'signal'):
            with self.subTest(stage=stage):
                (self.root / 'injected').unlink(missing_ok=True)
                self.install('/volume1', self.source, FAIL_ON=stage, success=False)
                if stage not in ('health', 'signal'):
                    self.assertTrue((self.root / 'injected').exists())
                for path in (self.unit, self.agent, self.config, self.base / SERVICE, self.root / 'active', self.root / 'enabled', self.root / 'run/nezha-agent-install.lock'):
                    self.assertFalse(path.exists(), path)

    def test_failed_rollback_reports_incomplete_recovery(self):
        self.unit.write_text('old unit')
        (self.root / 'active').touch()
        result = self.install('/volume1', self.source, FAIL_ON='restart', ROLLBACK_FAILURE='restart', success=False)
        self.assertIn('Rollback incomplete', result.stderr)
        self.assertEqual(self.unit.read_text(), 'old unit')
        self.assertFalse((self.root / 'active').exists())

    def test_exclusive_installation_lock(self):
        lock = self.root / 'run/nezha-agent-install.lock'
        lock.mkdir()
        self.install('/volume1', self.source, success=False)
        self.assertTrue(lock.is_dir())
        self.assertFalse((self.root / 'download').exists())
        self.assertFalse(self.unit.exists())

    def test_enabled_service_recovers_after_interrupted_restart(self):
        self.install('/volume1', self.source, ARCH='armv7l')
        self.assertIn('linux_arm.zip', (self.root / 'download').read_text())
        self.agent.write_text('previous executable')
        self.unit.write_text('previous unit')
        self.install('/volume1', FAIL_ON='signal', success=False)
        self.assertTrue((self.root / 'active').exists())
        self.assertTrue((self.root / 'enabled').exists())
        self.assertEqual(self.agent.read_text(), 'previous executable')
        self.assertEqual(self.unit.read_text(), 'previous unit')
        self.assertEqual(self.config.read_text(), CONFIG)
        self.assertEqual((self.root / 'log').read_text().splitlines()[-3:], ['stop', 'daemon-reload', 'restart'])

    def test_invalid_configuration_never_replaces_existing_node(self):
        self.base.mkdir()
        self.config.write_text('')
        self.install('/volume1', self.source, success=False)
        self.assertEqual(self.config.read_text(), '')
        self.assertFalse((self.root / 'download').exists())

    def test_existing_config_is_not_overwritten_by_a_download_time_change(self):
        self.base.mkdir()
        self.config.write_text(CONFIG)
        self.command('curl', '''echo 'debug: true' >> "$DSM/volume1/@nezha-agent/config.yml"; touch "$last"''')
        self.install('/volume1')
        self.assertEqual(self.config.read_text(), CONFIG + 'debug: true\n')

    def test_migration_uses_the_validated_copy(self):
        self.command('curl', '''echo 'uuid: invalid' > "$DSM/source.yml"; touch "$last"''')
        self.install('/volume1', self.source)
        self.assertEqual(self.config.read_text(), CONFIG)

    def test_update_failure_preserves_disabled_and_inactive_state(self):
        self.base.mkdir()
        self.config.write_text(CONFIG.replace(UUID, f'"{UUID}" # existing node'))
        self.agent.write_text('old executable')
        self.unit.write_text('old unit')
        (self.base / SERVICE).write_text('older backup')
        self.install('/volume1', FAIL_ON='health', success=False)
        self.assertEqual(self.agent.read_text(), 'old executable')
        self.assertEqual(self.unit.read_text(), 'old unit')
        self.assertEqual((self.base / SERVICE).read_text(), 'older backup')
        self.assertFalse((self.root / 'active').exists())
        self.assertFalse((self.root / 'enabled').exists())
        self.assertIn('stop', (self.root / 'log').read_text().splitlines())


if __name__ == '__main__':
    unittest.main()
