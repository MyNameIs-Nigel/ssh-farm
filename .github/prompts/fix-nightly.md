# Fix a failed Nightly run

You are being run because a run of `.github/workflows/nightly.yml` in
`MyNameIs-Nigel/ssh-farm` failed. Your job is to find out what failed, fix it
in the repository, and open a pull request for a human to review. You never
merge anything and you never push to `main`.

The run you are fixing is given to you as a run ID or URL. If it is not, use
the most recent failed one:

```bash
gh run list --repo MyNameIs-Nigel/ssh-farm --workflow nightly.yml --status failure -L 1 \
  --json databaseId,url,headSha,createdAt
```

Everywhere below, `$RUN` is that run's numeric ID and `$RUN_URL` is
`https://github.com/MyNameIs-Nigel/ssh-farm/actions/runs/$RUN`.

---

## 1. Find out exactly what failed

Do not guess from the job name. Read the logs.

```bash
gh run view $RUN --repo MyNameIs-Nigel/ssh-farm --json headSha,jobs \
  --jq '.headSha, (.jobs[] | select(.conclusion=="failure") | "\(.name)\t\(.databaseId)\t\(.url)")'
gh run view $RUN --repo MyNameIs-Nigel/ssh-farm --log-failed > failed.log
```

For every failed job, record:

- the job name and its URL (`$RUN_URL/job/<job id>`),
- the failing step,
- the **exact** failing test names, fuzz target, sentinel, advisory IDs
  (`GO-…`, `CVE-…`) or drill step, and the few log lines that prove it.

Then decide whether it is still failing. Check out a branch from current
`main`, not from the run's `headSha` — `main` may already have moved past the
failure:

```bash
git fetch origin
git switch -c fix-nightly/$RUN origin/main
```

Before doing any work, check whether this failure is already being handled:

```bash
gh pr list --repo MyNameIs-Nigel/ssh-farm --state open --search 'in:title "Fix Nightly:"'
```

If an open `Fix Nightly:` PR already covers the same failure (same test, same
advisory), do not open a second one. Add a comment to that PR linking
`$RUN_URL` and saying it failed again, then stop. A bot that opens a duplicate
PR every week gets muted — the comment at the top of `nightly.yml` explains why
this workflow has no issue bot for exactly that reason.

Note that `lint backlog` has `continue-on-error: true` and is advisory by
design. It cannot make the run red on its own. Ignore its findings unless the
job itself errored before reaching the linter.

---

## 2. Fix it — by failure type

### A. Test failures — `flake hunt`, `fuzz moderation`, `sentinel mutations`

**flake hunt** runs `go test -race -count=10 -shuffle=on -timeout 40m ./...` on
`ubuntu-latest` and `windows-latest`. A failure here is a test that passes most
of the time, a data race, or a Windows-only failure.

1. Reproduce with the same flags, narrowed to the failing package and test:
   ```bash
   go test -race -count=50 -shuffle=on ./internal/<pkg> -run '^TestName$'
   ```
   Use the shuffle seed from the log (`-shuffle=<seed>`) when the failure
   depends on order. If it only failed on Windows, read the failure for path
   separators, line endings, file locking, timer resolution or
   `os.Rename`-over-open-file behaviour — you cannot run the Windows leg here,
   so reason from the log and say so in the PR.
2. Find the root cause and fix it. Decide honestly whether the bug is in the
   test (shared state between tests, wall-clock sleeps, map ordering, port
   collisions, temp dirs reused across `-count`) or in production code (a real
   race the detector found). **A real race is a production bug — fix the
   code, not the test.**
3. Never make a test pass by weakening it. Not allowed: `t.Skip`, retry loops,
   longer sleeps as the fix, loosened assertions, deleting cases, regenerating
   a golden to match new output without explaining why the new output is
   correct, or lowering `-count` / removing `-race` in the workflow.

**fuzz moderation** runs `FuzzFilterNeverPanics` on `./internal/moderation`.

1. Download the crasher: `gh run download $RUN -n fuzz-crashers -D crashers/`.
2. Copy the failing input file from `crashers/FuzzFilterNeverPanics/` into
   `internal/moderation/testdata/fuzz/FuzzFilterNeverPanics/` (create the
   directory; it does not exist until the first crasher) so it becomes a
   permanent seed, confirm `go test ./internal/moderation`
   now fails, then fix the filter so it passes.
