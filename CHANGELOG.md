# Changelog

All notable changes to `tf-workflows` are documented here.

Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). This repo uses [semver](https://semver.org/).

---

## [Unreleased]

### Changed

- **Every reusable job now runs on ARM (`ubuntu-24.04-arm`) by default, through a new `runs-on` input.** Covers `tf-plan.yml`, `tf-apply.yml`, `tf-destroy.yml` and `tf-module-ci.yml` (previously `ubuntu-latest`, x64) and `tf-changed-stacks.yml` (already ARM; it now takes the input too). **A caller that bumps to this release moves to ARM unless it passes `runs-on: ubuntu-24.04`.** ARM minutes cost less than x64.
  - setup-terraform, setup-tflint, providers, and the checkov and conftest images (multi-arch indexes with `linux/arm64`) all resolve on arm64.
  - A lock file made on another platform still works (measured; see the README).
  - This repo's CI now runs on ARM. A new `runner-labels` job reads the run's own jobs from the API and checks each reusable landed on the runner it asked for, the x64 path included.

### Fixed

- **`tf-plan.yml` `policy_dir`: a stuck docker CLI can't hang the step** (PROOF and INFRA on #25). Over the conftest limit, `docker kill` (then `docker rm -f` if it fails) is each SIGKILLed after 30 s (`DOCKER_CLI_TIMEOUT`), and then the `docker run` CLI itself is SIGKILLed, so the final `wait` returns at once. Before, both the kill and the wait were unbounded. Tests T3 and H1 (a fake docker whose every call hangs and ignores SIGTERM, under a watchdog), wiring W13, mutants TO4-TO8; TO2 rewritten.
- **`tf-plan.yml` `policy_dir`: conftest is bounded.** A run over 300 s is stopped (the named container is `docker kill`ed directly) and the job fails closed; before, a slow or looping policy hung the job. The README names the two further residuals PROOF measured on #23: error-versus-fail (one state per run) and timing (bounded by the limit). Tests T1-T2, mutants TO1-TO3.

### Added

- **`tf-plan.yml` `policy_dir`** (opt-in): conftest v0.71.1 (by digest, no network) checks the plan against the caller's Rego, every package; a `deny`/`violation` fails the job. **Only pass/fail and the set of failing rule names leave the job** (the log, the step summary, the PR comment): never messages, metadata, counts, warnings, `print()` or conftest's errors. The residual (one bit per rule per run, which rules fired) is documented; the plan JSON is read through `terraform-bin` and deleted. Fails closed on a bad path, no Rego, a policy that doesn't load, a builtin error, or no rule at all. Tests: `tests/policy-dir.sh` (a policy that tries every leak channel, incl. a live listener for `http.send`), `tests/mutate-policy-dir.sh`, `tests/policy-dir-real.sh` (a real plan with a sensitive variable, the wrapper installed). CE-2026-12-11-05..08.

### Changed

- **Every action now runs on Node.js 24** (no more "Node.js 20 is deprecated" annotations), each SHA-pinned with its version comment:
  - `actions/checkout` v4 → v7.0.1; `actions/upload-artifact` v4 → v7.0.2; `actions/github-script` v7 → v9.0.0; `actions/create-github-app-token` v1 → v3.4.0;
  - `aws-actions/configure-aws-credentials` v4 → v6.3.2; `hashicorp/setup-terraform` v3 → v4.0.1; `terraform-linters/setup-tflint` v4 → v6.3.2.
  - **Breaking changes checked, none hit:** app-token v2 dropped the underscore inputs (we already pass `app-id`/`private-key`); github-script v9 breaks `require('@actions/github')`/`getOctokit` redeclaration (our scripts use neither); configure-aws v5 validates booleans (we pass none); setup-tflint v5 treats exit 2 as failure only in its wrapper (off by default, unused); checkout v6 keeps persisted credentials in a separate file (`git fetch` in `tf-apply` still works through it); checkout v7 refuses fork-PR checkouts under `pull_request_target`/`workflow_run` (none of the 37 workflow files in sbe-devops, fitbooks-io and moby-trading-group that reference `tf-workflows` uses those events; GitHub code search, 12-07).
  - **Not changed:** app-token v3 marks `app-id` deprecated in favour of `client-id`, which is a different value (the App's Client ID). Switching it changes what callers pass, so it's a separate, `minor/` decision.
- `tests/destroy-guard.sh` pins the new step lines.

### Fixed

- **`lock_timeout` on `tf-plan`, `tf-apply` and `tf-destroy` (default `5m`): a plan or apply waits for the state lock instead of failing on it** (G9, FB CE-2026-11-29-14).
  - Since v0.14.0, PR plans no longer queue, so two plans of one stack meet at the lock.
  - The value must be `<n>s`, `<n>m` or `<n>h`; anything else fails before terraform runs.
- **`tests/terraform-flags.sh`**: every `init`/`plan`/`apply`/`destroy` keeps `-input=false`, the workflow env keeps `TF_INPUT=0`, and every plan/apply keeps a validated `-lock-timeout`. 7 mutants, including "the checker crashes", which must fail rather than pass.
  - **G8 (a plan that PROMPTED and hung ~7 min holding the prod lock) was `tf-plan.yml@v0.9.1`.** That version has no `-input=false` and no `TF_INPUT`. Both landed in **v0.10.1** (`6e9ab7e`). This test keeps them.
- **README (G6):** don't add `queue: max` to the workflow-level block, because GitHub rejects it together with `cancel-in-progress`. It's optional on the per-stack apply group.

### Added

- **`client_id` input on `tf-plan`, `tf-apply` and `tf-destroy`: the App's Client ID (`Iv…`), preferred over `app_id`** (ORCA 12-07). Non-breaking: `app_id` still works.
  - The token step always sends one `client-id` key, set to `client_id || app_id`. `create-github-app-token` v3 reads `client-id || app-id` into the same value (`lib/main.js:21`), and the runner warns on a deprecated key whenever it's present in `with:`, even empty (`actions/runner` `ActionRunner.cs:192`). **So `app_id` callers now get no deprecation warning and need no change.**
  - **Both set, or a `client_id` that isn't `Iv…`, fails before any credential step** (`Refuse app_id and client_id together`).
  - **`tests/app-client-id.sh`:** 40 cases, running the refusal step's own bytes from each workflow. **`tests/mutate-app-client-id.sh`:** 6 mutants, all killed; a mutant whose anchor misses fails as a harness defect. Both run in `ci.yml`. `tests/destroy-guard.sh` pins the new step.

- **`tf-changed-stacks.yml` and `tf-stacks-gate.yml`: plan only the stacks a change can affect (D-30).**
  - **The selector:** a stack's own dir, or a local module it consumes (transitively), selects it. A workflow or lockfile change, an empty diff, or no computable diff selects ALL. A PR is diffed from its merge base.
  - **The gate** reads `toJSON(needs)` explicitly: a skipped plan passes only when nothing was selected.
  - **`tf-apply.yml` `superseded_paths`:** an older apply stands down if a newer commit on the default branch touches the stack (no silent revert). A commit not on the default branch is refused.
  - **A newer `[skip ci]` commit touching the stack** fails the older apply loudly, instead of leaving the stack unapplied. **`.github/actions/**`** is run-all.
  - **Tests:** 42 + 7 cases and 26 mutants, plus a live self-test in `ci.yml`.

### Security

- **The private-module token no longer appears in script source** (`tf-plan`, `tf-apply`, `tf-destroy`, "Configure git credentials for private modules").
  - **Before:** `${{ steps.module-token.outputs.token }}` was pasted into `run:`, so the token was written into the step's script file on the runner. It isn't injectable (a minted App token), but no secret belongs in source. Now it goes through `env:` (`MODULE_TOKEN`).
  - **`tests/no-expr-in-run.sh`** (bash and awk, dependency-free) fails on **any** expression inside a `run:` block. It has its own fixtures (`--self-test`: 4 shapes that must be flagged, 3 that mustn't). **On `main` @ `cb69652`: the 3 token lines.** Found by GITOPS's sweep after PROOF's container-workflows finding (corp `1a99223`).

### Fixed

- **A results comment can no longer fail validation** (`tf-module-ci.yml` "Post Results to PR", `tf-plan.yml` "Post Plan to PR").
  - **What happened:** on tf-aws-mcp-host#1 (2026-11-12), every check passed, then `createComment` got an **HTTP 500** from the GitHub API. github-script had `retries: 0`, and the job failed.
  - **Now:** `retries: 3` (github-script retries 5xx; 400/401/403/404/422 stay exempt) and `continue-on-error: true`. The "Fail if …" steps are still the gate.
  - **`tests/comment-step-guard.sh`** derives every `createComment` step from the workflows and requires both settings. It has 7 mutants, including a new unguarded step.

### Added

- **`tf-module-ci.yml`: an optional `validate_directory` input, for a module that declares provider `configuration_aliases`** (tf-aws-static-site#3, 2026-11-02).
  - **The problem:** `terraform validate` at such a module's root fails with *"Provider configuration not present"*, because only a caller can supply an aliased provider. `tf-aws-static-site` needs `aws.us_east_1` for its CloudFront certificate. It is the only one of the 19 `tf-aws-*` modules with an alias, so its PRs could never pass `Validate / Validate`.
  - **The fix:** set `validate_directory: examples/basic`, an example that configures the alias and calls the module. `terraform validate` checks the module through it, child modules included. Measured: a module error fails validate via the example.
  - **Only `validate` moves, with an init of its own** (`if: validate_directory != '.'`). fmt, tflint, checkov and `terraform test` stay at `working_directory`, so they still read the module and not the example. **The root's init stays too:** `terraform test` runs there, and without it the test step failed `unknown provider` (PROOF on #13).
  - **The default is `"."`. A consumer that doesn't set it runs the same commands in the same directory as before** (`<working_directory>/.`).
  - 🔴 **A new step, *Assert validate loads the module*, fails the job when `validate_directory` doesn't call the module.** Init's module manifest must list a `Dir` resolving to the module root. Without it, a typo'd or stale path holding valid Terraform would pass green having read none of the module. At the module root it passes without a manifest, which terraform doesn't write for a root that calls no module.
  - The PR comment's Validate row says `(via <dir>)` when it didn't run at the root.
  - **Tests:**
    - `tests/validate-directory.sh` has 23 assertions: what moves and what stays (the root init included), the default, the step order, the guard's hardness, and the guard's own bytes against 8 directory layouts.
    - `tests/mutate-validate-directory.sh` has 14 mutations, all killed.
    - `ci.yml` runs `tf-module-ci.yml` at the PR's head on two fixtures: `plain`, with the default, and `aliased`, via `examples/basic`. `aliased` ships a `terraform test`, so a test at a root validated elsewhere is exercised. A third job proves the aliased fixture fails at its root, for the alias, and that a module error fails via its example.

## [v0.12.0] - 2026-10-27

### Fixed

- 🔴 **Checkov scanned almost nothing: on a stack that is one module call, exactly ONE check** (Fitbooks FB-08, on `tst/wireguard`). There were three causes, and each one alone would have kept it that way:
  - it ran before the module token;
  - it never fetched external modules;
  - `bridgecrewio/checkov-action@v12.1347.0` is from 2022 and runs checkov **2.0.930**, which parses `tf-aws-wireguard` to zero resources even when the module is on disk.

  Measured on Fitbooks' 9 tst stacks with SBE modules, the total went from **40 checks to 964**; on `tst/wireguard`, from **1 to 87**.
  - **`tf-plan.yml`:** a new step of ours, *Fetch modules for checkov*. It fetches each `git::https://github.com/…?ref=` module, recursively (skipping modules' `examples/` and `tests/`), with the module token, through plain `git`, into checkov's own layout, and keeps no `.git`.
    - **It fetches by ref, so a module pinned by commit SHA is scanned too.**
    - A module it can't fetch, and a source it doesn't fetch (the registry, another host, `../` outside the mount), are each a `::warning` naming them. Only `module` blocks are read.
  - 🔴 **A fetched module's sources are third-party input** (INFRA on this PR). In the first version, `../..?ref=main.tf` resolved to the stack's own `main.tf`, and a failed clone `rm -rf`'d it.
    - Now the org, repo and ref must each be **one allow-listed path component**, never `.` or `..`. A refused source is a `::warning`.
    - Every fetch goes into a fresh `mktemp -d` under the root.
    - The destination must resolve under the root (`pwd -P`) before the move.
    - **The step removes nothing but its own temp dir.** It runs with no hooks (`core.hooksPath=/dev/null`) and no LFS smudge.
  - **Both `tf-plan.yml` and `tf-module-ci.yml`:** checkov runs as `docker run` of `ghcr.io/bridgecrewio/checkov@sha256:3cc125b5…` (3.3.29, **by digest**), with **`--network none`**, the working directory mounted **read-only**, and **no token**.
  - **The third-party action is gone.** Its first replacement (PROOF on this PR) handed `GITHUB_PAT` and the tokenised clones to an image behind a mutable tag.
  - **Still report-only:** `--soft-fail`, and `continue-on-error` so a crash can't turn a consumer red either.
  - `tests/checkov-sees-modules.sh` pins the checkov step's keys and bytes, and fails if the token reaches any step but the git credentials. `tests/checkov-fetch.sh` runs the fetch step's own bytes against fixture stacks, including six climbing sources and a sentinel. It fails 10 assertions on the first version. `tests/mutate-checkov.sh` has 24 mutations, all killed.

---

## [v0.11.0] - 2026-10-14

### Fixed

- 🔴 **The destroy guard's own tests could be walked around, and `v0.11.0` was held until they could not** (#9). The hard-step assertion first grepped for one spelling of `continue-on-error: true`; PROOF got past it with the expression form, `if: always()` on the apply, `|| true` on the plan, a blank line or comment before the key, a **second** apply step, and finally a **nameless** `- run:` step. The destroy plan step, the apply step **and the ordered list of every step in the job** are now pinned as literals — an allow-list of the structure, so anything added fails without anyone predicting it. `tests/mutate-destroy-guard.sh` declares **28** mutations and fails if the number that ran differs, after one mutation once silently never executed while the sweep reported green.

- 🔴 **"The Environment does not exist" was listed as an `AccessDenied` cause. It is the one cause that SUCCEEDS.** **GitHub auto-creates an Environment a workflow references but the repository does not have, with NO protection rules** — so if the IAM trust pins `prod` before a *protected* `prod` exists, the first run creates `prod` with no reviewers, the token carries `environment: prod`, the role is assumed and the apply proceeds **unreviewed**. The pin is satisfied and the gate simply is not there. *Found by PROOF on this PR; my README had it wrong in the dangerous direction.*

  The README now carries the **ordering rule** — create and protect the Environment, **turn off "Allow administrators to bypass configured protection rules"** (it is ON by default, and the identity holding the automation token is an administrator, ADR-0046 A4.1b), *then* pin it in IAM, *then* pass it here — and states plainly that **steps 1–2 cannot be verified from this repo**: an Environment's protection lives in the consumer's repository settings, which no reusable workflow can read. A4.2's live check reads them instead. **Until it runs, "the Environment is protected" is a claim, not a control.**

- **`tests/destroy-guard.sh` now asserts the destroy plan and apply steps are never `continue-on-error`.** Measured on `tf-aws-bootstrap#2`: `terraform plan -destroy` against a `prevent_destroy` resource exits 1 **and still writes the plan file**, which `terraform show` renders as a destroy with *"planned the following actions, but then encountered a problem"*. So the only thing stopping the apply is the plan step failing the job — and this repo's house pattern for other steps is `continue-on-error: true` plus a later `Fail if …`, which applied here would hand the apply a plan file produced by a failed plan. Two mutations (M20, M21) prove the assertion fails when either step is softened.


- 🔴 **The stated reason for `terraform init -upgrade` in `tf-plan.yml`/`tf-apply.yml` is wrong, and the flag is worse than unnecessary.** `v0.8.1` justified it as making *"pinned module sources always re-fetched from the declared `?ref=` tag rather than the runner cache."* **There is no runner cache to defeat:** no workflow here has an `actions/cache` step (verified across all five), every job is `ubuntu-latest`, and each run starts from a fresh checkout with no `.terraform/` directory — so plain `init` already fetches modules fresh. *Found by INFRA (T3); confirmed independently here.*

  ⚠️ **And measuring it turned up the real problem, which points the other way.** With a committed `.terraform.lock.hcl` pinning `hashicorp/aws 5.0.0` under a `>= 5.0.0` constraint:

  ```
  terraform init           → "Reusing previous version … from the dependency lock file"   → 5.0.0
  terraform init -upgrade  → "Installing hashicorp/aws v6.68.0"                           → 6.68.0, lock REWRITTEN
  ```

  ⇒ **`-upgrade` ignores and overwrites the committed lock file — across a MAJOR version.** `tf/aws-ecr` ships a lock file today, and plan and apply are **separate runs**, so the provider version a human reviewed in the plan is not guaranteed to be the one the apply uses. **That is a reproducibility hole in an apply pipeline, not a cache optimisation.**

  **This release corrects the rationale only.** Removing the flag is a behaviour change for every consumer and gets its own PR, release note and review — with the measurement above as the argument, and INFRA's `init` + `terraform get -update` split as the shape if a cache step is ever added. **`-upgrade` must not come back while any consumer commits a lock file.**

### Added

- **`tf-plan.yml` and `tf-apply.yml` accept an `environment` input**, and both report the Environment they are running in before assuming a role. `tf-destroy.yml` got the same input in #6.

  **Why:** ADR-0046 Amendment 4 makes one live check the gate — every GitHub-OIDC role in an upper account must pin the `environment` claim to a named GitHub Environment. A token carries that claim only when its **job** runs in one, and 🔴 **`jobs.<id>.environment` is not a valid key on a `uses:` reusable-workflow call**, so a caller cannot put these jobs in an Environment from outside. **Without these inputs, no caller can satisfy Amendment 4 at all.**

  ⚠️ **The Environment name is one string duplicated across two repositories** — this input, and the enforcer trust in the consumer's `tf-aws-github-oidc` stack. Omitting it, or a typo, yields `Not authorized to perform sts:AssumeRoleWithWebIdentity` — **the same message as "not opted in", "wrong branch", and "Environment does not exist"**. So each job now echoes the resolved Environment *before* the credential step and emits a `::warning` when there is none. Fail-closed either way; this is what makes it diagnosable.

  🔴 **Open question, flagged rather than decided:** `tf-plan.yml` runs on `pull_request`, so an Environment with **required reviewers** makes every PR plan wait on a human. An Environment can exist without protection rules and still produce the claim, so the structural check can be met without gating PRs — but which way a consumer should go is a policy call, not a workflow one.

- **`tf-module-ci.yml`'s `terraform test` gate now detects both test syntaxes and fails when zero runs execute.** Two ways the gate shipped in `v0.11.0`'s predecessor could pass without testing anything (PROOF, review round 2 — which arrived after that PR had merged):

  · **`*.tftest.json` was not detected at all.** A JSON-only suite was skipped and the job went **green on no tests**. Detection now matches `*.tftest.hcl` **and** `*.tftest.json`.

  · **`-maxdepth 2` found more than `terraform test` runs, not less.** `examples/foo.tftest.hcl` was detected, terraform ignored it, and the run executed **zero** tests and still exited 0 — printing `Success! 0 passed, 0 failed.` Detection is now depth-unlimited *on purpose*: a test file anywhere means the module **intends** tests, and the new assertion reports it when terraform does not run them, rather than detection quietly deciding which paths count.

  🔴 **New step: `Assert the tests actually executed`.** It parses the run summary and **fails when `passed + failed == 0`**, when no summary can be found at all, and when no output was captured. The PR comment gains a third state — `❌ files found, zero runs executed` — because rendering that as a pass is the defect and rendering it as a skip would hide it.

  *Why it matters beyond this repo:* the original comment claimed `-maxdepth 2` covered "exactly" what terraform runs. It was wrong in both directions, and nothing could have caught it, because **the gate's failure mode was to pass.** `tests/` + `ci.yml` now run both gates' own bytes and 6 mutations against them.

- **`tf-destroy.yml`** — reusable teardown for a **lower** environment: plan the destroy to a file, upload both the binary plan and its `terraform show` rendering as a 90-day artifact, then apply **that saved plan**. Never a bare `terraform destroy -auto-approve`, so the artifact is what actually ran rather than a second evaluation of it.

  **Why:** ADR-0045 Amendment 1 defines the lower-environment deliverable as change + teardown + stand-up, all through CI. This repo had a plan path and an apply path and **no destroy path**, so every teardown was a laptop holding enforcer credentials. Fitbooks adopts first.

  🔴 **The control is a caller-owned allow-list, and it fails closed.** `destroyable_directories` is a **required** input listed in the caller's own PR-gated workflow file; only an **exact** path match is destroyable, and an empty list makes nothing destroyable. ⇒ `tf/aws-bootstrap` (state bucket + lock table) and `tf/aws-github-oidc` (every CI role) are unreachable unless someone adds them in a reviewed PR. **A denylist would be destroyable-by-default, which is why there isn't one.**

  **The guard runs first — before `actions/checkout` and before any AWS credential exists**, so a refused run never holds a credential. A parent or child of a listed path, any `..`, any absolute path, and any glob are all refused. `..` is **refused rather than resolved**, because resolving it would make the guard, not the caller, the thing that decides what a path means. A glob in the allow-list is a **hard error naming globs** rather than a silent non-match: exact matching would refuse `tf/*` anyway, but a caller who believes patterns work will "fix" it by widening something else.

  **No `fmt -check`**, unlike `tf-apply.yml`: formatting gates what you are about to create, and blocking a teardown on cosmetics strands live resources until someone edits the stack.

- **`tf-destroy.yml` gained two more guards and an `environment` input (review round 2).**

  🔴 **The ref check (PROOF).** `workflow_dispatch` runs the workflow at whatever ref the dispatcher names, and the allow-list is read from the caller's file **at that ref** — so a branch that adds `tf/aws-bootstrap` to it needs no review, just a push and a dispatch. **Anything other than the default branch is refused**, and an undeterminable default branch is refused too rather than assumed to be `main` (a repo on `master` or `trunk` would otherwise be guessed at in whichever direction the guess went).

  🔴 **The workspace guard (INFRA, T1).** The allow-list is keyed on a **directory**; Terraform state is keyed on **(directory × workspace)**. For a workspace-per-environment stack, one entry therefore authorised **every** environment in that directory — and a fresh `init` selects `default`, so the run would have destroyed whatever lives in `default` while the operator was thinking of `staging`. **Any layout with more than the `default` workspace is now refused**, as is a non-`default` selection, a `TF_WORKSPACE` override, and a `workspace list` that fails. It refuses rather than selecting, because picking a workspace from a directory-keyed allow-list is a guess. *It runs after `init` because `workspace list` reads the backend; everything checkable before a credential exists already was.*

  **`environment` input (PROOF).** `jobs.<id>.environment` is **not valid on a `uses:` reusable-workflow call**, so the README's original `environment: teardown` example was not a thing Actions accepts — a caller cannot add a reviewer gate to a reusable workflow from outside. The gate is now an input the workflow applies to its own job. ⚠️ **Empty means no gate**, and that was measured rather than assumed: a throwaway branch called this workflow with the input omitted (run `37977151072`) and `Set up job` succeeded, so an empty environment expression resolves to no environment rather than failing the job.

  **README (INFRA, T2):** names the self-managing-backend case concretely — Fitbooks' `terraform/tst/bootstrap` holds the state bucket and lock table **every other stack's state lives in**, so destroying it removes the ability to plan, apply or destroy any of them, and the destroy's own state is in the bucket it is deleting. Also records that **the first real caller will fail on IAM** until the enforcer trust admits `tf-destroy.yml` by `job_workflow_ref` (INFRA's).

- **`tests/` + `ci.yml` — this repo now runs CI on itself, for the first time.** `tests/destroy-guard.sh` **extracts the guard's own bytes out of `tf-destroy.yml` and executes them** (58 assertions: allow-list matching, traversal, globs, the ref check, and the wiring), so there is no second copy of the logic to drift from. The extractor **fails closed** if the markers move, if the body shrinks, or if the guard grows a `${{ … }}` expression that would make the bytes un-runnable. 11 further assertions cover what the bytes cannot see: which input feeds which variable, that the guard precedes checkout/credentials/`init`, and that the apply applies the saved plan.

  `tests/workspace-guard.sh` does the same for the workspace guard against a **stubbed `terraform`** (11 cases), and `tests/mutate-destroy-guard.sh` weakens a guard **19 ways and requires a suite to go red each time**, printing the diff it applied — a harness that is silent on success cannot be told apart from one that did nothing. **Mapping `ALLOW_LIST` to the wrong input passes all 35 logic cases and is caught only by the wiring assertions**, which is the clearest argument for keeping both halves.

  **One live refusal is measured** — a throwaway branch dispatched the workflow at `tf/aws-bootstrap` (run `37977151072`, branch deleted) and every step after the guard shows `skipped`: no checkout, no credentials, no `init`, no plan. ⚠️ **What it did not prove:** it refused on the **ref** check, since a probe branch is by definition not the default branch, so the **allow-list** refusal is still shell-tested rather than observed live. A `uses:` job cannot be `continue-on-error`, so an in-repo "expect this to fail" job would just be a red check.

- `tf-module-ci.yml` now runs **`terraform test`** when the module ships `*.tftest.hcl` files, and **fails the job** when they fail. Auto-detected (`find . -maxdepth 2 -name '*.tftest.hcl'`), which covers both the module root and the default `tests/` directory — no new input, because the presence of the files is the opt-in. A module with no tests **skips** the step and is unaffected; the PR comment renders that as `⏭️ no *.tftest.hcl` rather than as a pass or a fail.

  **Why:** `tf-aws-ecr#3` shipped 1,239 lines of trust-policy test — a 491-line native suite, two golden policy documents, and a mutation harness whose weakenings `terraform test` catches *even when the golden is regenerated to agree* — and **this workflow ran none of it.** The PR went green on `fmt`/TFLint/Checkov/`validate` alone, so a later commit could have reverted the trust policy to its wide-open form unnoticed.

  **It also closes a second gap that was easy to miss:** a variable `validation` block fires at **plan** time with real values, not at `terraform validate`, so a module's own input guards were never exercised either. `terraform test` is the only step in this workflow that reaches either one.

  ⚠️ **Tests must mock their providers.** This job holds no AWS credentials by design, so a `run` block that reaches a real provider will fail — correctly, because it needs `mock_provider`, not secrets.

- README now documents `tf-module-ci.yml`, which shipped in `v0.10.0` and was never added to the Workflows section or the Inputs table.

### Fixed
- README now says that **`app_id` became an input rather than a secret in `v0.9.0`**. The Secrets table and the usage examples describe the `v0.8.1` contract they pin, which reads as current — a caller on `v0.10.1` following the Secrets table would pass an undeclared secret and fail. The examples' pins are untouched here; this only states which contract they show.

### Known gaps, not changed here
- **TFLint findings do not fail the build.** `tflint` runs with `continue-on-error: true` and, unlike `fmt` and `validate`, has no corresponding `Fail if …` step — so its result is reported in the PR comment and otherwise advisory. Checkov is explicitly `soft_fail: true`. Deliberately left alone: making either blocking is a behaviour change across every `tf-aws-*` consumer and belongs in its own decision, not in a release that adds a different gate.

---

## [v0.10.0] - 2026-07-20

### Added

- `tf-module-ci.yml` — reusable CI for TF **module** repos (`tf-aws-*`), as opposed to consumer/project repos. Validates the module in isolation with no backend/state/AWS credentials needed: `terraform fmt -check`, TFLint, Checkov (soft-fail), `terraform init -backend=false`, `terraform validate`. Every SBE TF module currently ships with only `release-drafter.yml` and no actual CI -- this is the gap-fill, starting with `tf-aws-vpc` and `tf-aws-eks-argocd-capability`.

---

## [v0.8.1] - 2026-05-08

### Fixed

- `terraform init -upgrade` replaces plain `terraform init` in both `tf-plan.yml` and `tf-apply.yml` so pinned module sources are always re-fetched from the declared `?ref=` tag rather than the runner cache.

---

## [v0.8.0] - 2026-05-06

### Changed

- GitHub App token is now generated **inside** the reusable workflow using `actions/create-github-app-token`. Callers pass `app_id` and `app_private_key` as secrets instead of a pre-generated token.
- Removed the `module_token` secret from both workflows. The v0.7.0 pattern of generating a token in the calling workflow and passing it via job outputs was broken — GitHub redacts masked secret values before they leave a job, so the token arrived empty.

### Migration from v0.7.0

Replace the calling-workflow token-generation step and `secrets.module_token` with the two App credential secrets:

```yaml
secrets:
  app_id: ${{ secrets.SBE_DEVOPS_APP_ID }}
  app_private_key: ${{ secrets.SBE_DEVOPS_APP_PRIVATE_KEY }}
```

---

## [v0.7.0] - 2026-05-06

### Changed

- Moved GitHub App token generation into the calling workflow. Reusable workflow accepted a `module_token` secret.

Note: this pattern was superseded by v0.8.0 due to GitHub secret-masking behavior.

---

## [v0.6.1] - 2026-05-06

### Fixed

- Corrected GitHub App step conditional — mapped `secrets.app_id` to a job-level `APP_ID` env var and switched step `if:` conditions to reference `env.APP_ID`. The `secrets` context is invalid in step `if:` expressions and caused a workflow schema error.

---

## [v0.6.0] - 2026-05-06

### Changed

- Replaced PAT-based private module access with GitHub App credentials (`app_id` + `app_private_key` secrets). Tokens are short-lived, require no expiry management, and satisfy the CC6.1 short-lived credential requirement.

---

## [v0.5.0] - 2026-05-06

### Added

- `app_id` and `app_private_key` secrets accepted by both workflows. When present, configures git URL rewrite so `terraform init` can fetch private `sbe-devops` module repos.

---

## [v0.4.0] - 2026-05-06

### Added

- `terraform validate` step added to `tf-plan.yml` after `terraform init`, before `terraform plan`.

---

## [v0.3.0] - 2026-05-06

### Fixed

- Pinned `bridgecrewio/checkov-action` to `v12.1347.0` to prevent unexpected upstream changes.

---

## [v0.2.0] - 2026-05-05

### Changed

- Removed GitHub Environment reviewer gates from the plan and apply jobs. Environment protection is now the caller's responsibility, applied in the calling workflow (e.g., via `environment: prod` on the calling job).

---

## [v0.1.0] - 2026-05-05

### Added

- Initial `tf-plan.yml`: fmt check, TFLint, Checkov, `terraform init`, validate, plan, PR comment.
- Initial `tf-apply.yml`: fmt check, `terraform init`, `terraform apply -auto-approve`.
- OIDC-based AWS credential exchange in both workflows via `aws-actions/configure-aws-credentials`.
- `working_directory`, `aws_region`, `role_arn`, `terraform_version` inputs in both workflows.
- `tflint_version` input in `tf-plan.yml`.
