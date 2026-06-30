# gitea-mirror-token-rotator

Rotate the GitHub access token embedded in every Gitea **pull mirror** by
rewriting it directly on the Gitea server's filesystem, with an optional pass
to trigger and validate each mirror's sync through the Gitea API.

## Why this exists

Gitea pull mirrors authenticate to GitHub with a token that is embedded in the
mirror's git remote URL. When that token expires or is revoked, every mirror
silently stops pulling. There is **no Gitea API endpoint to update a pull
mirror's credentials** — `auth_token` only exists when *creating* a mirror
(`/repos/migrate`), and `EditRepoOption` exposes `mirror_interval` but no auth
field. The credential is not in the database either: for a pull mirror, Gitea
reads the remote address back from the bare repo's git config at sync time
(`remote.origin.url`). Rewriting that one config key is the rotation.

This script does exactly that, in bulk, safely.

## Requirements

- Filesystem access to the Gitea `gitea-repositories` directory (SSH to the
  node, a mounted volume, `kubectl exec`, etc.). You must be able to read and
  write the bare repo `config` files.
- `git` on `PATH`.
- `curl` and a Gitea API token **only** if you use `--sync`.

## Usage

The new token is read from the environment, never passed as an argument, so it
cannot leak into shell history or `ps`.

```bash
export GGS_GITHUB_TOKEN='github_pat_yourNewToken'

# 1) Dry run — reports what WOULD change, writes nothing
./rotate-gitea-mirror-token.sh /mnt/nvme1/gitea/git/gitea-repositories

# 2) Apply — rewrites remote.origin.url for every GitHub pull mirror
./rotate-gitea-mirror-token.sh /mnt/nvme1/gitea/git/gitea-repositories --apply

# 3) Apply + validate — also queue a mirror-sync per repo and check it succeeds
export GGS_GITEA_BASE_URL='https://gitea.example.com'
export GGS_GITEA_TOKEN='your_gitea_api_token'
./rotate-gitea-mirror-token.sh /mnt/nvme1/gitea/git/gitea-repositories --apply --sync
```

`ROOT` defaults to the current directory if omitted.

### Flags

| Flag       | Effect                                                                 |
|------------|------------------------------------------------------------------------|
| *(none)*   | Dry run. Reports planned changes; touches nothing.                     |
| `--apply`  | Rewrite `remote.origin.url` for each GitHub pull mirror.               |
| `--sync`   | After each rewrite, `POST /api/v1/repos/<owner>/<repo>/mirror-sync` and check for HTTP 200. No effect without `--apply`. |
| `-h`       | Show usage.                                                            |

### Environment variables

| Variable             | Required           | Purpose                                  |
|----------------------|--------------------|------------------------------------------|
| `GGS_GITHUB_TOKEN`   | always             | The new GitHub token to write.           |
| `GGS_GITEA_BASE_URL` | with `--sync`      | Gitea base URL, e.g. `https://gitea.example.com`. |
| `GGS_GITEA_TOKEN`    | with `--sync`      | Gitea API token used to trigger syncs.   |

## What it touches (and what it doesn't)

- Walks `ROOT/<owner>/<repo>.git/config` and edits **only** the
  `remote.origin.url` key, leaving `mirror = true`, `fetch`, and everything
  else intact.
- Acts **only** on mirrors whose `origin` points at `github.com`. Canonical
  (non-mirror) Gitea repos have no `origin` remote and are skipped; wikis and
  non-GitHub remotes are skipped.
- Preserves an existing username in the URL. Gitea stores credentials as
  `https://oauth2:<token>@github.com/...`, so `oauth2` is kept and only the
  token is swapped. A token-only form (`https://<token>@github.com/...`) is
  also handled.
- Never prints the token — URLs are shown as `https://***@github.com/...`.

## Safety

- **Dry run by default.** Nothing changes until you pass `--apply`.
- **Per-file backup.** Each rewritten config is copied to
  `config.ggs-bak-<timestamp>` beside it before editing. Roll back by copying
  the backup over `config`.
- **Idempotent.** Repos already on the new token are reported as
  `already current` and skipped, so re-running after a partial failure does not
  re-sync everything.
- **Non-zero exit** on any write error or failed sync.

No Gitea restart is needed — the new token is read on the next sync.

### Cleaning up backups

Once you have confirmed the rotation, remove the backup files:

```bash
find /mnt/nvme1/gitea/git/gitea-repositories -name 'config.ggs-bak-*' -delete
```

## Notes and caveats

- `mirror-sync` only **queues** a sync; HTTP 200 means Gitea accepted the
  request. To observe the actual pull result, watch the Gitea logs or the
  repo's mirror status in the UI.
- With hundreds of mirrors, `--sync` queues hundreds of GitHub fetches at once.
  That is normally fine; if you want to stagger them, open an issue / extend the
  script with a delay or limit.
- Prefer running during a quiet window. Editing a config mid-sync of that one
  repo is harmless (only `config` is touched, never refs or objects), but it is
  cleaner to avoid.

## Example config it operates on

```ini
[core]
        repositoryformatversion = 0
        filemode = true
        bare = true
[remote "origin"]
        url = https://oauth2:<token>@github.com/sfmetrics/model-politician.git
        fetch = +refs/*:refs/*
        mirror = true
        fetch = +refs/tags/*:refs/tags/*
```

After rotation, only the `<token>` portion of `url` changes.