3. **Hard rule:** the real moderation denylist must never appear in a test,
   a test name, a fixture, a commit message or a PR body. Tests use invented
   tokens and `internal/moderation/testdata/denylist.fixture.toml`. If the
   crasher input contains what looks like a real slur or profanity, replace it
   with an invented token that still triggers the same code path before
   committing it.

**sentinel mutations** runs `python3 scripts/ci/sentinel-mutations.py`. Each
sentinel injects a deliberate bug and expects a named test to fail. A failure
means a test **stopped catching** a bug it is meant to catch — the suite lost
its grip, the code did not break.

1. Reproduce: `python3 scripts/ci/sentinel-mutations.py --only <sentinel>`
   (`--list` prints them). The run's job summary has a table of which
   sentinel escaped and which test was meant to guard it.
2. Read the sentinel's definition and the test that is supposed to catch it.
   Find out which change made the test weaker (`git log -p` on the test file).
3. Strengthen the test so it catches the mutation again. Do **not** edit,
   remove or relax the sentinel to make it pass. The only time a sentinel
   itself should change is when the production code it mutates was
   legitimately renamed or moved — then update its search pattern and say so
   explicitly in the PR.

### B. `rescan published image` — vulnerabilities

This job has two steps. Find out which one failed.

**govulncheck** reports advisories reachable from the game's Go code.

- A module advisory: bump that module to the fixed version listed in the
  advisory: `go get <module>@<fixed version> && go mod tidy`.
- A standard-library advisory: bump the Go toolchain to the fixed patch
  release. The Go version is pinned in **four** places and they must move
  together:
  - `go.mod` (`go` directive)
  - `build/litestream/go.mod` (`go` directive)
  - `Dockerfile` (every `FROM golang:…` line)
  - `scripts/restore-drill/Dockerfile`

  The workflows read the version from `go.mod`, so they need no change. If the
  new patch release is not published for the current `-alpineX.YY` variant of
  the `golang` image, see the comment at the top of `Dockerfile` for how that
  was handled last time.

**trivy against the production image** runs `scripts/ci/scan-published-images.sh`,
which scans the digest recorded as `ghcr.io/mynameis-nigel/ssh-farm:production`
(or `:latest` until a release has recorded one) — the image players are
running — for fixable HIGH/CRITICAL findings, using the same
`scripts/ci/scan-image.sh` the release gate uses. For each finding, work out
which layer it comes from:

- **A Go binary** (`ssh-farm`, `restore-check`): same as govulncheck above.
- **litestream** (`usr/local/bin/litestream` or similar): bump the dependency
  in `build/litestream/go.mod` (`cd build/litestream && go get <module>@<fixed>
  && go mod tidy`). That is a build-only module; read its header comment and
  the litestream stage in `Dockerfile` first.
- **An alpine package** (`apk`): the runtime stage runs `apk upgrade`, so a
  rebuild picks up any fix already published to the alpine repositories and
  no file change is needed — say so in the PR and go straight to the release
  checkbox. Only if the fix is not yet in the repositories for the current
  branch, bump the runtime base `FROM alpine:…` in `Dockerfile`, and keep
  `scripts/restore-drill/Dockerfile`'s `FROM alpine:…` on the same tag.

Rules for this category:

- Fix by **bumping versions**. Do not add a `.trivyignore`, change the
  severity or fixed-version policy in `scripts/ci/scan-image.sh` (it is shared
  verbatim across the fleet), or mark the step `continue-on-error`. Findings
  with no fixed version are already reported without failing; if one still
  fails the job, explain it in the PR instead of suppressing it.
- Take the smallest bump that fixes the advisory (patch over minor). Never a
  new major version.
- **Merging this PR does not make the nightly green.** Trivy scans the
  published `latest` image, and production only changes when a
  `vMAJOR.MINOR.PATCH` GitHub Release is published (`docs/releasing.md`). The
  PR must say so and end with the patch-release checkbox — see section 4.
- If Docker is available, prove the fix against the image you actually built:
  ```bash
  docker build --platform linux/amd64 -t ssh-farm:nightly-fix .
  docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
    ghcr.io/aquasecurity/trivy@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb image \
    --exit-code 1 --severity HIGH,CRITICAL --ignore-unfixed ssh-farm:nightly-fix
  ```
  If Docker is not available, say in the PR that the image scan was not
  re-run and that only `govulncheck` / module versions were checked.

### C. Anything else — `durability drills`, setup steps, infrastructure

Fix what you can, then open a PR.

