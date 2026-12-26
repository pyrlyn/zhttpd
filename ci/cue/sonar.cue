package ci

import (
	"github.com/pyrlyn/ci/pipeline"
	shared "github.com/pyrlyn/ci/steps"
)

// ci.yml calls this workflow after the Linux jobs.
workflows: sonar: {
	name: "SonarQube Cloud"
	on: workflow_call: secrets: SONAR_TOKEN: {
		description: "Not set for pull requests from forks, where the analysis is skipped"
		required:    false
	}
	permissions: contents: "read"
	jobs: sonar: {
		"runs-on":         "ubuntu-24.04"
		"timeout-minutes": 15
		permissions: {
			contents:        "read"
			actions:         "write" // stop the run when this job fails
			"pull-requests": "read"  // find the pull request of a manual run
		}
		env: MISE_ENABLE_TOOLS: "go"
		steps: [{
			uses: shared.#Actions.checkout.ref
			with: {
				"fetch-depth":         0
				"persist-credentials": false
			}
		}, {
			name: "Install pinned Go toolchain"
			uses: shared.#Actions.mise.ref
			with: {
				version:          "2026.11.14"
				cache_key_prefix: "mise-sonar-go"
			}
		}, {
			name: "Raft race tests and coverage"
			run:  "go -C modules/raft test -race -count=1 -coverprofile=coverage.out ./..."
		}, {
			// A manual run has no pull request event, so the scanner is told which one it analyses.
			name: "Find the pull request of a manual run"
			id:   "pull"
			if:   "github.event_name == 'workflow_dispatch'"
			env: GH_TOKEN: "${{ github.token }}"
			run: """
				args=$(gh api -X GET "repos/$GITHUB_REPOSITORY/pulls" -f state=open \\
				  -f head="$GITHUB_REPOSITORY_OWNER:$GITHUB_REF_NAME" \\
				  --jq '.[0] // empty | "-Dsonar.pullrequest.key=\\(.number) -Dsonar.pullrequest.branch=\\(.head.ref) -Dsonar.pullrequest.base=\\(.base.ref)"')
				echo "args=$args" >> "$GITHUB_OUTPUT"

				"""
		}, {
			name: "SonarQube Cloud analysis"
			if:   "github.repository == 'pyrlyn/zhttpd' && github.actor != 'dependabot[bot]' && (github.event_name != 'pull_request' || (github.event.pull_request.head.repo.full_name == github.repository && github.event.pull_request.user.login != 'dependabot[bot]'))"
			uses: shared.#Actions.sonar.ref
			with: args:       "${{ steps.pull.outputs.args }}"
			env: SONAR_TOKEN: "${{ secrets.SONAR_TOKEN }}"
		}, {
			if:   "failure()"
			uses: pipeline.#Uses.stopRun
		}]
	}
}
