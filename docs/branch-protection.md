# Branch Protection Setup

This document describes the GitHub repository settings required to enforce the CI workflow
as a required status check before any code can land on `main`.

> **Prerequisite:** The `ci.yml` workflow must have run at least once on `main` before
> GitHub registers the `build-and-test` check name in the branch protection search box.

---

## Steps

1. Navigate to your repository on GitHub.
2. Go to **Settings → Branches**.
3. Click **Add branch protection rule** (or edit the existing `main` rule).
4. Set **Branch name pattern** to `main`.
5. Enable the following options:

| Setting | Value |
|---------|-------|
| Require a pull request before merging | ✅ Enabled |
| Require status checks to pass before merging | ✅ Enabled |
| → Status check: `build-and-test` | ✅ Add (search for this name) |
| Require branches to be up to date before merging | ✅ Enabled |
| Do not allow bypassing the above settings | ✅ Recommended |

6. Click **Save changes**.

---

## Status Check Name

The required check name comes from the `jobs:` key in [`.github/workflows/ci.yml`](../.github/workflows/ci.yml):

```yaml
jobs:
  build-and-test:   # ← this is the check name GitHub registers
```

If you rename the job in `ci.yml`, update the branch protection rule to match.

---

## CODEOWNERS (Optional)

To require a review from specific team members on any PR that touches the provider source,
create `.github/CODEOWNERS`:

```
# Require review from the provider maintainer team for all provider source changes
/terraform-provider-dataprotect/   @your-github-team-or-user
```

---

## Workflow Summary

After branch protection is enabled:

```
Developer pushes a branch
        ↓
Opens a Pull Request → main
        ↓
ci.yml triggers automatically
  • go vet ./...
  • go test -race -count=1 ./...
  • make build VERSION=ci   (cross-compile smoke check)
        ↓
All checks green? → PR can be merged
Any check red?    → Merge is blocked
```

---

## Release Workflow

Releases are published automatically when a version tag is pushed — no PR or approval needed:

```bash
git tag v1.2.0
git push origin v1.2.0
# → release.yml triggers, cross-compiles all 4 platforms, creates GitHub Release v1.2.0
#   with binaries attached as release assets
```

Release binaries are then available for download via `install-provider.sh`:

```bash
./install-provider.sh                   # installs latest release
./install-provider.sh --version v1.2.0  # installs a specific version
./install-provider.sh --local           # installs from local dist/ (offline)
./install-provider.sh --build           # rebuilds from source, then installs
```
