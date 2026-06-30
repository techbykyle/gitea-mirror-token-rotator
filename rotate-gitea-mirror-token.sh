#!/usr/bin/env bash
#
# rotate-gitea-mirror-token.sh
#
# Rewrites the embedded GitHub token in every Gitea *pull mirror* under a
# gitea-repositories directory. For a pull mirror, Gitea stores the credential
# in the bare repo's git config (remote.origin.url), NOT in the database, so
# editing that key is the rotation. No Gitea restart is needed; the new token
# is read on the next mirror sync.
#
# Usage:
#   export GGS_GITHUB_TOKEN='github_pat_...'           # new token (never an arg)
#   ./rotate-gitea-mirror-token.sh [ROOT]              # dry run (default)
#   ./rotate-gitea-mirror-token.sh [ROOT] --apply      # rewrite configs
#   ./rotate-gitea-mirror-token.sh [ROOT] --apply --sync  # rewrite + validate
#
#   ROOT defaults to the current directory. Point it at e.g.
#   /mnt/nvme1/gitea/git/gitea-repositories
#
# --sync calls the Gitea API mirror-sync for each repo it rewrote, to confirm
# the new token authenticates. It requires (env only):
#   GGS_GITEA_BASE_URL   e.g. https://gitea.example.com
#   GGS_GITEA_TOKEN      a Gitea API token
#
set -euo pipefail

ROOT="."
APPLY=0
SYNC=0
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --sync)  SYNC=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    -*) echo "unknown flag: $arg" >&2; exit 2 ;;
    *) ROOT="$arg" ;;
  esac
done

TOKEN="${GGS_GITHUB_TOKEN:-}"
if [[ -z "$TOKEN" ]]; then
  echo "ERROR: GGS_GITHUB_TOKEN is not set (export it; do not pass on the command line)" >&2
  exit 3
fi
if [[ ! -d "$ROOT" ]]; then
  echo "ERROR: root directory not found: $ROOT" >&2
  exit 3
fi
command -v git >/dev/null 2>&1 || { echo "ERROR: git not found on PATH" >&2; exit 3; }

# --sync prerequisites
API=""
if [[ "$SYNC" -eq 1 ]]; then
  command -v curl >/dev/null 2>&1 || { echo "ERROR: curl not found on PATH (needed for --sync)" >&2; exit 3; }
  : "${GGS_GITEA_BASE_URL:?ERROR: GGS_GITEA_BASE_URL is required for --sync}"
  : "${GGS_GITEA_TOKEN:?ERROR: GGS_GITEA_TOKEN is required for --sync}"
  base="${GGS_GITEA_BASE_URL%/}"
  case "$base" in
    */api/v1) API="$base" ;;
    *)        API="$base/api/v1" ;;
  esac
  if [[ "$APPLY" -eq 0 ]]; then
    echo ">> note: --sync has no effect in a dry run (nothing is rewritten)."
  fi
fi

sync_repo() {  # owner repo
  local owner="$1" repo="$2" code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Authorization: token $GGS_GITEA_TOKEN" \
    "$API/repos/$owner/$repo/mirror-sync" 2>/dev/null || echo 000)"
  if [[ "$code" == "200" ]]; then
    echo "     sync: OK ($owner/$repo)"
    sync_ok=$((sync_ok + 1))
  else
    echo "     sync: FAILED http=$code ($owner/$repo)" >&2
    sync_fail=$((sync_fail + 1))
  fi
}

ts="$(date +%Y%m%d-%H%M%S)"
scanned=0 mirrors=0 changed=0 already=0 skipped=0 errors=0 sync_ok=0 sync_fail=0

if [[ "$APPLY" -eq 1 ]]; then
  echo ">> APPLY mode: configs WILL be rewritten (backups: config.ggs-bak-$ts)"
else
  echo ">> DRY RUN: nothing will be changed. Re-run with --apply to write."
fi
echo ">> root: $ROOT"
echo

# Bare repos live at  ROOT/<owner>/<repo>.git/config
while IFS= read -r -d '' cfg; do
  scanned=$((scanned + 1))
  repodir="$(dirname "$cfg")"
  label="${repodir#"$ROOT"/}"

  url="$(git config --file "$cfg" --get remote.origin.url 2>/dev/null || true)"
  [[ -z "$url" ]] && continue   # canonical (non-mirror) repo: no origin remote

  # Split scheme :// [userinfo @] host/path
  proto="${url%%://*}"
  rest="${url#*://}"
  if [[ "$rest" == *"@"* ]]; then
    creds="${rest%%@*}"
    hostpath="${rest#*@}"
  else
    creds=""
    hostpath="$rest"
  fi

  # Only GitHub mirrors
  [[ "$hostpath" == github.com/* ]] || continue
  mirrors=$((mirrors + 1))

  mirror_flag="$(git config --file "$cfg" --get remote.origin.mirror 2>/dev/null || true)"
  if [[ "$mirror_flag" == "false" ]]; then
    echo "SKIP (origin.mirror=false): $label"
    skipped=$((skipped + 1))
    continue
  fi

  # Preserve a username if one is present (user:token@), else token-only
  if [[ "$creds" == *:* && -n "${creds#*:}" ]]; then
    newcreds="${creds%%:*}:$TOKEN"
  else
    newcreds="$TOKEN"
  fi
  newurl="$proto://$newcreds@$hostpath"
  redacted="$proto://***@$hostpath"

  if [[ "$url" == "$newurl" ]]; then
    echo "OK   (token already current): $redacted"
    already=$((already + 1))
    continue
  fi

  # owner/repo for the API: ROOT/<owner>/<repo>.git
  owner="$(basename "$(dirname "$repodir")")"
  repo="$(basename "$repodir")"; repo="${repo%.git}"

  if [[ "$APPLY" -eq 1 ]]; then
    if cp -p "$cfg" "$cfg.ggs-bak-$ts" \
       && git config --file "$cfg" remote.origin.url "$newurl"; then
      echo "SET  $redacted   ($label)"
      changed=$((changed + 1))
      [[ "$SYNC" -eq 1 ]] && sync_repo "$owner" "$repo"
    else
      echo "ERR  failed to update: $label" >&2
      errors=$((errors + 1))
    fi
  else
    echo "WOULD SET  $redacted   ($label)"
    changed=$((changed + 1))
  fi
done < <(find "$ROOT" -mindepth 3 -maxdepth 3 -type f -name config -path '*.git/config' -print0)

echo
echo "Summary:"
echo "  configs scanned:        $scanned"
echo "  github mirrors found:   $mirrors"
if [[ "$APPLY" -eq 1 ]]; then
  echo "  rewritten:              $changed"
else
  echo "  would rewrite:          $changed"
fi
echo "  already current:        $already"
echo "  skipped (not mirror):   $skipped"
if [[ "$SYNC" -eq 1 && "$APPLY" -eq 1 ]]; then
  echo "  mirror-sync ok:         $sync_ok"
  echo "  mirror-sync failed:     $sync_fail"
fi
echo "  errors:                 $errors"
(( errors > 0 || sync_fail > 0 )) && exit 1 || exit 0
