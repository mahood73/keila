# Fork ARM64 images

This fork builds Keila for the ARM64 author-platform VPS. It starts from upstream
v0.40.2 (`d5f83d32bb0141265490755e893111d9fd3e9e1b`). No workflow writes to
pentacent repositories or registries. Deployment is a separate decision.

The maintained base is `release/0.40.2`, created at the deployed upstream tag.
The fork's `main` contains newer upstream development and is left untouched.
Image-build PRs target the release branch so merging does not silently upgrade
Keila. The workflow does not automatically publish pushes to `main`.

## Build and publish

The **ARM64 image** workflow runs on pull requests, pushes to `release/0.40.2` and
`codex/arm64-image-build`, tags matching `keila-v*`, and manual dispatches once
the workflow is present on the default branch. Pull requests test/build only.
Pushes and manual runs publish only after tests and the image smoke test pass.
Enabling Actions does not replay earlier pushes: if no runs appear after enabling
workflows, make a new commit on the build branch. The manual Run workflow control
requires this workflow's dispatch trigger on the repository's default branch.
Upstream's Docker Hub/Cloud publishing workflows are replaced in this branch.

- Native runner: `ubuntu-24.04-arm`, output `linux/arm64`.
- `ops/Dockerfile` pins the same Elixir base digest used by author-platform.
- Flags: `WITH_EXTRA=0`, `KEILA_CLOUD=0`; no Cloud license or mail credentials.
- Registry: `ghcr.io/mahood73/keila`.
- Every published build gets `sha-<full source commit>`; release tags such as
  `keila-v0.40.2-1` also become image tags. There is no floating `latest` tag.
- Authentication uses the workflow's `GITHUB_TOKEN` with `packages: write`.
- Enable Actions for the fork if GitHub has disabled them. If publishing is
  restricted by repository/account settings, permit this workflow to write packages.
- New GHCR packages default to private: after the first successful publication,
  change this package's visibility to **Public** in its package settings.
  Then verify an anonymous pull. No VPS registry credentials are needed for a
  public image. Repository visibility alone does not make the package public.

The image is built and loaded on the runner, smoke-tested, then that same local
image is tagged and pushed. The smoke script creates an internal Docker network,
Postgres on tmpfs and an empty Keila instance. It checks login, migrations, no
campaigns and an application restart. It publishes no host ports and performs no
mail sends. Containers, database and network are removed on exit.

Run the same checks locally:

```sh
docker build --platform linux/arm64 --build-arg WITH_EXTRA=0 \
  --build-arg KEILA_CLOUD=0 -f ops/Dockerfile -t keila:local-test .
sh ops/smoke-image.sh keila:local-test
```

## Consume an approved build

Use the registry digest printed in the successful workflow summary, for example
`ghcr.io/mahood73/keila@sha256:<registry-digest>`. It identifies the registry
manifest; it is not the old Docker image/config ID used for archive loading.

Before the first registry deployment, author-platform needs a reviewed change:
switch `keila/compose.yml` to that registry reference, replace `pull_policy: never`
with an appropriate pull policy, and update `keila/preflight.py` to validate the
registry image and this fork's source revision. Keep `platform: linux/arm64`.
Do not run the old archive deployment commands against the new reference.

After that separate change is approved, normal delivery is a scoped Compose pull
and recreation of Keila, followed by health checks. Publishing here never
contacts the VPS. Keep the previous approved digest for rollback; database
migration compatibility must also be considered for an application downgrade.

Full source remains in this public fork, and OCI labels link each image to its
source commit. Extra/Cloud code is excluded from the build.
