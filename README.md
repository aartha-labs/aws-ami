# GitSnap runner AMIs

Packer pipeline that bakes the public EC2 AMIs [GitSnap](https://gitsnap.dev)
launches its self-hosted GitHub Actions runners from. Users choose an OS in
[the GitSnap app](https://app.gitsnap.dev), and GitSnap picks the newest AMI
this repository published for it.

Each image has the runner's native dependencies (icu, openssl, krb5, zlib,
lttng-ust) and a verified, pre-extracted
[actions/runner](https://github.com/actions/runner) under `/opt/actions-runner`.
Instances launched from them therefore skip the per-boot dependency install
and runner download.

| Distro | Versions | Arches |
|---|---|---|
| Ubuntu | 22.04, 24.04, 26.04 | x86_64, arm64 |
| Amazon Linux | 2023 | x86_64, arm64 |
| CentOS Stream | 9, 10 | x86_64, arm64 |

## How GitSnap finds images

This repository does not publish AMI IDs: they change with every weekly build,
and an AMI is deleted a day after its replacement is published. GitSnap
resolves the newest image per OS, arch and region by owner and name:

```bash
aws ec2 describe-images --region us-east-1 --owners 797662664101 \
  --filters 'Name=name,Values=gitsnap-runner-ubuntu-24.04-x86_64-*' \
  --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text
```

Only the newest image for each `gitsnap-runner-<os>-<os-version>-<arch>` in
each region in `regions.txt` is guaranteed to exist.

## What is in an image

| Path | Contents |
|---|---|
| `/opt/actions-runner/<version>/` | Extracted runner, root-owned, read-only to others |
| `/opt/actions-runner/current` | Symlink to the version above |
| `/opt/actions-runner/cache/actions-runner-linux-<arch>-<version>.tar.gz` | sha256-verified tarball |
| `/etc/gitsnap/ami-manifest.json` | Bake description (`schema: 1`), see `provision/40-manifest.sh` |

The images deliberately do **not** create a `runner` user. User creation is
left to the launch-time bootstrap, and bootstraps commonly run
`useradd -m runner` under `set -e`, which a pre-existing user would break. On Ubuntu, `apt-daily`/`unattended-upgrades` are disabled so they
cannot hold the dpkg lock during boot. Security patches arrive by rebuilding
instead: every build applies all available package updates on top of the
newest base AMI (`provision/05-upgrade-packages.sh`). `build.yml` rebuilds
every image weekly; dispatch it when a fix cannot wait.

AMI tags: `gitsnap:managed=true`, `gitsnap:os`, `gitsnap:os-version`,
`gitsnap:arch`, `gitsnap:runner-version`, `gitsnap:manifest-schema`,
`gitsnap:source-ami`, `gitsnap:build-sha`, `gitsnap:ami-version`. AWS shows
tags only to the owning account, even on public AMIs, so they drive this
pipeline (promote, prune) but other accounts cannot filter on them. Other
accounts discover images by owner `797662664101` and name. Names follow
`gitsnap-runner-<os>-<os-version>-<arch>-<YYYYMMDD>-<n>`, for example
`gitsnap-runner-al2023-2023-x86_64-20261230-1`. `scripts/next-ami-version.sh`
picks `n` as one more than the highest number already used that day in any
region in `regions.txt`; `make build AMI_VERSION=…` overrides it.

## Layout

```
packer/            Packer template (one amazon-ebs source, provisioners, manifest)
distros/           One var-file per distro: base AMI owner/name filter per arch, SSH user
provision/         Provisioners, run in order; 90-cleanup.sh must stay last
tests/             Audit user data for the smoke test
scripts/           smoke, simulate, promote, prune, sweep-orphans, latest-runner,
                   lint-secrets, next-ami-version, setup-github
terraform/ci/      OIDC provider, build/publish/prune roles, public AMI unblock
runner-version.json  Pinned runner version + sha256 per arch
regions.txt        Regions the AMIs are copied to and made public in
```

## Local usage

Requires `packer`, `jq`, `shellcheck` and AWS credentials for the builder
account.

```sh
make lint                                         # fmt, validate (all 12 combos), shellcheck, secret lint
make build DISTRO=ubuntu-24.04 ARCH=x86_64        # private AMI in us-east-1, log in build-<distro>-<arch>.log
make smoke AMI=ami-... DISTRO=ubuntu-24.04 ARCH=x86_64
scripts/promote.sh ami-... us-east-1              # copy, make public, deprecate in 180 days
scripts/prune.sh [--apply] [--keep 1]             # dry run by default
```

Without local Packer, pass the Docker image:
`make lint PACKER="docker run --rm -v $PWD:/w -w /w -e PACKER_PLUGIN_PATH=/w/.packer.d/plugins hashicorp/packer:light"`.
`scripts/promote.sh` needs bash 4+, so on macOS run it in CI or with Homebrew bash.

## Container simulation

`make simulate DISTRO=… ARCH=…` runs the provisioners inside the distro's
container image. It is a quick, AWS-free check of the bake only (packages,
runner and manifest). Containers are not representative of cloud-init or sshd;
the smoke test covers those on real EC2.

## Secrets hygiene

The images are public, and anyone can copy their snapshot and read raw blocks.
Defenses, in order:

1. **No secret ever enters the build instance.** It has no instance profile,
   no EC2 user data and no tokens; provisioners get only version, sha and os
   values. `scripts/lint-secrets.sh` enforces this in CI.
2. **`provision/90-cleanup.sh`** removes:
   - every `authorized_keys` file and the SSH host keys
   - cloud-init state, `machine-id` and the random seed
   - DHCP leases, shell histories, `/tmp` and `/var/tmp`
   - journals, logs and package caches

   It then fails the build if any key or credential file, or secret-like
   content, remains.
3. **Smoke test (audit instance)** boots the AMI without a key pair. It
   checks that no `authorized_keys` exists, that host keys and `machine-id`
   differ from the build's, that nothing in tmp predates boot, and that the
   logs hold only one boot.

## CI

| Workflow | Trigger | AWS role | What it does |
|---|---|---|---|
| `lint.yml` | PR, push | none | `make lint`; `simulate` matrix (6 distros × x86_64/arm64 runners) |
| `build.yml` | dispatch, weekly, push to image files on `main` | build → publish | Steps below |
| `runner-bump.yml` | daily | none | Opens a PR when actions/runner releases |
| `prune.yml` | daily | prune (`ami-maintenance`) + build | Keeps the newest public AMI per os/version/arch per region and deregisters older ones 24 hours after their replacement was published. Unpublished AMIs go after 24 hours and never replace a public one. Also sweeps CI leftovers older than 3h |

`build.yml` runs:

1. **matrix**: validates the inputs.
2. **build** (×12):
   - Packer builds a private AMI.
   - The smoke test boots the AMI without a key pair: leftover audit, identity regeneration, and the runner copied and run unprivileged.
3. **collect**: gathers the AMIs that passed.
4. **promote**: runs in the `public-ami` environment and **waits for a reviewer**, including on weekly runs. One approval covers the run. It copies each AMI to `regions.txt`, sets IMDSv2, makes it public and schedules deprecation (180 days, a fallback in case builds stop).

### Three roles, gated by OIDC subject

| Role | Assumable from | Can |
|---|---|---|
| `gitsnap-ami-build` | jobs on `main` (no environment) | Build and smoke-test in us-east-1 only. Private AMIs; cannot share, copy or deregister |
| `gitsnap-ami-publish` | `public-ami` environment only (reviewed) | Copy, make public and deprecate. Only for images tagged `gitsnap:managed=true` |
| `gitsnap-ami-prune` | `ami-maintenance` environment only | Deregister and delete snapshots of `gitsnap:managed=true` images; cannot share |

Pull requests never get AWS credentials. Nothing becomes public without a
reviewer approving the `public-ami` deployment. The build role can only tag
resources as it creates them (plus its own images and snapshots), so it cannot
tag its way into terminating or opening up other instances or security groups.
All actions are pinned to commit SHAs; `.github/dependabot.yml` keeps them current.

Repository settings (set by `scripts/setup-github.sh`):

| Name | Kind | Purpose |
|---|---|---|
| `AWS_BUILD_ROLE_ARN`, `AWS_PUBLISH_ROLE_ARN`, `AWS_PRUNE_ROLE_ARN` | variable | Terraform outputs |
| `PRUNE_ENABLED` | variable | `true` lets scheduled prune/sweep delete |
| `BOT_APP_ID` + `BOT_APP_PRIVATE_KEY` | variable + secret | Optional GitHub App; bump PRs it opens trigger lint |

The script also sets these repository settings:
- The `main` ruleset: no deletion or force-push, and changes go through a PR. Admins can bypass it.
- A read-only default `GITHUB_TOKEN`.
- Approval required for every external contributor's fork PR.
- Required SHA pinning for actions.

## One-time setup

The repository must be **public**. The publish gate relies on required
reviewers on the `public-ami` environment, and GitHub only offers those on
private repositories with Enterprise; `aartha-labs` is on Team.
`setup-github.sh` refuses to run otherwise.

1. Dispatch `oidc-probe.yml` and confirm that the printed `sub` values match
   the trust policies:
   - `<prefix>:ref:refs/heads/main`
   - `<prefix>:environment:ami-maintenance`

   Here `<prefix>` is `github_oidc_sub_prefix` in `terraform/ci/variables.tf`.
   The repo uses GitHub's immutable subjects (`owner@id/repo@id`), not
   `repo:owner/name`.
2. Apply `terraform/ci` through the Terraform Cloud workspace `aws-ami-ci`
   (org `gitsnap`) against account 797662664101. This creates:
   - the GitHub OIDC provider
   - the three roles above
   - public AMI sharing unblocked in every region in `regions.txt`
3. Run `scripts/setup-github.sh <reviewer-login>...` with AWS credentials for
   the account. It looks up the three role ARNs with `aws iam get-role`, so no
   local Terraform state is needed; you can instead pass `AWS_BUILD_ROLE_ARN`,
   `AWS_PUBLISH_ROLE_ARN` and `AWS_PRUNE_ROLE_ARN`, for example copied from the
   TFC run outputs. It then creates the environments, sets the role
   variables, and verifies the gate.
4. Dispatch `build.yml` for one distro/arch. Check the private AMI, then
   approve the promote step.
