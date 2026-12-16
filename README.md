# tf-workflows

Reusable GitHub Actions workflows for SBE Terraform plan and apply. Every SBE client engagement calls these workflows from their project repo rather than duplicating CI logic. The workflows handle format checking, linting, static analysis, OIDC-based AWS credential exchange, and plan output as PR comments.

Both workflow files live in `.github/workflows/` and are consumed via GitHub's `uses:` reusable-workflow syntax. No secrets are embedded in the workflow YAML — security lives in IAM trust policies (OIDC) and scoped repository secrets.

---

## Workflows

### `tf-plan.yml`

Runs on pull requests. Performs the following steps in order:

1. Checks out the calling repo
2. Exchanges a GitHub OIDC token for short-lived AWS credentials via the IAM planner role
3. Installs the requested Terraform version
4. Runs `terraform fmt -check -recursive` (non-blocking; result reported in PR comment)
5. Installs and runs TFLint (non-blocking; result reported)
6. Runs a Checkov scan via `bridgecrewio/checkov-action` with `soft_fail: true` (non-blocking; result reported)
7. If `client_id` (or `app_id`) is provided, generates a short-lived GitHub App token and configures git credentials for private `sbe-devops` Terraform module repos
8. Runs `terraform init -upgrade` then `terraform validate`
9. Runs `terraform plan -out=tfplan`
10. If `policy_dir` is set, checks the plan with conftest (see below)
11. Posts a summary table (format / TFLint / validate / plan outcomes, and the policy outcome) as a PR comment
12. Fails the job if the plan step itself failed, or if the policy check didn't pass

**`policy_dir`: a Rego policy gate where nothing from the plan leaves the job.** Opt-in. `policy_dir` is a directory of Rego files in your checkout (e.g. `policy/terraform`). After a successful plan, conftest v0.71.1 (its image pinned by digest) runs on the plan JSON, across every package (`--all-namespaces`). A `deny`/`violation` rule that fires fails the job; a `warn` rule doesn't fail it.

- **What leaves the job: pass/fail, and WHICH rules fired.** The plan JSON holds every value in clear, sensitive ones included. So the log, the step summary and the PR comment show only pass/fail and the sorted **set** of failing rule names (`<package>.<rule>`). Never a message or metadata (they can quote plan values), never a count (a policy can encode a value in how many times a rule fires: PROOF decoded a test secret from per-rule counts), never a warning, never `print()` output, never conftest's error output.
- **The residuals, stated.** A policy can still signal facts about the plan through what the job shows, and every such signal is in your own policy's diff, reviewed like any code:
  - **which rules fired:** one bit per rule per run;
  - **error versus fail:** a policy that errors only on some plans (a builtin error, `--show-builtin-errors`) gives "conftest did not run" instead of a pass or a fail, so one more state per run;
  - **timing:** how long the check takes is visible in the job log (PROOF measured 0.30 s vs 4.70 s from a policy that slows on one character), a few bits per run. It's bounded: conftest is **killed after 300 s** and the job fails closed, which also stops a policy that hangs. Each docker call made to stop it (`docker kill`, then `docker rm -f` if that fails) is itself killed after 30 s, and so is the `docker run` CLI, so a stuck Docker daemon or CLI can't hang the job either: the step ends within about 360 s whatever Docker does.

  That is within the trust the caller already has: its own Terraform runs in the same job, with the same role.
- **Warnings (`warn` rules) are not shown in CI**, for the same reason; read them locally.
- **How:** the plan JSON is written by the real terraform binary (not setup-terraform's wrapper, which copies stdout into the log), into a temporary directory removed when the step ends. conftest runs with **no network** (`http.send` can't carry anything out), the plan and the policies read-only. A rule name is conftest's own `data.<package>.<rule>` path, which a policy can't set.
- **Fails closed:** a run over the 300 s limit (the container is killed, and every docker call involved is bounded), a path outside the checkout, a directory with no `.rego` file, a policy that doesn't load, a builtin error (`--show-builtin-errors`: without it a failing builtin makes its rule undefined, which would pass), policies with no `deny`/`violation`/`warn` rule at all, and any conftest error each fail the job.
- **To read the messages, counts and warnings**, run conftest on your own machine: `terraform show -json tfplan > plan.json && conftest test plan.json -p <policy_dir> --all-namespaces`.

Intended trigger: `on: pull_request` targeting `main`.

### `tf-apply.yml`

Runs on merge to `main` (lower environments) or `workflow_dispatch` (production). Steps:

1. Checks out the calling repo
2. Exchanges OIDC token for short-lived AWS credentials via the IAM enforcer role
3. Installs the requested Terraform version
4. Runs `terraform fmt -check -recursive` (blocking — apply is gated on clean formatting)
5. If `client_id` (or `app_id`) is provided, generates a GitHub App token and configures private module access
6. Runs `terraform init -upgrade`
7. Runs `terraform apply -auto-approve`

Intended triggers: `on: push` to `main` for test/dev; `on: workflow_dispatch` with a GitHub Environment reviewer gate for production.

### `tf-destroy.yml`

Tears a **lower** environment down through CI, so teardown is a reviewed, logged, repeatable run
rather than a laptop holding credentials. Steps:

1. 🔴 **Refuses any `working_directory` that is not on the caller's `destroyable_directories`
   allow-list** — before checkout, and before any AWS credential exists
