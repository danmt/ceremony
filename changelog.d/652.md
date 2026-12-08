### Added

- The release guard: `actions/release-label` fails a PR that turns a version into a release without the `release` label, as the check `release-label`; the housekeeping caller gains the job, and `--format json` prints a check-run body for crew's engine (#652).
- `.github/labels.conf` takes `version_file=` (default `VERSION`, several for release tracks), `maintainer=`, `maintainer_merge=` and `maintainer_merge_release=` (both `off` by default) (#652).
- `bin/ceremony-merge-gate` answers whether the maintainer's `merge-approved` may merge a PR; MAINTAINER.md joins the vendored role files, and TRIAGE.md gains the crew path (#652).

### Changed

- The sweep's `pr_workflow_graded` default is `refs-not-closing release-label`, so a red release guard counts toward `blocker:ci-red` (#652).
