package ci

import (
	shared "github.com/pyrlyn/ci/steps"
)

workflows: release: {
	name: "Release"
	on: workflow_dispatch: inputs: {
		bump: {
			description: "Next stable version"
			type:        "choice"
			options:     ["patch", "minor", "major"]
			default:     "patch"
			required:    true
		}
		publish: {
			description: "Publish the tested archives (unchecked is a dry run)"
			type:        "boolean"
			default:     false
		}
	}
	permissions: contents: "read"
	concurrency: {
		group:                "zrust-manual-release"
		"cancel-in-progress": false
	}
	jobs: {
		version: {
			if:        "github.ref_name == github.event.repository.default_branch && github.ref_type == 'branch'"
			"runs-on": "ubuntu-latest"
			outputs: {
				version:  "${{ steps.version.outputs.version }}"
				previous: "${{ steps.version.outputs.previous }}"
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: {
					"fetch-depth":         0
					"persist-credentials": false
				}
			}, {
				id: "version"
				env: BUMP: "${{ inputs.bump }}"
				run: """
					test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
					python3 scripts/release-version.py "$BUMP" >> "$GITHUB_OUTPUT"

					"""
			}]
		}
		package: {
			needs: "version"
			strategy: matrix: include: [{
				runner: "macos-15"
				triple: "aarch64-apple-darwin"
			}, {
				runner: "ubuntu-22.04"
				triple: "x86_64-unknown-linux-gnu"
			}]
			"runs-on": "${{ matrix.runner }}"
			env: {
				VERSION: "${{ needs.version.outputs.version }}"
				TRIPLE:  "${{ matrix.triple }}"
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.mise.ref
				with: version: "2026.12.15"
			}, {
				if:  "runner.os == 'Linux'"
				run: "sudo apt-get update && sudo apt-get install -y patchelf"
			}, {
				run: """
					test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
					mise run build -- "-Drelease-version=$VERSION"
					mise exec -- python3 scripts/package-release.py "$VERSION" "$TRIPLE" zig-out dist

					"""
			}, {
				name: "Compile and execute from the extracted archive"
				run: """
					set -euo pipefail
					stem="zrust-v$VERSION-$TRIPLE"
					work=$(mktemp -d)
					(cd dist; shasum -a 256 -c "$stem.tar.gz.sha256")
					tar -xzf "dist/$stem.tar.gz" -C "$work"
					cp tests/run-pass/exit42.rs "$work/exit42.rs"
					cd "$work"
					driver="$work/$stem/bin/zrust"
					"$driver" --version | grep -F "$VERSION"
					for provider in zjit llvm; do
					  env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH -u ZRUST_RUSTC ZRUST_BACKEND="$provider" \\
					    "$driver" build exit42.rs -C panic=abort -C default-linker-libraries -o "$provider-app"
					  status=0
					  "./$provider-app" || status=$?
					  test "$status" = 42
					done

					"""
			}, {
				uses: shared.#Actions.uploadArtifact.ref
				with: {
					name:                "zrust-${{ matrix.triple }}"
					path:                "dist/"
					"if-no-files-found": "error"
				}
			}]
		}
		metadata: {
			needs:     ["version", "package"]
			"runs-on": "ubuntu-latest"
			env: VERSION: "${{ needs.version.outputs.version }}"
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.downloadArtifact.ref
				with: {
					pattern:          "zrust-*"
					"merge-multiple": true
					path:             "dist"
				}
			}, {
				run: """
					(cd dist && cat ./*.tar.gz.sha256 > SHA256SUMS && sha256sum --check SHA256SUMS)
					python3 scripts/release-install-metadata.py "$VERSION" dist dist

					"""
			}, {
				uses: shared.#Actions.uploadArtifact.ref
				with: {
					name:                "zrust-verified-release"
					path:                "dist/"
					"if-no-files-found": "error"
				}
			}]
		}
		publish: {
			if:        "inputs.publish"
			needs:     ["version", "metadata"]
			"runs-on": "ubuntu-latest"
			permissions: contents: "write"
			env: {
				VERSION:        "${{ needs.version.outputs.version }}"
				PREVIOUS:       "${{ needs.version.outputs.previous }}"
				DEFAULT_BRANCH: "${{ github.event.repository.default_branch }}"
				BUMP:           "${{ inputs.bump }}"
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: {
					"fetch-depth":         0
					"persist-credentials": false
				}
			}, {
				uses: shared.#Actions.downloadArtifact.ref
				with: {
					name: "zrust-verified-release"
					path: "dist"
				}
			}, {
				env: GH_TOKEN: "${{ github.token }}"
				run: """
					set -euo pipefail
					test "$GITHUB_REF" = "refs/heads/$DEFAULT_BRANCH"
					test "$(git ls-remote origin "$GITHUB_REF" | cut -f1)" = "$GITHUB_SHA"
					git fetch --tags --force origin
					test "$(python3 scripts/release-version.py "$BUMP")" = "$(printf 'version=%s\\nprevious=%s' "$VERSION" "$PREVIOUS")"
					test -z "$(git ls-remote origin "refs/tags/v$VERSION")"
					(cd dist && sha256sum --check SHA256SUMS)
					previous_args=()
					if [ -n "$PREVIOUS" ]; then previous_args+=(--notes-start-tag "$PREVIOUS"); fi
					gh release create "v$VERSION" --target "$GITHUB_SHA" --title "ZRust v$VERSION" \\
					  --draft --generate-notes --notes "Binary archives: macOS arm64 and Linux x86-64. Verify SHA256SUMS. The matching Rust nightly is required; see docs/release.md." "${previous_args[@]}" \\
					  dist/*.tar.gz dist/*.tar.gz.sha256 dist/SHA256SUMS dist/zrust.rb dist/zrust.mise.toml
					gh release edit "v$VERSION" --draft=false
					test "$(gh api "repos/$GITHUB_REPOSITORY/commits/v$VERSION" --jq .sha)" = "$GITHUB_SHA"

					"""
			}]
		}
	}
}
