#!/usr/bin/env bash
set -euo pipefail
umask 077

# Requires Bash 4.3+, Git, OpenSSH and GNU coreutils (Linux).
CONFIG=${FORGEJO_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/forgejo-project/config.env}
STATE=${FORGEJO_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/forgejo-project}
usage() { echo 'Usage: forgejo-project.sh [--status | --remove [--dry-run]] ORG PROJECTPATH REPONAME'; }
die() { echo "Error: $*" >&2; exit 1; }
action=setup; dry=false
while [[ ${1:-} == --* ]]; do
    case $1 in
        --status) action=status;;
        --remove) action=remove;;
        --dry-run) dry=true;;
        --help) usage; exit 0;;
        *) die "Unknown option: $1";;
    esac
    shift
done
[[ $dry == false || $action == remove ]] || die '--dry-run requires --remove'

# First run: create a private configuration file and stop.
if [[ $action == setup && ! -e $CONFIG ]]; then
    mkdir -p -- "$(dirname -- "$CONFIG")"
    (set -o noclobber; cat > "$CONFIG" <<'EOF'
# Literal KEY=value settings; no quotes or shell expansion.
FORGEJO_HOST=
# Workstation label for new SSH keys; empty uses the local hostname.
FORGEJO_ENV_NAME=
FORGEJO_PORT=22
FORGEJO_SSH_USER=git
FORGEJO_BRANCH=main
REPOWORK_URL=https://github.com/kagop/repowork.git
REPOWORK_BRANCH=main
# Optional overrides (absolute paths for directories/files):
# PROJECTS_DIR=
# SSH_DIR=
# SSH_CONFIG=
# FORGEJO_PROJECT_DIR=
# FORGEJO_ALIAS=
# FORGEJO_KEY_FILE=
# FORGEJO_REMOTE=
EOF
    )
    printf 'Configuration created. Edit it and run again:\n  vim %q\n' "$CONFIG"
    exit 0
fi

# Read only recognised settings; exported variables take precedence.
if [[ -f $CONFIG ]]; then
    while IFS='=' read -r name value || [[ -n $name ]]; do
        case $name in
            FORGEJO_HOST|FORGEJO_ENV_NAME|FORGEJO_PORT|FORGEJO_SSH_USER|FORGEJO_BRANCH|REPOWORK_URL|REPOWORK_BRANCH|PROJECTS_DIR|SSH_DIR|SSH_CONFIG|FORGEJO_PROJECT_DIR|FORGEJO_ALIAS|FORGEJO_KEY_FILE|FORGEJO_REMOTE)
                [[ -v $name ]] || printf -v "$name" '%s' "$value";;
        esac
    done < "$CONFIG"
    # This setting was replaced by the explicit ORG positional argument.
    if grep -q '^FORGEJO_REMOTE_ORG=' "$CONFIG"; then
        tmp=$(mktemp "${CONFIG}.XXXXXX")
        awk '!/^FORGEJO_REMOTE_ORG=/' "$CONFIG" > "$tmp"
        chmod --reference="$CONFIG" "$tmp"
        mv -- "$tmp" "$CONFIG"
        printf 'Removed obsolete FORGEJO_REMOTE_ORG setting from %s\n' "$CONFIG"
    fi
fi