2. Checks out the calling repo
3. Exchanges OIDC for short-lived AWS credentials via the IAM enforcer role
4. Installs the requested Terraform version
5. If `client_id` (or `app_id`) is provided, generates a GitHub App token and configures private module access
6. Runs `terraform init -upgrade`
7. Runs `terraform plan -destroy -out=destroy.tfplan`
8. Uploads **both** the binary plan and its `terraform show` rendering as a 90-day artifact
9. Runs `terraform apply destroy.tfplan` — **the saved plan**, never a second evaluation

Intended trigger: `on: workflow_dispatch`, ideally behind a GitHub Environment with reviewers.
No `fmt -check`: formatting is a gate on what you are about to create, and blocking a teardown on
cosmetics strands live resources until someone edits the stack.

> ### 🔑 **THE ALLOW-LIST IS THE CONTROL, AND IT BELONGS TO THE CALLER.**
> `destroyable_directories` is **required**, lives in the caller's own PR-gated workflow file, and only
> an **exact** path match is destroyable. ⇒ *`tf/aws-bootstrap` (the state bucket and lock table) and
> `tf/aws-github-oidc` (every CI role) are unreachable unless someone adds them in a reviewed PR.*
> **A denylist has the opposite property — everything is destroyable until someone remembers to add
> it** — which is why there isn't one.

**What the guard refuses, and why each is a refusal rather than a normalisation:**

| shape | result |
|---|---|
| a path absent from the list | **refused** — this is the whole mechanism |
| a **parent or child** of a listed path *(`terraform`, `terraform/test/modules`)* | **refused** — the match is exact, not a prefix |
| `..` anywhere *(`terraform/test/../prod`)* | **refused**, never resolved. *Resolving it would mean the guard decides what a path means instead of the caller* |
| an absolute path | **refused** — paths are relative to the repo root |
| a **glob** in the list *(`tf/*`)* | 🔴 **hard ERROR naming globs.** *Exact matching would refuse it anyway, but silently — and a caller who believes patterns work will "fix" it by widening something else* |
| an empty or whitespace-only list | **refused.** *Fail closed: nothing is destroyable* |
| a call at any ref other than the **default branch** | **refused.** *`workflow_dispatch` runs at whatever ref the dispatcher picks, and the allow-list is read from the caller's file **at that ref** — so on a branch, adding `tf/aws-bootstrap` to it needs no review at all. The allow-list is only a control where changing it needs a reviewed PR* |
| a stack with **more than the `default` workspace** | **refused.** *See below — the allow-list keys on a directory, state keys on (directory × workspace)* |

Only whitespace, a leading `./` and a trailing `/` are normalised, identically on both sides. No case
folding *(Linux paths are case-sensitive)*, no symlink resolution, no glob expansion.

> ### 🔴 **NEVER LIST A STACK THAT MANAGES ITS OWN BACKEND.**
> *Fitbooks' `terraform/tst/bootstrap` is the concrete case: it creates the S3 state bucket and the
> DynamoDB lock table that **every other stack's state lives in**.* **Destroying it does not remove one
> environment — it removes the ability to plan, apply or destroy any of them**, and the destroy's own
> state is in the bucket it is deleting. The same goes for any `tf-aws-github-oidc` stack: that one takes
> the CI roles, so the pipeline cannot be used to put it back.
> ⚠️ **This is the one mistake the allow-list cannot catch for you** — the workflow has no way to know
> which of your directories owns the backend. *`tf-aws-bootstrap` also carries `prevent_destroy` on those
> resources (belt and braces, INFRA), but `prevent_destroy` is in the module, and a caller who removed it
> would be left with only this line.*

**Workspaces: a stack with more than `default` is refused, after `init`.**

| | |
|---|---|
| why | *the allow-list is keyed on a **directory**; Terraform state is keyed on **(directory × workspace)**. For a workspace-per-environment stack, one entry would authorise **every** environment in that directory* |
| and worse | *a fresh `init` selects `default`, so the run would destroy whatever lives in `default` while the operator was thinking of `staging`* |
| why it refuses rather than selecting | *picking a workspace from a directory-keyed allow-list is a guess. The allow-list would have to grow a workspace dimension first* |
| where it runs | **after `init`**, because `terraform workspace list` reads the backend and needs credentials. *Everything checkable before a credential exists already is* |

*Give such a stack one directory per environment, or say so and the allow-list can learn workspaces.*

**It is tested, and the tests are tested** *(`tests/`, run on every PR by `ci.yml`)*. Both suites
**extract the guards' own bytes out of the workflow and execute them**, so there is no second copy of
the logic to drift from, and both extractors **fail closed** if the markers move, the body shrinks, or a
`${{ … }}` appears inside it:

| suite | what it runs | count |
|---|---|---|
| `tests/destroy-guard.sh` | the pre-credential guard: allow-list matching, traversal, globs, the default-branch ref check — plus assertions on the **wiring** those bytes cannot see *(which input feeds which variable, that the guard precedes checkout/credentials/`init`, that the apply applies the saved plan)* | **58** |
| `tests/workspace-guard.sh` | the post-`init` workspace guard, against a **stubbed `terraform`** that reproduces every layout — workspace-per-env, a selected non-default workspace, a backend that errors | **11** |
| `tests/mutate-destroy-guard.sh` | weakens a guard **19 ways** and requires a suite to go red each time, printing the diff it applied | **19 killed, 0 survived** |

