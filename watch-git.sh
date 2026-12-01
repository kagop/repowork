#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

interval=${1:-5}
if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
  printf 'Usage: %s [poll-seconds]\n' "$0" >&2
  exit 2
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
