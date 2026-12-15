#!/bin/bash
# Manual retention for complete recovery sets produced since v2.1.0.
set -Eeuo pipefail
shopt -s inherit_errexit
export LC_ALL=C
umask 077
readonly SCRIPT_VERSION='2.2.0'

usage() {
    printf 'Nextcloud Backup Cleanup %s\n' "$SCRIPT_VERSION"
    cat <<'HELP'
Usage: nextcloud-backup-cleanup [--dry-run] [--remote-only]
       nextcloud-backup-cleanup --help | --version

Run manually on the Nextcloud host. Inspect the plan before typing DELETE.
Whole recovery sets, including any data backups, follow the same policy.
--dry-run      Show the plan without compressing or deleting backups.
--remote-only  Manage only BACKUP_SSH_DEST. Still check the live installation.

Pass settings with sudo env NAME=value ... nextcloud-backup-cleanup
  NEXTCLOUD_PATH    Installation (/var/www/nextcloud)
  BACKUP_PATH       Recovery root (/var/backups/nextcloud)
  WEB_USER          Account for occ (www-data)
  PHP_BIN           PHP CLI executable (php)
  KEEP_UNCOMPRESSED Newest sets kept as-is (1 or more, default 1)
  KEEP_COMPRESSED   Additional sets kept compressed (0 or more, default 1)
  BACKUP_SSH_DEST   Also manage [user@]host:/directory (no SSH by default)
HELP
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
dry=no remote_only=no
for arg in "$@"; do
    case $arg in
        --help|-h) [[ $# == 1 ]] || exit 2; usage; exit 0 ;;
        --version) [[ $# == 1 ]] || exit 2; printf 'nextcloud-backup-cleanup %s\n' "$SCRIPT_VERSION"; exit 0 ;;
        --dry-run) dry=yes ;;
        --remote-only) remote_only=yes ;;
        *) die "Unknown option: $arg" ;;
    esac
done
[[ $EUID == 0 ]] || die 'Run with sudo.'
installation=${NEXTCLOUD_PATH-/var/www/nextcloud}
backups=${BACKUP_PATH-/var/backups/nextcloud}
web_user=${WEB_USER-www-data}
php=${PHP_BIN-php}
keep=${KEEP_UNCOMPRESSED-1}
compress=${KEEP_COMPRESSED-1}
dest=${BACKUP_SSH_DEST-}
[[ $keep =~ ^[1-9][0-9]{0,8}$ && $compress =~ ^(0|[1-9][0-9]{0,8})$ ]] ||
    die 'Use decimal counts, KEEP_UNCOMPRESSED >= 1 and KEEP_COMPRESSED >= 0 (up to nine digits).'
[[ $remote_only == no || -n $dest ]] || die '--remote-only requires BACKUP_SSH_DEST.'
if [[ -n $dest ]]; then
    [[ $dest =~ ^([A-Za-z0-9_][A-Za-z0-9_.@-]*):(/.*)$ && $dest != *[[:cntrl:]]* ]] ||
        die 'Invalid BACKUP_SSH_DEST. Use [user@]host:/absolute/directory.'
    host=${BASH_REMATCH[1]}
    remote_dir=${BASH_REMATCH[2]%/}
    [[ -n $remote_dir ]] || die 'Use a dedicated remote directory.'
fi
[[ $web_user =~ ^[A-Za-z_][A-Za-z0-9_.-]*\$?$ && $(id -u "$web_user") =~ ^[1-9][0-9]*$ ]] ||
    die 'WEB_USER must be an existing non-root account.'
