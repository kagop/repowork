#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<EOF
Usage: ${0##*/} [DIRECTORY] [--once] [--remote HOST] [--source PATH] [--destination PATH] [--source-root PATH] [--local-root PATH] [--interval SECONDS]

Mirror a remote project folder into a local directory with rsync.
By default, use the current Git repository's root, or the current directory
when outside a repository. DIRECTORY overrides it.
The loop does not delete local files when the remote source removes them.
Defaults can also be set with SYNC_REMOTE, SYNC_SOURCE, SYNC_DESTINATION,
SYNC_SOURCE_ROOT, SYNC_LOCAL_ROOT, and SYNC_INTERVAL environment variables.
EOF
}

invocation_dir=$PWD
remote=${SYNC_REMOTE:-manudeployer}
source_path=${SYNC_SOURCE:-}
destination=${SYNC_DESTINATION:-}
source_root=${SYNC_SOURCE_ROOT:-/srv/codex-workspace/projects}
local_root=${SYNC_LOCAL_ROOT:-}
interval=${SYNC_INTERVAL:-2}
once=false
positional_args=()

while (($#)); do
    case $1 in
        --remote)
            (($# >= 2)) || { usage >&2; exit 2; }
            remote=$2
            shift 2
            ;;
        --source)
            (($# >= 2)) || { usage >&2; exit 2; }
            source_path=$2
            shift 2
            ;;
        --destination)
            (($# >= 2)) || { usage >&2; exit 2; }
            destination=$2
            shift 2
            ;;
        --source-root)
            (($# >= 2)) || { usage >&2; exit 2; }
            source_root=$2
            shift 2
            ;;
        --local-root)
            (($# >= 2)) || { usage >&2; exit 2; }
            local_root=$2
            shift 2
            ;;
        --interval)
            (($# >= 2)) || { usage >&2; exit 2; }
            interval=$2
            shift 2
            ;;
        --once)
            once=true
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
        *)
            positional_args+=("$1")
            shift
            ;;
    esac
done

if ((${#positional_args[@]} > 1)); then
    usage >&2
    exit 2
fi
if ((${#positional_args[@]} == 1)); then
    if [[ -n $destination ]]; then
        printf 'Use either DIRECTORY or --destination, not both.\n' >&2
        exit 2
    fi
    destination=${positional_args[0]}
fi

[[ $interval =~ ^[1-9][0-9]*$ ]] || {
    printf 'Interval must be a positive whole number of seconds.\n' >&2
    exit 2
}
[[ $remote =~ ^[a-zA-Z0-9._@-]+$ ]] || {
    printf 'Invalid SSH host or alias: %s\n' "$remote" >&2
    exit 2
}
for command_name in rsync ssh; do
    command -v "$command_name" >/dev/null 2>&1 || {
        printf 'Required command is missing: %s\n' "$command_name" >&2
        exit 127
    }
done

if [[ -z $destination ]]; then
    script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
    invocation_repo=$(git -C "$invocation_dir" rev-parse --show-toplevel 2>/dev/null || true)
    script_parent=''
    if [[ $(basename -- "$script_dir") == repowork ]]; then
        script_parent=$(cd -- "$script_dir/.." && pwd)
    fi
    if [[ -n $invocation_repo ]]; then
        if [[ $invocation_repo == "$script_dir" && -n $script_parent ]]; then
            destination=$(git -C "$script_parent" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$script_parent")
        else
            destination=$invocation_repo
        fi
    elif [[ $invocation_dir == "$script_dir" && -n $script_parent ]]; then
        destination=$script_parent
    else
        destination=$invocation_dir
    fi
elif [[ $destination != /* ]]; then
    destination="$invocation_dir/$destination"
fi
destination=$(cd -- "$destination" 2>/dev/null && pwd) || {
    printf 'Destination directory does not exist: %s\n' "$destination" >&2
    exit 2
}

if [[ -z $source_path ]]; then
    if [[ -z $local_root ]]; then
        for root_candidate in "$HOME/projects" "$HOME/sources"; do
            if [[ $destination == "$root_candidate" || $destination == "$root_candidate/"* ]]; then
                local_root=$root_candidate
                break
            fi
        done
    fi
    if [[ -n $local_root && ( $destination == "$local_root" || $destination == "$local_root/"* ) ]]; then
        relative_path=${destination#"$local_root"}
        relative_path=${relative_path#/}
    else
        relative_path=$(basename -- "$destination")
    fi
    if [[ -n $relative_path ]]; then
        source_path="${source_root%/}/$relative_path"
    else
        source_path=${source_root%/}
    fi
fi
[[ $source_path == /* && $source_path != *$'\n'* && $source_path != *$'\r'* ]] || {
    printf 'Source path must be absolute and contain no line breaks.\n' >&2
    exit 2
}

archive_filters=(
    --exclude='*.[zZ][iI][pP]' --exclude='*.[tT][aA][rR]' --exclude='*.[tT][gG][zZ]'
    --exclude='*.[tT][bB][zZ]' --exclude='*.[tT][bB][zZ]2' --exclude='*.[tT][xX][zZ]'
    --exclude='*.[tT][zZ][sS][tT]' --exclude='*.[gG][zZ]' --exclude='*.[bB][zZ]2'
    --exclude='*.[xX][zZ]' --exclude='*.[zZ][sS][tT]' --exclude='*.[lL][zZ]'
    --exclude='*.[lL][zZ][mM][aA]' --exclude='*.[lL][zZ][oO]' --exclude='*.[lL][zZ]4'
    --exclude='*.[rR][aA][rR]' --exclude='*.[cC][pP][iI][oO]' --exclude='*.[aA][rR]'
    --exclude='*.[cC][aA][bB]' --exclude='*.[aA][cC][eE]' --exclude='*.[iI][sS][oO]'
    --exclude='*.[jJ][aA][rR]' --exclude='*.[wW][aA][rR]' --exclude='*.[eE][aA][rR]'
    --exclude='*.[zZ]' --exclude='*.7[zZ]'
)
rsync_args=(
    -aP -e ssh --protect-args
    "${archive_filters[@]}"
    --exclude='.git/'
    --exclude='repowork/'
    --exclude='.ssh/'
    --include='.env.example'
    --exclude='.env'
    --exclude='.env.*'
    --exclude='*.pem'
    --exclude='*.key'
    --exclude='id_*'
    --exclude='**/instance/config.py'
    --exclude='app_data/'
    --exclude='**/app/logs/'
    --exclude='backups/'
    --exclude='backup/'
)

sync_once() {
    rsync "${rsync_args[@]}" -- "$remote:$source_path/" "$destination/"
}

if $once; then
    printf 'Syncing once from %s:%s/ to %s.\n' "$remote" "$source_path" "$destination"
    sync_once
    exit
fi

printf 'Syncing %s:%s/ to %s every %s seconds. Press Ctrl-C to stop.\n' \
    "$remote" "$source_path" "$destination" "$interval"
while true; do
    if ! sync_once; then
        printf '[%s] Sync failed; will retry.\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" >&2
    fi
    sleep "$interval"
done
