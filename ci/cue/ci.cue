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
				with: version: "2026.12.7"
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

				// Linux only: the tests are the same everywhere, and hosted macOS machines are scarce.
				name:              "Tests of rustc's UI suite"
				if:                "runner.os == 'Linux'"
				"timeout-minutes": 15
				run:               #"mise run ui-subset -- --checkout "$RUNNER_TEMP/rust-ui" --out "$RUNNER_TEMP/ui-subset" --mode both --jobs 4 --min-free-gib 4"#
			}, {

				// Temporary measured upstream baseline on the native-backend draft only.
				// Hosted Linux runner, no user-machine workload and no unreviewed source execution.
				name:              "Pinned reviewed upstream Rust UI baseline"
				if:                "runner.os == 'Linux' && github.event_name == 'pull_request' && github.event.pull_request.number == 52"
				"timeout-minutes": 8
				run: """
					report_dir="$RUNNER_TEMP/zrust-rust-ui-report"
					checkout_dir="$RUNNER_TEMP/zrust-rust-ui-pinned"
					status=0
					# Hosted runners are separate, small ephemeral disks; sparse checkout is bounded.
					mise run rust-upstream-suite -- --checkout "$checkout_dir" --out "$report_dir" --suite all-inventory --mode both --min-free-gib 4 || status=$?
					if [ -f "$report_dir/report.json" ]; then cat "$report_dir/report.json"; fi
					if [ "$status" -ne 0 ] && [ -f "$report_dir/report.json" ]; then
					  # Show only relevant reviewed failed diagnostics; strict capability refusals
					  # already have a distinct result and are not unexpected CI failures.
					  python3 - "$report_dir" <<'PY_LOGS'
					import json, pathlib, sys
					root = pathlib.Path(sys.argv[1])
					report = json.loads((root / 'report.json').read_text())
					for index, row in enumerate(report['rows']):
					    for mode in ('stock', 'auto', 'zjit'):
					        if row[mode]['status'] == 'PASS' or row[mode]['provider'] == 'strict-refused':
					            continue
					        folder = root / f"{index:03d}-{pathlib.Path(row['path']).stem}" / mode
					        for name in ('build.stderr', 'run.stderr'):
					            file = folder / name
					            if file.is_file():
					                print(f"{row['path']} {mode} {name}:\\n{file.read_text(errors='replace')[-12000:]}")
					PY_LOGS
					fi
					if { [ "$status" -eq 0 ] || [ "$status" -eq 1 ]; } && [ -f "$report_dir/report.json" ]; then
					  # Native is still incomplete. Preserve strict-refused FAIL rows in the report,
					  # but gate the CI on stock/auto compatibility and any unexpected strict failure.
					  python3 - "$report_dir/report.json" <<'PY_GATE'
					import json, sys
					report = json.load(open(sys.argv[1]))
					assert len(report['rows']) == report['selected_cases'] == 46
					assert report['inventory']['unreviewed_executed'] == 0
					assert report['inventory']['not_a_test_count']
					assert all(row['stock']['status'] == row['auto']['status'] == 'PASS' for row in report['rows'])
					assert all(row['zjit']['status'] == 'PASS' or (row['zjit']['status'] == 'FAIL' and row['zjit']['provider'] == 'strict-refused') for row in report['rows'])
					PY_GATE
					else
					  # Missing report is an infrastructure failure even after a zero exit.
					  if [ "$status" -eq 0 ]; then exit 2; fi
					  exit "$status"
					fi

					"""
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
				with: version: "2026.12.7"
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

				// Linux only: the tests are the same everywhere, and hosted macOS machines are scarce.
				name:              "Tests of rustc's UI suite"
				if:                "runner.os == 'Linux'"
				"timeout-minutes": 15
				run:               #"mise run ui-subset -- --checkout "$RUNNER_TEMP/rust-ui" --out "$RUNNER_TEMP/ui-subset" --mode both --jobs 4 --min-free-gib 4"#
			}, {

				// Temporary measured upstream baseline on the native-backend draft only.
				// Hosted Linux runner, no user-machine workload and no unreviewed source execution.
				name:              "Pinned reviewed upstream Rust UI baseline"
				if:                "runner.os == 'Linux' && github.event_name == 'pull_request' && github.event.pull_request.number == 52"
				"timeout-minutes": 8
				run: """
					report_dir="$RUNNER_TEMP/zrust-rust-ui-report"
					checkout_dir="$RUNNER_TEMP/zrust-rust-ui-pinned"
					status=0
					# Hosted runners are separate, small ephemeral disks; sparse checkout is bounded.
					mise run rust-upstream-suite -- --checkout "$checkout_dir" --out "$report_dir" --suite all-inventory --mode both --min-free-gib 4 || status=$?
					if [ -f "$report_dir/report.json" ]; then cat "$report_dir/report.json"; fi
					if [ "$status" -ne 0 ] && [ -f "$report_dir/report.json" ]; then
					  # Show only relevant reviewed failed diagnostics; strict capability refusals
					  # already have a distinct result and are not unexpected CI failures.
					  python3 - "$report_dir" <<'PY_LOGS'
					import json, pathlib, sys
					root = pathlib.Path(sys.argv[1])
					report = json.loads((root / 'report.json').read_text())
					for index, row in enumerate(report['rows']):
					    for mode in ('stock', 'auto', 'zjit'):
					        if row[mode]['status'] == 'PASS' or row[mode]['provider'] == 'strict-refused':
					            continue
					        folder = root / f"{index:03d}-{pathlib.Path(row['path']).stem}" / mode
					        for name in ('build.stderr', 'run.stderr'):
					            file = folder / name
					            if file.is_file():
					                print(f"{row['path']} {mode} {name}:\\n{file.read_text(errors='replace')[-12000:]}")
					PY_LOGS
					fi
					if { [ "$status" -eq 0 ] || [ "$status" -eq 1 ]; } && [ -f "$report_dir/report.json" ]; then
					  # Native is still incomplete. Preserve strict-refused FAIL rows in the report,
					  # but gate the CI on stock/auto compatibility and any unexpected strict failure.
					  python3 - "$report_dir/report.json" <<'PY_GATE'
					import json, sys
					report = json.load(open(sys.argv[1]))
					assert len(report['rows']) == report['selected_cases'] == 46
					assert report['inventory']['unreviewed_executed'] == 0
					assert report['inventory']['not_a_test_count']
					assert all(row['stock']['status'] == row['auto']['status'] == 'PASS' for row in report['rows'])
					assert all(row['zjit']['status'] == 'PASS' or (row['zjit']['status'] == 'FAIL' and row['zjit']['provider'] == 'strict-refused') for row in report['rows'])
					PY_GATE
					else
					  # Missing report is an infrastructure failure even after a zero exit.
					  if [ "$status" -eq 0 ]; then exit 2; fi
					  exit "$status"
					fi

					"""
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
				with: version: "2026.12.7"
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
