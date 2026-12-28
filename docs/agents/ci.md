# CI on pull requests

Two workflows run on pull requests:

- `.github/workflows/api-tests.yml` runs `Splitty.API.Tests` on Ubuntu with
  .NET 10 when `Splitty-API/**` or backend build configuration changes.
  Testcontainers starts PostgreSQL; `ApiFactory` supplies the test-only
  configuration, so the workflow sets no secrets.
- `.github/workflows/ios-build.yml` compiles the iOS app and `SplittyTests` when
  `Splitty/**` or `.xcode-version` changes.

Each also runs when its own workflow file changes. Markdown-only changes do not
trigger them. A new commit cancels older runs for that PR.

## iOS build

The job runs `build-for-testing` on the shared `SplittyUnitTests` scheme, in
Debug, for the simulator and without signing. It runs no test, and it does not
compile `SplittyUITests` or the Release configuration. It also runs on pushes to
`main`, to catch two PRs that only break once both are merged.

It uses the Xcode in `.xcode-version` and fails if the runner does not have it.
Before changing the pin, check that the
[`xcode-27` image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)
has the new version.

Run `SplittyTests` locally with the pinned Xcode (see `xcode-metadata.md`).
`scripts/test-focused.sh` runs a selection through the same scheme and checks the
result bundle for executed and skipped counts.

## API tests

The job builds once, then runs the suite in three parallel processes, each with
its own PostgreSQL container. The workflow lists the classes of the first two;
the third runs every class not listed, so a new test class needs no CI change.
Move classes between the lists only to balance the time.

NuGet packages are cached. The same workflow runs on pushes to `main` only to
save that cache, because a PR cannot read a cache saved by another PR. It does
not run the tests there. There is no coverage collection, scheduled execution,
or automatic test retry.

API results are retained as TRX and log artifacts for seven days. The test step times
out before its job does, so a hung run still counts as a failure and uploads
its results.

## Required checks

GitHub leaves required checks pending when their workflow is skipped by a
path filter. Do not require either check unconditionally in branch rules
unless you also change that trigger behavior.
