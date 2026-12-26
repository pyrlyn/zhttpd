package ci

import (
	shared "github.com/pyrlyn/ci/steps"
)

workflows: "benchmark-charts": {
	name: "Benchmark charts"

	// Regenerates the benchmark SVG charts with pyrlyn-charts (https://github.com/pyrlyn/benchcharts) from
	// the committed data and fails if they differ from the committed SVGs. Charts are SVG only.
	// ci.yml calls this workflow before its tests.
	on: {
		workflow_call:     null
		workflow_dispatch: null
	}
	permissions: contents: "read"
	jobs: charts: {
		name:              "charts (regenerate and compare)"
		"runs-on":         "ubuntu-24.04"
		"timeout-minutes": 10
		steps: [{
			uses: shared.#Actions.checkout.ref
			with: "persist-credentials": false
		}, {
			name: "Install pyrlyn-charts"
			run: """
				python3 -m venv "$RUNNER_TEMP/charts-venv"
				"$RUNNER_TEMP/charts-venv/bin/pip" install -r docs/benchmarks/charts/requirements.txt

				"""
		}, {
			name: "Regenerate the SVG charts"
			run: """
				"$RUNNER_TEMP/charts-venv/bin/python" docs/benchmarks/charts/zhttpd_charts.py
				"$RUNNER_TEMP/charts-venv/bin/python" bench/macos/report_macos.py

				"""
		}, {
			name: "Test the macOS report and chart script"
			run: """
				"$RUNNER_TEMP/charts-venv/bin/python" -m unittest discover -s bench/macos -p 'test_*.py' -v

				"""
		}, {
			name: "Committed SVGs are up to date"
			run: """
				git status --short
				git diff --exit-code --stat -- '*.svg'

				"""
		}]
	}
}
