#!/usr/bin/env bash
# Secret scanning, one pinned gitleaks for CI and for the pre-commit hook.
#
#   history   every commit reachable from HEAD (CI: the `test` job, which needs the full clone)
#   staged    what is about to be committed (.githooks/pre-commit)
#   selftest  plants a secret in a throwaway repository and checks both modes refuse it
#
# Exit 0 clean, 2 a secret was found, anything else the scan itself failed — gitleaks exits 1 for
# a bad config too, so `--exit-code 2` is what tells a finding from a broken gate.
#
# Findings are never printed in the clear (`--redact`). A false positive is answered with an
# inline `gitleaks:allow` comment on the line or, for a commit already in history, its fingerprint
# in .gitleaksignore with the reason beside it — never with a wider allowlist in .gitleaks.toml.
set -euo pipefail

VERSION=8.30.1
IMAGE=ghcr.io/gitleaks/gitleaks@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f

root="$(cd "$(dirname "$0")/.." && pwd)"

# Without it gitleaks reads every ref, and a self-hosted runner's clone keeps those of old runs.
HISTORY=--log-opts=HEAD

# scan <repository> <gitleaks git flags…>. The repository's own .gitleaks.toml and .gitleaksignore.
scan() {
  local repo="$1"
  shift
  local args=(git "$repo" --config "$repo/.gitleaks.toml" --gitleaks-ignore-path "$repo/.gitleaksignore"
    --redact --no-banner --exit-code 2 --verbose "$@")
  if command -v gitleaks >/dev/null 2>&1 && [ "$(gitleaks version | sed 's/^v//')" = "$VERSION" ]; then
    gitleaks "${args[@]}"
    return
  fi
  if ! command -v docker >/dev/null 2>&1; then
    echo "gitleaks ${VERSION} is not installed and there is no docker to run it: brew install gitleaks" >&2
    return 1
  fi
  # Mounted at its own path, so a git worktree's .git file (an absolute path into the main
  # clone's .git) still resolves; safe.directory because the container's user is not the checkout's.
  local mounts=(-v "$repo:$repo")
  local common
  common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
  case "$common" in "$repo"/*) ;; *) mounts+=(-v "$common:$common") ;; esac
  # `git commit -a` gives its hook an index of its own.
  docker run --rm "${mounts[@]}" -w "$repo" ${GIT_INDEX_FILE:+-e GIT_INDEX_FILE} \
    -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
    "$IMAGE" "${args[@]}"
}

# expect <wanted exit code> <what> <gitleaks flags…> — scan the throwaway repository `$tmp`.
expect() {
  local wanted="$1" what="$2" rc=0
  shift 2
  scan "$tmp" "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" = "$wanted" ] || { echo "selftest: $what exited $rc, expected $wanted" >&2; return 1; }
}

# What the self-test plants is assembled here, so this file holds no secret-shaped string for the
# scan to find in itself, and goes only into a throwaway repository. Neither was ever issued: the
# first has the shape of a rule gitleaks ships (it skips runs of the alphabet and low-entropy
# bodies, so it cannot be a tidier pattern), the second the shape of this repository's own rule
# (.gitleaks.toml) with a repeated body.
selftest() {
  local planted=("ghp_Zq7Xk2mWv9""RtLp4NbYc8""HdJf3GsAe6""UoIi1T"
    "qv_pat_1a2b3c4d5e6f_$(printf 'xX9%.0s' {1..14})x")
  local secret
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  git -C "$tmp" init -q
  git -C "$tmp" config user.email selftest@example.invalid
  git -C "$tmp" config user.name selftest
  cp "$root/.gitleaks.toml" "$tmp/"
  : >"$tmp/.gitleaksignore"

  echo "nothing to see" >"$tmp/notes.txt"
  git -C "$tmp" add notes.txt
  expect 0 "a staged scan of a clean file" --staged
  git -C "$tmp" commit -q -m clean
  expect 0 "a history scan of a clean repository" "$HISTORY"

  for secret in "${planted[@]}"; do
    echo "token = $secret" >"$tmp/planted.env"
    git -C "$tmp" add planted.env
    expect 2 "a staged scan of ${secret:0:7}…" --staged
    git -C "$tmp" reset -q
    GIT_INDEX_FILE="$tmp/.git/index.of-commit-a" git -C "$tmp" add -A
    GIT_INDEX_FILE="$tmp/.git/index.of-commit-a" expect 2 "a scan of ${secret:0:7}… staged by commit -a" --staged
    git -C "$tmp" add planted.env
    git -C "$tmp" commit -q -m planted
    expect 2 "a history scan of ${secret:0:7}…" "$HISTORY"
    git -C "$tmp" branch -q -f elsewhere
    git -C "$tmp" reset -q --hard HEAD~1
    expect 0 "a history scan with ${secret:0:7}… on another branch" "$HISTORY"
  done
  echo "selftest: a planted secret is refused staged and in history; a clean repository passes"
}

case "${1:-}" in
  history) scan "$root" "$HISTORY" ;;
  staged) scan "$root" --staged ;;
  selftest) selftest ;;
  *) echo "usage: $0 history|staged|selftest" >&2; exit 64 ;;
esac