[[ $# == 3 ]] || { usage; exit 1; }
ORG=$1; PROJECT_DIR_ARG=$2; PROJECT=$3
[[ -n $PROJECT_DIR_ARG ]] || die 'Project path cannot be empty'
valid_name() { [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]]; }
# TSV records use absolute paths without tabs or newlines.
safe_field() { [[ $1 != *$'\t'* && $1 != *$'\n'* && $1 != *$'\r'* ]]; }
valid_name "$ORG" && valid_name "$PROJECT" || die 'Invalid organisation or repository name'
safe_field "$PROJECT_DIR_ARG" || die 'Project path contains unsupported control characters'
MANIFEST=$STATE/$ORG/$PROJECT/manifest.tsv
track() { printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >> "$MANIFEST"; }
hash_file() { sha256sum < "$1" | cut -d ' ' -f1; }
track_file() { track FILE "$1" "$(hash_file "$1")"; }
# Refuse symlink components before touching a tracked resource.
plain_path() {
    local p=$1
    [[ $p == /* && /$p/ != */../* && /$p/ != */./* ]] || return 1
    while [[ $p != / ]]; do
        [[ ! -L $p ]] || return 1
        p=$(dirname -- "$p")
    done
}
make_dir() {
    local p=$1
    [[ -d $p ]] && return 0
    make_dir "$(dirname -- "$p")"
    mkdir -- "$p"
    track DIR "$p"
}

# Remove directly managed SSH host sections.
remove_host_section() {
    local file=$1 alias=$2 start="# forgejoscript begin $2" end="# forgejoscript end $2" tmp
    [[ $(grep -Fxc -- "$start" "$file" || true) == 1 &&
       $(grep -Fxc -- "$end" "$file" || true) == 1 ]] || return 1
    tmp=$(mktemp "${file}.XXXXXX")
    awk -v start_marker="$start" -v end_marker="$end" \
        '$0 == start_marker { inside=1; next } $0 == end_marker { inside=0; next } !inside { print }' \
        "$file" > "$tmp"
    chmod --reference="$file" "$tmp"
    mv -- "$tmp" "$file"
}

move_managed_hosts_to_end() {
    local file=$1 marker=$2 base blocks merged
    base=$(mktemp "${file}.XXXXXX")
    blocks=$(mktemp "${file}.XXXXXX")
    if ! awk -v blocks="$blocks" -v marker="$marker" '
        $0 == marker { next }
        $0 ~ /^# forgejoscript begin / {
            if (inside) { failed=1; exit 2 }
            inside=1
            print >> blocks
            next
        }
        $0 ~ /^# forgejoscript end / {
            if (!inside) { failed=1; exit 2 }
            print >> blocks
            print "" >> blocks
            inside=0
            next
        }
        inside {
            if ($0 !~ /^[[:space:]]*Host[[:space:]]+\*[[:space:]]*$/) print >> blocks
            next
        }
        { print }
        END { if (inside || failed) exit 2 }
    ' "$file" > "$base"; then
        rm -f -- "$base" "$blocks"
        return 1
    fi
    merged=$(mktemp "${file}.XXXXXX")
    { cat -- "$base"; printf '\n%s\n' "$marker"; cat -- "$blocks"; } > "$merged"
    chmod --reference="$file" "$merged"
    mv -- "$merged" "$file"
    rm -f -- "$base" "$blocks"
}

if [[ $action != setup ]]; then
    [[ -f $MANIFEST ]] || { echo 'No tracked installation.'; exit 0; }
    if [[ $action == status ]]; then
        cat -- "$MANIFEST"
        exit 0
    fi
    remaining=$(mktemp)
    trap 'rm -f -- "$remaining"' EXIT
    # Reverse order: detach SSH host entry and remote before deleting files.
    while IFS=$'\t' read -r type path value; do
        keep=true
        if ! plain_path "$path"; then
            echo "Preserve unsafe path: $path"
        else
            case $type in
                FILE)
                    if [[ ! -e $path ]]; then keep=false
                    elif [[ -f $path && $(hash_file "$path") == "$value" ]]; then
                        echo "Remove file: $path"
                        if ! $dry; then rm -- "$path" && keep=false; fi
                    else echo "Preserve modified file: $path"; fi;;
                DIR)
                    if [[ ! -e $path ]]; then keep=false
                    else
                        echo "Remove directory if empty: $path"
                        if ! $dry; then rmdir -- "$path" 2>/dev/null && keep=false || true; fi
                    fi;;
                SSH_HOST)
                    start="# forgejoscript begin $value"
                    if [[ ! -f $path ]] || ! grep -Fxq -- "$start" "$path"; then keep=false
                    else
                        echo "Remove SSH host entry: $value"
                        if ! $dry; then remove_host_section "$path" "$value" && keep=false || true; fi
                    fi;;
                REMOTE)
                    current=$(git -C "$path" config --local --get remote.origin.url 2>/dev/null || true)
                    if [[ -z $current ]]; then keep=false
                    elif [[ $current == "$value" && $(git -C "$path" config --local --get-regexp '^remote\.origin\.' | wc -l) == 2 && $(git -C "$path" config --local --get remote.origin.fetch || true) == '+refs/heads/*:refs/remotes/origin/*' ]] && [[ -z $(git -C "$path" for-each-ref refs/remotes/origin) ]] && ! git -C "$path" config --local --get-regexp '^branch\..*\.remote$' | grep -Eq ' origin$'; then
                        echo "Remove Git remote: $current"
                        if ! $dry; then git -C "$path" remote remove origin && keep=false || true; fi
                    else echo "Preserve changed or used Git remote: $path"; fi;;
                GIT_CONFIG)
                    echo "Preserve repository Git setting: $value";;
                UPSTREAM)
                    echo "Preserve branch tracking: $value";;
                GIT) echo "Preserve Git metadata and history: $path";;
                LOCATION)
                    if [[ ! -e $path ]]; then keep=false
                    elif [[ -f $path && $(cat -- "$path") == "$value" ]]; then
                        echo "Remove project path marker: $path"
                        if ! $dry; then rm -- "$path" && keep=false; fi
                    else echo "Preserve changed project path marker: $path"; fi;;
                *) echo "Preserve unknown record: $type $path";;
            esac
        fi
        if $keep; then printf '%s\t%s\t%s\n' "$type" "$path" "$value" >> "$remaining"; fi
    done < <(tac -- "$MANIFEST")
    if ! $dry; then tac -- "$remaining" > "$MANIFEST"; fi
    exit 0
fi

HOST=${FORGEJO_HOST:-}; PORT=${FORGEJO_PORT:-22}
ENV_NAME=${FORGEJO_ENV_NAME:-$(hostname)}
[[ -n $ENV_NAME && $ENV_NAME != *$'\n'* && $ENV_NAME != *$'\r'* && $ENV_NAME != *$'\t'* ]] || die 'Invalid workstation name'
SSH_USER=${FORGEJO_SSH_USER:-git}
BRANCH=${FORGEJO_BRANCH:-main}; PROJECTS=${PROJECTS_DIR:-$HOME/projects}
SSH_DIR=${SSH_DIR:-$HOME/.ssh}; SSH_CONFIG=${SSH_CONFIG:-$SSH_DIR/config}
REPOWORK=${REPOWORK_URL-https://github.com/kagop/repowork.git}
REPOWORK_BRANCH=${REPOWORK_BRANCH:-main}
[[ -n $HOST ]] || die "Set FORGEJO_HOST in $CONFIG"
[[ $HOST =~ ^[a-zA-Z0-9][a-zA-Z0-9.:-]*$ ]] || die 'Invalid hostname'
[[ $PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || die 'Invalid port'
valid_name "$SSH_USER" || die "Invalid SSH user: $SSH_USER"
PROJECT_PATH_NAME=$(basename -- "$PROJECT_DIR_ARG")
ALIAS=${FORGEJO_ALIAS:-forgejo-$PROJECT_PATH_NAME-$PROJECT}
valid_name "$ALIAS" || die 'Invalid SSH alias'
KEY_ORG=${ORG//-/_}; KEY_PATH=${PROJECT_PATH_NAME//-/_}; KEY_PROJECT=${PROJECT//-/_}
KEY=${FORGEJO_KEY_FILE:-$SSH_DIR/id_ed25519_${KEY_ORG}_${KEY_PATH}_${KEY_PROJECT}}
REMOTE=${FORGEJO_REMOTE:-ssh://$ALIAS/$ORG/$PROJECT.git}
if [[ $PROJECT_DIR_ARG == /* ]]; then
    DIR=$(realpath -m -- "$PROJECT_DIR_ARG/$PROJECT")
else
    DIR=$(realpath -m -- "$PROJECTS/$PROJECT_DIR_ARG/$PROJECT")
fi
DIR=${FORGEJO_PROJECT_DIR:-$DIR}
for p in "$DIR" "$KEY" "$SSH_CONFIG" "$STATE"; do
    safe_field "$p" && plain_path "$p" || die "Use absolute paths without symlinks or control characters: $p"
done
# SSH config interpolation is deliberately restricted to safe literal paths.
[[ $KEY != *'"'* && $KEY != *'\'* && $KEY != *'%'* && $KEY != *'$'* ]] || die "Unsupported SSH path: $KEY"
safe_field "$REMOTE" || die 'Invalid remote URL'
[[ ! -e $DIR || -d $DIR ]] || die 'Project path is not a directory'
mkdir -p -- "$(dirname -- "$MANIFEST")"
touch -- "$MANIFEST"
# Avoid accidentally reusing one manifest for a different directory.
LOCATION=${MANIFEST%/*}/project-path
if [[ -f $LOCATION ]]; then
    recorded_dir=$(cat -- "$LOCATION")
    if [[ $recorded_dir != "$DIR" ]]; then
        if [[ ! -e $recorded_dir && ! -L $recorded_dir ]]; then
            printf 'Stale project path marker: %s\nRecorded directory no longer exists: %s\nUpdating marker to: %s\n' \
                "$LOCATION" "$recorded_dir" "$DIR" >&2
            printf '%s\n' "$DIR" > "$LOCATION"
            track LOCATION "$LOCATION" "$DIR"
        else
            printf 'Error: This project is already tracked in another directory.\n  Marker: %s\n  Recorded directory: %s\n  Requested directory: %s\nUse --remove for the recorded directory, or set FORGEJO_PROJECT_DIR to its intended location.\n' \
                "$LOCATION" "$recorded_dir" "$DIR" >&2
            exit 1
        fi
    fi
else
    printf '%s\n' "$DIR" > "$LOCATION"
    track LOCATION "$LOCATION" "$DIR"
fi
make_dir "$DIR"

make_dir "$SSH_DIR"
make_dir "$(dirname -- "$KEY")"
if [[ ! -e $KEY && ! -e $KEY.pub ]]; then
    ssh-keygen -t ed25519 -f "$KEY" -C "$ORG/$PROJECT@$ENV_NAME"
    track_file "$KEY"; track_file "$KEY.pub"
elif [[ ! -f $KEY || ! -f $KEY.pub || -L $KEY.pub ]]; then
    die 'Incomplete or unsafe existing key pair; resolve manually'
fi

make_dir "$(dirname -- "$SSH_CONFIG")"
# Keep the main SSH config, even if it did not previously exist.
if [[ ! -e $SSH_CONFIG ]]; then touch -- "$SSH_CONFIG"; fi
# Keep every managed Forgejo host entry at the end of the SSH config.
marker='# forgejoscript hosts'
marker_count=$(grep -Fxc -- "$marker" "$SSH_CONFIG" || true)
[[ $marker_count -le 1 ]] || die "Expected at most one '$marker' marker in $SSH_CONFIG; found $marker_count"
move_managed_hosts_to_end "$SSH_CONFIG" "$marker" || die "Could not safely move Forgejo host entries to the end of $SSH_CONFIG"
host_start="# forgejoscript begin $ALIAS"
host_end="# forgejoscript end $ALIAS"
host_start_count=$(grep -Fxc -- "$host_start" "$SSH_CONFIG" || true)
host_end_count=$(grep -Fxc -- "$host_end" "$SSH_CONFIG" || true)
if [[ $host_start_count == 0 && $host_end_count == 0 ]]; then
    tmp=$(mktemp "${SSH_CONFIG}.XXXXXX")
    host_block=$(printf '%s\nHost %s\n    HostName %s\n    User %s\n    Port %s\n    IdentityFile "%s"\n    IdentitiesOnly yes\n%s' \
        "$host_start" "$ALIAS" "$HOST" "$SSH_USER" "$PORT" "$KEY" "$host_end")
    { cat -- "$SSH_CONFIG"; printf '\n%s\n' "$host_block"; } > "$tmp"
    chmod --reference="$SSH_CONFIG" "$tmp"
    mv -- "$tmp" "$SSH_CONFIG"
elif [[ $host_start_count != 1 || $host_end_count != 1 ]]; then
    die "Incomplete or duplicate managed SSH host entry for $ALIAS in $SSH_CONFIG"
fi
host_record=$(printf 'SSH_HOST\t%s\t%s' "$SSH_CONFIG" "$ALIAS")
if ! grep -Fqx -- "$host_record" "$MANIFEST"; then track SSH_HOST "$SSH_CONFIG" "$ALIAS"; fi

printf '\nCopy this public key into Forgejo (prefer a writable deploy key):\n'
cat -- "$KEY.pub"
if [[ ! -e $DIR/.git ]] || ! git -C "$DIR" rev-parse --verify HEAD >/dev/null 2>&1; then
    read -r -p 'After the admin registers this key in Forgejo, press Enter to continue (Ctrl-C to stop): ' _
fi

cd -- "$DIR"
if [[ ! -e .git ]]; then
    # Do not initialise a nested repository accidentally.
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then die 'Current directory belongs to another Git repository'; fi
    if [[ -z $(find . -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        if git ls-remote --exit-code --heads "$REMOTE" "refs/heads/$BRANCH" >/dev/null 2>&1; then
            git clone --branch "$BRANCH" -- "$REMOTE" .
            track GIT "$DIR/.git"
            track REMOTE "$DIR" "$REMOTE"
        else
            git init -b "$BRANCH"
            track GIT "$DIR/.git"
        fi
    else
        git init -b "$BRANCH"
        track GIT "$DIR/.git"
    fi
fi
if git remote get-url origin >/dev/null 2>&1; then
    current_remote=$(git remote get-url origin)
    if [[ $current_remote != "$REMOTE" ]]; then
        printf 'Error: Existing origin differs; left unchanged.\n  Existing origin: %s\n  Expected origin: %s\nSet FORGEJO_REMOTE in %s to the intended URL, or review and update origin manually.\n' \
            "$current_remote" "$REMOTE" "$CONFIG" >&2
        exit 1
    fi
else
    git remote add origin "$REMOTE"
    track REMOTE "$DIR" "$REMOTE"
fi

# Authenticate and fetch before importing files, so the remote wins on
# initial setup. A newly generated key must be registered before this works.
printf '\nVerify the server host key before connecting.\nTest: ssh -T %q\n' "$ALIAS"
if ! git fetch origin; then
    printf '\nFetch failed. Register the key, verify the host key and rerun.\nNo template files have been imported.\n' >&2
    exit 1
fi

# Configure only this repository, not the user's global Git settings.
# Git 2.37+ automatically sets upstream on the first successful push.
if ! git config --local --get push.autoSetupRemote >/dev/null; then
    git config --local push.autoSetupRemote true
    track GIT_CONFIG "$DIR" 'push.autoSetupRemote=true'
fi
current=$(git symbolic-ref --quiet --short HEAD) || die 'Detached HEAD; select a branch before rerunning'
[[ $current == "$BRANCH" ]] || die "Current branch is $current, expected $BRANCH; no branch switched"
if git show-ref --verify --quiet "refs/remotes/origin/$BRANCH"; then
    if ! git rev-parse --verify HEAD >/dev/null 2>&1; then
        # Unborn local branch: start from remote history, without forcing
        # checkout or overwriting conflicting untracked files.
        git checkout -B "$BRANCH" "origin/$BRANCH"
    elif git merge-base --is-ancestor HEAD "origin/$BRANCH"; then
        git merge --ff-only "origin/$BRANCH"
    elif ! git merge-base --is-ancestor "origin/$BRANCH" HEAD; then
        die 'Local and remote histories diverge; no automatic merge or template import performed'
    fi
    upstream=$(git for-each-ref --format='%(upstream:short)' "refs/heads/$BRANCH")
    if [[ -z $upstream ]]; then
        git branch --set-upstream-to="origin/$BRANCH" "$BRANCH"
        track UPSTREAM "$DIR" "$BRANCH"
    elif [[ $upstream != "origin/$BRANCH" ]]; then
        die "Existing upstream differs: $upstream"
    fi
else
    printf '\nRemote branch %s does not exist yet; first git push will set upstream.\n' "$BRANCH"
fi

legacy_script=$DIR/forgejo-project.sh
legacy_hash=$(awk -F '\t' -v p="$legacy_script" '$1 == "FILE" && $2 == p {print $3; exit}' "$MANIFEST")
if [[ -n $legacy_hash && -f $legacy_script && ! -L $legacy_script &&
      $(hash_file "$legacy_script") == "$legacy_hash" ]] &&
   ! git ls-files --error-unmatch -- forgejo-project.sh >/dev/null 2>&1; then
    rm -- "$legacy_script"
    tmp_manifest=$(mktemp "${MANIFEST}.XXXXXX")
    awk -F '\t' -v p="$legacy_script" '$1 != "FILE" || $2 != p' "$MANIFEST" > "$tmp_manifest"
    mv -- "$tmp_manifest" "$MANIFEST"
    echo "Remove obsolete imported file: $legacy_script"
fi

if [[ -n $REPOWORK ]]; then
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' EXIT
    git clone --depth 1 --branch "$REPOWORK_BRANCH" -- "$REPOWORK" "$tmp/template"
    for template_name in watch-git.sh sync-repo.sh; do
        src=$tmp/template/$template_name
        dest=$DIR/$template_name
        if [[ -f $src && ! -L $src ]] && safe_field "$dest" && plain_path "$dest"; then
            if [[ ! -e $dest && ! -L $dest ]]; then
                cp -p -- "$src" "$dest"
                chmod u+x -- "$dest"
                track_file "$dest"
                git add -- "$template_name"
            elif [[ -f $dest && ! -L $dest ]]; then
                expected=$(awk -F '\t' -v p="$dest" '$1 == "FILE" && $2 == p {print $3; exit}' "$MANIFEST")
                if [[ -n $expected && $(hash_file "$dest") == "$expected" ]] &&
                   ! git ls-files --error-unmatch -- "$template_name" >/dev/null 2>&1; then
                    git add -- "$template_name"
                fi
            fi
        fi
    done
fi
printf '\nProject: %s\nSSH alias: %s\nWorkstation: %s\n' "$DIR" "$ALIAS" "$ENV_NAME"
git remote -v
printf '\nEnter project: cd %q\n' "$DIR"
