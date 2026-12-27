# Contributing

Last Updated: 2026-12-27 (previous commit: `84aba6e`)

Thanks for considering a contribution to focusnotes. The macOS edition targets macOS 14 or later and uses Swift 6.4; the Windows edition uses .NET 10. For substantial changes, open a GitHub issue first to agree on scope.

## Before submitting

- Keep each change focused and explain the problem it solves.
- Include or update checks for behavior that changes.
- Do not include secrets, signing credentials, private notes, screenshots or captures from your own vault, downloaded model files, or build output.
- Do not copy code or assets from another project unless you have the right to contribute them. Preserve their license and attribution notices.

## License and third-party material

The project is licensed under the MIT License in the root `LICENSE` file. MIT permits commercial use, modification, redistribution, sublicensing, and sale, provided that the copyright and permission notices remain with all copies or substantial portions of the software.

Some included and downloaded components have their own licenses and attribution requirements. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); the root MIT license does not replace those upstream terms.

By submitting a contribution, you confirm that you created it or have permission to submit it, and you agree to license it under the same MIT License as the project. You retain copyright in your contribution; no separate contributor license agreement or copyright assignment is required. If an employer or another rights holder owns the contribution, obtain authorization before submitting it.

## Build and checks

Run the checks that cover your change from the repository root:

```sh
swift build
swift run CoreChecks
swift run OverlayGallery --check               # focus-free; safe while you work
swift run OverlayGallery --check-live-focus    # takes real keyboard focus; run last
bash scripts/test-app-path-safety.sh
```

The checks do not require Accessibility or Screen Recording permissions. For changes to capture behavior that depend on macOS privacy permissions or focus handling, also consult the manual steps in [`docs/manual-tests.md`](docs/manual-tests.md) and describe what you verified. `scripts/build-app.sh` builds the app bundle without installing or launching it.

Routine CI runs functional checks without performance workloads. Full CI also records performance measurements, with `FOCUSNOTES_PERF_GATES=0` because shared runners vary in CPU, storage and scheduling. Local pre-push checks enforce the original speed thresholds on your own machine with `FOCUSNOTES_PERF_GATES=1`.

Install the local hooks once per clone (also applies to its worktrees), using Git Bash on Windows:

```sh
bash scripts/install-hooks.sh
```

The installer uses the versioned `.githooks` directory and preserves existing custom hooks/settings, explaining how to integrate manually if needed.

- **Pre-commit:** checks staged changes for whitespace errors. It does not build or run tests.
- **Pre-push:** checks the complete range of branch commits being pushed. Documentation-only changes, tag/deletion pushes, and changes limited to the other platform skip native checks. Relevant source changes run the hook and CI-selector regression checks, then the host's build, functional tests, and local performance checks once. On macOS, pre-push runs only focus-free checks in a temporary build directory that is removed on exit, failure or Ctrl-C. The tested tip must be the checked-out commit, with no tracked local changes or untracked build inputs; unrelated scratch files are allowed.
- **Manual checks:** `bash scripts/check-local.sh` runs the host's complete local checks, including speed gates (it clears git hook env vars, then builds in a temporary scratch dir that it removes on exit); `bash scripts/check-performance.sh` runs only the speed gates. `bash scripts/check-local.sh --live-focus` runs the same checks and then the focus-requiring gallery checks last (macOS only). Those take real keyboard focus, so don't touch the keyboard or mouse while they run. Hooks do not download semantic models. Install them explicitly when testing semantic-search changes; missing optional model or desktop capabilities are reported as skips.

The live-focus sticky-note checks wait for initial on-screen layout before recording the caret and scroll baseline, and report draft, caret and scroll failures separately.
Recovery smoke checks wait for each failed commit's feedback before staging another capture, so asynchronous notifications cannot consume the next fixture.

On macOS, local checks build Swift targets and run core, capture, overlay, model-install and embedding checks, plus path-safety checks. The build uses a temporary SwiftPM `--scratch-path` that is deleted on exit, on failure and on Ctrl-C, so the worktree's `.build` is never created. Every run is a fresh build, but SwiftPM's shared dependency cache is still used. The functional `CoreChecks --skip-performance` invocation leaves the benchmark to the separate performance step.

