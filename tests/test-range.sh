#!/usr/bin/env bash
# One range of the test groups of tests/regression.mjs, for a job test of the
# pipeline (test-jobs in .github/workflows/docker.yml): runs the npm script of
# each group it names to its end, also after a failed one, and fails when any
# of them failed. The groups test the images under the names docker-compose.yml
# gives them as they are (OPENCLAW_E2E_PUBLISHED_IMAGES=true, tests/stack.sh):
# the pipeline pulls the images its job build pushed under those names, and on
# a workstation `npm run build` builds them first.
# Usage: tests/test-range.sh <npm script>...

set -uo pipefail
cd "$(dirname "$0")/.."

if [[ $# -eq 0 ]]; then
    echo "usage: tests/test-range.sh <npm script>..." >&2
    exit 2
fi
export OPENCLAW_E2E_PUBLISHED_IMAGES=true
FAILED_SCRIPTS=()
for script in "$@"; do
    started=$(date +%s)
    echo "==> range: npm run ${script}"
    if npm run --silent "${script}"; then
        echo "==> range: ${script} passed in $(( $(date +%s) - started ))s"
    else
        echo "==> range: ${script} failed in $(( $(date +%s) - started ))s"
        FAILED_SCRIPTS+=("${script}")
    fi
done
if [[ ${#FAILED_SCRIPTS[@]} -gt 0 ]]; then
    echo "==> range: failed: ${FAILED_SCRIPTS[*]}"
    exit 1
fi
echo "==> range: every group passed: $*"
