# Releasing Honu

The [release workflow](.github/workflows/release.yml) accepts stable tags
of the form `vMAJOR.MINOR.PATCH`. Pushing a tag starts the release.

## Prepare a release

1. Set `@version` in [mix.exs](mix.exs) and update the installation example
   and any affected guides. Document breaking changes, database migrations
   and recovery steps.
2. Put the release first in [CHANGELOG.md](CHANGELOG.md). Use a heading
   such as `## 0.4.0` and `###` for subsections. Remove the `(unreleased)`
   marker before tagging. GitHub and Hex record the publication dates.
   Relative links in the notes are resolved against the tagged changelog.
3. Review the release in a pull request. Confirm all new guides are
   tracked. The [CI workflow](.github/workflows/ci.yml) tests the supported
   versions, checks formatting, builds the docs and package, and runs
   `mix hex.publish --dry-run`.

To preview the notes and inspect the package locally, run these commands
from the repository root with the version you intend to release.

```bash
tag=v0.4.0
mix run --no-start --no-compile --no-deps-check scripts/release_notes.exs "$tag"
MIX_ENV=dev mix deps.get --only dev --check-locked
MIX_ENV=dev mix docs --warnings-as-errors
package_dir="$(mktemp -d)/honu"
MIX_ENV=dev mix hex.build --unpack --output "$package_dir"
MIX_ENV=dev mix hex.publish --dry-run --yes
```

Check the guides and formatter settings in `$package_dir`.
The documentation links point to the release tag. Those links become live
once the tag exists on GitHub.

## Publish

Merge the release pull request. From a clean checkout, fetch `main` and
confirm the commit is the reviewed release commit.

```bash
git fetch origin main --tags
git log -1 --oneline origin/main
```

After verifying the commit, create and push only the release tag.

```bash
tag=v0.4.0
git tag -a "$tag" origin/main -m "Release $tag"
git push origin "refs/tags/$tag"
```

1. The workflow verifies that the commit is on `main`, the tag matches
   `@version` and the first changelog entry is ready. It runs the full CI
   matrix against that commit.
2. The publish job runs `mix hex.publish --yes --wait` in the `hex`
   environment. Open **Staged releases** on Hex. Check the repository,
   tag, commit, version, package and documentation before approving with
   2FA. Stay available while the job waits.
3. After Hex accepts the release, a separate job creates the GitHub
   release from the changelog using the existing tag.
4. Check [Hex](https://hex.pm/packages/honu),
   [HexDocs](https://honu.hexdocs.pm/) and
   [GitHub releases](https://github.com/elixir-honu/honu/releases).
   Install the exact version in a clean consumer and check the upgrade
   guide and source links.

## If a release stops

- **Checks failed before publishing.** Retry transient failures on the
  same commit. For source changes, prepare a new version and tag.
- **Approval timed out or the publish job failed.** Check both staged and
  public releases on Hex before retrying. An expired Actions job can
  leave a pending release. Resolve it on Hex first. If the version is
  already public, skip publishing and finish the GitHub release below.
- **Only the GitHub release failed.** Re-run the failed job. If the
  publish job timed out and Hex was approved later, use the commands
  below from a checkout of the exact published tag. Check that the release
  does not already exist. The recovery commands below require the GitHub CLI.
- **A published version needs a correction.** Prefer a new patch release
  for compatible changes. Keep existing tags intact. Consult the
  [Hex publishing guide](https://hex.pm/docs/publish) for exceptional
  cases such as a package that must be retired.

To create a missing GitHub release after confirming publication on Hex,
check out the published tag and run the following.

```bash
tag=v0.4.0
notes="$(mktemp)"
mix run --no-start --no-compile --no-deps-check scripts/release_notes.exs "$tag" > "$notes" &&
  gh release create "$tag" --verify-tag --title "$tag" --notes-file "$notes"
```

## One-time setup

Complete these checks before pushing the first release tag.

1. In GitHub, protect `main` and restrict who can create `v*` tags. Block
   updates and deletions of release tags. Review workflow changes before
   merging. Create the `hex` environment and allow deployments from tags
   matching `v*` only.
2. On [Honu's Hex page](https://hex.pm/packages/honu), a package owner
   with 2FA must open **Settings → Workload identities** and add the
   following [GitHub identity](https://hex.pm/docs/workload-identity).

   | Field | Value |
   | --- | --- |
   | Repository owner | `elixir-honu` |
   | Repository | `honu` |
   | Workflow filename | `release.yml` |
   | Environment | `hex` |

3. Turn on **Settings → Staged publishing** on Hex. Confirm a maintainer
   with 2FA can approve the release. **Without this setting, the publish
   job can release immediately.** The `--wait` flag waits for an approval
   that Hex requires. It cannot turn on approval.
4. Keep Hex credentials out of GitHub. Only the publish job can request
   an OIDC token. Keep its actions pinned to full commit SHAs and review
   those pins when upgrading. Hex exchanges the GitHub identity for a
   short-lived token scoped to Honu.
