"""Run cleanup against isolated upgrade sets. No real sudo, SSH or host backups."""
import fcntl
import gzip
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import unittest

import test_upgrade

SCRIPT = test_upgrade.SCRIPT.with_name('nextcloud-backup-cleanup.sh')


class CleanupTests(test_upgrade.UpgradeFixture, unittest.TestCase):
    service_manager = 'systemd'

    def setUp(self):
        super().setUp()
        r = self.root
        self.backups = r / 'backups'
        self.remote = r / "remote copies' $(touch escaped)"
        self.remote.mkdir(mode=0o700)
        self.dest = 'backup@backup-host:' + str(self.remote)
        self.lock = r / 'upgrade.lock'
        self.env.pop('BACKUP_SSH_DEST', None)
        self.env.pop('KEEP_UNCOMPRESSED', None)
        self.env.pop('KEEP_COMPRESSED', None)
        self.cleanup = r / 'cleanup'
        source = SCRIPT.read_text().replace('[[ $EUID == 0 ]]', f'[[ $EUID == {os.geteuid()} ]]')
        source = source.replace('/run/lock/nextcloud-upgrade.lock', str(self.lock))
        self.cleanup.write_text(source.replace('</dev/tty', '<"$TEST_ROOT/answer"'))
        for command in ('sort', 'ln', 'tr'):
            if not (r / 'bin' / command).exists():
                (r / 'bin' / command).symlink_to(shutil.which(command))

    def prepare(self):
        # The upgrade fixture simulates root ownership. Use actual ownership
        # for the cleanup account and run the remote worker on a second tree.
        tools = self.root / 'bin'
        for command in ('stat', 'ssh'):
            (tools / command).unlink()
        (tools / 'stat').symlink_to(shutil.which('stat'))
        (tools / 'ssh').write_text("""#!/bin/bash
set -eu
echo ssh >> "$TEST_ROOT/events"
[[ ${@: -2:1} == backup@backup-host && ${!#} == 'bash --noprofile --norc -s' ]] || exit 23
cd "$TEST_ROOT"
exec /bin/bash --noprofile --norc -s
""")
        (tools / 'ssh').chmod(0o755)
        (self.root / 'status').write_text(json.dumps(dict(installed=True, maintenance=False,
                                                         needsDbUpgrade=False, version='34.0.1.0')))

    def recovery(self, day, data=False):
        name = f'upgrade-34.0.0.0-202601{day:02d}T010101Z.ABCDEFGH'
        d = self.backups / name
        d.mkdir(mode=0o700)
        (d / 'application/config').mkdir(parents=True)
        for file in ('occ', 'version.php', 'config/config.php'):
            (d / 'application' / file).write_text('previous code')
        (d / 'phase').write_text('complete\n')
        (d / 'status.version').write_text('34.0.1.0')
        (d / 'database.sql.gz').write_bytes(gzip.compress(b'CREATE TABLE test;\n-- Dump completed on today\n'))
        (d / 'manifest').write_text(f"""installation={self.root}/nextcloud
previous_version=34.0.0.0
target_version=34.0.1
database_type=mysql
old_application={d}/application
backup_data={'yes' if data else 'no'}
backup_ssh_destination={self.dest}
""")
        if data:
            (d / 'data').mkdir()
            (d / 'data/file').write_text('user data')
        return d

    def send(self, d):
        archive = self.remote / (d.name + '.tar')
        (d / 'phase').write_text('backups-ready\n')
        with tarfile.open(archive, 'w') as saved:
            for file in d.iterdir():
                if file.name != 'status.version':
                    saved.add(file, arcname=file.name)
        (d / 'phase').write_text('complete\n')
        archive.chmod(0o600)
        return archive

    def run_cleanup(self, *args, answer='DELETE', success=True, **options):
        (self.root / 'answer').write_text(answer + '\n')
        env = dict(self.env, **options)
        p = subprocess.run(['/bin/bash', str(self.cleanup), *args], env=env, text=True,
                           cwd=self.root, capture_output=True, timeout=30)
        self.assertEqual(p.returncode == 0, success, p.stdout + p.stderr)
        return p.stdout + p.stderr

    def test_upgrade_sets_and_ssh_copies_follow_independent_inventories(self):
        self.assertEqual(self.run_upgrade(extra={'BACKUP_SSH_DEST': self.dest, 'BACKUP_DATA': 'yes'}).returncode,
                         0, self.output)
        newest = next(self.backups.glob('upgrade-*'))
        remote_newest = next(self.remote.glob('*.tar'))
        self.prepare()
        middle = self.recovery(2, data=True)
        remote_middle = self.send(middle)
        old = self.recovery(1)
        remote_old = self.send(old)
        self.assertIn('data=yes', self.run_cleanup('--dry-run'))
        self.assertIn('Cancelled', self.run_cleanup(answer='NO'))
        self.assertTrue(old.exists())
        self.run_cleanup()
        self.assertNotIn('ssh', (self.root / 'events').read_text().splitlines())
        self.assertTrue(newest.is_dir() and remote_newest.is_file() and remote_old.is_file())
        self.assertFalse(old.exists() or middle.exists())
        local_gz = self.backups / (middle.name + '.tar.gz')
        with tarfile.open(local_gz) as saved:
            self.assertEqual(saved.extractfile(middle.name + '/data/file').read(), b'user data')
        self.assertIn('Nothing to change', self.run_cleanup())
        self.run_cleanup('--remote-only', BACKUP_SSH_DEST=self.dest)
        self.assertFalse(remote_old.exists() or remote_middle.exists())
        self.assertTrue(remote_newest.is_file() and local_gz.exists())
        with tarfile.open(str(remote_middle) + '.gz') as saved:
            self.assertEqual(saved.extractfile('data/file').read(), b'user data')
        self.assertFalse((self.root / 'escaped').exists())
        self.assertIn('Nothing to change', self.run_cleanup(BACKUP_SSH_DEST=self.dest))

    def test_custom_counts_keep_whole_sets_and_leave_legacy_alone(self):
        self.prepare()
        legacy, old, second, newest = [self.recovery(n, data=True) for n in range(1, 5)]
        manifest = legacy / 'manifest'
        manifest.write_text(manifest.read_text().replace(str(legacy / 'application'),
                                                         str(self.root / ('nextcloud.old.' + legacy.name))))
        self.run_cleanup(KEEP_UNCOMPRESSED='2', KEEP_COMPRESSED='0')
        self.assertTrue(legacy.is_dir() and second.is_dir() and newest.is_dir())
        self.assertFalse(old.exists())
        self.assertEqual((self.root / 'storage/sentinel').read_text(), 'Never modify or duplicate EFS data')

    def test_refusals_leave_candidates_untouched(self):
        self.prepare()
        old, middle, newest = [self.recovery(n) for n in range(1, 4)]
        self.run_cleanup('--remote-only', success=False)
        self.run_cleanup('--force', success=False)
        for bad in ('0', '-1', '1+1'):
            self.run_cleanup(KEEP_UNCOMPRESSED=bad, success=False)
        with self.lock.open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn('already running', self.run_cleanup(success=False))
        active = self.backups / 'upgrade-active'
        active.touch()
        self.assertIn('interrupted', self.run_cleanup(success=False))
        active.unlink()
        (newest / 'status.version').write_text('34.0.2.0')
        self.assertIn('live installation', self.run_cleanup(success=False))
        (newest / 'status.version').write_text('34.0.1.0')
        (middle / 'database.sql.gz').write_bytes(gzip.compress(b'partial sql'))
        self.assertIn('database dump', self.run_cleanup(success=False))
        self.assertTrue(old.exists() and middle.exists())

    def test_invalid_remote_prevents_local_deletion(self):
        self.prepare()
        old, newest = self.recovery(1), self.recovery(2)
        (self.remote / 'upgrade-unfinished.tar.partial').touch()
        self.run_cleanup(BACKUP_SSH_DEST=self.dest, KEEP_COMPRESSED='0', success=False)
        self.assertTrue(old.is_dir() and newest.is_dir())

    def test_combined_cleanup_compresses_two_sets_per_destination(self):
        self.prepare()
        sets = [self.recovery(n) for n in range(1, 5)]
        for d in sets:
            self.send(d)
        options = dict(BACKUP_SSH_DEST=self.dest, KEEP_COMPRESSED='2')
        preview = self.run_cleanup('--dry-run', **options)
        self.assertIn('LOCAL:', preview)
        self.assertIn('SSH:', preview)
        self.assertEqual(preview.count('COMPRESS '), 4)
        self.run_cleanup(**options)
        self.assertEqual(len(list(self.backups.glob('*.tar.gz'))), 2)
        self.assertEqual(len(list(self.remote.glob('*.tar.gz'))), 2)
        self.assertFalse(sets[0].exists() or (self.remote / (sets[0].name + '.tar')).exists())
        self.assertTrue(sets[-1].is_dir() and (self.remote / (sets[-1].name + '.tar')).is_file())

    def test_publication_failure_preserves_source_and_older_sets(self):
        self.prepare()
        sets = [self.recovery(n) for n in range(1, 4)]
        link = self.root / 'bin/ln'
        link.unlink()
        link.write_text('#!/bin/bash\necho publication-failed >&2\nexit 1\n')
        link.chmod(0o755)
        self.assertIn('publication-failed', self.run_cleanup(success=False))
        self.assertEqual(set(self.backups.iterdir()), set(sets))

    def test_changed_nested_file_invalidates_confirmation(self):
        self.prepare()
        sets = [self.recovery(n) for n in range(1, 4)]
        # Change a nested file while the operator is answering the prompt.
        self.cleanup.write_text(self.cleanup.read_text().replace(
            '<"$TEST_ROOT/answer"', '< <(echo changed > "$CHANGE_FILE"; cat "$TEST_ROOT/answer")'))
        output = self.run_cleanup(success=False, CHANGE_FILE=str(sets[-1] / 'application/config/config.php'))
        self.assertIn('inventory changed', output)
        self.assertEqual(set(self.backups.iterdir()), set(sets))
