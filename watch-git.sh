#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

interval=5
target_branch=''
legacy_interval_set=0
while (($#)); do
  case "$1" in
    -b|--branch)
      if (($# < 2)) || [[ -z "$2" ]]; then
        printf 'Usage: %s [poll-seconds] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
        exit 2
      fi
      target_branch=$2
      shift 2
      ;;
    -i|--interval)
      if (($# < 2)) || [[ -z "$2" ]]; then
        printf 'Usage: %s [poll-seconds] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
        exit 2
      fi
      interval=$2
      shift 2
      ;;
    --help|-h)
      printf 'Usage: %s [poll-seconds] [--branch BRANCH] [--interval SECONDS]\n' "$0"
      exit 0
      ;;
    *)
      if ((legacy_interval_set)) || [[ ! "$1" =~ ^[1-9][0-9]*$ ]]; then
        printf 'Usage: %s [poll-seconds] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
        exit 2
      fi
      interval=$1
      legacy_interval_set=1
      shift
      ;;
  esac
done

if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Usage: %s [poll-seconds] [--branch BRANCH] [--interval SECONDS]\n' "$0" >&2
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