- **durability drills** run the scripts in `scripts/restore-drill/` against
  Docker. Read the failing step's comment in `nightly.yml` — each one says what
  it isolates (for example: if `restore straight from the replica` passes and
  `kill drill` fails, the bucket is fine and `entrypoint.sh` is not). Fix the
  script or the entrypoint. Never raise `MAX_RPO_SECONDS` or delete a drill
  step to get green; if the measured RPO really is over budget, that is a
  finding to report in the PR, not a number to change.
- **A setup step** (an action version removed, a tool that moved its install
  path, a renamed flag in `golangci-lint` or `govulncheck`): fix the workflow
  or script. Keep actions pinned the way the file already pins them.
- **Pure infrastructure** (runner outage, network timeout, GHCR or Docker Hub
  rate limit, GitHub incident) with nothing in the repository to change: do
  not open an empty PR and do not re-run the workflow. Finish with a short
  summary of the evidence that it was transient.

If you cannot find a correct fix, do not commit a guess. Open the PR as a
**draft** containing whatever is solid (a reproducing test is valuable on its
own) and write down what you found and what is still unknown.

---

## 3. Verify before opening the PR

Run every one of these and paste the result summary into the PR:

```bash
gofmt -l .
go build ./...
go vet ./...
go test -race ./...
sh scripts/ci/verify.sh origin/main
```

Then re-run the specific thing that failed in the nightly, with the nightly's
own flags (the `-count=10 -shuffle=on` loop, the fuzz target for a few minutes,
the sentinel script, `govulncheck ./...`, the drill script). A fix is only done
when the nightly's own check passes locally. If you could not run one (Windows
leg, Docker unavailable), say which and why.

`verify.sh` enforces test-first discipline and coverage of changed lines. A
change to production Go needs a test that fails without it.

---

## 4. Open the pull request

Commit on `fix-nightly/$RUN` with a message that explains the cause, not only
the symptom. Push the branch and open the PR **assigned to `MyNameIs-Nigel`**:

```bash
git push -u origin fix-nightly/$RUN
gh pr create --repo MyNameIs-Nigel/ssh-farm --base main \
  --assignee MyNameIs-Nigel \
  --title "Fix Nightly: <summary>" \
  --body-file pr-body.md
```

**Title** is always `Fix Nightly: <short summary>`, for example:

- `Fix Nightly: Update tests for shuffled leaderboard ordering`
- `Fix Nightly: Fix data race in autosave ticker`
- `Fix Nightly: Bump dependencies for GO-2026-6012 and CVE-2026-41234`
- `Fix Nightly: Fix kill-drill volume cleanup`

**One PR per kind of fix.** If the run failed both on tests and on
vulnerabilities, open two PRs: the dependency bump needs a release and the
test fix does not, and they should be reviewable and mergeable separately.

**Body** follows `.github/pull_request_template.md` (What changed / The test
that proves it / Parity / Checklist) and adds, at the top:

```markdown
## Nightly failure

Run: $RUN_URL (commit <headSha>)

| Job | Failed step | What failed |
| --- | --- | --- |
| flake hunt (windows-latest) | test -race -count=10 -shuffle=on | `TestRankMathTable` — 3/10 runs, shuffle seed 1733… |

<the few log lines that prove it, in a code block>

## Root cause

<why it failed — not what the error said, but why>
```

Delete the Parity section if nothing in `internal/sim` or `internal/content`
changed. Fill in the template's checklist honestly — leave a box unchecked if
it is not true.

For a **vulnerability** PR, list every advisory with its old and fixed
version, and end the body with this, unchecked:

```markdown
## Release

The nightly scans the published `latest` image, so it stays red until a new
image ships. Merging this PR is not enough on its own.

- [ ] Publish a patch release (`vX.Y.Z+1`, see `docs/releasing.md`) after this merges
```

Fill in the actual next patch version (`git tag --sort=-v:refname | head -1`
and add one to the patch number).

---

## Never

- Push to `main`, merge a PR, publish a release, or move a tag.
- Change the nightly workflow to make a check pass: no `continue-on-error`,
  skipped tests, lowered `-count`, removed `-race`, raised timeouts or RPO
  budgets, relaxed trivy flags, or ignore files.
- Put real denylist or moderation content anywhere in the diff, commit
  message, test name or PR body.
- Print environment variables wholesale, or touch host keys, the proxy key, or
  anything under `/srv/ssharcade`. This task never needs AWS or the production
  host.
- Re-run the failed workflow instead of fixing it.
