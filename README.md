# TZ-DevOps-Global

Centralized GitHub Actions and reusable workflows for Taazaa DevOps pipelines.
Logic that is **identical across all repos** lives here — reference it from any repo's workflow instead of duplicating code.

> **This repository is public.** Never commit credentials, internal hostnames, registry or image names, project or customer names, IP addresses or run ids. Callers pass those as variables and secrets. Every change goes through a pull request approved by a DevOps owner (CODEOWNERS).

---

## What's Here

| Type | Name | Path | Purpose |
|------|------|------|---------|
| Composite Action | `github-restrictions` | `.github/actions/github-restrictions` | PR gate: branch naming + forbidden file detection + PR size limits |
| Composite Action | `gitleaks-scan` | `.github/actions/gitleaks-scan` | Secret scanning via Gitleaks (latest push and the PR's net change, central config and exceptions) |
| Composite Action | `trivy-scan` | `.github/actions/trivy-scan` | Trivy scan of the built image and the repo dependency files, one merged report (blocks fixable CRITICAL and HIGH) |
| Composite Action | `sonar-scan-cli` | `.github/actions/sonar-scan-cli` | SonarQube analysis with the official SonarScanner CLI image (pinned), for any non-.NET language; coverage reports picked up automatically |
| Composite Action | `sonar-java-scan` | `.github/actions/sonar-java-scan` | Java: build and test in the official Maven image (Java version from the project), JaCoCo coverage, analysis with the official SonarScanner CLI. No custom image |
| Composite Action | `sonar-quality-gate` | `.github/actions/sonar-quality-gate` | Waits for THIS run's Sonar analysis and checks its quality gate (fails closed) |
| Composite Action | `scan-card` | `.github/actions/scan-card` | One short result card per service on the job summary page |
| Composite Action | `dd-report` | `.github/actions/dd-report` | Pull requests: cleans the Gitleaks and Trivy reports of the job and uploads them as a short-lived artifact for the security dashboard |
| Composite Action | `validate-branch` | `.github/actions/validate-branch` | Branch naming only (lightweight, use github-restrictions instead) |
| Reusable Workflow | `check-for-changes` | `.github/workflows/check-for-changes.yml` | Incremental change detection — outputs JSON list of changed services |
| Reusable Workflow | `code-quality-security` | `.github/workflows/code-quality-security.yml` | Gitleaks, then Trivy, then SonarQube, per changed service (matrix) |

---

## Reusable Workflows

Reference workflows using `taazaainc/TZ-DevOps-Global/.github/workflows/<name>.yml@master`

### check-for-changes

Reads `variables.json` from the calling repo, diffs the branch, and outputs a JSON array of service objects that have changes.

**Inputs:**

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `runner` | No | `'["self-hosted"]'` | JSON array of runner labels |
| `variables-json-path` | No | `.github/workflows/variables.json` | Path to variables.json in the calling repo |

**Outputs:**

| Output | Description |
|--------|-------------|
| `changed_services` | JSON array of service objects with changes, or `[]` if none |

**Scan strategy (incremental by default):**
- `pull_request / synchronize` → diffs only the commits in this push (`BEFORE..HEAD`)
- `pull_request / opened or reopened` → full branch scan (`merge-base..HEAD`)
- `push to deploy/*` → only what this merge brought in (`HEAD^..HEAD`)

**Example:**
```yaml
check-for-changes:
  uses: taazaainc/TZ-DevOps-Global/.github/workflows/check-for-changes.yml@master
  with:
    runner: '["self-hosted", "linux", "your-runner-label"]'
```

**variables.json format** — each service entry:
```json
{
  "my-service": {
    "name": "MyService",
    "sonar_key": "MyService_Key",
    "changeset_path": "src/Services/MyService/**",
    "project_path": "src/Services/MyService/MyService.Api/MyService.Api.csproj",
    "image_name": "registry.example.com/myproject/myservice",
    "image_base": "myservice",
    "dockerfile": "src/Services/MyService/Dockerfile",
    "context_path": "src/",
    "helm_path": "charts/myservice",
    "dotnet_version": "8.0"
  }
}
```

Multiple changeset paths (comma-separated):
```json
"changeset_path": "src/Services/MyService/**, src/Shared/Common/**"
```

---

### code-quality-security

Runs GitLeaks, a Docker build with a Trivy scan, and SonarQube analysis for each changed service (matrix). **Order: GitLeaks, then Trivy, then Sonar.** Each security scan runs even if an earlier step failed, so a failing Sonar can never hide a secret or vulnerability result; the job still ends red if any step failed. Includes a stable `Scan Summary` job suitable for use as a required branch ruleset check.

**Inputs:**

| Input | Required | Description |
|-------|----------|-------------|
| `runner` | No | JSON array of runner labels |
| `changed_services` | No | JSON array from `check-for-changes` output. Pass `[]` to skip. |
| `base_container_image` | No | Job container image (.NET SDK, docker CLI). When empty, the workflow reads the organisation/repository variable `BASE_CONTAINER_IMAGE` itself; an explicit value wins. |
| `sonar_nodejs_image` | No | **Deprecated**: accepted but no longer used. Non-.NET services are scanned with the official SonarScanner CLI image pinned in `policy/tool-versions.env`. |
| `sonar_java_image` | No | **Deprecated**: accepted but no longer used. Java services are built in the official Maven image and analysed with the official SonarScanner CLI, both pinned in `policy/tool-versions.env`. |
| `fail-on-critical` | No | Controls whether Trivy CRITICAL CVEs block the pipeline. See **Enabling / Disabling Trivy & GitLeaks blocking** below. |
| `fail-on-secrets` | No | Controls whether GitLeaks secret findings block the pipeline. See **Enabling / Disabling Trivy & GitLeaks blocking** below. |
| `maven-central-mirror` | No | Java services only. https URL of a Maven Central mirror (a port is allowed), for when `repo.maven.apache.org` rate-limits the runner IP (HTTP 429), for example `https://maven-central.storage-download.googleapis.com/maven2/`. Empty (default): no change. See **Maven Central mirror** below. |

**Secrets required:**

| Secret | Description |
|--------|-------------|
| `SONAR_TOKEN` | SonarQube authentication token |
| `SONAR_HOST_URL` | SonarQube server URL |
| `TCR_USERNAME` | Container registry username (for pulling build container + Trivy image) |
| `TCR_PASSWORD` | Container registry password |
| `PRE_BUILD_AWS_ACCESS_KEY_ID` / `PRE_BUILD_AWS_SECRET_ACCESS_KEY` | Optional: only for repos whose pre-build hook downloads files before the Docker build |
| `NEXUS_USERNAME` / `NEXUS_PASSWORD` | Optional: only for Java services that pull from a private Nexus |

**Tool versions and exceptions are central:** Gitleaks and Trivy are installed fresh in every job from `policy/tool-versions.env` (pinned versions, SHA256 verified). The SonarScanner CLI image is pinned by digest in the same file. Ignore lists live in `policy/` (see `policy/README.md`). `vars.TRIVY_IMAGE` and `vars.SONAR_NODEJS_IMAGE` are no longer used.

**variables.json — additional fields for scanning:**
```json
{
  "my-service": {
    "dotnet_version": "8.0",
    "common_lib_paths": "src/Shared/Common",
    "scanner_type": null
  },
  "my-ui": {
    "scanner_type": "nodejs"
  }
}
```

- Omit `scanner_type` (or set `null`) → .NET scanning path (sonar-scanner via dotnet, in the job container), **except** when the service has `"language": "java"` (case-insensitive): then the Java path is used. An explicit `scanner_type` always wins. The effective scanner is computed once per job (`SCANNER_TYPE_EFFECTIVE`)
- `scanner_type: "nodejs"`, `"generic"`, `"python"` or `"go"` → the official SonarScanner CLI (`sonar-scan-cli` action). It analyses JavaScript/TypeScript (Angular, React, Node), Python, Go, PHP, Ruby, HTML/CSS, YAML, Docker and more from source, with no image per language
- `scanner_type: "java"` → the Java path (`sonar-java-scan` action), described below

**SonarQube analysis for Java services (`sonar-java-scan`):**
- **Build and test** in the official Maven image (Eclipse Temurin JDK). The Java version (8, 11, 17 or 21) is read from the project (`java.version`, `maven.compiler.release/source/target`), or set `java_version`. Gradle (wrapper) and any other build are supported through `build_tool` and `build_command`.
- **Analysis** with the official SonarScanner CLI image (Java 21), from source, compiled classes and the JaCoCo report. Both images are pinned by digest in `policy/tool-versions.env`; no custom image has to be maintained.
- **Coverage is automatic**: JaCoCo is added when the poms do not bind it (also when it is only declared in `pluginManagement` or a profile), an `argLine` in the Surefire/Failsafe configuration that would drop the agent is bypassed, all JaCoCo XML reports are found wherever the build wrote them, and when tests live in a separate module one report is built from all execution data. Gradle projects get the `jacoco` plugin through an init script. Tests that need a database or Docker do not work in the build container; `skipTests` in the pom disables coverage (a warning is printed). When developers add unit tests later, coverage appears without any change in the calling repo.
- **The repository's own `sonar-project.properties` wins**: the central defaults (binaries `**/target/classes`, test binaries, libraries `**/target/dependency/*.jar`, JaCoCo path, exclusions, source level) are only added for keys the file does not set. Multi-module projects work with the defaults.
- **Failing unit tests do not hide the Sonar result**: the analysis still runs and the quality gate is checked, then a separate step `Java unit tests` turns the job red.
- **Private Maven repositories**: `NEXUS_USERNAME` and `NEXUS_PASSWORD` (org secrets) are passed to the build by name. Use them from a settings file in the repository through `${env.NEXUS_USERNAME}` and `${env.NEXUS_PASSWORD}` (key `settings_file`). Without a settings file, a Maven settings file is generated inside the build container (never in the repository; placeholders only, the values come from the container environment) with one server entry per repository id of the project poms that points to a non-public host. Ids declared only by a parent pom can be listed in the environment variable `MAVEN_PRIVATE_REPO_IDS` (comma separated). Do not commit credentials.
- **Maven Central mirror** (input `maven-central-mirror`, optional): Maven Central limits downloads per IP, and all jobs on the shared runners share one IP, so Java builds can fail with HTTP 429 (`Non-resolvable parent POM`). When the input is set, public libraries come from the given mirror:
  - Sonar Java build: the mirror is added to the generated settings (a settings file with only the mirror is generated when there are no Nexus credentials). A repository's own `settings_file` is used as it is.
  - Docker build for Trivy: the mirror is added to the checkout copy of `settings.xml` **at the root of the build context** (nothing is committed). A service without that file, or with it in another folder, still downloads from Maven Central in the Docker build and can still hit 429 there. When `settings_file` points to that same file, the Sonar build sees the edited copy and uses the mirror as well.
  - The mirror id is `central`, so a second `mvn` call in a Dockerfile without `-s settings.xml` still uses the downloaded files.
  - Only `central` is mirrored; private repositories are not changed. A project that already sends everything through a repository manager with `mirrorOf *` gets public libraries from this mirror instead (the `central` mirror is the more specific match), so leave the input empty for such projects.
  - Google's mirror of Maven Central needs no login.
- **Isolation**: no host folder is mounted. The code is streamed into a throwaway Docker volume, built there, read by the scanner from the same volume, and the volume is deleted at the end. The scanner runs with all Linux capabilities dropped and `no-new-privileges`; the token is passed by environment name.
- Optional keys per service in `variables.json`: `java_version`, `build_tool` (`auto`, `maven`, `gradle`, `custom`), `run_tests` (`false` skips the tests), `maven_args` (for example `-Pci`), `settings_file`, `build_command`. Gradle and `build_command` are provided for future projects and have not been exercised on a real project yet.

**SonarQube analysis for non-.NET services (`sonar-scan-cli`):**
- Same analysis settings for every service: project key and name (`sonar_key`), sources (`project_path`), project version (branch and run number), git SCM.
- **Coverage is automatic**: when the tests wrote `lcov.info` (JS/TS), `coverage.xml` (Python, Cobertura) or `coverage.out` (Go) anywhere under the service folder, it is passed to Sonar. Without tests the scan still runs, without coverage. No change in the calling repo is needed when teams add tests.
- **Isolation**: the scanner runs in a throwaway container as a non-root user with all Linux capabilities dropped and `no-new-privileges`. No host folder is mounted: the code is streamed into the container (without `node_modules`), and only the scanner's report comes back. The token is passed by environment name, never on a command line.
- A failed scan fails the step and shows on the result card. The quality gate step then checks the gate of **this** run's analysis (it waits for Sonar to finish processing; no fixed sleep).
- To move to a newer scanner: update `SONAR_SCANNER_CLI_IMAGE` (tag and digest) in `policy/tool-versions.env` through a pull request.

**Jobs produced:**
- `<ServiceName>-SCA & Security Scan` — one per changed service (dynamic name, not suitable for required checks)
- `Scan Summary` — **stable name**, always runs, exits 1 if any service failed → **use this as your required check**

**Example:**
```yaml
code-quality-security:
  uses: taazaainc/TZ-DevOps-Global/.github/workflows/code-quality-security.yml@master
  needs: [github-restrictions]
  if: github.event_name == 'pull_request' && (startsWith(github.head_ref, 'feature/') || startsWith(github.head_ref, 'release/'))
  with:
    runner: '["self-hosted", "linux", "your-runner-label"]'
    changed_services: ${{ needs.github-restrictions.outputs.changed_services }}
    base_container_image: ${{ vars.BASE_CONTAINER_IMAGE }}
    # sonar_nodejs_image is no longer needed (still accepted, ignored)
    # fail-on-critical: 'false'  # override only if you need to bypass CRITICAL blocking for this repo
    # fail-on-secrets: 'false'   # override only if you need to bypass secret detection blocking for this repo
  secrets:
    SONAR_TOKEN: ${{ secrets.SONAR_TOKEN }}
    SONAR_HOST_URL: ${{ secrets.SONAR_HOST_URL }}
    TCR_USERNAME: ${{ secrets.TCR_USERNAME }}
    TCR_PASSWORD: ${{ secrets.TCR_PASSWORD }}
```

**Thin caller (recommended for new repos):** pass only the runner and the changed services and inherit the secrets. The base image comes from the organisation variable `BASE_CONTAINER_IMAGE`; new tools added centrally need no change in the caller.
```yaml
code-quality-security:
  uses: taazaainc/TZ-DevOps-Global/.github/workflows/code-quality-security.yml@master
  needs: [github-restrictions]
  if: github.event_name == 'pull_request' && (startsWith(github.head_ref, 'feature/') || startsWith(github.head_ref, 'release/'))
  with:
    runner: '["self-hosted", "linux", "your-runner-label"]'
    changed_services: ${{ needs.github-restrictions.outputs.changed_services }}
  secrets: inherit
```
Callers with explicit inputs and an explicit secrets list keep working unchanged. `secrets: inherit` gives the called workflow every secret visible to the caller; see the security note in the design notes.

**Enabling / Disabling Trivy & GitLeaks blocking:**

The org-wide default for both is **blocking (`true`)**. There are two ways to change this:

**Option A — Disable org-wide (affects ALL repos):**

Edit `code-quality-security.yml` in this repo. Find these two lines and change `'true'` → `'false'`:

```yaml
# Line ~278 — Trivy
fail-on-critical: ${{ inputs.fail-on-critical || 'true' }}

# Line ~289 — GitLeaks
fail-on-secrets: ${{ inputs.fail-on-secrets || 'true' }}
```

Effect: All repos stop being blocked by Trivy CRITICALs / GitLeaks secrets. Scans still run and are reported in the job log and summary, but the pipeline does not fail.

**Option B — Bypass for ONE specific repo only:**

In that repo's caller workflow, pass the override explicitly under `with:`:

```yaml
code-quality-security:
  uses: taazaainc/TZ-DevOps-Global/.github/workflows/code-quality-security.yml@master
  with:
    ...
    fail-on-critical: 'false'   # ← bypasses Trivy blocking for this repo only
    fail-on-secrets: 'false'    # ← bypasses GitLeaks blocking for this repo only
```

Effect: Only this repo is bypassed. All other repos still enforce blocking.

**Reports for the security dashboard (pull requests):**

On pull requests every scan job also hands its scan results to the central security dashboard. Nothing changes in the calling repos, and the scans and their pass/fail result stay exactly the same.

- The Gitleaks and Trivy steps keep a copy of each report **that ran correctly** (a report that is missing means "not scanned", never "nothing found"): `trivy-image.json`, `trivy-dependencies.json`, `trivy-config.json`, `gitleaks.json`.
- The step `Security dashboard reports` (`dd-report` action) cleans them and uploads them as the run artifact `dd-reports-<job>-<attempt>`, kept 2 days:
  - image report: the per-job scan tag becomes `ci` everywhere; image id, digests, tags, layer ids and image config are removed (a report that still holds the job tag is not published);
  - vulnerability reports keep MEDIUM and above, the same floor as the cluster scans;
  - dependency and configuration reports: file paths are made relative to the repository root;
  - Gitleaks: already redacted; commit, author, e-mail, date, message, link and fingerprint are removed (a report with an unredacted match is not published).
- `manifest.json` in the artifact (schema 1) says which repository, pull request (number, target branch, commits), service (from `variables.json`), image and tool versions the reports belong to, with a checksum and finding count per report.
- A collector next to the dashboard fetches the artifacts through the GitHub API and imports them. **No dashboard address, key or token is needed in GitHub.**
- The step runs with `continue-on-error`: it can never fail or block a pull request. It takes a few seconds.
- **Switch it off** without a code change: set the organisation (or repository) variable `DD_REPORTS` to `off`.

---

## Composite Actions

Reference actions using `taazaainc/TZ-DevOps-Global/.github/actions/<action-name>@master`

### github-restrictions

Centralized PR gate. Enforces branch naming convention, forbidden file detection, and optional PR size limits. Add new checks here — all repos that call this action inherit them automatically.

**Checks (in order):**

1. **Branch naming** — validates `head_ref` against allowed prefixes
2. **Forbidden files** — blocks PRs containing build artifacts, secrets, IDE folders, OS junk, or compiled files (see list below)
3. **PR size** — optionally enforces max files changed and max lines changed

**Forbidden file patterns detected:**

| Category | Patterns |
|----------|----------|
| Build artifacts | `bin/`, `obj/`, `dist/`, `build/`, `target/`, `out/` |
| Dependencies | `node_modules/`, `vendor/` |
| Temp / cache | `tmp/`, `temp/`, `cache/`, `logs/`, `__pycache__/` |
| IDE folders | `.idea/`, `.vscode/` |
| OS files | `.DS_Store`, `Thumbs.db` |
| Secrets | `.env`, `.env.*`, `*.pem`, `*.key` |
| Compiled files | `*.class`, `*.pyc`, `*.log` |

**Inputs:**

| Input | Default | Description |
|-------|---------|-------------|
| `allowed-prefixes` | `feature,bugfix,hotfix,release` | Comma-separated allowed branch prefixes |
| `skip-prefixes` | `deploy` | Branches bypassing all validation (e.g. deploy/*→deploy/*) |
| `max-files` | `0` (disabled) | Max changed files in a PR (0 = no limit) |
| `max-lines` | `0` (disabled) | Max lines added in a PR (0 = no limit) |
| `size-exempt-label` | `size-exempt` | PR label that bypasses size checks |

**Example:**
```yaml
github-restrictions:
  name: GitHub Restrictions
  runs-on: [self-hosted, linux, your-runner-label]
  steps:
    - uses: taazaainc/TZ-DevOps-Global/.github/actions/github-restrictions@master
```

---

### trivy-scan

Scans a pre-built **local** Docker image **and the repo dependency files** with Trivy, and reports both as **one merged list**. Fails closed. Settings, version and ignore list are central; nothing is read from the scanned repo.

- Vulnerability database is downloaded in the job; the job fails if the download fails or the DB is older than `max-db-age-hours`.
- **Why both:** the image scan sees what is in the final image (OS packages, and app packages that keep their metadata: .NET `*.deps.json`, Java jars, Python `site-packages`, Go binaries, `node_modules`). The dependency-file scan (`fs-scan`) sees what the build stages download, **dev dependencies included** (`package-lock.json`, `yarn.lock`, `pnpm-lock.yaml`, NuGet `packages.lock.json`, `pom.xml`, `gradle.lockfile`, Python lock files, `go.mod`). This matters most for SPA frontends (React/Vite/Angular served by nginx): their final image only has bundled JS, which Trivy cannot read, so their npm packages were not scanned before.
- **No duplicates:** a finding in both scans (same CVE + package + installed version) is listed once with *Found in: both*. The card shows one Trivy row and one "What to fix" table with a *Found in* column (`image`, `dependency file (<file>)`, `both`).
- **What blocks:** fixable CRITICAL and HIGH findings (`gate-severity`) in the image, and in the dependency files when `fs-scan: block` (the reusable workflow passes `block`), or when Trivy or its database fail. Unfixed findings are counted but do not block. Secrets in the image are off by default (`image-secrets`).
- If the Docker build failed (`image-built: false`), only the dependency files are scanned; the failed build already makes the job red.
- Also reports Dockerfile / Helm / Kubernetes configuration issues (`misconfig`).
- A repo without a dependency file Trivy can read (for example .NET without `packages.lock.json`, Gradle without locking, unpinned `requirements.txt`) is covered by the image scan only.
- Ignore list: `policy/trivy/<owner>__<repo>.trivyignore.yaml` (entries need an expiry date).
- Use an image tag that is unique per job (the reusable workflow uses `scan-<run id>-<attempt>-<job index>`).

**Inputs:**

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `image-name` | Yes | — | Full local image name with tag |
| `service-name` | Yes | — | Used in messages |
| `fail-on-critical` | No | `true` | `true` blocks, `false` only warns (name kept for compatibility) |
| `gate-severity` | No | `CRITICAL,HIGH` | Severities that block (fixable findings only) |
| `image-secrets` | No | `off` | `off` / `report` / `block` (Gitleaks is the secret scanner) |
| `fs-scan` | No | `report` | `off` / `report` / `block`: repo dependency files, dev dependencies included, merged with the image findings. The reusable workflow passes `block` |
| `image-built` | No | `true` | `false` when the Docker build failed: only the dependency files are scanned |
| `misconfig` | No | `report` | `off` / `report` |
| `scan-path` | No | `.` | Folder in the workspace for the repo scans |
| `max-db-age-hours` | No | `48` | Fail if the database is older |
| `severity`, `trivy-image`, `registry`, `registry-username`, `registry-password` | No | — | **Deprecated, ignored** |

**Example:**
```yaml
- name: Trivy Security Scan
  uses: taazaainc/TZ-DevOps-Global/.github/actions/trivy-scan@master
  with:
    image-name: "${{ matrix.service.image_name }}:${{ env.SCAN_IMAGE_TAG }}"
    service-name: ${{ matrix.service.name }}
    scan-path: ${{ matrix.service.context_path || '.' }}
```

---

### gitleaks-scan

Scans the commits of a pull request for secrets. Fails closed. Version, config and ignore list are central; a repo-local `.gitleaks.toml`, `.gitleaksignore` or inline `gitleaks:allow` is not accepted.

- First scan of a PR (opened, reopened, or after a force-push): the whole PR (`base..head`).
- Later pushes: only the commits of that push, so a secret that was found, fixed and pushed again does not block twice.
- Every run also scans the files the PR changes (net change), so nothing unscanned can be merged.
- When a secret is found: **rotate it first**; removing it from the file does not undo the exposure.
- Ignore list: `policy/gitleaks/<owner>__<repo>/.gitleaksignore` (add only after the secret is rotated).

**Inputs:**

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `service-name` | Yes | — | Used in messages |
| `fail-on-secrets` | No | `true` | `true` blocks, `false` only warns |
| `gitleaks-version`, `config-file` | No | — | **Deprecated, ignored** (version and config are central) |

**Example:**
```yaml
- name: GitLeaks Secret Scanning
  uses: taazaainc/TZ-DevOps-Global/.github/actions/gitleaks-scan@master
  with:
    service-name: ${{ matrix.service.name }}
```

---

### sonar-quality-gate

Checks the SonarQube quality gate **of the analysis this run just submitted**. It replaces "sleep 30 seconds, then read the project status", which could return the status of an older analysis while Sonar was still processing the new report.

How it works (same flow as SonarSource's own quality-gate action):
1. Reads the `report-task.txt` the scanner wrote in this run (must be newer than the job's Sonar start marker, and match the project key).
2. Polls the background task (`api/ce/task`) until it is `SUCCESS`, `FAILED` or `CANCELED` (default limit 600 s).
3. Takes the `analysisId` of that task and reads the gate of exactly that analysis (`api/qualitygates/project_status?analysisId=`).
4. `OK` passes, `WARN` passes with a warning, `ERROR` fails and lists the failed conditions; anything else (no gate on the project, unknown, timeout, missing report, server unreachable) **fails**.

Needs `SONAR_TOKEN` and `SONAR_HOST_URL` in the job environment.

| Input | Required | Default | Description |
|-------|----------|---------|-------------|
| `project-key` | Yes | — | Sonar project key of the service |
| `service-name` | No | — | Used in messages |
| `timeout-seconds` | No | `600` | Maximum wait for Sonar to process the report |
| `fail-on-gate` | No | `true` | `false` only warns |

---

### dd-report

Used by `code-quality-security` on pull requests (see **Reports for the security dashboard** above). Cleans the reports kept by the Gitleaks and Trivy steps of the job, writes `manifest.json` and uploads them with `actions/upload-artifact`. Does nothing when the workflow did not set `DD_REPORT_DIR`. Never fails the job.

---

### scan-card

Publishes one short result card per service on the run's summary page, for developers: one status line per check (🟢 passed, 🔴 failed or critical/high, 🟡 warning), then only what to fix (worst findings first, and where they come from). No tool versions or policy text; those stay in the job log. Use `mode: init` at the start of the job and `mode: publish` at the end with `if: always()`. The scan actions fill the card themselves.

---

## Variables & Secrets Strategy

| Value | Where to store | Why |
|-------|---------------|-----|
| `TRIVY_IMAGE` | Org-level variable (`vars.TRIVY_IMAGE`) | All repos get private mirror automatically; repo-level overrides if needed |
| `DOTNET_CONTAINER_IMAGE` | Repo-level variable | Project-specific .NET + sonar-scanner image |
| `SONAR_NODEJS_IMAGE` | Repo-level variable | Project-specific Node.js scanner image |
| `SONAR_TOKEN` | Repo or org secret | SonarQube auth token |
| `SONAR_HOST_URL` | Repo or org secret | SonarQube server URL |
| `TCR_USERNAME` / `TCR_PASSWORD` | Repo or org secret | Container registry credentials |
| `DD_REPORTS` | Org-level variable, optional | `off` stops the reports for the security dashboard (default: on for pull requests) |

**Variable precedence:** Repo-level → Org-level → Workflow default. Moving a variable from repo to org level requires no pipeline code changes.

---

## Versioning

All pipelines reference `@master`. When making a breaking change:
1. Tag master (e.g. `v2`) after the change
2. Update consuming repos to reference `@v2`

Non-breaking changes: push to master — all repos pick it up automatically.

---

## Runner Requirements

| Component | Requirements |
|-----------|-------------|
| `check-for-changes` | `git`, `jq` |
| `code-quality-security` | Docker socket (`/var/run/docker.sock`), `jq`, `curl`; runs inside container (`dotnet_container_image`) |
| `github-restrictions` | None — runs on any runner |
| `trivy-scan` | Docker socket, image must be pre-built before calling |
| `gitleaks-scan` | `wget`, `tar`, `jq` — downloads gitleaks binary automatically |
