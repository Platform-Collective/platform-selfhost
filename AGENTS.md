# Instructions for coding agents

This repository holds the self-hosting scripts and manifests for the platform: it is what
users clone onto their servers. A change here runs unattended on production installs with
real data, so prefer small, reviewable changes and never trade safety of existing installs
for convenience.

## Working mode

- **Edit and validate only.** Do not start, stop, upgrade, back up or restore a stack, and do
  not touch host services. Never run: `./setup.sh` without `--no-start`, `./restore.sh`,
  `./nginx.sh`, `./migrate-from-huly.sh`, `traefik/setup.sh`, `docker compose up|down|restart|rm|exec|run`,
  `kubectl apply|delete`, `helm install|upgrade|push`, anything with `sudo`.
- **Do not read local config or secrets**, even if they exist in the working copy:
  `huly_v7.conf` (and `.env`, which is a tracked symlink to it), `huly.conf`, `custom.conf`,
  `compose.override.yml`, `.*.secret`, `backup-offsite.env`, `backups/`, `traefik/config/`,
  `traefik/certs/`, `traefik/letsencrypt/`, `traefik/.dashboard.password`. Work from the
  tracked templates (`.template.*.conf`, `*.example`) instead.
- Never commit real hostnames, e-mail addresses, tokens or generated secrets. The demo values
  in `kube/config/secret.yaml` are intentional placeholders for the kind-based CI.

## Deployment variants

| Variant | Files | Status | Checked by |
|---|---|---|---|
| Docker Compose (CockroachDB, default) | `compose.yml`, `setup.sh`, `.template.*.conf`, `.huly.nginx`, `nginx.sh` | primary, supported | `compose-smoke` (fresh install + upgrade) |
| Docker Compose + PostgreSQL | `compose.postgres.yml` overlay | supported | `compose-smoke` matrix |
| Traefik | `traefik/` | **stale on `main`**; rewrite in progress in PR #21 (becomes the `compose.traefik.yml` overlay) | nothing on `main` |
| Kubernetes sample | `kube/` | sample, kept in sync | `ci` workflow (kind) |
| Helm chart | `helm/huly/` | published to GHCR on every push to `main` that touches `helm/**` | `helm lint` + `helm template` |
| Migration from upstream Huly | `migrate-from-huly.sh`, `migration/` | supported | `migrate-from-huly` (unit + e2e) |

- Do not edit `traefik/` on `main` while PR #21 is open; contribute to that PR instead.
- `compose.yml` is the source of truth. When you add, remove or rename a service, port,
  volume or environment variable there, update the other places in the same change, or say
  in the PR description which ones are intentionally left alone:
  `.template.*.conf` and `setup.sh` (new variables), `.huly.nginx` (routes), the overlays
  (`compose.postgres.yml`, later `compose.traefik.yml`), `kube/`, `helm/huly/`,
  `migration/image-map.txt` (new images), `backup.sh`/`restore.sh` (new volumes),
  `ARCHITECTURE_OVERVIEW.md` and `README.md`.

## Versions

- The platform version lives in several places that must agree. `tests/check-versions.sh`
  verifies them; bump all of them together:
  - `.template.huly.conf`: `HULY_VERSION` and `DESKTOP_CHANNEL` (same number without the
    leading letter)
  - `kube/*/*-deployment.yaml`: every `platformcollective/*` image tag
  - `helm/huly/values.yaml`: `hulyVersion`; `helm/huly/Chart.yaml`: `appVersion`
- The Helm chart is pushed to GHCR on every push to `main` that touches `helm/**`, under
  `version` from `helm/huly/Chart.yaml`. When you change chart templates or the shape of
  `values.yaml`, say so in the PR description so the maintainer can decide on a chart
  version bump.
- Do not bump stateful infrastructure images (PostgreSQL, CockroachDB, Redpanda,
  Elasticsearch, Silo, MongoDB) on your own. Their on-disk formats need a manual migration;
  the policy is written down in `.github/dependabot.yml`. If a task asks for such a bump, it
  needs a `MIGRATION.md` section with the upgrade steps.
- If an upgrade needs any manual step from the user (config change, new or removed service,
  data migration), describe it in `MIGRATION.md` and, when relevant, `guides/upgrading.md`.

## Compatibility rules for scripts

- Existing installs must keep working: `setup.sh` is re-run on upgrade and regenerates
  `huly_v7.conf` from the templates. Keep user-set values, never rotate existing secrets,
  never switch `DB_TYPE`, never move or delete data without an explicit flag.
- Scripts must run on a plain Linux server and on macOS: bash, no GNU-only flags without a
  fallback (`sed -i.bak` then remove the backup, not `sed -i`), support both `docker compose`
  and `docker-compose` where the script already does.
- Anything destructive (`rm -rf`, volume wipes, overwriting config) must be scoped to a
  variable that was validated as non-empty and must be reachable only through an explicit
  option or confirmation.
- `setup.sh` and `MIGRATION.md` are edited by most PRs. Rebase on the latest `main` before
  touching them, and in `MIGRATION.md` only add your own section.

## Validation without starting anything

Run what applies to your change before finishing:

```bash
tests/lint.sh                      # bash -n + shellcheck for every script (or pass files)
tests/check-versions.sh            # version pins agree across compose/kube/helm
python3 -m unittest discover -s tests/migration -v      # migration planner tests
helm lint helm/huly && helm template huly helm/huly --set domain=ci.example.com >/dev/null
```

To validate the Compose files you need a config. In a scratch clone with **no** existing
`huly_v7.conf`, generate a throwaway one, then check every overlay combination:

```bash
./setup.sh --quick --no-start < /dev/null      # add `--db postgres` for the PostgreSQL overlay
docker compose config -q
```

Full install, upgrade and migration tests need Docker and run in CI (`compose-smoke`,
`migrate-from-huly`, `ci`); do not try to reproduce them locally unless asked. State in your
summary which checks you ran and which are left to CI.

## Commits and authorship

- **The author of a commit is the person who asked for the change** and is accountable for
  it; the agent is credited in a trailer. Commit with the git identity that is already
  configured: do not pass `--author`, `-c user.name=...` / `-c user.email=...`, do not set
  `GIT_AUTHOR_*` / `GIT_COMMITTER_*`, and do not change the git config.
- End every commit message you write with a trailer naming the agent and model, for example:

  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  ```

  Keep a `Claude-Session:` trailer if your environment adds one.
- `Signed-off-by` is the person's own statement. Never write it by hand and never add it
  for someone else; use `git commit -s` only when the user asked for a sign-off, so that it
  carries their configured identity.
- If the configured identity is the agent's own (a cloud session without the user's git
  identity), do not invent or guess a person's name or e-mail. Commit as configured, without
  `Signed-off-by`, and name the person who requested the work in the pull request
  description.
- Do not rewrite the author of existing commits, and do not amend or force-push commits you
  did not create in this session.

## Style

- Documentation and comments are in English. Explain *why* in comments, as the existing
  scripts do, especially around anything that protects user data.
- Keep user-facing messages and option names of the scripts stable; guides and third-party
  tutorials quote them.
