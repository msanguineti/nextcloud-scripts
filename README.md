# Nextcloud upgrade and backup cleanup

Upgrade an archive-based Nextcloud installation from the command line. The
script downloads a stable release, manages maintenance mode and services,
and saves the previous application and database together before migration.
User data backups and off-server copies are optional.

Use [manual backup cleanup](#manual-backup-cleanup) to review, compress and
remove older recovery sets. Upgrades never run cleanup automatically.

## Requirements

- A single Nextcloud installation on Linux with systemd.
- Nginx with PHP-FPM, or Apache with PHP-FPM or `mod_php`.
- MariaDB/MySQL or PostgreSQL, with the matching client and dump tools installed.
- Bash, GNU tools, PHP CLI with SimpleXML, `sudo`, `curl`, `pgrep`, `flock`,
  `findmnt`, `tar` and `bzip2`. Account cron management also needs `crontab`.
- Monit only when using the optional `SERVICE_MANAGER=monit` backend.
- Space for the release, staged application and selected backups.

ZIP releases need `unzip`/`zipinfo`. Data backups and application backups to
a separate mount need `rsync` and a destination
supporting Unix ownership, permissions, ACLs and extended attributes. SSH backup
destinations need `tar` and GNU `sync` on the remote server.

Use your provider's updater for Docker/AIO, Snap, appliances or distribution
packages. Clusters, remote web/PHP services, SQLite, Oracle, external configuration
directories and external/nested app directories are unsupported. Database
connections needing extra TLS options or custom PostgreSQL ports are unsupported.

Installation and backup directories must be existing absolute paths without
symlinks. The application directory cannot be a mount point or contain mounts.
External data directories may contain mounts. Application symlinks must be
relative links to files within the installation, outside user data; configuration
links must stay within `config/`. Directory links and broken links are unsupported.

## Installation

Download the archive and checksum from
[Releases](https://github.com/msanguineti/nextcloud-scripts/releases). For example:

```bash
release=v2.2.0
url="https://github.com/msanguineti/nextcloud-scripts/releases/download/$release"
curl --fail --location --remote-name "$url/nextcloud-upgrade-$release.tar.gz"
curl --fail --location --remote-name "$url/nextcloud-upgrade-$release.tar.gz.sha256"
sha256sum -c "nextcloud-upgrade-$release.tar.gz.sha256"
tar -xzf "nextcloud-upgrade-$release.tar.gz"
cd "nextcloud-upgrade-$release"
```

Verify the checksum succeeds before extracting. The package contains both scripts,
README and license. Alternatively, clone the repository:

```bash
git clone https://github.com/msanguineti/nextcloud-scripts.git
cd nextcloud-scripts
```

Install the commands and create the default backup directory:

```bash
sudo install -o root -g root -m 0755 nextcloud-upgrade.sh /usr/local/sbin/nextcloud-upgrade
sudo install -o root -g root -m 0755 nextcloud-backup-cleanup.sh /usr/local/sbin/nextcloud-backup-cleanup
sudo install -d -o root -g root -m 0700 /var/backups/nextcloud
nextcloud-upgrade --version
nextcloud-backup-cleanup --version
```

To update, download a newer release or update your checkout, then repeat the
installation commands. Release packages require neither Git nor Docker.

## Upgrading Nextcloud

**Upgrading from v1.x?** Starting with v2.0.0, systemd is the default service
manager. If Monit starts or restarts your web or PHP services, set
`SERVICE_MANAGER=monit` in your upgrade commands and automation. See
[Services and background jobs](#services-and-background-jobs).

Before upgrading:

- Check the target release's [requirements](https://docs.nextcloud.com/server/stable/admin_manual/installation/system_requirements.html)
  and [upgrade notes](https://docs.nextcloud.com/server/stable/admin_manual/maintenance/upgrade.html),
  including CLI/web PHP versions, extensions and database compatibility.
- Check third-party app compatibility and disable incompatible apps.
- Confirm your data backup is current, or enable `BACKUP_DATA=yes`.
- If application data or backups reside on mounted storage (such as NFS or
  Amazon EFS), verify the expected filesystem is mounted and accessible before
  upgrading. The script checks data-directory identity for changes during the
  run, but does not validate the expected mount source. Run any site-specific
  storage health checks before invoking the script.
- Pause systemd timers, system cron entries and external CLI workers. The script
  manages account crontab entries only in cron mode. Stopping shared web/PHP
  services also interrupts other sites using them.

Find and install the next eligible stable update:

```bash
sudo nextcloud-upgrade
```

Review the versions, paths, services, background-job mode and backup settings at
confirmation. Enter `y` to proceed. Long preparation steps show a spinner and
elapsed time in a terminal, or status lines every 15 seconds in redirected output.
After enabling maintenance, the script allows 30 seconds for active
requests before stopping services and taking backups.

To use a 60-second settling pause:

```bash
sudo env WAIT_AFTER_MAINTENANCE=60 nextcloud-upgrade
```

To select a maintenance release within your installed major version:

```bash
sudo nextcloud-upgrade 34.0.5
```

Use automatic discovery for major upgrades, after installing the latest
maintenance release of your current major version. Downgrades, skipped major
versions and automatic upgrades from non-stable channels are rejected.

After upgrading, check login, file upload/download, client sync and Administration
Overview. Confirm background jobs resume, re-enable compatible apps and complete
any recommended database maintenance before another major upgrade.

```bash
nextcloud-upgrade --help
nextcloud-upgrade --version
```

Coloured `[✓]`, `[!]` and `[x]` indicate success, warnings and errors. Use
`NO_COLOR=1` to disable colours. Redirected output has no colour escapes.

## Services and background jobs

Defaults are systemd, Nginx, PHP 8.4 FPM and `www-data`. Use the default
backend when systemd manages service startup, shutdown and recovery, including
when Monit is used only for health checks and alerts. Services must already be
running. Start with maintenance mode disabled.

For an installation where Monit manages the selected services:

```bash
sudo env SERVICE_MANAGER=monit nextcloud-upgrade
```

In Monit mode, the selected service names must match their systemd units and
already be monitored by Monit with working start and stop actions. Functional
health checks alone are not suitable as service targets.

For older script versions that default to Monit, explicitly select systemd:

```bash
sudo env SERVICE_MANAGER=systemd nextcloud-upgrade
```

For Apache with embedded PHP:

```bash
sudo env SERVICE_MANAGER=systemd WEB_SERVICE=apache2 PHP_SERVICE=none nextcloud-upgrade
```

Use `WEB_SERVICE=httpd` if that is your service name. For separate PHP-FPM, set
`PHP_SERVICE` to its unit name. Set `WEB_USER`, `WEB_GROUP` and `PHP_BIN` to match
your installation. In systemd mode, pause other supervisors or activation
mechanisms that could restart these services. Systemd restart-on-failure
policies do not restart services following an intentional `systemctl stop`.

The script does not suppress monitoring alerts. Alert-only monitoring can
remain active during the upgrade: expect temporary service, HTTP, PHP-FPM
and possibly TLS check failures, followed by recovery notifications where
configured. Configuration-integrity monitoring may also report changes to
Nextcloud configuration. Investigate failures that persist after the upgrade.
Do not disable unrelated infrastructure monitoring.

After the upgrade, verify the relevant service and application health checks
have returned to normal. Allow for the monitoring system's polling interval.

The script detects and preserves your background-job setting:

| Mode | During the upgrade |
| --- | --- |
| Cron | Suspends this installation's entries in `WEB_USER`'s crontab and restores them afterward. |
| WebCron | Maintenance mode and stopped web services prevent web-triggered jobs. The external schedule is unchanged. |
| AJAX | Maintenance mode and stopped web services prevent page-triggered jobs. |
| Disabled | Jobs remain disabled. |

[Cron is recommended by Nextcloud](https://docs.nextcloud.com/server/stable/admin_manual/configuration_server/background_jobs_configuration.html).
For systemd timers, system cron or other external schedulers, pause and resume
them yourself. You may also pause your WebCron provider to avoid failed requests
during downtime. Cron mode without an account crontab is allowed with a warning.

## Backups

Each upgrade saves the previous application and matching database dump in
one recovery directory under `/var/backups/nextcloud`. Set `BACKUP_PATH` to
choose another root. **User data backup is off by default.** If you already
back up the data directory separately, for example on EFS, the default command
does not copy it. Check that you can restore compatible data if needed.

On the same mount the script renames the original application directory and
verifies its identity. On a separate mount it copies the application and
checks the contents and metadata with `rsync`. Allow space and downtime for
that copy. Database migration starts only after the application, database
and any requested data backup, archive and SSH transfer are ready.

To back up data and create a recovery bundle on a mounted destination:

```bash
sudo env BACKUP_PATH=/mnt/backups/nextcloud \
    BACKUP_DATA=yes BACKUP_ARCHIVE=yes nextcloud-upgrade
```

Create the destination first, owned by root and not writable by group or others.
It must not overlap the installation or data directories. Check that a mounted
destination is actually mounted before running the script.

Local storage, including `/var/backups/nextcloud`, is supported. An off-server
copy provides protection against server or disk failure. Storage advisories do
not block the upgrade.

To send an additional recovery archive over SSH:

```bash
sudo env BACKUP_SSH_DEST=backup@backup-server:/srv/backups/nextcloud nextcloud-upgrade
```

Create the remote directory and configure noninteractive SSH access and a
verified host key for root. Use an SSH host alias for custom ports or IPv6.
Local backups are retained; the SSH copy must succeed before migration. Add
`BACKUP_DATA=yes` to include filesystem data.

Data copies are verified and can extend downtime substantially. Pause other
applications writing directly to the data directory. Allow space for a full
copy and, with `BACKUP_ARCHIVE=yes`, an additional tar bundle. Old backups are
not deleted automatically.

Data inside the installation keeps its permissions when moved to the new
application. The old application directory contains no separate data copy.
`BACKUP_DATA` includes nested mounts in an external data directory. External
storage connected through apps needs separate backups. Primary object storage
cannot use `BACKUP_DATA=yes`.

### Recovery files

Each confirmed run creates
`BACKUP_PATH/upgrade-SOURCE_VERSION-TIMESTAMP.RANDOM`, for example
`upgrade-34.0.4.1-20261015T120000Z.A1B2C3D4`.

| Item | Contents |
| --- | --- |
| `database.sql.gz` | Pre-upgrade database dump. |
| `application/` | Complete previous installation except the live data directory. Includes `config/`, server overrides, apps, themes and files omitted from the new installation. |
| `data/` | Data copy, only with `BACKUP_DATA=yes`. |
| `backup.tar`, `backup.tar.sha256` | Optional recovery bundle and checksum. |
| `manifest`, `phase`, `failure`, `upgrade.log` | Versions, paths, background-job mode, status and diagnostic output, when available. |
| `cron.original`, `cron.disabled` | Account cron snapshots, when account cron is managed. |

Local bundles and SSH archives include `application/` and the matching database
dump. They include `data/` only when requested. Files and directories ending in
`.part` or `.partial` are incomplete.

After verifying an upgrade, you can remove an older completed recovery directory
as a unit when you no longer need that rollback point. Never delete an attempt
referenced by `upgrade-active`. Upgrades before v2.1.0 used a different layout.
Their `.old.upgrade-…` directories remain beside the installation and must be
managed separately. Update any restore scripts that expect top-level `config/`
or `custom/` directories.

### Failed upgrades

- **Before database migration:** the script attempts to restore the original
  application and resume normal operation. A successful rollback may move
  `application/` back into service. Check the reported result. If interrupted
  during replacement, inspect `rollback_staging` and `old_application` in the
  manifest before cleanup. Staging may still contain the original or live data.
- **After migration starts:** the script attempts to keep services stopped and
  maintenance enabled. Confirm both before recovery. Restore the matching
  database, configuration and application version. Restore data too if it
  changed or was lost.

Do not rerun blindly. Read `BACKUP_PATH/upgrade-active` and the referenced
recovery directory's `manifest`, `phase`, `failure` and `upgrade.log`. Resolve the
failure before removing the active marker. After a reboot, check that access is
blocked; the marker prevents another upgrade but does not stop services starting.

The `manifest` records the service manager and the web/PHP service names used
for the attempt. Use that backend for manual service control: `systemctl` in
systemd mode, or `monit` in Monit mode. Stop the web frontend before a separate
PHP runtime, and start the PHP runtime before the frontend. Confirm the actual
unit states with `systemctl`. Keep access blocked until recovery is complete;
monitoring alerts alone do not control services in systemd mode.

To inspect and extract a recovery bundle into an empty directory:

```bash
cd /path/to/upgrade-SOURCE_VERSION-TIMESTAMP.RANDOM
sha256sum -c backup.tar.sha256
tar -tf backup.tar
sudo tar --acls --xattrs --numeric-owner -xpf backup.tar -C /path/to/empty/restore-directory
```

Follow [Nextcloud's restore guide](https://docs.nextcloud.com/server/stable/admin_manual/maintenance/restore.html).
Restore `application/` with its matching `database.sql.gz` imported into a clean
database. Preserve the live data directory before replacing any installation
that contains it. Put it back at the path recorded in `manifest` or restore a
compatible backup. Check ownership and maintenance mode before resuming
services and background jobs. If the data backup is outdated, follow the guide's
client-synchronization instructions. Configuration and SQL cannot recover lost
user files. Keep recovery files until the upgraded installation is verified.

## Custom files

The script preserves `config.php`, configuration fragments, other local configuration
files, custom themes, additional app directories in `apps_paths`, and third-party
apps absent from the new release. Unmodified shipped files, including `.user.ini`,
`.htaccess` and configuration examples, use the new release's defaults. Nextcloud
regenerates its installation-specific `.htaccess` section during the upgrade.

Modified shipped configuration files are retained with a warning. Review them
against the new defaults; they may trigger integrity warnings. Changed configuration
templates are compared with reference files fetched from Nextcloud's official GitHub
source for the installed version. If original hashes or reference files are
unavailable, existing files are retained unless identical to the new defaults.
Recovery backups still contain the complete old configuration and both overrides.

Shipped app versions take precedence; removed shipped apps are not carried
forward. Check app/theme compatibility before upgrading.

For additional files, create `/root/nextcloud-preserve.txt`:

```text
# Paths relative to the Nextcloud installation
local-assets
my custom page.html
```

```bash
sudo env PRESERVE_PATHS_FILE=/root/nextcloud-preserve.txt nextcloud-upgrade
```

Use one existing file or directory per line, without quotes or wildcards. Hidden
files are included; blank lines and comments are ignored. Do not list data or
paths already preserved automatically. Absolute paths, overlapping paths,
paths through symlinks and conflicts with release content are rejected.

## Manual backup cleanup

Run cleanup on the Nextcloud host after verifying the upgrade. Check that the
expected filesystems are mounted and that no one else is modifying the backups.
The default plan keeps the newest recovery directory, compresses the second
newest to `upgrade-….tar.gz` and deletes older eligible sets.

```bash
sudo nextcloud-backup-cleanup --dry-run
sudo nextcloud-backup-cleanup
```

**Each action applies to the whole set, including any user data backup.**
Check the `data=yes` entries before typing `DELETE` at the terminal. Any other
answer cancels. There is no unattended mode. The script never schedules
cleanup or manages external snapshots such as AWS Backup recovery points.

Use the same `NEXTCLOUD_PATH`, `BACKUP_PATH`, `WEB_USER` and `PHP_BIN` settings
as for the upgrade. For example, to keep two recent directories and three
additional compressed sets on mounted storage, preview with:

```bash
sudo env BACKUP_PATH=/mnt/backups/nextcloud KEEP_UNCOMPRESSED=2 KEEP_COMPRESSED=3 \
    nextcloud-backup-cleanup --dry-run
```

Repeat with the same settings and omit `--dry-run` to confirm. Use `--help`
for defaults and `--version` to check the installed version.

| Cleanup setting | Default | Behaviour |
| --- | --- | --- |
| `KEEP_UNCOMPRESSED` | `1` | Keep at least one recent set as-is. Increasing this count does not unpack existing archives. |
| `KEEP_COMPRESSED` | `1` | Keep this many additional sets compressed. Use `0` to remove everything older than the first group. |
| `BACKUP_SSH_DEST` | Unset | Include this SSH destination in the plan. Omit it for local or mounted storage only. |

Cleanup orders sets by the UTC timestamp in the name. It leaves recognised
pre-v2.1.0 layouts out of the counts. It shares the upgrade lock, checks live
Nextcloud status and requires the newest local set to match the installed
version. An active marker, failed or incomplete local upgrade, unknown layout,
duplicate timestamp or mount inside a set stops cleanup. Inspect such entries
before retrying. Do not remove a recovery marker just to run cleanup.

For SSH, pass the exact destination used at upgrade time. The script never
contacts servers named only in a manifest. Preview both destinations or just
the SSH copies with:

```bash
sudo env BACKUP_SSH_DEST=backup@backup-server:/srv/backups/nextcloud \
    nextcloud-backup-cleanup --dry-run
sudo env BACKUP_SSH_DEST=backup@backup-server:/srv/backups/nextcloud \
    nextcloud-backup-cleanup --remote-only --dry-run
```

The same counts apply independently to each destination. Remote sets start
as `.tar` files and compress to `.tar.gz`. The SSH archives record
`backups-ready` because they are sent before migration. They do not prove
that an upgrade succeeded. Check the remote plan even if the local plan is
correct. Both inventories are inspected before confirmation. Remote changes
run first and can remain in place if a later step fails.

Use a private, dedicated directory per installation owned by the account
performing cleanup (root locally or the SSH account remotely). Group and
other write access are refused. SSH needs a verified host key, noninteractive
authentication and permission to run Bash and manage the remote files.
Both hosts need Bash 4.4+, GNU tar, gzip, GNU coreutils and findutils, awk,
grep, cmp, findmnt and flock. Compression needs temporary space and hard link
support. It verifies the new archive before removing its source. If interrupted,
inspect any duplicates and temporary files before another run.

Local cleanup archives contain the entire named recovery directory. Remote
archives contain the recovery files directly, like `backup.tar`. Inspect the
archive with `tar -tzf` and restore into an empty directory with
`tar --acls --xattrs --numeric-owner -xzpf`. Check the contents before
following the [recovery instructions](#failed-upgrades).

## Upgrade options

Pass settings with `sudo env NAME=value ... nextcloud-upgrade`.

| Setting | Default | Description |
| --- | --- | --- |
| `NEXTCLOUD_PATH` | `/var/www/nextcloud` | Installation directory. |
| `BACKUP_PATH` | `/var/backups/nextcloud` | Recovery backup destination. |
| `SERVICE_MANAGER` | `systemd` | `systemd` or `monit`. |
| `WEB_SERVICE` | `nginx` | Web-server service name. |
| `PHP_SERVICE` | `php8.4-fpm` | PHP-FPM service, or `none` for embedded PHP. |
| `WEB_USER` | `www-data` | HTTP account and owner of the managed crontab. |
| `WEB_GROUP` | Primary group of `WEB_USER` | Application file group. |
| `PHP_BIN` | `php` | PHP CLI executable; an absolute path is recommended. |
| `BACKUP_DATA` | `no` | Copy and verify filesystem data (`yes`/`no`). |
| `BACKUP_ARCHIVE` | `no` | Create a tar bundle and checksum (`yes`/`no`). |
| `BACKUP_SSH_DEST` | Unset | Additional archive at `[user@]host:/absolute/directory`. |
| `PRESERVE_PATHS_FILE` | Unset | File listing extra installation-relative paths. |
| `WAIT_AFTER_MAINTENANCE` | `30` | Grace period before service shutdown; `0` skips it. |
| `WAIT_BEFORE_BACKUP` | `60` | Maximum wait for running cron/occ processes. |
| `WAIT_AFTER_SERVER_START` | `20` | Maximum wait for each service state change. |
| `DOWNLOAD_FORMAT` | `tar.bz2` | `tar.bz2` or `zip`. |
| `CHECKSUM_TYPE` | `sha256` | `sha256`, `sha512` or `md5`. |
| `NO_COLOR` | Unset | Disable terminal colours. |

Release checksums come from the archive's HTTPS server; they are not independent
signature verification. Prefer SHA256 or SHA512 over MD5.

## Contributing

On Debian 13, install the development tools and run all checks:

```bash
sudo apt update
sudo apt install git python3 shellcheck php8.4-cli php8.4-xml rsync tar bzip2 unzip
git clone https://github.com/msanguineti/nextcloud-scripts.git
cd nextcloud-scripts
TEST_PHP=/usr/bin/php8.4 bash .github/scripts/check.sh
```

Tests need PHP 8.4 or newer with SimpleXML. They use temporary files and simulated
services, databases and GitHub requests; no root or live Nextcloud server is
needed. The runner uses two workers and reports slow tests. Use `TEST_JOBS=1`
for sequential execution. To run one test:

```bash
TEST_PHP=/usr/bin/php8.4 python3 -B -m unittest discover -s tests -k test_zip_success -v
```

### Development container

With Docker available, build once and run checks without installing the project
dependencies on your system:

```bash
docker build -t nextcloud-script-dev .devcontainer
docker run --rm --user "$(id -u):$(id -g)" \
  --mount "type=bind,source=$PWD,target=/workspace,readonly" \
  nextcloud-script-dev
```

Rebuild after changing the Dockerfile. The source mount is read-only and the
container is removed afterward. Add `-e TEST_JOBS=1` before the image name for
sequential tests.

### Code and releases

`nextcloud-backup-cleanup.sh` implements manual retention.
`nextcloud-upgrade.sh` contains the upgrade and recovery functions. `set_phase`
records recovery state; `on_exit` handles failures and interruption. Database
migration marks the boundary for manual recovery.

CI runs the full test suite on PRs targeting `main` and on manual CI runs.
After a merge, **Prepare release** compares `SCRIPT_VERSION` before and after
the push to `main`. It skips packaging if the version is unchanged.

To prepare a release, change `SCRIPT_VERSION` in both scripts to the same unused version in a PR
and update the version examples in this README. Merge after `Checks` passes.
**Prepare release** automatically tags the merged commit and creates a draft
with the archive, SHA256 checksum and release notes.

Open **Releases**, review the draft's downloads and notes, then click
**Publish release**. Creating a release yourself bypasses packaging.
Existing tags and releases are never overwritten. If preparation fails,
inspect the original **Prepare release** run and any partial tag or draft before
retrying that run. Immutable releases are supported.

Require up-to-date PRs with passing `Checks` on `main` and restrict the `release`
environment to `main`. Bypassing branch protection can produce an untested
draft because release preparation does not rerun CI.
If `v*` tag creation is restricted to automation, install
a GitHub App with **Contents: read and write**, allow it in the tag ruleset, and
set `RELEASE_APP_CLIENT_ID` (environment variable) and `RELEASE_APP_PRIVATE_KEY`
(environment secret) in GitHub's `release` environment.

To build a local package:

```bash
bash .github/scripts/package-release.sh v2.2.0
```

Downloads are written to `dist/`.

## License

[MIT](LICENSE.md). Not affiliated with or endorsed by Nextcloud.
