package ci

import (
	"github.com/pyrlyn/ci/pipeline"
	shared "github.com/pyrlyn/ci/steps"
)

// Order: Linux, then macOS and Windows; a failed job stops the rest. The repository has no linter.
// A pull request starts CI once, when it is opened or marked ready for review; drafts and later
// pushes start nothing. Comment `/ci` or `run ci` on the pull request to run it for the last commit
// (ci-command.yml). `manual-result` copies the result of such a run to the commit.
workflows: ci: {
	name: "CI"
	on: {
		push: branches:      ["main"]
		pull_request: types: pipeline.#PullRequestTypes
		workflow_dispatch: null
	}
	permissions: contents: "read"

	// A pull request and the manual runs on its branch share a group, so a new run replaces the old one.
	concurrency: pipeline.#Concurrency & {#push: "ref"}

	// Linux is the gate: macOS and Windows start only after it is green, and then run in parallel.
	// Job names stay `build (<runner>)` so existing required checks keep matching.
	jobs: {
		workflows: pipeline.#Generated & {#stopRun: true}
		"build-linux": {
			name:      "build (ubuntu-latest)"
			if:        pipeline.#NotDraft
			"runs-on": "ubuntu-latest"
			steps: [{
				uses: shared.#Actions.checkout.ref
			}, {
				name: "Install tools (mise.toml)"
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.15"
			}, {

				// This oracle checks a Mach-O relocation; Linux runs the regular suite without it.
				name:              "Stock compiler cross-CGU oracle"
				if:                "runner.os == 'macOS' && runner.arch == 'ARM64'"
				"timeout-minutes": 2
				run: """
					python3 -B -m unittest discover -s tests/support/cross-cgu-control -p test_check.py
					python3 -B tests/support/cross-cgu-control/check.py \\
					  --rustc "$(rustup which --toolchain nightly-2026-11-24 rustc)"

					"""
			}, {

				// A clean checkout also checks that the local CI task builds before smoke testing.
				name: "Build, test and smoke-check"
				run:  "mise run ci"
			}, {

				// The existing build supplies the provider under test; don't rebuild it merely to measure the eight tiny fixtures.
				name: "Native provider fixture baseline"
				run: """
					report_dir="$RUNNER_TEMP/zrust-backend-audit"
					status=0
					mise run bench-backend-audit -- --out "$report_dir" || status=$?
					if [ -f "$report_dir/report.json" ]; then cat "$report_dir/report.json"; fi
					if [ "$status" -ne 0 ] && [ -d "$report_dir" ]; then
					  find "$report_dir" -name candidate-build.stderr -exec tail -80 {} \\;
					fi
					exit "$status"

					"""
			}, {

				// The runner of checked MIR is for Apple Silicon only (docs/MIR_RUN.md).
				name:              "MIR runner against the pinned rustc"
				if:                "runner.os == 'macOS' && runner.arch == 'ARM64'"
				"timeout-minutes": 10
				run:               "mise run test-mir"
			}, {

				// Linux only: the tests are the same everywhere, and hosted macOS machines are scarce.
				name:              "Tests of rustc's UI suite"
				if:                "runner.os == 'Linux'"
				"timeout-minutes": 15
				run:               #"mise run ui-subset -- --checkout "$RUNNER_TEMP/rust-ui" --out "$RUNNER_TEMP/ui-subset" --mode both --jobs 4 --min-free-gib 4"#
			}]
		}
		"build-macos": {
			name:      "build (macos-latest)"
			"runs-on": "macos-latest"
			needs:     ["workflows", "build-linux"]
			steps: [{
				uses: shared.#Actions.checkout.ref
			}, {
				name: "Install tools (mise.toml)"
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.15"
			}, {

				// This oracle checks a Mach-O relocation; Linux runs the regular suite without it.
				name:              "Stock compiler cross-CGU oracle"
				if:                "runner.os == 'macOS' && runner.arch == 'ARM64'"
				"timeout-minutes": 2
				run: """
					python3 -B -m unittest discover -s tests/support/cross-cgu-control -p test_check.py
					python3 -B tests/support/cross-cgu-control/check.py \\
					  --rustc "$(rustup which --toolchain nightly-2026-11-24 rustc)"

					"""
			}, {

				// A clean checkout also checks that the local CI task builds before smoke testing.
				name: "Build, test and smoke-check"
				run:  "mise run ci"
			}, {

				// The existing build supplies the provider under test; don't rebuild it merely to measure the eight tiny fixtures.
				name: "Native provider fixture baseline"
				run: """
					report_dir="$RUNNER_TEMP/zrust-backend-audit"
					status=0
					mise run bench-backend-audit -- --out "$report_dir" || status=$?
					if [ -f "$report_dir/report.json" ]; then cat "$report_dir/report.json"; fi
					if [ "$status" -ne 0 ] && [ -d "$report_dir" ]; then
					  find "$report_dir" -name candidate-build.stderr -exec tail -80 {} \\;
					fi
					exit "$status"

					"""
			}, {

				// The runner of checked MIR is for Apple Silicon only (docs/MIR_RUN.md).
				name:              "MIR runner against the pinned rustc"
				if:                "runner.os == 'macOS' && runner.arch == 'ARM64'"
				"timeout-minutes": 10
				run:               "mise run test-mir"
			}, {

				// Linux only: the tests are the same everywhere, and hosted macOS machines are scarce.
				name:              "Tests of rustc's UI suite"
				if:                "runner.os == 'Linux'"
				"timeout-minutes": 15
				run:               #"mise run ui-subset -- --checkout "$RUNNER_TEMP/rust-ui" --out "$RUNNER_TEMP/ui-subset" --mode both --jobs 4 --min-free-gib 4"#
			}]
		}
		"build-windows": {
			name:      "build (windows-latest)"
			"runs-on": "windows-latest"
			needs:     ["workflows", "build-linux"]
			permissions: {
				contents: "read"
				actions:  "write" // stop the run when this job fails
			}
			// Git Bash: the Windows subset task is a bash script. A full `zig build` is not supported yet
			// (no llvm-config or libLLVM-22 dylib on this OS; see toolchain.md).
			defaults: {
				run: shell: "bash"
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
			}, {
				name: "Install tools (mise.toml)"
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.15"
			}, {
				name: "Windows subset"
				run:  "mise run ci-windows"
			}, {
				if:   "failure()"
				uses: pipeline.#Uses.stopRun
			}]
		}

		// The macOS job takes its steps from the Linux one, so a job of its own stops Windows for it.
		"macos-failed": {
			name:              "stop after macOS failed"
			needs:             ["build-macos"]
			if:                "failure() && needs.build-macos.result == 'failure'"
			"runs-on":         "ubuntu-latest"
			"timeout-minutes": 5
			permissions: actions: "write"
			steps: [{uses: "pyrlyn/ci/.github/actions/stop-run@6ef9d2e4bb1b1e1bcd3b33fad962d0de7e29d106"}]
		}
		"manual-result": pipeline.#ManualResult & {needs: ["workflows", "build-linux", "build-macos", "build-windows"]}
	}
}