[[ -n $php && $php != -* ]] || die 'Invalid PHP_BIN.'
for path in "$backups" "$installation"; do
    [[ $path == /* && $path != / && $path != *[[:cntrl:]]* && $(realpath -m -- "$path") == "$path" ]] ||
        die 'Use canonical absolute paths without symlinks.'
done
[[ $installation/ != "$backups/"* && $backups/ != "$installation/"* ]] || die 'Backup and installation paths overlap.'

exec 9>>/run/lock/nextcloud-upgrade.lock
flock -n 9 || die 'An upgrade or cleanup is already running.'

check_live() {
    local status data
    [[ ! -e $backups/upgrade-active && ! -L $backups/upgrade-active ]] || die 'Resolve the interrupted upgrade before cleanup.'
    status=$(cd "$installation" && sudo -u "$web_user" "$php" ./occ status --output=json) || die 'Cannot read Nextcloud status.'
    # shellcheck disable=SC2016 # PHP reads JSON on stdin.
    live=$("$php" -r '
        $s = json_decode(stream_get_contents(STDIN), true, 512, JSON_THROW_ON_ERROR);
        if (($s["installed"] ?? false) !== true || ($s["maintenance"] ?? true) !== false ||
            ($s["needsDbUpgrade"] ?? true) !== false) exit(1);
        echo $s["version"] ?? "";
    ' <<< "$status") || die 'Nextcloud must be installed, out of maintenance and up to date with its database.'
    [[ $live =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die 'Invalid live version.'
    if [[ $remote_only == no ]]; then
        data=$(cd "$installation" && sudo -u "$web_user" "$php" ./occ config:system:get datadirectory)
        [[ $data == /* && $data != / ]] || die 'Cannot determine live data path.'
        data=$(realpath -e -- "$data")
        [[ $data/ != "$backups/"* && $backups/ != "$data/"* ]] || die 'Backup and live data paths overlap.'
    fi
}

# This same function runs locally or under the SSH account. No remote output
# is evaluated as shell code. Only an exact match to the preview permits writes.
manage() (
    set -Eeuo pipefail
    shopt -s nullglob inherit_errexit
    export LC_ALL=C
    unset TAR_OPTIONS GZIP GLOBIGNORE
    umask 077
    local scope=$1 root=$2 app=$3 destination=$4 raw=$5 zipped=$6 version=$7 approved=$8
    local root_id path base stamp source phase metadata old flag prefix current name action size
    local -A by_date=() identities=() flags=() db=() targets=() prefixes=()
    local -a eligible=() retained=() pack=() remove=() inventory=()
    local tmp='' archive plan digest
    trap 'if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    regular() { [[ -f $1 && ! -L $1 && -s $1 ]]; }
    field() {
        awk -v key="$1" 'index($0,key "=")==1 {n++; v=substr($0,length(key)+2)}
            END {if(n!=1 || v=="") exit 1; print v}' <<< "$metadata"
    }
    guard() {
        local mounts m
        [[ -d $root && ! -L $root && $root != / && $(realpath -e -- "$root") == "$root" &&
           $(stat -c '%d:%i:%u:%a' -- "$root") == "$root_id" ]] || die "Backup root changed: $root"
        [[ ! -e $root/upgrade-active && ! -L $root/upgrade-active ]] || die "Interrupted upgrade in $root"
        mounts=$(findmnt --kernel --raw --noheadings --output TARGET)
        while IFS= read -r m; do
            printf -v m '%b' "$m"
            [[ $m != "$root/upgrade-"* ]] || die "Mount inside recovery set: $m"
        done <<< "$mounts"
    }
    # Top-level directory times do not reflect writes to existing files.
    identity() {
        if [[ -d $1 && ! -L $1 ]]; then
            find "$1" -xdev -printf '%D:%i:%s:%T@:%C@:%p\0' | sort -z | sha256sum
        else
            stat -c '%d:%i:%s:%y:%z' -- "$1"
        fi
    }
    unchanged() {
        local actual
        [[ -e $1 && ! -L $1 ]] || die "Missing or replaced: $1"
        actual=$(identity "$1")
        [[ $actual == "${identities[$1]}" ]] || die "Recovery entry changed: $1"
    }
    before_removal() {
        local saved
        if [[ $scope == local ]]; then
            check_live
            [[ $live == "$version" ]] || die 'Live version changed during cleanup.'
        fi
        guard
        for saved in "${retained[@]}"; do unchanged "$saved"; done
        unchanged "$1"
    }
    # Local cleanup archives contain the directory name. Upgrade SSH archives
    # instead start at the recovery components and precede database migration.
    read_member() {
        if [[ -d $1 ]]; then
            regular "$1/$2" || die "Missing or invalid $1/$2"
            cat -- "$1/$2"
        else
            tar -xOf "$1" -- "${prefixes[$1]}$2"
        fi
    }
    check_dump() {
        case ${db[$1]} in
            mysql) gzip -dc | tail -n 5 | grep '^-- Dump completed on ' >/dev/null ;;
            pgsql) gzip -dc | tail -n 10 | grep '^-- PostgreSQL database dump complete' >/dev/null ;;
            *) die "Unsupported database type in $1" ;;
        esac
    }
    validate_archive() {
        local a=$1
        if [[ $a == *.gz ]]; then gzip -t -- "$a"; fi
        tar --numeric-owner --quoting-style=escape -tvf "$a" |
            awk -v b="${prefixes[$a]}" -v data="${flags[$a]}" '
            BEGIN {
                need[b "manifest"]=need[b "phase"]=need[b "database.sql.gz"]=1
                need[b "application/occ"]=need[b "application/version.php"]=need[b "application/config/config.php"]=1
                if(b!="") need[b "status.version"]=1
                if(data=="yes") need[b "data/"]=1
            }
            $6==b "failure" {bad=1}
            $6==b "data/" && data!="yes" {bad=1}
            $6 in need {
                seen[$6]++
                if (NF!=6) bad=1
                if ($6==b "data/") {if (substr($1,1,1)!="d") bad=1}
                else if (substr($1,1,1)!="-" || $3+0<=0) bad=1
            }
            END {for(p in need) if(seen[p]!=1) bad=1; exit bad}' ||
            die "Incomplete or invalid archive: $a"
    }
    validate_directory() {
        local d=$1 f
        [[ -d $d/application && ! -L $d/application && -d $d/application/config && ! -L $d/application/config ]] ||
            die "Missing application/configuration directory: $d"
        for f in application/occ application/version.php application/config/config.php database.sql.gz status.version; do
            regular "$d/$f" || die "Missing or invalid recovery file: $d/$f"
        done
        [[ ! -L $d/data ]] || die "Unexpected data link in $d"
        if [[ ${flags[$d]} == yes ]]; then
            [[ -d $d/data ]] || die "Missing data backup in $d"
        else
            [[ ! -e $d/data ]] || die "Unexpected data in $d"
        fi
    }

    if [[ $scope == local && ! -e $root && ! -L $root && -z $approved ]]; then
        printf 'No local backup directory.\nNONE\n'
        exit 0
    fi
    root_id=$(stat -c '%d:%i:%u:%a' -- "$root")
    [[ $(stat -c %u -- "$root") == "$EUID" ]] || die "Unexpected backup root owner: $root"
    (( (8#${root_id##*:} & 0022) == 0 )) || die "Backup root writable by group or others: $root"
    guard
    if [[ $scope == remote ]]; then
        exec 8<"$root"
        flock -n 8 || die 'Remote cleanup already running.'
    fi
    inventory=("$root"/upgrade-*)
    for path in "${inventory[@]}"; do
        name=${path##*/}
        base=${name%.tar.gz}
        if [[ $scope == remote ]]; then base=${base%.tar}; fi
        [[ $base =~ ^upgrade-([0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?)-([0-9]{8}T[0-9]{6}Z)\.[A-Za-z0-9]{8}$ ]] ||
            die "Unrecognized recovery name: $name"
        source=${BASH_REMATCH[1]}
        stamp=${BASH_REMATCH[3]}
        [[ ! -L $path && $(stat -c %u -- "$path") == "$EUID" ]] || die "Invalid owner or link: $name"
        if [[ $scope == local && $name == "$base" ]]; then
            [[ -d $path && $(stat -c %a -- "$path") == 700 ]] || die "Invalid recovery directory: $name"
            [[ ! -e $path/failure && ! -L $path/failure ]] || die "Failure record present: $name"
        else
            [[ $name == "$base.tar.gz" || ( $scope == remote && $name == "$base.tar" ) ]] ||
                die "Unexpected archive name: $name"
            regular "$path" || die "Invalid archive: $name"
            [[ $(stat -c %a -- "$path") == 600 ]] || die "Expected private archive: $name"
        fi
        prefix=$base/
        if [[ $scope == remote ]]; then prefix=''; fi
        prefixes[$path]=$prefix
        identities[$path]=$(identity "$path")
        phase=$(read_member "$path" phase)
        metadata=$(read_member "$path" manifest)
        [[ $(field installation) == "$app" && $(field previous_version) == "$source" ]] ||
            die "Unexpected installation or source version: $name"
        old=$(field old_application)
        if [[ $old == "$app.old.$base" ]]; then
            printf 'LEAVE LEGACY SET UNCHANGED  %s\n' "$name"
            continue
        fi
        if [[ $scope == remote ]]; then
            [[ $phase == backups-ready && $old == /*/"$base/application" && $(field backup_ssh_destination) == "$destination" ]] ||
                die "Unexpected SSH destination, layout or phase: $name"
        else
            [[ $phase == complete && $old == "$root/$base/application" ]] ||
                die "Unexpected local layout or incomplete upgrade: $name"
        fi
        [[ ! ${by_date[$stamp]+present} ]] || die "Ambiguous timestamp or interrupted compression: $stamp"
        by_date[$stamp]=$path
        flag=$(field backup_data)
        [[ $flag == yes || $flag == no ]] || die "Invalid backup_data: $name"
        flags[$path]=$flag
        db[$path]=$(field database_type)
        targets[$path]=$(field target_version)
        if [[ -d $path ]]; then validate_directory "$path"; else validate_archive "$path"; fi
    done

    if (( ${#by_date[@]} )); then
        current=$(printf '%s\n' "${!by_date[@]}" | sort -r)
        while read -r stamp; do eligible+=("${by_date[$stamp]}"); done <<< "$current"
    fi
    if [[ $scope == local && ${#eligible[@]} -gt 0 ]]; then
        path=${eligible[0]}
        [[ -d $path ]] || die 'Newest local recovery set must be a directory.'
        [[ $version =~ ^([0-9]+\.[0-9]+\.[0-9]+)(\.[0-9]+)?$ ]]
        [[ ${BASH_REMATCH[1]} == "${targets[$path]}" && $(<"$path/status.version") == "$version" ]] ||
            die 'Newest local backup does not match the live installation.'
    fi
    local i
    for i in "${!eligible[@]}"; do
        path=${eligible[i]}
        if (( i < raw + zipped )); then
            read_member "$path" database.sql.gz | check_dump "$path" || die "Incomplete database dump: $path"
            retained+=("$path")
            action=KEEP
            if [[ $path == *.tar.gz ]]; then
                action=KEEP-COMPRESSED
            elif (( i >= raw )); then
                action=COMPRESS
                pack+=("$path")
            fi
        else
            action=DELETE
            remove+=("$path")
        fi
        size=$(du -shx -- "$path")
        printf '%-16s data=%-3s %8s  %s\n' "$action" "${flags[$path]}" "${size%%[[:space:]]*}" "${path##*/}"
    done
    if (( ! ${#pack[@]} && ! ${#remove[@]} )); then
        [[ -z $approved ]] || die 'Inventory changed since confirmation.'
        printf 'Nothing to change.\nNONE\n'
        exit 0
    fi
    if (( ${#pack[@]} )); then df -h -- "$root"; fi
    digest=$({
        printf '%s\0' "$scope" "$root" "$root_id" "$raw" "$zipped" "${inventory[@]}"
        for path in "${eligible[@]}"; do printf '%s\0' "$path" "${identities[$path]}"; done
    } | sha256sum)
    plan=${digest%% *}
    if [[ -z $approved ]]; then
        printf '%s\n' "$plan"
        exit 0
    fi
    [[ $plan == "$approved" ]] || die 'Recovery inventory changed. Run cleanup again.'

    # Complete every compression before pruning any older set. An interrupted
    # publication leaves duplicates, which the timestamp check refuses to rank.
    local verified before
    for i in "${!retained[@]}"; do
        path=${retained[i]}
        if (( i < raw )) || [[ $path == *.tar.gz ]]; then continue; fi
        guard
        unchanged "$path"
        archive=$path.tar.gz
        if [[ $scope == remote ]]; then archive=$path.gz; fi
        tmp=$(mktemp "$root/.cleanup-archive.XXXXXXXX")
        printf 'Compressing %s\n' "$path"
        if [[ $scope == remote ]]; then
            gzip -c -- "$path" > "$tmp"
            gzip -dc -- "$tmp" | cmp - "$path"
        else
            tar --create --gzip --acls --xattrs --numeric-owner --one-file-system \
                --file="$tmp" -C "$root" -- "${path##*/}"
            tar --compare --gzip --acls --xattrs --numeric-owner --file="$tmp" -C "$root"
        fi
        before=$(identity "$tmp")
        gzip -t -- "$tmp"
        sync -f "$tmp"
        guard
        unchanged "$path"
        [[ $(identity "$tmp") == "$before" ]] || die 'Temporary archive changed.'
        verified=$(stat -c '%d:%i' -- "$tmp")
        ln -T -- "$tmp" "$archive"
        sync -f "$root"
        [[ ! -L $archive && $tmp -ef $archive ]] || die 'Archive publication failed.'
        rm -- "$tmp"
        tmp=''
        [[ $(stat -c '%d:%i' -- "$archive") == "$verified" ]] || die 'Published archive changed.'
        identities[$archive]=$(identity "$archive")
        prefixes[$archive]=${prefixes[$path]}
        flags[$archive]=${flags[$path]}
        db[$archive]=${db[$path]}
        validate_archive "$archive"
        read_member "$archive" database.sql.gz | check_dump "$archive" || die "Bad archived dump: $archive"
        before_removal "$archive"
        rm -r --one-file-system -- "$path"
        retained[i]=$archive
        sync -f "$root"
    done
    for path in "${remove[@]}"; do
        before_removal "$path"
        printf 'Deleting %s\n' "$path"
        rm -r --one-file-system -- "$path"
        sync -f "$root"
    done
)

# Send only the worker and quoted arguments over standard input. The SSH
# command is constant, including for paths with spaces or shell punctuation.
run_store() {
    if [[ $1 == local ]]; then
        manage local "$backups" "$installation" '' "$keep" "$compress" "$live" "$2"
    else
        {
            declare -f die manage
            printf 'manage %q %q %q %q %q %q %q %q\n' remote "$remote_dir" "$installation" "$dest" "$keep" "$compress" "$live" "$2"
        } | ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 \
            -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -- "$host" 'bash --noprofile --norc -s'
    fi
}

check_live
scopes=()
if [[ -n $dest ]]; then scopes+=(remote); fi
if [[ $remote_only == no ]]; then scopes+=(local); fi
declare -A plans=()
for scope in "${scopes[@]}"; do
    if [[ $scope == remote ]]; then printf '\nSSH: %s\n' "$dest"; else printf '\nLOCAL: %s\n' "$backups"; fi
    report=$(run_store "$scope" '')
    token=${report##*$'\n'}
    [[ $token == NONE || $token =~ ^[a-f0-9]{64}$ ]] || die "Invalid $scope plan."
    printf '%s\n' "${report%$'\n'*}" | tr -d '\000-\011\013-\037\177'
    if [[ $token != NONE ]]; then plans[$scope]=$token; fi
done
if [[ $dry == yes || ${#plans[@]} == 0 ]]; then exit 0; fi
printf '\nDELETE removes whole sets including listed data backups. COMPRESS replaces the original after verification.\n'
printf 'Type DELETE to confirm all listed changes: '
if ! IFS= read -r answer </dev/tty || [[ $answer != DELETE ]]; then
    printf '\nCancelled. Nothing changed.\n'
    exit 0
fi
check_live
for scope in "${scopes[@]}"; do
    if [[ ${plans[$scope]+present} ]]; then run_store "$scope" "${plans[$scope]}"; fi
done
printf 'Cleanup complete.\n'
