# DevSecOps Node API

A small Express service that ships as both an npm package and a Docker image. It demonstrates a basic, solid JFrog implementation on [tomjpd2.jfrog.io](https://tomjpd2.jfrog.io) using the **`devsecops`** JFrog Project and three GitHub Actions workflows.

Entitlements used: **Artifactory, Xray (SCA), Projects, Evidence.** The main demo deliberately does not depend on AppTrust or JFrog Advanced Security (Contextual Analysis, secrets, SAST). Curation appears only in the sandbox setup (see [Notes](#notes)). An **optional AppTrust example** shows where AppTrust picks up from this pipeline; it needs an AppTrust entitlement and is off by default (see [Optional: AppTrust example](#optional-apptrust-example)).

All workflows authenticate to JFrog with GitHub OIDC, so no long-lived JFrog credential is stored in GitHub. The CI workflow also uses one repository secret for evidence signing (`EVIDENCE_PRIVATE_KEY`).

## The workflows

| Workflow | File | Trigger | Purpose |
|----------|------|---------|---------|
| Shift Left Security | `shift-left.yml` | Push to `FEAT-*`, manual | Xray SCA audit from the lockfile, about a minute, report-only |
| DevSecOps CI | `devsecops.yml` | Push to `main`, manual | Build, test, publish to DEV, attach evidence, scan, **gate** |
| DevSecOps Promote and Deploy | `promote.yml` | Called by CI after the gate passes, or manual | Promote the Docker image DEV to QA to PROD, then deploy from PROD |
| DevSecOps AppTrust Release (optional) | `apptrust.yml` | Called by CI when `promotion=apptrust`, or manual | Alternate to the row above: create an AppTrust application version and promote it through evidence gates |

### Shift Left Security

Runs `jf audit --sca` against the committed `package-lock.json`. No install, image or build-info is needed, so developers get dependency findings shortly after pushing. It is **report-only** so teams can see the noise before deciding what should block. Results appear in the workflow log and in Xray.

### DevSecOps CI

1. Authenticate through OIDC and point npm at the `devsecops-npm-virtual` repository.
2. Install (`jf npm install`) and test (`npm run test:ci`).
3. Publish the npm package to `devsecops-npm-dev-local` and attach signed **test-results evidence** (`jf evd create`).
4. Build the Docker image, scan it (informational), push it to `devsecops-docker-dev-local`, and attest SLSA build provenance, which `setup-jfrog-cli` ingests as Evidence.
5. Publish **build-info**: one record tying the npm package, the image, its dependencies, the git commit and CI environment together.
6. **Gate:** `jf build-scan` evaluates the whole build under the `devsecops-critical-gate-policy` (`fail_build` on Critical). A Critical finding exits non-zero and the promote job never runs. High and below are recorded by the observe-only policy.
7. Apply build-info retention (`jf rt build-discard --max-builds=20`).

### DevSecOps Promote and Deploy

Runs only if the CI job, including the Xray gate, succeeded. It promotes the **OCI image**, the deployable, from DEV to QA and then from QA to PROD with `jf rt docker-promote --source-tag=<build number> --copy=true`, then pulls the image from the **PROD repository** as the stand-in for a real deployment. The npm package is a build output and stays in DEV. The PROD job uses a GitHub Environment named `production`; add required reviewers in repository settings to turn it into a manual approval.

It is a separate file called from CI so the same workflow can be run by hand to re-promote an earlier build (**Actions, DevSecOps Promote and Deploy, Run workflow**, enter the build number). Its first step re-runs the Xray gate (`jf build-scan --fail=true`) for that build, so a build that failed the gate cannot be promoted by hand.

### Demonstrating a blocked promotion

Run **DevSecOps CI** manually with **inject_vulnerable_dependency** set to true. The run adds `minimist@1.2.5` (Critical CVE-2021-44906) before install. On an instance that also has Curation, that package is blocked at install unless waived; `setup-platform.sh` adds a waiver for exactly that version in the sandbox so the run reaches the Xray gate. Tests pass and artifacts are published to DEV, but the build scan fails, the job fails, and **Promote and deploy** is skipped. The artifacts stay in DEV, which is where the retention policy below applies.

### Provenance follows the image

The CI run attests SLSA build provenance for the image (`actions/attest-build-provenance`), and `setup-jfrog-cli` ingests it into Artifactory as signed Evidence on the image. When the image is promoted, the evidence is copied with it. In QA and PROD, open the image in the repository tree, then the **Evidence** tab, to see the same `slsa-provenance` predicate, still verified. That lets a deploy step or an auditor verify where the PROD image came from without going back to DEV. (Evidence is part of the Artifactory platform; it does not require AppTrust.)

---

## Optional: AppTrust example

The basic pipeline above is a complete, working DevSecOps flow. AppTrust picks up where it stops: instead of promoting one image by tag, it creates an **application version** from the build-info (the npm package and the image together), then promotes that version through stages whose **gates** require evidence.

**How to run it:** run **DevSecOps CI** manually and set **promotion** to `apptrust`. CI builds, scans and gates exactly as before. Then the `apptrust` job runs *instead of* the basic promote job, so the two never promote the same build. A normal push always uses the basic path.

| | Basic path | AppTrust path |
|---|---|---|
| Unit promoted | The OCI image, selected by tag | An application version: npm package and image from one build |
| Promotion control | The Xray gate before promotion | The Xray gate, then Unified Policy gates at each stage |
| Evidence | Travels with the image, nothing enforces it | Required: the gates check that specific evidence exists |
| Record | Build-info and the image's properties | A versioned release with an evaluation per stage |

**The gates** (created by `scripts/setup-apptrust.sh`, all in the `devsecops` project):

| Gate | Mode | Requires |
|------|------|----------|
| QA entry | **Warning** | SLSA provenance on the image, and test-results evidence on the npm package |
| PROD release | **Block** | The same two pieces of evidence |

Both come from the basic pipeline, so a normal run passes every gate. QA entry only warns, so a missing item shows up in the promote evaluation without stopping the run. PROD release blocks.

**Show a blocked release:** run CI with `promotion=apptrust` and **skip_test_evidence** set to true. The npm package is published without its test-results evidence. QA entry promotes with a `warn` decision (the evaluation names the unmet test-results gate), and then **Release to PROD** is refused by the release gate. The step fails, the deploy step is skipped, and the image never reaches the PROD repository.

**Setup and entitlement:** run `scripts/setup-apptrust.sh` once. It is idempotent and never deletes anything. It creates the npm QA and PROD repositories mapped to the QA and PROD stages, enables QA as a promotion stage, creates the `devsecops-node-api` application, and creates the rules and policies above. It requires an AppTrust entitlement, which the target customer does not currently have, so treat this as a reference for what an upgrade would add.

---

## Why these design choices

| Choice | Why | Where you might depart |
|--------|-----|------------------------|
| OIDC instead of access tokens | Short-lived credentials, nothing to rotate or leak | Self-hosted JPD must be reachable from GitHub, or use self-hosted runners |
| Virtual repository in front of local and remote | One URL for developers and CI; remote cache protects against upstream outages | Add more remotes or local repos as teams grow |
| One JFrog Project | Scopes repos, builds, policies and permissions for a team | Many teams on one instance usually means one Project each |
| Promote the image with `docker-promote` | One built-in, server-side command per hop; supports retagging (`--target-tag`); evidence travels with the image | Add `jf rt copy` for other package types, or Release Bundles (separate entitlement) to promote several artifacts as one release |
| Gate on Critical only | Gives a blocking control without stopping every build on day one | Tighten to High, add license policies, or require a fix to be available |
| Shift-left is report-only | See the findings before enforcing | Switch `--fail=false` to `--fail=true` once triaged |
| Promote by copy | Audit trail stays intact; retention is applied per stage | Use move to keep DEV small. `docker-promote` moves unless you pass `--copy=true` |
| Lockfile-only audit | Fast feedback with no build | Frogbot adds PR comments and differential scanning |

---

## Retention

Two controls keep a shared instance from filling up:

* **Cleanup policy** `devsecops-dev-cleanup`, created by `scripts/setup-platform.sh`: deletes DEV-stage npm and Docker packages in this project older than 30 days, always keeping the 3 newest versions. It is created **disabled with no schedule**. Preview with a dry run before running it:

  ```bash
  jf api -X PUT "/artifactory/api/cleanup/packages/policies/devsecops-dev-cleanup/run?dryRun=true"
  ```

  In the UI: **Administration, Artifactory Settings, Retention Policies**. Requires Artifactory 7.111 or later for the `*InDays` criteria.
* **Build-info retention**: each CI run keeps the 20 most recent build records.

Promoted copies in the QA and PROD repositories are outside the policy's scope. Builds blocked by the Xray gate stay in DEV, so the policy reclaims them.

---

## Platform layout

All resources belong to the **`devsecops`** JFrog Project.

```
devsecops-npm-remote           ──┐
                                  ├── devsecops-npm-virtual  →  resolve
devsecops-npm-dev-local  (DEV)  ──┘

devsecops-docker-remote          ──┐
                                    ├── devsecops-docker-virtual  →  base image
devsecops-docker-dev-local  (DEV)  ──┘
devsecops-docker-qa-local   (QA)
devsecops-docker-prod-local (PROD)

devsecops-build-info  →  build-info storage
```

Xray policies and watches: `devsecops-observe-only-policy` (High+, report only) and `devsecops-critical-gate-policy` (Critical, `fail_build`), each with a repository or build watch.

---

## Running the workflows

* **Shift Left Security:** push to a `FEAT-*` branch, or run it manually from the Actions tab.
* **DevSecOps CI:** push to `main`, or run it manually (optionally with the vulnerable dependency switch).
* **Promote and Deploy:** runs automatically after a passing CI run, or manually with a build number.
* **AppTrust example (optional):** run CI manually with `promotion` set to `apptrust`. Run `scripts/setup-apptrust.sh` first.

Provision the platform first with `scripts/setup-platform.sh` (idempotent, needs the `jf` CLI configured for the sandbox).

Required repository variables:

| Variable | Value |
|----------|-------|
| `JF_URL` | `https://tomjpd2.jfrog.io` |
| `JF_DOCKER_REGISTRY` | `tomjpd2.jfrog.io` |
| `JF_PROJECT` | `devsecops` |
| `JF_OIDC_PROVIDER` | `github-oidc-integration` |
| `JF_OIDC_AUDIENCE` | `jfrog-github` |
| `EVIDENCE_KEY_ALIAS` | `evidence-key` |

Required repository secret:

| Secret | Purpose |
|--------|---------|
| `EVIDENCE_PRIVATE_KEY` | Private key PEM matching the `EVIDENCE_KEY_ALIAS` trusted key in JFrog Platform |

---

## What to look for after a run

| Where | What |
|-------|------|
| GitHub, Actions | The three workflows, the gate result in the job summary, and the promote job |
| Artifactory, `devsecops-npm-dev-local` | Published npm package and its signed test-results evidence |
| Artifactory, `devsecops-docker-dev-local` | Docker image tagged with the run number (a re-run adds an attempt suffix, for example `21.2`), with SLSA provenance evidence |
| Artifactory, `devsecops-docker-qa-local` and `-prod-local` | The promoted image after a passing run, with its SLSA provenance on the Evidence tab |
| AppTrust, `devsecops-node-api` (optional example) | The application version, its stage, and the QA entry and PROD release evaluations |
| Artifactory, Builds, `devsecops-node-api` | Build-info with npm and Docker modules |
| Xray, Violations | Build-scan findings. A failed gate shows the Critical violation. |
| Administration, Retention Policies | `devsecops-dev-cleanup` and its dry-run results |

---

## Application

A minimal Express API with three endpoints:

| Method | Path | Purpose |
|--------|------|---------|
| `GET` | `/healthz` | Health check with server timestamp |
| `POST` | `/config` | Parse a JSON5 configuration body |
| `GET` | `/releases?range=` | Validate a semver range from query parameters |

The dependency set (`json5`, `moment`, `semver`) intentionally includes older versions with High-severity advisories, so the observe-only policy and Xray have findings to report while the Critical-only gate still passes.

---

## Notes

* **Partly exercised:** the gate policy, gate watch and cleanup policy were created on the sandbox and a cleanup dry run was accepted. A normal run passes the gate end to end (build, QA, PROD, deploy), and the injected-dependency run is stopped by the gate with promotion skipped. Base-image findings are excluded from the gate by Skip base image, which needs Base Image Detection to be active.
* **Curation:** `setup-platform.sh` still configures Curation waivers for the Docker base image because the sandbox's curated remote needs them, plus a one-version waiver for `minimist@1.2.5` used by the blocked-run demo. Customers without a Curation entitlement can use a plain remote repository.
* **Promotion is by tag:** `docker-promote` selects the image by tag (the run number, with an attempt suffix on re-runs), not by build. Tags are mutable, so the promote workflow re-runs the Xray gate on the same build number first. `docker-promote` has no dry-run. Always pass `--source-tag`; without it every tag of the image is promoted.
* **Evidence on promotion (verified on the sandbox):** the signed SLSA provenance on the DEV image is copied with it by `jf rt docker-promote --copy=true`. The copy has its own evidence file in the target repository's `.evidence` folder and still reports as verified, including when the image is retagged. Not yet verified: what happens to the promoted copy's evidence if the DEV image is later deleted by the cleanup policy, and the `--copy=false` (move) behavior.
* **Production posture:** the Critical gate is a starting point, not a recommendation. Policies, severity thresholds and exception handling should follow your risk requirements.
