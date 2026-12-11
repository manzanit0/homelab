#!/usr/bin/env bash
# Copy your GitHub repositories to the Gitea in services/gitea. Gitea does
# the cloning itself, through its migration API, so nothing is downloaded to
# the machine this runs on.
#
#   GITEA_URL=https://gitea.<tailnet>.ts.net GITEA_TOKEN=... \
#     tools/gitea-import/import.sh [options] [OWNER...]
#
# With no OWNER, every repository of the GitHub account `gh` is logged in to.
# Other owners (a user or an organisation) land under the Gitea account that
# owns GITEA_TOKEN as OWNER-NAME, so their names cannot clash with yours.
#
# Options:
#   -n, --dry-run        list what would be copied; changes nothing
#       --mirror         keep each copy in sync with GitHub (every 8 hours).
#                        A mirror is read-only in Gitea: nobody can push to it.
#       --skip-forks     leave out repositories that are forks
#       --skip-archived  leave out archived repositories
#       --with-metadata  also copy issues, pull requests, labels, milestones,
#                        releases and the wiki. Slow, and uses more of
#                        GitHub's API rate limit.
#   -h, --help           this text
#
# Environment:
#   GITEA_URL     the Gitea's address, as in https://gitea.<tailnet>.ts.net
#   GITEA_TOKEN   an access token for it: Settings, Applications, with the
#                 scopes `write:repository` and `read:user`
#   GITHUB_TOKEN  what Gitea clones with; default: the token of `gh auth`
#
# Run it from a device on the tailnet that is allowed to reach Gitea. A
# repository already in Gitea is skipped, so it is safe to run again, for
# instance after a failure part way.
#
# Gitea keeps GITHUB_TOKEN with a mirror, so that it can fetch again. Use a
# token that can only read what it must (a fine-grained one, with read access
# to contents) when you pass --mirror.

set -euo pipefail

dry_run=0 mirror=false skip_forks=0 skip_archived=0 metadata=false
owners=()

usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; }
die() { echo "error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n | --dry-run) dry_run=1 ;;
    --mirror) mirror=true ;;
    --skip-forks) skip_forks=1 ;;
    --skip-archived) skip_archived=1 ;;
    --with-metadata) metadata=true ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) owners+=("$1") ;;
  esac
  shift
done

for tool in gh jq curl; do
  command -v "$tool" >/dev/null || die "$tool is not installed"
done

if [[ $dry_run -eq 0 ]]; then
  : "${GITEA_URL:?set GITEA_URL to the Gitea address}"
  : "${GITEA_TOKEN:?set GITEA_TOKEN to a Gitea access token}"
  GITEA_URL="${GITEA_URL%/}"
  GITHUB_TOKEN="${GITHUB_TOKEN:-$(gh auth token)}"
  [[ -n "$GITHUB_TOKEN" ]] || die "no GitHub token: run gh auth login or set GITHUB_TOKEN"
fi

# gitea METHOD PATH [BODY]: call Gitea's API and print the response body,
# then its HTTP status on a last line. The token goes in through a pipe, not
# the command line, where other users of this machine could read it.
gitea() {
  local method="$1" path="$2"
  shift 2
  curl -sS -X "$method" --max-time 1800 -w '\n%{http_code}' \
    -K <(printf 'header = "Authorization: token %s"\n' "$GITEA_TOKEN") \
    -H 'Content-Type: application/json' \
    "$@" "$GITEA_URL/api/v1$path"
}

github_user="$(gh api user --jq .login)"
if [[ $dry_run -eq 0 ]]; then
  response="$(gitea GET /user)" || die "cannot reach $GITEA_URL"
  [[ "${response##*$'\n'}" == 200 ]] || die "Gitea refused the token: ${response%$'\n'*}"
  gitea_user="$(jq -r .login <<<"${response%$'\n'*}")"
  echo "copying to $GITEA_URL as $gitea_user"
fi

# Repositories as one JSON object per line.
list_repos() {
  local owner="$1"
  gh repo list ${owner:+"$owner"} --limit 4000 \
    --json name,owner,description,isPrivate,isFork,isArchived,url \
    --jq '.[] | {owner: .owner.login, name, description, private: .isPrivate, fork: .isFork, archived: .isArchived, url}'
}

copied=0 skipped=0 failed=()

import_repo() {
  local repo="$1" owner name target
  owner="$(jq -r .owner <<<"$repo")"
  name="$(jq -r .name <<<"$repo")"
  target="$name"
  [[ "$owner" == "$github_user" ]] || target="$owner-$name"

  if [[ $skip_forks -eq 1 && "$(jq -r .fork <<<"$repo")" == true ]]; then
    echo "skip   $owner/$name (fork)"; skipped=$((skipped + 1)); return
  fi
  if [[ $skip_archived -eq 1 && "$(jq -r .archived <<<"$repo")" == true ]]; then
    echo "skip   $owner/$name (archived)"; skipped=$((skipped + 1)); return
  fi

  if [[ $dry_run -eq 1 ]]; then
    echo "would  $owner/$name -> $target"; copied=$((copied + 1)); return
  fi

  local status
  status="$(gitea GET "/repos/$gitea_user/$target" -o /dev/null | tail -n 1)"
  if [[ "$status" == 200 ]]; then
    echo "skip   $owner/$name (already in Gitea as $target)"; skipped=$((skipped + 1)); return
  fi

  echo "copy   $owner/$name -> $target"
  local body response
  body="$(jq -n \
    --argjson repo "$repo" --arg target "$target" --arg token "$GITHUB_TOKEN" \
    --argjson mirror "$mirror" --argjson meta "$metadata" '{
      clone_addr: $repo.url,
      service: "github",
      auth_token: $token,
      repo_name: $target,
      description: ($repo.description // ""),
      private: $repo.private,
      mirror: $mirror,
      mirror_interval: "8h0m0s",
      lfs: true,
      issues: $meta, pull_requests: $meta, labels: $meta,
      milestones: $meta, releases: $meta, wiki: $meta
    }')"
  response="$(gitea POST /repos/migrate --data-binary @- <<<"$body")" || {
    echo "fail   $owner/$name: could not reach Gitea" >&2
    failed+=("$owner/$name"); return
  }
  status="${response##*$'\n'}"
  if [[ "$status" == 201 ]]; then
    copied=$((copied + 1))
  else
    echo "fail   $owner/$name: HTTP $status $(jq -r '.message // empty' <<<"${response%$'\n'*}" 2>/dev/null)" >&2
    failed+=("$owner/$name")
  fi
}

for owner in "${owners[@]:-}"; do
  while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    import_repo "$repo"
  done < <(list_repos "$owner")
done

echo
echo "done: $copied copied, $skipped skipped, ${#failed[@]} failed"
if [[ ${#failed[@]} -gt 0 ]]; then
  printf 'failed: %s\n' "${failed[@]}" >&2
  exit 1
fi