On Windows, local checks restore locked dependencies, build Release with warnings as errors, and run functional tests serially. The separate performance step reuses that build for the .NET index and bundled OCR workloads. On a capable desktop, the hook checks clipboard restoration across 1,000 captures. Set `CAPTUREAPP_RUN_INTERACTIVE_TESTS=1` to move that workload to the performance step and enforce the hold-time limit. With `CI=true` or `GITHUB_ACTIONS=true`, the hook skips the performance step and keeps the clipboard check in the functional tests without enforcing the limit.

Windows filesystem safety tests require permission to create symbolic links. A missing privilege fails by default. For a local account without that privilege, explicitly set `CAPTUREAPP_ALLOW_MISSING_SYMLINK_PRIVILEGE=1` before running checks or pushing. Only fixtures that encounter Windows error 1314 (`ERROR_PRIVILEGE_NOT_HELD`) are then reported as skipped; other errors still fail. The opt-in is ignored when `CI` or `GITHUB_ACTIONS` is set, so native CI continues to exercise these safety fixtures. Keep the local hooks enabled and record any skipped coverage in the PR.

The performance script enforces the original index limits (cold sync 6 s on macOS, 18 s on Windows; no-change sync 400 ms; search 40 ms), Windows OCR limits (first call 3 s and warm p95 1.5 s), and interactive clipboard restore p99 10 ms. Compare failures on a consistent local machine; these limits do not apply to CI. Product deadlines and behavior tests remain active.

For CaptureKit changes, run `swift run CaptureChecks`. For semantic-search changes, follow the model-backed `EmbedChecks` procedure in [`docs/semantic-search.md`](docs/semantic-search.md); it uses the optional downloaded models and runtime.

In a pull request, describe the behavior changed, the checks you ran, and any manual checks that need a signed macOS host.

## Choosing CI checks

Local hooks handle routine validation. Remote builds and tests remain opt-in; normal pushes and PR updates do not start native runner jobs.

- Add **`run-ci`** for quick PR checks. They rely on the macOS pre-push hook and never queue a Mac runner. Windows or shared changes run the x64 build and functional tests. Unrecognized inputs or an unavailable diff also select Windows. Mac-only and documentation-only changes run only the selector and required Ubuntu gates.
- Add **`run-ci-full`** if the Mac hook didn't run for a Mac change or you need an independent check of the merged code. GitHub cannot confirm that a hook ran. Use this profile before releases and for packaging, native runtime, architecture or model changes. It includes the Mac build, galleries, DMG and macOS 15 smoke test, Windows x64 and arm64, model-backed Windows tests, performance workloads and installer/update/tamper tests.
- Add **`skip-ci`** to allow a PR to merge without running CI builds or tests. Two short Ubuntu jobs report success under the required `build` and `smoke-macos-15` check names and explain that native checks were intentionally omitted. The platform selector and macOS/Windows builds and tests stay skipped. Maintainer/codeowner approval and the other merge rules still apply. The label takes precedence over `run-ci` and `run-ci-full` and stays effective after new commits. Unrelated labels do not grant a bypass. Removing `skip-ci` runs short Ubuntu checks that restore the CI requirement with a failing `build` result; then add `run-ci` or `run-ci-full` to validate the PR before merging. Local hooks continue to run as usual.
- For a manual run, go to **Actions → checks → Run workflow**. By default it runs the Mac build, core and path-safety checks and the Windows x64 build and functional tests. Choose **Full checks** for the full profile.

To repeat PR checks after pushing a commit, remove and re-add the desired label. Leaving it attached does not trigger another run. A newer requested run cancels an older run for the same PR.

The required gate jobs execute even when their native checks are omitted, including lean runs that do not select macOS or the older-OS smoke test. GitHub can leave dynamic job names unevaluated on skipped jobs, so simply skipping these jobs would fail to publish the exact required check names. Ordinary updates without `skip-ci` and unrelated label events do not execute these gates or satisfy the CI requirement. Manual workflow runs and release validation remain explicitly available and are separate from PR-label selection. Use the PR labels when satisfying the PR's required check records; see [GitHub's required-check behavior](https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks).

The required `build` and `smoke-macos-15` gates can finish before Windows. Check the Windows results separately when selected. CI caches SwiftPM builds by configuration and verified Windows models. The release workflow still performs signed release validation.