🔑 *Mapping `ALLOW_LIST` to the wrong input passes all 35 allow-list cases and is caught **only** by the
wiring assertions — which is why both halves exist.*

**One live refusal is measured, and exactly one.** A throwaway branch dispatched this workflow at
`tf/aws-bootstrap` with the path absent from the allow-list *(run `37977151072`, branch since deleted)*.
The guard refused and **every later step shows `skipped`** — no checkout, no credentials, no `init`, no
plan, no apply.

⚠️ **What that run did NOT prove:** it refused on the **ref** check, because a probe branch is by
definition not the default branch, so the **allow-list** refusal remains shell-tested rather than
observed live. A `uses:` job cannot be marked `continue-on-error`, so an in-repo "expect this to fail"
job would just be a red check; the honest position is that the allow-list path is proven by its own bytes
plus static wiring, and the first allow-list refusal in anger will be the first real caller's.

---

### `tf-module-ci.yml`

CI for a **module** repo (`tf-aws-*`), as opposed to a consumer/project repo. Validates the module in
isolation — **no backend, no state, no AWS credentials**:

| step | gate |
|---|---|
| `terraform fmt -check -recursive` | 🔴 **fails the job** |
| TFLint | reported only — see *Known gaps* in the CHANGELOG |
| Checkov | reported only (`soft_fail: true`) |
| `terraform init -backend=false` *(at the root, and in `validate_directory` when set)* | 🔴 fails the job |
| the module is loaded *(only when `validate_directory` isn't the root)* | 🔴 fails the job |
| `terraform validate` *(in `validate_directory`)* | 🔴 **fails the job** |
| `terraform test` *(only when `*.tftest.hcl` exists)* | 🔴 **fails the job** |

**`terraform test` is auto-detected**, not opt-in: a `*.tftest.hcl` or `*.tftest.json` file at any depth
means the module intends to have tests, and a run that then executes zero of them fails. A module with no
tests **skips** the step and is unaffected. The PR comment shows `⏭️ no *.tftest.{hcl,json}`, which is
neither a pass nor a failure.

**A module that declares provider `configuration_aliases`** can't be validated at its root: only a
caller can supply an aliased provider, so validate fails with *"Provider configuration not present"*.
Set `validate_directory` to an example that configures the alias and calls the module. Only `validate`
(and an init for it) runs there. fmt, tflint, checkov and the tests stay at the module root. The job fails if that
directory doesn't load the module. The root is still initialised, for the tests.

```yaml
    uses: sbe-devops/tf-workflows/.github/workflows/tf-module-ci.yml@v0.13.0
    with:
      validate_directory: examples/basic   # tf-aws-static-site: aws.us_east_1
```

> ⚠️ **It is the only step that reaches two things the others cannot.** A variable `validation` block
> fires at **plan** time with real values, so `terraform validate` never exercises a module's input
> guards; and a native test suite is invisible to every other step here. A module can therefore ship a
> large, correct, passing test estate that CI never runs — which is exactly what `tf-aws-ecr` did.

> ⚠️ **Tests must mock their providers.** This job holds no AWS credentials by design, so that CI is
> runnable on a PR from anyone. A `run` block reaching a real provider will fail, and that failure is
> correct: it needs `mock_provider`, not secrets.

## `tf-changed-stacks.yml` + `tf-stacks-gate.yml`: plan only the stacks a change can affect (D-30)

A repo with many Terraform stacks shouldn't plan every one on every PR. One fitbooks-io/infra PR ran 77 jobs, about 43 billed minutes.

**Which stacks a change selects:**
- **A stack** is a directory matching `stack_globs` (e.g. `terraform/*/*`; `*` stays inside one path segment, `**` spans them) that holds a `*.tf` file.
- **It is selected** when a changed file is in its own directory, or in a **local module it consumes, transitively**. The selector reads each `source = "./…"` / `"../…"`, so there is no map to keep up to date. A registry or git module is pinned in the stack, so a bump is a change to the stack.
- **Every stack is selected** when:
  - a file matches `run_all_globs` (by default, any workflow file and any `.terraform.lock.hcl`);
  - the diff is empty;
  - no diff can be computed (a new branch, a force-push, `workflow_dispatch`).
- **A PR is diffed from its merge base,** so commits that landed on `main` after the branch are not the PR's change.
- **A module `source` that leaves the repository** stops the selector.

**The caller:** plan on PRs and apply on pushes, in one workflow, with one gate.

```yaml
on:
  pull_request:
  push:
    branches: [main]

# A PR cancels its OWN older runs. A push is its own group here (never cancelled or replaced at the WORKFLOW level),
# and its applies are serialized PER STACK below.
# ⚠️ Do NOT add `queue: max` to THIS block: GitHub rejects `queue` together with `cancel-in-progress` (FB measured
#    it, CE-2026-11-29-05), and this block needs the cancel for PRs. Two plans of one stack can therefore run at
#    once; they meet at the state lock, where tf-plan's `lock_timeout` (default 5m) makes the second one wait.
concurrency:
  group: terraform-${{ github.event_name == 'pull_request' && github.event.pull_request.number || github.sha }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  changes:
    uses: sbe-devops/tf-workflows/.github/workflows/tf-changed-stacks.yml@vX.Y.Z
    with:
      stack_globs: |
        terraform/*/*

  plan:
    needs: changes
    if: github.event_name == 'pull_request' && needs.changes.outputs.count != '0'
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.changes.outputs.matrix) }}
    permissions: { id-token: write, contents: read, pull-requests: write }
    uses: sbe-devops/tf-workflows/.github/workflows/tf-plan.yml@vX.Y.Z
    with:
      working_directory: ${{ matrix.stack }}
      # role_arn, … as today

  apply:
    needs: changes
    if: github.event_name == 'push' && needs.changes.outputs.count != '0'
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.changes.outputs.matrix) }}
    # ONE apply per stack at a time, never cancelled. A newer PENDING apply of the same stack may replace an older
    # pending one: that is safe, because a newer push that has a job for this stack touched it, and its tree holds
    # the older change too (main is linear).
    concurrency:
      group: tf-apply-${{ github.repository }}-${{ matrix.stack }}
      cancel-in-progress: false
      # Optional: `queue: max` HERE (and only here, where there is no cancel) keeps every pending apply instead
      # of letting a newer one replace an older one.
    permissions: { id-token: write, contents: read }
    uses: sbe-devops/tf-workflows/.github/workflows/tf-apply.yml@vX.Y.Z
    with:
      working_directory: ${{ matrix.stack }}
      # The older run stands down if a newer commit on main touches this stack (it would otherwise revert it).
      superseded_paths: ${{ matrix.paths }}
      # role_arn, … as today

  # The ONE required check. GitHub counts a SKIPPED job as passing, so the gate reads every result itself.
  gate:
    needs: [changes, plan, apply]
    if: always()
    uses: sbe-devops/tf-workflows/.github/workflows/tf-stacks-gate.yml@vX.Y.Z
    with:
      results: ${{ toJSON(needs) }}
      selected_count: ${{ needs.changes.outputs.count }}
      may_skip: |
        plan
        apply
      not_this_event: ${{ github.event_name == 'pull_request' && 'apply' || 'plan' }}
```

**Why applies stay in order:** two applies of one stack never overlap (the per-stack group). A newer run that reaches a stack first doesn't get reverted, because the older run's `superseded_paths` check sees the newer commit on main touching the stack's closure and **skips**, saying so. A commit that isn't on the default branch is refused.
- **Never re-run an older apply by hand:** it would stand down anyway. To re-apply, re-run the **newest** run that touched the stack.
- Two overlapping applies of *different* stacks are fine.
- **A newer commit that skips CI** (`[skip ci]`, `[ci skip]`, `[no ci]`, `[skip actions]`, `[actions skip]`) and touches the stack makes the older apply **fail loudly** rather than stand down. Its own run never applies the stack, so standing down would leave it unapplied, and applying the older tree would apply a stale one. Apply it from a run at the newest commit.
- **A composite action under `.github/actions/`** is a run-all file: it's checked before `ignore_globs`, so `.github/**` never swallows it.

**The gate:**
- **On a PR,** `apply` may be skipped (`not_this_event`), and `plan` may be skipped only if nothing was selected.
- **On a push,** the same rules apply with `plan` and `apply` swapped.
- **A job named in `may_skip` or `not_this_event`, or `changes`, that is missing from the gate's `needs`** refuses the gate.

**Remove any per-stack `paths:` filter:** the selector replaces it. A `paths:` filter skips the whole workflow, and with it the gate, which then never reports.

**Not parsed:** `*.tf.json` module sources and computed paths. A change to a file the selector can't attribute to a stack, and that isn't in `ignore_globs`, **selects ALL** (the fail-safe), so those still run.

**Tests:**
- `tests/changed-stacks.sh` runs 40 cases against a fixture git repo.
- `tests/apply-superseded.sh` runs 5 cases of the apply's superseded check.
- `tests/mutate-changed-stacks.sh` runs 24 mutants.
- `ci.yml` calls both workflows live on the fixture modules.

## Usage

### Calling `tf-plan.yml`

```yaml
# .github/workflows/tf-plan.yml  (in your project repo)
name: Terraform Plan

on:
  pull_request:
    branches: [main]

jobs:
  plan-test:
    permissions:
      id-token: write
      contents: read
      pull-requests: write
    uses: sbe-devops/tf-workflows/.github/workflows/tf-plan.yml@v0.8.1
    with:
      working_directory: terraform/test
      role_arn: arn:aws:iam::123456789012:role/your-project-terraform-planner
      aws_region: us-east-1
      terraform_version: "1.9.0"
    secrets:
      app_id: ${{ secrets.SBE_DEVOPS_APP_ID }}
      app_private_key: ${{ secrets.SBE_DEVOPS_APP_PRIVATE_KEY }}
```

### Calling `tf-apply.yml` (test environment — auto on merge)

```yaml
# .github/workflows/tf-apply-test.yml  (in your project repo)
name: Terraform Apply — test

on:
  push:
    branches: [main]

jobs:
  apply-test:
    permissions:
      id-token: write
      contents: read
    uses: sbe-devops/tf-workflows/.github/workflows/tf-apply.yml@v0.8.1
    with:
      working_directory: terraform/test
      role_arn: arn:aws:iam::123456789012:role/your-project-terraform-enforcer
      aws_region: us-east-1
      terraform_version: "1.9.0"
    secrets:
      app_id: ${{ secrets.SBE_DEVOPS_APP_ID }}
      app_private_key: ${{ secrets.SBE_DEVOPS_APP_PRIVATE_KEY }}
```

### Calling `tf-apply.yml` (production — manual dispatch with reviewer gate)

```yaml
# .github/workflows/tf-apply-prod.yml  (in your project repo)
name: Terraform Apply — prod

on:
  workflow_dispatch:

jobs:
  apply-prod:
    environment: prod          # GitHub Environment with required reviewers configured
    permissions:
      id-token: write
      contents: read
    uses: sbe-devops/tf-workflows/.github/workflows/tf-apply.yml@v0.8.1
    with:
      working_directory: terraform/prod
      role_arn: arn:aws:iam::123456789012:role/your-project-terraform-enforcer
      aws_region: us-east-1
      terraform_version: "1.9.0"
    secrets:
      app_id: ${{ secrets.SBE_DEVOPS_APP_ID }}
      app_private_key: ${{ secrets.SBE_DEVOPS_APP_PRIVATE_KEY }}
```

### Calling `tf-destroy.yml` (lower-environment teardown)

```yaml
# .github/workflows/tf-destroy-test.yml  (in your project repo)
name: Terraform Destroy — test

on:
  workflow_dispatch:
    inputs:
      working_directory:
        description: "Which lower stack to tear down"
        required: true
        type: choice
        options:
          - terraform/test
          - terraform/poc

jobs:
  destroy-test:
    permissions:
      id-token: write
      contents: read
    uses: sbe-devops/tf-workflows/.github/workflows/tf-destroy.yml@v0.11.0
    with:
      working_directory: ${{ inputs.working_directory }}
      # 🔴 THE REVIEWER GATE IS AN INPUT, NOT A JOB KEY. `environment:` is not
      # valid on a job that is a `uses:` call, so it is declared inside the
      # reusable workflow and selected from here. Omit it and there is NO
      # reviewer gate — the job runs, measured, rather than failing.
      environment: teardown
      # 🔴 THE ALLOW-LIST. Exact paths, one per line. Anything absent is refused, and
      # adding a line is a reviewed PR to this file.
      destroyable_directories: |
        terraform/test
        terraform/poc
      role_arn: arn:aws:iam::123456789012:role/your-project-terraform-enforcer
      aws_region: us-east-1
      terraform_version: "1.9.0"
      client_id: ${{ vars.SBE_DEVOPS_APP_CLIENT_ID }}
    secrets:
      app_private_key: ${{ secrets.SBE_DEVOPS_APP_PRIVATE_KEY }}
```

> 🔑 **The `choice` list and the allow-list are two different controls, and you want both.** *The
> `choice` stops a typo at dispatch time; the allow-list stops anything else, including a caller
> wired to free-text input, a `push` trigger, or another workflow calling this one. **Only the
> allow-list is enforced inside the reusable workflow**, where a consumer repo cannot edit it.*

⚠️ **Dispatch it from the DEFAULT BRANCH.** A `workflow_dispatch` run uses the workflow file — and
therefore the allow-list — from whichever ref you pick, so the guard refuses anything else. *That is the
difference between a list a reviewer approved and a list the dispatcher wrote.*

> ### 🔴 **THE FIRST CALLER WILL FAIL ON IAM, AND THAT IS EXPECTED.**
> *The enforcer role's trust policy currently admits `tf-apply.yml` by `job_workflow_ref`, which does not
> match `tf-destroy.yml`.* **Until that trust is widened (INFRA owns it), the `Configure AWS credentials`
> step fails with `Not authorized to perform sts:AssumeRoleWithWebIdentity`.**
> ✅ *This is the right order: the guard, the tests and the review land first, and the credential that
> makes it real is granted last. A destroy path that could assume the enforcer role before anyone had
> reviewed the guard would be the wrong way round.*

---

## Inputs

| Workflow | Input | Type | Required | Default | Description |
|---|---|---|:---:|---|---|
| `tf-plan.yml` | `working_directory` | `string` | yes | — | Path to the Terraform root module (relative to the repo root) |
| `tf-plan.yml` | `role_arn` | `string` | yes | — | IAM role ARN to assume — must be the planner role |
| `tf-plan.yml` | `aws_region` | `string` | no | `us-east-1` | AWS region passed to `aws-actions/configure-aws-credentials` |
| `tf-plan.yml` | `terraform_version` | `string` | no | `latest` | Terraform version for `hashicorp/setup-terraform` |
| `tf-plan.yml` | `lock_timeout` | `string` | no | `5m` | How long `terraform plan` waits for the state lock (`-lock-timeout`); `<n>s`, `<n>m` or `<n>h`, anything else fails before terraform runs |
| `tf-plan.yml` | `tflint_version` | `string` | no | `latest` | TFLint version for `terraform-linters/setup-tflint` |
| `tf-plan.yml` | `policy_dir` | `string` | no | `""` | Opt-in Rego policy gate: a directory in your checkout; conftest checks the plan and a `deny`/`violation` fails the job. Only pass/fail and the set of failing rule names are shown: never messages, counts or warnings. See `tf-plan.yml` above |
| `tf-apply.yml` | `working_directory` | `string` | yes | — | Path to the Terraform root module (relative to the repo root) |
| `tf-apply.yml` | `role_arn` | `string` | yes | — | IAM role ARN to assume — must be the enforcer role |
| `tf-apply.yml` | `aws_region` | `string` | no | `us-east-1` | AWS region passed to `aws-actions/configure-aws-credentials` |
| `tf-apply.yml` | `terraform_version` | `string` | no | `latest` | Terraform version for `hashicorp/setup-terraform` |
| `tf-apply.yml` | `lock_timeout` | `string` | no | `5m` | How long `terraform apply` waits for the state lock (`-lock-timeout`); `<n>s`, `<n>m` or `<n>h`, anything else fails before terraform runs |
| `tf-plan.yml` | `environment` | `string` | no | `""` | GitHub Environment to run the job in. **Required to satisfy ADR-0046 Amendment 4** — see below. Empty means no environment and no `environment` claim |
| `tf-apply.yml` | `environment` | `string` | no | `""` | GitHub Environment to run the job in. **Required to satisfy ADR-0046 Amendment 4** — see below. Empty means no environment and no `environment` claim |

| `tf-destroy.yml` | `working_directory` | `string` | **yes** | — | Root module to **destroy** (relative to the repo root). Must appear verbatim in `destroyable_directories` |
| `tf-destroy.yml` | `destroyable_directories` | `string` | **yes** | — | 🔴 Newline-separated allow-list of root modules this caller may destroy. **Exact paths only** — globs are rejected, not expanded; anything absent is refused |
| `tf-destroy.yml` | `role_arn` | `string` | **yes** | — | IAM role ARN to assume — must be the enforcer role |
| `tf-destroy.yml` | `aws_region` | `string` | no | `us-east-1` | AWS region passed to `aws-actions/configure-aws-credentials` |
| `tf-destroy.yml` | `terraform_version` | `string` | no | `latest` | Terraform version for `hashicorp/setup-terraform` |
| `tf-destroy.yml` | `lock_timeout` | `string` | no | `5m` | How long `terraform plan -destroy` / `apply` waits for the state lock (`-lock-timeout`); `<n>s`, `<n>m` or `<n>h`, anything else fails before terraform runs |
| `tf-destroy.yml` | `environment` | `string` | no | `""` | GitHub Environment for the destroy job, for a required-reviewer gate. **Declared here because `environment:` is not valid on a `uses:` job.** Empty means no environment and **no gate** |
| `tf-destroy.yml` | `app_id` | `string` | no | `""` | GitHub App ID for reading private `sbe-devops` module repos. Still accepted; prefer `client_id`. Never both |
| `tf-plan.yml` | `client_id` | `string` | no | `""` | **Preferred.** The App's **Client ID** (`Iv…`, from its settings page; not a secret) for reading private `sbe-devops` module repos. Pass via `with:` using `vars.SBE_DEVOPS_APP_CLIENT_ID`. Set exactly one of `app_id` / `client_id` |
| `tf-apply.yml` | `client_id` | `string` | no | `""` | **Preferred.** The App's **Client ID** (`Iv…`, from its settings page; not a secret) for reading private `sbe-devops` module repos. Pass via `with:` using `vars.SBE_DEVOPS_APP_CLIENT_ID`. Set exactly one of `app_id` / `client_id` |
| `tf-destroy.yml` | `client_id` | `string` | no | `""` | **Preferred.** The App's **Client ID** (`Iv…`, from its settings page; not a secret) for reading private `sbe-devops` module repos. Pass via `with:` using `vars.SBE_DEVOPS_APP_CLIENT_ID`. Set exactly one of `app_id` / `client_id` |
| `tf-module-ci.yml` | `working_directory` | `string` | yes | — | Path to the module (relative to the repo root) |
| `tf-module-ci.yml` | `validate_directory` | `string` | no | `.` | Where `validate` runs, with its own `init`, relative to `working_directory`. For a module with provider aliases, an example that calls it (e.g. `examples/basic`) |
| `tf-module-ci.yml` | `terraform_version` | `string` | no | `latest` | Terraform version for `hashicorp/setup-terraform` |
| `tf-module-ci.yml` | `tflint_version` | `string` | no | `latest` | TFLint version for `terraform-linters/setup-tflint` |
| `tf-plan.yml` | `runs-on` | `string` | no | `ubuntu-24.04-arm` | The runner label for the job. ARM by default (see below); pass `ubuntu-24.04` for x64 |
| `tf-apply.yml` | `runs-on` | `string` | no | `ubuntu-24.04-arm` | The runner label for the job. ARM by default (see below); pass `ubuntu-24.04` for x64 |
| `tf-destroy.yml` | `runs-on` | `string` | no | `ubuntu-24.04-arm` | The runner label for the job. ARM by default (see below); pass `ubuntu-24.04` for x64 |
| `tf-module-ci.yml` | `runs-on` | `string` | no | `ubuntu-24.04-arm` | The runner label for the job. ARM by default (see below); pass `ubuntu-24.04` for x64 |
| `tf-changed-stacks.yml` | `runs-on` | `string` | no | `ubuntu-24.04-arm` | The runner label for the job. ARM by default (see below); pass `ubuntu-24.04` for x64 |

### Runners: ARM by default

Each job runs on `ubuntu-24.04-arm` unless the caller passes `runs-on`. GitHub-hosted ARM minutes cost less than x64. Everything the jobs install resolves for arm64:
- `hashicorp/setup-terraform` and `terraform-linters/setup-tflint` download for the runner's architecture.
- Terraform providers are fetched for the platform `init` runs on.
- The checkov and conftest images are pinned by the digest of a multi-arch index that includes `linux/arm64`.

This repo's own CI proves it: `module-ci-plain` and `changed-stacks` run on the default, `changed-stacks-x64` passes `runs-on: ubuntu-24.04`, and `runner-labels` reads the run's jobs from the API and fails unless each one landed on the runner it asked for.

**A lock file made on another platform still works** for registry providers. The `zh:` hashes it records cover every platform. Measured: a lock written with `-platform=linux_amd64` only, then `init` on arm64, passes both by default and with `-lockfile=readonly`. Without readonly, `init` just adds the arm64 `h1:` hash to the runner's copy.

---

## The `environment` input, and why every workflow here has one

**ADR-0046 Amendment 4 makes one live check the gate:** every GitHub-OIDC role in an **upper** account must carry a `StringEquals` on the `environment` claim, pinned to a named GitHub Environment. A token only carries that claim when **its job runs in an Environment**.

> ### 🔴 **AND A CALLER CANNOT PUT A REUSABLE WORKFLOW'S JOB IN ONE.** `jobs.<id>.environment` is not a valid key on a job that is a `uses:` call.
> ⇒ *Without an input on this side, **no caller can satisfy Amendment 4 at all**.* That is the whole reason these inputs exist; they are not a convenience.

```yaml
jobs:
  apply-prod:
    permissions:
      id-token: write
      contents: read
    uses: sbe-devops/tf-workflows/.github/workflows/tf-apply.yml@v0.11.0
    with:
      working_directory: terraform/prod
      role_arn: arn:aws:iam::123456789012:role/your-project-terraform-enforcer
      environment: prod              # ← the job runs HERE, so the token carries it (A4.1a: <env>, Eric-gated)
```

⚠️ **The name is one string that has to be identical in two repositories** — this input, and `destroy_environment` / the enforcer trust in the consumer's `tf-aws-github-oidc` stack. A mismatch, or omitting this input, produces **`Not authorized to perform sts:AssumeRoleWithWebIdentity`** — the *same* message as "not opted in" and "wrong branch". So each of these workflows **echoes the Environment it is actually running in, before the credential step**, and warns loudly when there is none. The echo is what makes those causes tellable apart.

> ### 🔴 **"THE ENVIRONMENT DOES NOT EXIST" IS THE ONE CAUSE THAT DOES *NOT* FAIL — IT SUCCEEDS.**
> **GitHub auto-creates an Environment a workflow references but that the repository does not have, and the created one has NO protection rules.** *(Found by PROOF on this PR; GitHub's own documented behaviour.)*
> ⇒ **If the IAM trust pins `prod` before a protected `prod` exists, the first run creates `prod` with no reviewers, the token carries `environment: prod`, the role is assumed, and the apply proceeds unreviewed.** The pin is satisfied and the gate is not there. *An earlier version of this section listed "Environment does not exist" as an `AccessDenied` cause; that was wrong in the dangerous direction.*
>
> **So the ORDER matters, and it is not optional:**
> 1. **create the Environment and configure its protection** *(required reviewers on `<env>`; none on `<env>-plan`)*
> 2. 🔴 **turn OFF "Allow administrators to bypass configured protection rules"** — *it is ON by default, and the people who hold the automation token are administrators ([A4.1b](https://github.com/sbe-devops/corp/blob/main/decisions/0046-ensemble-mcp-the-governed-path-for-agent-action.md)). With bypass on, the reviewer requirement is advisory for exactly the identity it is meant to constrain*
> 3. **then** pin it in IAM, and **then** pass it here
>
> ⚠️ **Steps 1–2 are not verifiable from this repo.** An Environment's existence and its protection rules live in the consumer's repository settings, and nothing in a reusable workflow can read them. **A4.2's live check reads them instead** *(`environment_pin_findings`: the pin, and the bypass setting, read live — unreadable counts as a finding).* Until that check runs, **"the Environment is protected" is a claim, not a control.**

### 🔑 Two Environments per environment — the pair A4.1a rules

`tf-plan.yml` runs on `pull_request`. If the Environment it names carried **required reviewers**, **every PR plan would wait on a human** — for a *read-only* planner role. So **ADR-0046 A4.1a** rules a pair, and a consumer needs both:

| workflow | Environment | protection rules | why |
|---|---|---|---|
| `tf-plan.yml` | **`<env>-plan`** | 🔴 **none** | the claim has to exist for A4.2's check to pass, and a PR plan must not block on a human |
| `tf-apply.yml` · `tf-destroy.yml` | **`<env>`** | ✅ **Eric-gated** (required reviewers) | anything that mutates stops for a person |

**Both are pinned in IAM** — the planner role pins `<env>-plan`, the enforcer pins `<env>`. ⇒ *An Environment with no protection rules still produces the `environment` claim, so the structural check is satisfied without gating pull requests.* 🔑 **The pair is the point: it is the plan/apply split expressed as two Environments, so "may I look" and "may I change it" stop being the same approval.**

```yaml
# PR plans — no reviewers on tst-plan, so they just run
with: { environment: tst-plan, role_arn: …terraform-planner }

# merges and dispatches — tst has required reviewers
with: { environment: tst,      role_arn: …terraform-enforcer }
```

---

## Secrets

| Workflow | Secret | Required | Description |
|---|---|:---:|---|
| `tf-plan.yml` | `app_id` | no | GitHub App ID for reading private `sbe-devops` Terraform module repos. Omit if all modules are public. |
| `tf-plan.yml` | `app_private_key` | no | GitHub App private key corresponding to `app_id`. |
| `tf-apply.yml` | `app_id` | no | GitHub App ID for reading private `sbe-devops` Terraform module repos. Omit if all modules are public. |
| `tf-apply.yml` | `app_private_key` | no | GitHub App private key corresponding to `app_id`. |
| `tf-destroy.yml` | `app_private_key` | no | GitHub App private key corresponding to the `app_id` **input**. |

> ⚠️ **`app_id` moved from a secret to an INPUT in `v0.9.0`** *(it is not a credential; the private key
> is)*. **The `app_id` rows above, and the `secrets: app_id:` lines in the usage examples, describe the
> `v0.8.1` contract those examples pin.** *Callers on `v0.9.0` or later pass `app_id` under `with:` —
> `tf-destroy.yml` has never accepted it as a secret, which is why it has no row here.*

Both secrets are optional but coupled — if `client_id` or `app_id` is present the workflow generates a short-lived token and configures git credentials; if absent the private-module steps are skipped entirely.

> 🔑 **`client_id` or `app_id`: exactly one, or neither.** *`actions/create-github-app-token` v3 deprecated
> its `app-id` input in favour of `client-id`. These workflows always send the one `client-id` key, set to
> `client_id || app_id`, because the action reads both into the same value (`lib/main.js:21`) and the runner
> would warn on `app-id` even when it's empty. So **`app_id` callers keep working with no warning and no
> change**. `client_id` is the forward path. Setting both, or a `client_id` that isn't `Iv…` (e.g. the numeric
> App ID), fails before any credential is requested.*

Store the values in the project repo as `SBE_DEVOPS_APP_ID` and `SBE_DEVOPS_APP_PRIVATE_KEY` and pass them through as shown in the usage examples. Do not generate the token in the calling workflow and pass it as a pre-built value — GitHub redacts masked secrets before they leave a job, so the token arrives empty in the reusable workflow.

---

## Permissions required

The calling job must declare every permission the reusable workflow's job uses. Permissions do not inherit automatically through a `uses:` boundary.

| Permission | Required for | Applies to |
|---|---|---|
| `id-token: write` | OIDC token exchange with AWS | `tf-plan.yml`, `tf-apply.yml`, `tf-destroy.yml` |
| `contents: read` | `actions/checkout` | all workflows |
| `pull-requests: write` | Posting the plan summary comment | `tf-plan.yml` only |

`tf-destroy.yml` needs **no** additional permission for its plan artifact — `actions/upload-artifact`
uses the run's own token.

For `tf-apply.yml` callers, `pull-requests: write` is not needed and should be omitted.

---

## Compliance posture

These workflows are part of the SBE SOC 2 Type II control baseline (ADR-0003).

| SOC 2 Control | Mechanism |
|---|---|
| **CC1.4** — Audit evidence | Every plan and apply execution is a permanent, immutable GitHub Actions run log. Checkov and TFLint output is captured in the same run. Plan comments on PRs create a reviewable record at the change-approval layer. |
| **CC6.1** — Logical access | AWS credentials are obtained via OIDC — no long-lived access keys. The planner role is constrained to read-only operations; the enforcer role is constrained to write. Neither role's credentials are ever stored or logged. |
| **CC8.1** — Change management | Production applies require `workflow_dispatch` and a GitHub Environment with required reviewers. No production change can run automatically on push. Combined with branch protection on `main`, every production apply has a documented approval trail. |

The GitHub App pattern for private module access (rather than a PAT) satisfies CC6.1's short-lived credential requirement: tokens are scoped to the workflow run and expire automatically.

---

## Versioning

This repo follows [semver](https://semver.org/): `vMAJOR.MINOR.PATCH`. MAJOR increments on breaking input, output, or permission changes. MINOR increments on backward-compatible additions. PATCH increments on bug fixes.

Pin to a release tag in every consumer — never `@main`:

```yaml
uses: sbe-devops/tf-workflows/.github/workflows/tf-plan.yml@v0.8.1
```

To upgrade: update the `@v...` tag in your caller workflow.

Releases at [sbe-devops/tf-workflows/releases](https://github.com/sbe-devops/tf-workflows/releases). Cutting procedure and **fail-forward** rule are documented in [SBE GitHub Actions standards](https://github.com/sbe-devops/standards/blob/main/github-actions.md#versioning).

---

## References

- [SBE GitHub Actions standards](https://github.com/sbe-devops/standards/blob/main/github-actions.md)
- [SBE Terraform standards](https://github.com/sbe-devops/standards/blob/main/terraform.md)
- [GitHub — Reusable workflows](https://docs.github.com/en/actions/sharing-automations/reusing-workflows)
- [GitHub — Workflow syntax reference](https://docs.github.com/en/actions/writing-workflows/workflow-syntax-for-github-actions)
- [GitHub — Permissions in workflows](https://docs.github.com/en/actions/writing-workflows/choosing-what-your-workflow-does/controlling-permissions-for-github_token)
- [GitHub — Environments and reviewer gates](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-deployments/managing-environments-for-deployment)
- [GitHub — OIDC hardening for AWS](https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/configuring-openid-connect-in-amazon-web-services)
- [GitHub Apps vs PATs](https://docs.github.com/en/apps/creating-github-apps/about-creating-github-apps/about-creating-github-apps)
- [AWS OIDC identity provider](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html)
- [hashicorp/setup-terraform action](https://github.com/hashicorp/setup-terraform)
- [bridgecrewio/checkov-action](https://github.com/bridgecrewio/checkov-action)
- [terraform-linters/setup-tflint](https://github.com/terraform-linters/setup-tflint)
