# Sprintr runner AMIs

Packer pipeline that bakes public EC2 AMIs for Sprintr's GitHub Actions
runners. Each image has the runner's native dependencies (icu, openssl, krb5,
zlib, lttng-ust) and a verified, pre-extracted
[actions/runner](https://github.com/actions/runner) under `/opt/actions-runner`.
Instances therefore skip most of the per-boot install work in Sprintr's user
data.

| Distro | Versions | Arches |
|---|---|---|
| Ubuntu | 22.04, 24.04, 26.04 | x86_64, arm64 |
| Amazon Linux | 2023 | x86_64, arm64 |
| CentOS Stream | 9, 10 | x86_64, arm64 |

## What is in an image

| Path | Contents |
|---|---|
| `/opt/actions-runner/<version>/` | Extracted runner, root-owned, read-only to others |
| `/opt/actions-runner/current` | Symlink to the version above |
| `/opt/actions-runner/cache/actions-runner-linux-<arch>-<version>.tar.gz` | sha256-verified tarball |
| `/etc/sprintr/ami-manifest.json` | Bake description (`schema: 1`), see `provision/40-manifest.sh` |

The images deliberately do **not** create the `runner` user. Sprintr's user
data runs `useradd -m runner` under `set -e`, so a pre-existing user would
break it. On Ubuntu, `apt-daily`/`unattended-upgrades` are disabled so they
cannot hold the dpkg lock during boot. Security patches arrive through the
weekly rebuild instead.

AMI tags, which form the discovery contract:
`sprintr:managed=true`, `sprintr:os`, `sprintr:os-version`, `sprintr:arch`,
`sprintr:runner-version`, `sprintr:manifest-schema`, `sprintr:source-ami`,
`sprintr:build-sha`. Names follow
`sprintr-runner-<os>-<version>-<arch>-r<runner>-<timestamp>`.

## Layout

```
packer/            Packer template (one amazon-ebs source, provisioners, manifest)
distros/           One var-file per distro: base AMI owner/name filter per arch, SSH user
provision/         Provisioners, run in order; 90-cleanup.sh must stay last
tests/             Audit user data for the smoke test
scripts/           smoke, render-userdata, simulate, promote, prune, sweep-orphans,
                   latest-runner, lint-secrets, setup-github
terraform/ci/      OIDC provider, build/publish roles, public AMI unblock
sprintr-ref.txt    Sprintr repo@ref whose user_data.sh the smoke test runs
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
scripts/prune.sh [--apply] [--keep 3]             # dry run by default
```

Without local Packer, pass the Docker image:
`make lint PACKER="docker run --rm -v $PWD:/w -w /w -e PACKER_PLUGIN_PATH=/w/.packer.d/plugins hashicorp/packer:light"`.
`scripts/promote.sh` needs bash 4+, so on macOS run it in CI or with Homebrew bash.

## Compatibility gate (`COMPAT_MODE`)

The smoke test boots a second instance from every new AMI. That instance runs
**Sprintr's real `user_data.sh`**, which `scripts/render-userdata.sh` renders the
way Django does. It is fetched at the ref pinned in `sprintr-ref.txt`, and it
runs under cloud-init exactly as in production, up to runner registration.
Registration is cut because it needs a real GitHub token.

- `enforce` (default): the AMI is not promoted unless the user data reaches
  the RunnerConfig step.
- `warn`: report and continue.

Bump `sprintr-ref.txt` when Sprintr's user data changes. Fetching it needs
either the `BOT_APP_*` GitHub App or a `SPRINTR_REPO_TOKEN` secret. Locally,
`SPRINTR_SRC=/path/to/sprintr scripts/render-userdata.sh` reads from a clone
instead.

`make simulate DISTRO=… ARCH=…` runs the provisioners in a container. It is
a quick check of the bake only (packages, runner and manifest). Containers are
not representative of cloud-init, sshd or Sprintr's boot path, so they are
never used to judge compatibility.

## Secrets hygiene

The images are public, and anyone can copy their snapshot and read raw blocks.
Defenses, in order:

1. **No secret ever enters the build instance.** It has no instance profile,
   no user data and no tokens; provisioners get only version, sha and os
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
| `build.yml` | dispatch, weekly, push to `main` | build → publish | Steps below |
| `runner-bump.yml` | daily | none | Opens a PR when actions/runner releases |
| `prune.yml` | weekly | prune (`ami-maintenance`) + build | Keeps the newest 3 AMIs per os/version/arch per region, and sweeps CI leftovers older than 3h |

`build.yml` runs:

1. **matrix**: validates the inputs.
2. **build** (×12):
   - Packer builds a private AMI.
   - The smoke test runs on two instances: the leftover audit, and Sprintr's real user data.
3. **collect**: gathers the AMIs that passed.
4. **promote**: runs in the `public-ami` environment and **waits for a reviewer**. One approval covers the run. It copies each AMI to `regions.txt`, sets IMDSv2, makes it public and schedules deprecation.
5. **index**: creates a GitHub Release with `published-amis.json`.

### Three roles, gated by OIDC subject

| Role | Assumable from | Can |
|---|---|---|
| `sprintr-ami-build` | jobs on `main` / `ci/*` (no environment) | Build and smoke-test in us-east-1 only. Private AMIs; cannot share, copy or deregister |
| `sprintr-ami-publish` | `public-ami` environment only (reviewed) | Copy, make public and deprecate. Only for images tagged `sprintr:managed=true` |
| `sprintr-ami-prune` | `ami-maintenance` environment only | Deregister and delete snapshots of `sprintr:managed=true` images; cannot share |

Pull requests never get AWS credentials. Nothing becomes public without a
reviewer approving the `public-ami` deployment. The build role can only tag
resources as it creates them (plus its own images and snapshots), so it cannot
tag its way into terminating or opening up other instances or security groups.
All actions are pinned to commit SHAs; `.github/dependabot.yml` keeps them current.

Repository settings (set by `scripts/setup-github.sh`):

| Name | Kind | Purpose |
|---|---|---|
| `AWS_BUILD_ROLE_ARN`, `AWS_PUBLISH_ROLE_ARN`, `AWS_PRUNE_ROLE_ARN` | variable | Terraform outputs |
| `COMPAT_MODE` | variable | Default gate for non-dispatch builds (`enforce`) |
| `PRUNE_ENABLED` | variable | `true` lets scheduled prune/sweep delete |
| `BOT_APP_ID` + `BOT_APP_PRIVATE_KEY` | variable + secret | GitHub App: reads `sprintr-dev/sprintr`, opens bump PRs that trigger lint |
| `SPRINTR_REPO_TOKEN` | secret | Alternative to the app for reading `sprintr-dev/sprintr` |

## One-time setup

1. Create the TFC workspace `aws-ami-ci` in org `gitsnap`, then run
   `terraform -chdir=terraform/ci init && terraform -chdir=terraform/ci apply`
   against account 797662664101. This creates:
   - the GitHub OIDC provider
   - the three roles above
   - public AMI sharing unblocked in every region in `regions.txt`
2. Run `scripts/setup-github.sh <reviewer-login>...`. It creates the
   environments and sets the role variables.
3. Add the GitHub App or `SPRINTR_REPO_TOKEN` (see above).
4. Dispatch `build.yml` for one distro/arch. Check the private AMI, then
   approve the promote step.

## Consuming these AMIs from Sprintr (follow-up work)

- **User data fast path:** if `/etc/sprintr/ami-manifest.json` exists, skip the
  dependency install and copy `runner_path` (or extract `runner_tarball`)
  instead of downloading.
- **Discovery:** add the publisher account ID to `search_amis` owners in
  `src/cloud/aws/__init__.py`. Make `get_default_ami` prefer
  `tag:sprintr:managed=true` images.
- **Version sync:** keep `latest_version_label` in `user_data.sh` in sync with
  `runner-version.json`.