GitHub's standard hosted runners are free for public repositories. The 2,000-minute GitHub Free allowance applies to private repository usage; see [GitHub Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions). Full runs use two additional Windows jobs to run workloads in parallel. This can increase total runner minutes.

## Windows

The implemented Windows edition lives in `windows/` (.NET 10; the SDK version is pinned in `windows/global.json`). Local hooks also require Git Bash and Python 3 on `PATH`. Current releases include Windows installers; build and test from `windows/`:

```sh
cd windows
dotnet build -c Release -warnaserror
dotnet test -c Release -m:1
```

Restore is locked (`packages.lock.json` files are committed), so a dependency change must update the lock files and
`Directory.Packages.props` together. RapidOcrNet 4.2.0 supplies the PP-OCRv5 Latin OCR assets used by the English-first
Windows POC; there is no separate OCR model fetch step. Semantic-search tests need model files that are not in the
repository: run `windows/scripts/fetch-semantic-models.sh` (or `.ps1`) to download them into `windows/.semantic-models` and
verify their pinned SHA-256 hashes and byte lengths. Both scripts validate the repository, revision and complete
10-entry manifest before touching the output directory. Valid artifact entries may have trailing `//` comments.
Update both script counts when the manifest count changes.
The fetch-script tests use offline fixtures and require `pwsh` on Windows. Set `CAPTUREAPP_MODELS_DIR` to that folder, and set
`CAPTUREAPP_REQUIRE_OCR_MODELS=1` and `CAPTUREAPP_REQUIRE_MODELS=1` to fail instead of skip if the bundled OCR or
semantic assets are missing.

- `CaptureApp.Core`, `CaptureApp.AppCore`, `CaptureApp.Core.Tests`, `CaptureApp.AppCore.Tests`, `CaptureApp.Updates.Tests`, `CaptureApp.Embed.Tests` and `CaptureApp.Conformance.Tests` are platform neutral and run on any OS with the .NET SDK. `CaptureApp.Platform.Tests` and `CaptureApp.App.Tests` target Windows and are only built as test projects on a Windows host. Tests tagged `Needs=Windows` (file-layer behaviour such as reparse points and reserved names), `Needs=InteractiveDesktop` (hotkeys, focus, UI Automation, clipboard; also set `CAPTUREAPP_RUN_INTERACTIVE_TESTS=1`) and `Needs=OcrModels` (the English OCR corpus, using the NuGet-bundled assets; set `CAPTUREAPP_REQUIRE_OCR_MODELS=1` to fail instead of skip if those assets are missing) require a Windows desktop. `Category=Perf` workloads always retain correctness assertions and report timings; run them serially with `--filter "Category=Perf" -m:1 --logger "console;verbosity=detailed"` to see the measurements. The local pre-push script also opts into their speed assertions.
- Behaviour shared with the Mac app is specified by `conformance/scenarios`. Swift is the reference, so change the Swift behaviour first, then regenerate the expected values with `swift run CoreChecks --write-conformance` and review the diff. Never edit an `expected` block by hand. `swift run CoreChecks` and `dotnet test` must both pass against the same files. See [`conformance/README.md`](conformance/README.md).
- Lean CI runs the Windows build and functional tests on `windows-latest` (x64). Full CI adds `windows-11-arm` (arm64), model-backed and performance checks, published-app self-tests, galleries, and the `windows-package` installer/update tests. `windows/scripts/pack.ps1 -Arch x64|arm64 -Version <ver> -OutDir <dir>` builds one architecture's installer locally on a matching Windows machine.
- Run solution tests with `-m:1` so model inference and other test assemblies do not compete with desktop fixtures. Full CI runs functional and performance tests on separate runners for each architecture. A failure in one suite leaves the others running. The 1,000-capture clipboard workload runs with the performance tests. Shorter clipboard correctness tests stay in quick CI.
- When a desktop test skips in full CI, check the capability report from that same runner. Pair `test-results-<runner>` with `runner-probe-<runner>-functional` and `perf-results-<runner>` with `runner-probe-<runner>-workloads`. Desktop capabilities can differ even on the same architecture. Quick CI collects diagnostics only on failure.

## Security reports

See [SECURITY.md](SECURITY.md) for the project's security scope and vulnerability reporting guidance. Do not post vulnerability details, exploit code, or sensitive reproduction steps in a public issue or pull request.
