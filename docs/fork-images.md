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
`codex/arm64-image-build`, release tags matching `keila-v*-hoodhaus-followups.*`, and manual dispatches once
the workflow is present on the default branch. Pull requests test/build only.
Branch pushes and manual runs publish SHA candidates only after tests, image
smoke and the isolated SMTP follow-up proof pass. Release-tag pushes promote an
already-tested manifest; they do not rebuild or run the application.
Enabling Actions does not replay earlier pushes: if no runs appear after enabling
workflows, make a new commit on the build branch. The manual Run workflow control
requires this workflow's dispatch trigger on the repository's default branch.
Upstream's Docker Hub/Cloud publishing workflows are replaced in this branch.

- Native runner: `ubuntu-24.04-arm`, output `linux/arm64`.
- `ops/Dockerfile` pins the same Elixir base digest used by author-platform.
- Flags: `WITH_EXTRA=0`, `KEILA_CLOUD=0`; no Cloud license or mail credentials.
- Registry: `ghcr.io/mahood73/keila`.
- Every published build gets unique `sha-<source>-run-<run-id>-<attempt>`. The
  canonical `sha-<source>` alias is created only if absent and never moved, so
  rebuilding the same source preserves its earlier image. Permanent release aliases
  use `<upstream>-hoodhaus-followups.<revision>`, e.g.
  `0.40.2-hoodhaus-followups.1`. There is no floating `latest` tag.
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
`ghcr.io/mahood73/keila:0.40.2-hoodhaus-followups.1@sha256:<registry-digest>`. It identifies the registry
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

## Stable upstream policy and permanent release promotion

Track published stable `pentacent/keila` releases only. Unreleased upstream
commits require an explicit reviewed exception. Author-platform's existing
Renovate tracks the upstream baseline and opens a draft, manual-review MR;
that MR stays open until a linked fork port is tested and its released image
is pinned there. See author-platform `docs/keila-releases.md`. Do not merge a
tracking-only bump as if it represented a completed source upgrade.

Keep the fork patches when porting an upstream release. Continue using the
maintained release/feature lineage rather than merging development `main`.
The current welcome-follow-up source is `424ad918552bb29d3c246383f20d638a7e266e16`
on draft PR #2, which remains a separate unmerged feature decision. Release
promotion does not merge that PR or enable any follow-ups.

Each distinct artifact, including a rebuild of the same source, gets a fresh
positive revision: `.1`, `.2`, and so on. Reset to `.1` when the upstream version
changes. Preserve all old release and SHA tags. The image label records its
actual source commit; the Git release tag records the promotion request and
may point at a later metadata/workflow commit.

1. Build a source candidate through the normal branch CI: application tests,
   native ARM64 image, startup/restart smoke and isolated SMTP proof. Review
   the successful `ARM64 image` publication run and its digest/source evidence.
2. Update `ops/release.json` with the upstream version, next fork revision,
   tested full source SHA, exact registry manifest digest and `artifact_tag`
   from the successful build summary. A same-source rebuild must use its unique
   run/attempt tag; old descriptors without this field retain the historical
   `sha-<source>` default. The source must
   be an ancestor of this checkout and contain the welcome-follow-up code.
3. Run `python3 ops/promote-release.py --ref keila-v0.40.2-hoodhaus-followups.1`
   (substitute the selected release). Verification is read-only by default.
   It checks source version, successful push or manual-dispatch publication CI,
   exact run/attempt for unique candidates, candidate-tag identity,
   manifest/config hashes, platform and source labels. An existing release
   must resolve to the identical manifest; lookup errors never mean missing.
4. Review/commit the metadata and workflow, then create and push the matching
   Git tag, e.g. `keila-v0.40.2-hoodhaus-followups.1`. The tag-triggered job
   checks out that promotion commit and repeats verification before logging
   in using the workflow's package-write token.
5. The job uses `docker buildx imagetools create --prefer-index=false` to copy
   the single-image manifest without creating an index or rebuilding. It then
   verifies the release manifest byte-for-byte. Matching retries are no-ops;
   an existing different release is rejected. Only one operator should promote
   releases at a time; GHCR tags themselves do not enforce immutability.
6. Independently verify anonymous resolution, digest and ARM64 source labels.
   Update author-platform's original draft MR with the release-tag-plus-digest
   reference, preflight expectations and evidence. Do not deploy here.

The initial descriptor promotes the already-reviewed 0.40.2 follow-up image:
`sha256:9e4ce97ee23725b068fce5b068cffbb89f1996a3af4d964af57fd63a7819e314`.
Neither a new build nor a new schema/application change is involved.
