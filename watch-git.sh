#!/usr/bin/env bash
set -euo pipefail

invocation_dir=$PWD
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$script_dir

interval=5
target_branch=''
positional_args=()
while (($#)); do
  case "$1" in
    -b|--branch)
      if (($# < 2)) || [[ -z "$2" ]]; then
        printf 'Usage: %s [BRANCH] [DIRECTORY] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
        exit 2
      fi
      target_branch=$2
      shift 2
      ;;
    -i|--interval)
      if (($# < 2)) || [[ -z "$2" ]]; then
        printf 'Usage: %s [BRANCH] [DIRECTORY] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
        exit 2
      fi
      interval=$2
      shift 2
      ;;
    --help|-h)
      printf 'Usage: %s [BRANCH] [DIRECTORY] [--branch BRANCH] [--interval SECONDS]\n' "$0"
      exit 0
      ;;
    *)
      positional_args+=("$1")
      shift
      ;;
  esac
done

if ((${#positional_args[@]} > 2)); then
  printf 'Usage: %s [BRANCH] [DIRECTORY] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
  exit 2
fi
if ((${#positional_args[@]} >= 1)); then
  if [[ -z "$target_branch" ]]; then
    target_branch=${positional_args[0]}
    if ((${#positional_args[@]} == 2)); then
      repo_dir=${positional_args[1]}
    fi
  elif ((${#positional_args[@]} == 1)); then
    repo_dir=${positional_args[0]}
  else
    printf 'Specify the branch either positionally or with --branch, not both.\n' >&2
    exit 2
  fi
fi
if [[ "$repo_dir" != "$script_dir" ]]; then
  if [[ "$repo_dir" != /* ]]; then
    repo_dir="$invocation_dir/$repo_dir"
  fi
fi

if [[ ! -d "$repo_dir" ]]; then
  printf 'Directory not found: %s\n' "$repo_dir" >&2
  exit 2
fi
cd -- "$repo_dir"
if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  printf 'Not a Git repository: %s\n' "$repo_dir" >&2
  exit 2
fi

if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Interval must be a positive whole number of seconds.\n' >&2
  exit 2
fi

if [[ -n "$target_branch" ]]; then
  if ! git check-ref-format --branch "$target_branch" >/dev/null 2>&1; then
    printf 'Invalid branch name: %s\n' "$target_branch" >&2
    exit 2
  fi
  if git show-ref --verify --quiet "refs/heads/$target_branch"; then
    git switch "$target_branch"
  elif git show-ref --verify --quiet "refs/remotes/origin/$target_branch"; then
    git switch --track -c "$target_branch" "origin/$target_branch"
  else
    printf 'Branch not found locally or on origin: %s\n' "$target_branch" >&2
    exit 1
  fi
fi

last_state=''
printf 'Watching Git changes in %s every %s seconds. Press Ctrl-C to stop.\n' "$PWD" "$interval"
while true; do
  branch=$(git branch --show-current)
  upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
  new_commits=''
  pull_status=''
  pulled=0

  if [[ -n "$upstream" ]]; then
    previous_upstream=$(git rev-parse "$upstream" 2>/dev/null || true)
    if ! git fetch --quiet --prune; then
      printf '[%s] Could not fetch remote updates. Will retry.\n' "$(date '+%Y-%m-%d %H:%M:%S')" >&2
      sleep "$interval"
      continue
    fi
    upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
  fi

  if [[ -n "$upstream" ]]; then
    if [[ -n "$previous_upstream" ]]; then
      new_commits=$(git log --oneline "$previous_upstream..$upstream" 2>/dev/null || true)
    fi
    counts=$(git rev-list --left-right --count "$upstream"...HEAD)
    read -r behind ahead <<< "$counts"
    if (( behind > 0 && ahead == 0 )); then
      if [[ "$branch" == "main" || "$branch" == "master" ]]; then
        pull_status="Auto-pull is disabled on $branch. Switch to a development branch."
      elif [[ -z "$(git status --porcelain=v1)" ]]; then
        if merge_output=$(git merge --ff-only --no-overwrite-ignore --quiet "$upstream" 2>&1); then
          pulled=1
        else
          pull_status="Could not fast-forward $branch: $merge_output"
        fi
      else
        pull_status='Remote updates are waiting; local changes prevent auto-pull.'
      fi
    fi
    counts=$(git rev-list --left-right --count "$upstream"...HEAD)
    read -r behind ahead <<< "$counts"
    latest_commit=$(git log -1 --format='%h %s')
    summary="Branch: $branch | upstream: $upstream | ahead: $ahead | behind: $behind | latest: $latest_commit"
  else
    latest_commit=$(git log -1 --format='%h %s')
    summary="Branch: $branch | no upstream configured | latest: $latest_commit"
  fi

  status=$(git status --porcelain=v1 --branch)
  state="$summary
$status
$new_commits
$pulled
$pull_status"
  if [[ "$state" != "$last_state" ]]; then
    printf '\n[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$summary"
    if [[ -n "$(git status --porcelain=v1)" ]]; then
      git status --short
    else
      printf '%s\n' 'Working tree clean'
    fi
    if [[ -n "$new_commits" ]]; then
      printf 'New remote commits:\n%s\n' "$new_commits"
    fi
    if [[ -n "$pull_status" ]]; then
      printf '%s\n' "$pull_status" >&2
    fi
    if (( pulled )); then
      printf '%s\n' 'Fast-forwarded to the remote branch.'
    fi
    last_state="$state"
  fi
  sleep "$interval"
done
