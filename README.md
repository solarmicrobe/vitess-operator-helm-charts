# Vitess Operator Helm charts

Unofficial Helm packaging of the [PlanetScale Vitess Operator](https://github.com/planetscale/vitess-operator).

See the [chart README](charts/vitess-operator/README.md) for installation, configuration, upstream sources, and upgrade instructions. The chart installs the operator and CRDs; database clusters are created separately through custom resources.

Run the dependency-free render regression checks with `ruby tests/render.rb` (requires Helm and Ruby).

## Upstream updates

`upstream.lock.json` records the current official tag, resolved commit, release publication cursor, CRD filename mapping, and hashes of upstream deployment manifests. Source checks fetch through the existing GitHub CLI (`gh auth login` locally, `GITHUB_TOKEN` in Actions); Ruby uses only its standard library. Upstream files are data and are never executed.

```sh
ruby tests/upstream_test.rb
ruby tests/publish_prerelease_test.rb
ruby scripts/upstream.rb check-current
ruby scripts/upstream.rb detect
ruby scripts/upstream.rb prepare --dry-run
ruby scripts/upstream.rb prepare
ruby tests/render.rb
helm lint charts/vitess-operator
```

`check-current` compares all eight local CRDs and their fixtures directly with live source at the immutable commit, verifies the tag has not moved, and checks RBAC fixtures against upstream permissions. `detect` also examines every page of official GitHub releases, includes stable and prerelease releases, excludes drafts, and exits **2** when an update is queued (**1** for errors, **0** when current). This failed-check signal can notify repository watchers even when automated PR creation is unavailable. Configure GitHub notification preferences for Actions failures.

`prepare` processes exactly the next release after the locked publication timestamp and release ID, ordered by those fields. Backports therefore remain visible even when their operator version is lower. It resolves that tag once and fetches raw CRDs at the resulting commit. Dry runs and checks write nothing. Preparation validates all inputs and target paths before writing and restores prior files if a write fails. Run it in a clean worktree. CRD set changes, retargeted tags, fixture mismatches, or changes to upstream operator/RBAC/service-account/priority/kustomization manifests stop for manual reconciliation with the custom Helm templates. Schema byte changes within the existing eight CRDs can be prepared automatically. New unsupported tag formats also stop for review.

Each distinct upstream core version gets a new chart minor, starting with `v2.17.2` → `0.17.0`. Consecutive prereleases of the same core share the chart base (`v2.18.0-rc1` → `0.18.0-rc.1`), and stable promotion uses that base (`0.18.0`). If another release family interleaves, the next update allocates a fresh minor to preserve increasing chart versions. The command reports the selected chart version; it never reuses or downgrades one. Historical mappings stay in `tests/release-map.json` and the chart README; prep appends new entries.

The daily **Monitor upstream operator releases** workflow validates current source, then prepares and validates one PR on a deterministic `automation/upstream-<tag>` branch (for example, `automation/upstream-v2.17.2`) using only `GITHUB_TOKEN`. Any open PR from an in-repository branch with the reserved `automation/upstream-` prefix is left for review before another release is queued. Each release uses its own branch, so merged branches can remain without blocking future updates. If the target release branch exists without an open PR, preparation fails safely; inspect it and open its PR manually after a creation failure. Enable **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests** and allow job write permissions. Organization policy can block this setting; the failed workflow remains the notification fallback. No personal access token or automatic merge is required.

Bot PRs may require workflow approval, and events caused by `GITHUB_TOKEN` may not start ordinary CI. The preparation job runs automation tests, render tests, Helm lint, and live source verification before pushing, and records the validated head SHA in the PR. Reviewers must approve/run any required workflows and meet branch protection before merging. Preparing or merging a PR does not itself authorize bypassing the repository's release checks.

GitHub [automatically disables scheduled workflows in public repositories after 60 days without repository activity](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/disable-and-enable-workflows). If monitoring stops, re-enable it in the Actions tab or run `gh workflow enable monitor-upstream.yml`; run `gh workflow run monitor-upstream.yml` for a manual check.

Prerelease publication creates a draft marked as a prerelease and not latest before publishing, merges its chart into the Helm repository index, and explicitly refreshes GitHub Pages.
