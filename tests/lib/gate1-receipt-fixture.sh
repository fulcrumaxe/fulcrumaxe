# tests/lib/gate1-receipt-fixture.sh — a passing Gate 1 result for a suite that
# drives a loop's merge step, handed to the check through its test-mode variables.

# gate1_test_env <pr> <repo>: sets GATE1_TEST_ENV, VAR=value words for `env`,
# saying the PR's head is a commit whose tests passed.
gate1_test_env() {
  local pr="$1" repo="$2" sha="abcdef0123456789abcdef0123456789abcdef01" json
  json='{"schema":1,"caller":{"pr":'"$pr"',"repo":"'"$repo"'","pr_head_sha":"'"$sha"'","tree_root":"/tmp/t","gate1_runner_copy":"/tmp/op/run-pr-tests.sh","gate1_containment":"NONE (same-uid)","containment_probes":{},"containment_verdict":"UNCONTAINED","env":{},"written_at":"2026-01-01T00:00:00Z","receipt_path":"/tmp/r.json"},"head_reported":{"routing":[],"tests_run":[{"command":"true","exit_code":0}],"partial":false,"measured_tree":{}}}'
  GATE1_TEST_ENV=(
    "GATE1_RECEIPT_HEAD_SHA_${pr}=$sha"
    "GATE1_RECEIPT_PR_BODY_${pr}=Gate 1: PASS"
    "GATE1_RECEIPT_JSON_${pr}=$json"
  )
}
