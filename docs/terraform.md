# Terraform Support

This template ships an optional Terraform workspace under `config/infra` to create and harden a GitHub repository.

Purpose:

- create or manage a GitHub repository through Terraform
- apply a solo-maintainer-friendly hardening baseline
- keep plan and apply behavior behind the root `make infra` workflow
- keep tokens and local state out of tracked files

Runtime shape:

- the infra image keeps a Debian-based nonroot runtime layer
- the image copies in `terraform` from the selected Terraform Docker Hub image
- the root workflow is implemented by
  [`scripts/infra.sh`](../scripts/infra.sh)

Usage:

```sh
PROJECT_CFG_FILE=config/project.cfg make infra
APPLY=true GITHUB_TOKEN=... make infra
```

Workflow notes:

- `make example` still points at the smaller Go demo under `src`
- use `make infra` for the Terraform workspace under `config/infra`
- `make infra` builds the infra dev container image
- `make infra` checks Terraform formatting and validates using the reviewed
  `.terraform.lock.hcl`; ordinary runs never delete or update provider locks
- `make infra` generates `.tmp/infra/github-repository.tfplan`
- `make infra` prints the reviewed apply command
- `APPLY=true make infra` reuses the same flow, then applies the generated plan

Release-scan defaults:

- SBOM generation is disabled by default for this workspace
- Grype scanning is disabled by default for this workspace
- the infra flow is centered on the generated Terraform plan
- the infra workspace is not treated as a published release artifact set

Misconfiguration scanning:

- `make scan` runs Trivy against `config/infra` with the Terraform checks
  enabled, skipping the downloaded `config/infra/.terraform` providers and
  any downloaded modules (`--tf-exclude-downloaded-modules`)
- `config/.trivyignore` suppresses `GIT-0001` (repository is public) because
  this template's own repository is public on purpose
- a derived private repository should set `repository_visibility = "private"`
  and delete that entry so Trivy flags any accidental switch back to public

Repository hardening defaults:

- Dependabot alerts stay enabled
- Dependabot security updates default to off because Renovate opens
  vulnerability-fix PRs from those alerts
- default-branch rulesets stay enabled
- linear history stays enabled
- non-fast-forward protection stays enabled
- merge review requirements default to off so a single owner can keep working
  without needing a second approver
- required status checks validate automation but do not supply independent
  approval; teams can opt into the commented review profile in
  `config/infra/terraform.tfvars.example` after assigning real code owners
- public repositories get secret scanning and push protection through the
  `security_and_analysis` block
- private or internal repositories depend on GitHub Secret Protection plan and
  organization settings for secret scanning and push protection
- the default branch ruleset requires the `test-code`, `test-repo`, and
  `scan-repo` GitHub Actions checks before merge
- the release tag ruleset protects `refs/tags/v*` tags from deletion or
  retagging
- neither ruleset has a bypass actor by default; set
  `ruleset_admin_bypass = true` to let repository admins bypass both (for
  example, to fix a mistaken release tag)
- the release workflow also verifies that a tag points at default-branch history
  before publishing artifacts
- `archive_on_destroy` defaults to `true`, so a Terraform destroy archives the
  repository instead of deleting it

Before `make infra`:

- update `terraform.tfvars.example` with your repository details
- keep `default_branch = null` when an existing repository's current default
  branch should stay unchanged
- set `default_branch` only when Terraform should manage that setting

Before `APPLY=true make infra`:

- export a token in the environment
- do not commit the token to Terraform files, examples, plans, logs, or docs

```sh
export GITHUB_TOKEN=replace-with-a-real-token
```

For an existing repository whose rulesets were created outside Terraform:

- import them before the first apply, or apply creates duplicates
- the import ID is `<repository>:<ruleset id>`; list IDs with
  `gh api repos/OWNER/REPO/rulesets`
- match `ruleset_admin_bypass` to the live bypass list, then review the plan

```sh
terraform import github_repository_ruleset.default_branch REPO:BRANCH_RULESET_ID
terraform import github_repository_ruleset.release_tags REPO:TAG_RULESET_ID
```

For organization or GitHub Enterprise repositories:

- adjust provider settings before applying
- adjust input defaults before applying
- verify GitHub-side controls before relying on them

Review ownership in a derived repository's `.github/CODEOWNERS`: assign real
maintainers or teams to `.github/workflows/`, `scripts/`, `config/infra/`, and
the release policy files (`scripts/release-policy.sh`,
`config/release-exception.cfg`). Keep owners independent of routine authors
where review must be independent. A sample entry is
`/.github/workflows/ @your-org/release-maintainers`; replace the handle before
enabling `require_code_owner_review`.

After an authorized apply, inspect **Settings → Rules → Rulesets** for active
default-branch and `v*` tag rulesets, bypass actors, approval count, stale and
last-push approval, and the actual `test-code`, `test-repo`, and `scan-repo`
contexts. Confirm the checks have run at least once. Inspect **Settings →
General → Releases** for immutable releases; Terraform does not enable that
setting. An unapplied plan supplies no protection. GitHub rulesets are available
for public repositories on Free and for public/private repositories on Pro,
Team, and Enterprise Cloud; verify the derived repository's plan and visibility.

If CodeQL is enabled, add its actual per-language check names to
`required_status_checks` after they have appeared on a pull request. The
template cannot require CodeQL by default because derived repositories may
not enable it or may analyze different languages. Keep
`ruleset_admin_bypass = false` if the checks must apply to administrators too.
Enable immutable releases in GitHub settings before the next publication;
the setting protects published assets and their associated tags, while the
tag ruleset protects `v*` refs before publication.

## Provider Lock Maintenance

- Keep `config/infra/.terraform.lock.hcl` in version control and the template
  archive. It records provider checksums for Linux amd64 and arm64 containers,
  following [Terraform's lockfile guidance](https://developer.hashicorp.com/terraform/language/files/dependency-lock).
- After changing the provider version, run `INFRA_UPDATE_LOCK=true make infra`
  and review the lockfile together with the version change. This also applies
  to Renovate PRs that change the provider selector; they require this reviewed
  lock refresh before the ordinary validation check can pass.
- Lock maintenance cannot be combined with `APPLY=true`. Normal validation uses
  `terraform init -lockfile=readonly` and fails on an outdated lock.
- The container receives `GITHUB_TOKEN` by environment variable name. No token
  is placed in command arguments or build layers.
