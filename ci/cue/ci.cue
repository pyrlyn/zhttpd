package ci

import (
	"github.com/pyrlyn/ci/pipeline"
	shared "github.com/pyrlyn/ci/steps"
)

// Order: the chart check, then the Linux jobs, then macOS and SonarQube Cloud. A failed job stops the
// rest. A pull request starts CI once, when it is opened or marked ready for review; drafts and later
// pushes start nothing. Comment `/ci` or `run ci` on the pull request to run it for the last commit
// (ci-command.yml). GitHub does not count such a run on the pull request, so `manual-result` copies
// its result to the commit.
workflows: ci: {
	name: "CI"
	on: {
		push: branches:      ["main"]
		pull_request: types: pipeline.#PullRequestTypes
		workflow_dispatch: null
	}
	permissions: contents: "read"

	// A pull request and the manual runs on its branch share a group, so a new run replaces the old one.
	// Pushes to main have their own group.
	concurrency: pipeline.#Concurrency & {#push: "ref"}
	env: {
		PYTHONUNBUFFERED:     "1"
		ZIG_GLOBAL_CACHE_DIR: "${{ github.workspace }}/.run/cache/zig"
		GOCACHE:              "${{ github.workspace }}/.run/cache/go-build"
		GOMODCACHE:           "${{ github.workspace }}/.run/cache/go-mod"
	}
	jobs: {
		workflows: pipeline.#Generated & {#stopRun: true}
		charts: {
			if:   pipeline.#NotDraft
			uses: "./.github/workflows/benchmark-charts.yml"
		}
		native: {
			name:              "Build, unit and Raft (ubuntu-24.04)"
			needs:             ["workflows", "charts"]
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 25
			permissions: {
				contents: "read"
				actions:  "write" // stop the run when this job fails
			}
			env: MISE_ENABLE_TOOLS: "zig,go,python"
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				name: "Install pinned Zig, Go and Python"
				uses: shared.#Actions.mise.ref
				with: {
					version:          "2026.12.15"
					cache_key_prefix: "mise-native"
				}
			}, {
				name: "Check Perl version pin"
				run:  "python3 tests/perl_pin.py"
			}, {
				name: "Cache Zig compilation"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						.zig-cache
						${{ env.ZIG_GLOBAL_CACHE_DIR }}

						"""
					key: "zig-v1-${{ runner.os }}-${{ runner.arch }}-native-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-${{ github.sha }}"
					"restore-keys": """
						zig-v1-${{ runner.os }}-${{ runner.arch }}-native-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-

						"""
				}
			}, {
				name: "Cache Go modules and compilation"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						${{ env.GOMODCACHE }}
						${{ env.GOCACHE }}

						"""
					key: "go-v1-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'modules/raft/go.mod', 'modules/raft/go.sum') }}-${{ github.sha }}"
					"restore-keys": """
						go-v1-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'modules/raft/go.mod', 'modules/raft/go.sum') }}-

						"""
				}
			}, {
				name: "Build release server and Raft companion"
				run:  "zig build -j2 -Doptimize=ReleaseFast install raft --summary all"
			}, {
				name: "Zig unit tests"
				run:  "zig build test -j2 --summary all"
			}, {
				name: "Raft unit and mTLS tests with race detector"
				run:  "go -C modules/raft test -race -count=1 ./..."
			}, {
				name: "Load balancing and Raft cluster E2E"
				run:  "zig build test-load-balancer-e2e test-raft-e2e -j2 --summary all"
			}, {
				if:   "failure()"
				uses: pipeline.#Uses.stopRun
			}]
		}
		protocols: {
			name:              "Protocol E2E (${{ matrix.group }})"
			needs:             ["workflows", "charts"]
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 25
			permissions: {
				contents: "read"
				actions:  "write" // stop the run when this job fails
			}
			strategy: {
				"fail-fast": true
				matrix: group: ["core", "reload", "tls", "sni", "acme", "encryption", "rotation", "acme_reload", "acme_auto"]
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				name: "Install pinned complete toolchain"
				uses: shared.#Actions.mise.ref
				with: {
					version:          "2026.12.15"
					cache_key_prefix: "mise-protocols"
				}
			}, {
				name: "Cache compiled OpenSSL and HTTP codecs"
				id:   "native-deps"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						deps/openssl-install
						deps/http-install

						"""
					key: "native-deps-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'deps/SHA256SUMS', 'scripts/fetch-deps.sh', 'scripts/build-openssl.sh', 'deps/patches/**', 'tests/quic-stream-gc.c', 'tests/openssl-tls-mem.c', 'scripts/build-http-deps.sh') }}"
				}
			}, {
				name: "Build pinned OpenSSL and HTTP codecs"
				if:   "steps.native-deps.outputs.cache-hit != 'true'"
				run: """
					mise run deps:tls
					mise run deps:http

					"""
			}, {
				name: "Install locked Python E2E dependencies"
				run:  "mise run deps:python"
			}, {
				name: "Restore Zig compilation cache"
				id:   "zig-cache"
				uses: shared.#Actions.cacheRestore.ref
				with: {
					path: """
						.zig-cache
						${{ env.ZIG_GLOBAL_CACHE_DIR }}

						"""
					key: "zig-v1-${{ runner.os }}-${{ runner.arch }}-protocols-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-${{ github.sha }}"
					"restore-keys": """
						zig-v1-${{ runner.os }}-${{ runner.arch }}-protocols-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-

						"""
				}
			}, {
				name: "Select runner libc for Zig"
				// Conda clang's sysroot has linker scripts for /lib64, unlike Ubuntu.
				// Dependency builds above still use the pinned compiler through mise.
				run: """
					echo "CC=/usr/bin/cc" >> "$GITHUB_ENV"
					CC=/usr/bin/cc zig libc

					"""
			}, {
				name: "Build release server with TLS, HTTP/2 and HTTP/3"
				if:   "matrix.group == 'core'"
				run:  "zig build -j2 -Doptimize=ReleaseFast -Dtls=true -Dhttp=true -Dopenssl=deps/openssl-install -Dhttp-deps=deps/http-install --summary all"
			}, {
				name: "Unit tests with TLS and HTTP codecs enabled"
				if:   "matrix.group == 'core'"
				run:  "zig build test -j2 -Dtls=true -Dhttp=true -Dopenssl=deps/openssl-install -Dhttp-deps=deps/http-install --summary all"
			}, {
				name: "Run E2E group"
				env: E2E_GROUP: "${{ matrix.group }}"
				run: #"zig build test-e2e -j5 -De2e-parallel-adapters=true -Dtls=true -Dhttp=true -Dopenssl=deps/openssl-install -Dhttp-deps=deps/http-install -De2e-python=.run/venv/bin/python -De2e-group="$E2E_GROUP" --summary all"#
			}, {

				// All groups compile the same debug server. Only core writes the shared
				// cache, which also includes release builds, unit tests and SDK examples.
				name: "Save Zig compilation cache"
				if:   "matrix.group == 'core' && steps.zig-cache.outputs.cache-hit != 'true'"
				uses: shared.#Actions.cacheSave.ref
				with: {
					path: """
						.zig-cache
						${{ env.ZIG_GLOBAL_CACHE_DIR }}

						"""
					key: "${{ steps.zig-cache.outputs.cache-primary-key }}"
				}
			}, {
				if:   "failure()"
				uses: pipeline.#Uses.stopRun
			}]
		}
		"aws-lc": {
			name:              "AWS-LC HTTP/1.1 TLS"
			needs:             ["workflows", "charts"]
			"runs-on":         "ubuntu-24.04"
			"timeout-minutes": 25
			permissions: {
				contents: "read"
				actions:  "write" // stop the run when this job fails
			}
			env: {
				CC:  "gcc"
				CXX: "g++"
			}
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				uses: shared.#Actions.mise.ref
				with: {
					version:          "2026.12.15"
					cache_key_prefix: "mise-aws-lc"
				}
			}, {
				name: "Cache compiled OpenSSL and HTTP codecs"
				id:   "native-deps"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						deps/openssl-install
						deps/http-install

						"""
					key: "native-deps-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'deps/SHA256SUMS', 'scripts/fetch-deps.sh', 'scripts/build-openssl.sh', 'deps/patches/**', 'tests/quic-stream-gc.c', 'tests/openssl-tls-mem.c', 'scripts/build-http-deps.sh') }}"
				}
			}, {
				name: "Build pinned OpenSSL and HTTP codecs"
				if:   "steps.native-deps.outputs.cache-hit != 'true'"
				run: """
					mise run deps:tls
					mise run deps:http

					"""
			}, {
				name: "Cache pinned AWS-LC"
				id:   "aws-deps"
				uses: shared.#Actions.cache.ref
				with: {
					path: "deps/aws-lc-install"
					key:  "aws-lc-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('scripts/build-aws-lc.sh', 'scripts/patches/aws-lc-*.patch') }}"
				}
			}, {
				name: "Build pinned AWS-LC"
				if:   "steps.aws-deps.outputs.cache-hit != 'true'"
				run:  "CC=gcc CXX=g++ bash scripts/build-aws-lc.sh"
			}, {
				name: "Unit tests and release build"
				run:  "CC=/usr/bin/cc zig build test install -j2 -Doptimize=ReleaseFast -Dtls=true -Dtls-backend=aws_lc -Dopenssl=deps/aws-lc-install --summary all"
			}, {
				name: "TLS backpressure, large files, KeyUpdate, SNI and resumption"
				run: """
					python3 tests/tls-io.py zig-out/bin/zhttpd
					python3 tests/tls-config.py zig-out/bin/zhttpd

					"""
			}, {
				if:   "failure()"
				uses: pipeline.#Uses.stopRun
			}]
		}
		"native-macos": {
			name:              "Build, unit and Raft (macos-15)"
			needs:             ["native", "protocols", "aws-lc"]
			"runs-on":         "macos-15"
			"timeout-minutes": 25
			permissions: {
				contents: "read"
				actions:  "write" // stop the run when this job fails
			}
			env: MISE_ENABLE_TOOLS: "zig,go,python"
			steps: [{
				uses: shared.#Actions.checkout.ref
				with: "persist-credentials": false
			}, {
				name: "Install pinned Zig, Go and Python"
				uses: shared.#Actions.mise.ref
				with: {
					version:          "2026.12.15"
					cache_key_prefix: "mise-native"
				}
			}, {
				name: "Cache Zig compilation"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						.zig-cache
						${{ env.ZIG_GLOBAL_CACHE_DIR }}

						"""
					key: "zig-v1-${{ runner.os }}-${{ runner.arch }}-native-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-${{ github.sha }}"
					"restore-keys": """
						zig-v1-${{ runner.os }}-${{ runner.arch }}-native-${{ hashFiles('mise.toml', 'build.zig.zon', 'deps/SHA256SUMS', 'scripts/build-*.sh') }}-

						"""
				}
			}, {
				name: "Cache Go modules and compilation"
				uses: shared.#Actions.cache.ref
				with: {
					path: """
						${{ env.GOMODCACHE }}
						${{ env.GOCACHE }}

						"""
					key: "go-v1-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'modules/raft/go.mod', 'modules/raft/go.sum') }}-${{ github.sha }}"
					"restore-keys": """
						go-v1-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('mise.toml', 'modules/raft/go.mod', 'modules/raft/go.sum') }}-

						"""
				}
			}, {
				name: "Build release server and Raft companion"
				run:  "zig build -j2 -Doptimize=ReleaseFast install raft --summary all"
			}, {
				name: "Zig unit tests"
				run:  "zig build test -j2 --summary all"
			}, {
				name: "Raft unit and mTLS tests with race detector"
				run:  "go -C modules/raft test -race -count=1 ./..."
			}, {
				name: "Load balancing and Raft cluster E2E"
				run:  "zig build test-load-balancer-e2e test-raft-e2e -j2 --summary all"
			}, {
				if:   "failure()"
				uses: pipeline.#Uses.stopRun
			}]
		}
		sonar: {
			needs: ["native", "protocols", "aws-lc"]
			permissions: {
				contents:        "read"
				actions:         "write"
				"pull-requests": "read"
			}
			uses: "./.github/workflows/sonar.yml"
			secrets: SONAR_TOKEN: "${{ secrets.SONAR_TOKEN }}"
		}
		"manual-result": pipeline.#ManualResult & {needs: ["workflows", "charts", "native", "protocols", "aws-lc", "native-macos", "sonar"]}
	}
}
