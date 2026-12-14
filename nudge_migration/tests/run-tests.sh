#!/usr/bin/env bash
#
# run-tests.sh — offline tests for nudge-migrate.sh
#
# Uses a mock kubectl (tests/mock-kubectl/kubectl) and JSON fixtures, so no
# cluster is required. Run from anywhere:
#
#   bash nudge_migration/tests/run-tests.sh
#
set -uo pipefail

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$TESTS_DIR/../nudge-migrate.sh"
FIXTURES="$TESTS_DIR/fixtures"
MOCK_DIR="$TESTS_DIR/mock-kubectl"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
declare -a FAILURES=()
CASE_NAME=""
CASE_DIR=""
FIXTURE_DIR=""
BACKUP_DIR=""
OUTPUT=""
RC=0
EXTRA_ENV=()

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------
pass() { PASS=$((PASS + 1)); printf '   ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILURES+=("$CASE_NAME: $1"); printf '   FAIL %s\n' "$1"; }

begin_case() {
  CASE_NAME=$1
  CASE_DIR="$WORK/$CASE_NAME"
  FIXTURE_DIR="$CASE_DIR/fixtures"
  BACKUP_DIR="$CASE_DIR/backups"
  mkdir -p "$FIXTURE_DIR" "$BACKUP_DIR"
  cp "$FIXTURES/namespaces.txt" "$FIXTURE_DIR/"
  cp "$FIXTURES/components.json" "$FIXTURE_DIR/"
  cp "$FIXTURES/pipelineruns.json" "$FIXTURE_DIR/"
  : > "$CASE_DIR/calls.log"
  EXTRA_ENV=()
  printf '\n== %s\n' "$CASE_NAME"
}

use_config() {
  [[ "$1" == "none" ]] && return 0
  cp "$FIXTURES/nudgeconfig-$1.json" "$FIXTURE_DIR/nudgeconfig.json"
}

use_components() { cp "$FIXTURES/$1" "$FIXTURE_DIR/components.json"; }

use_appstudio_config() { cp "$FIXTURES/appstudio-nudgeconfig.json" "$FIXTURE_DIR/"; }

use_pipelineruns() { cp "$FIXTURES/$1" "$FIXTURE_DIR/pipelineruns.json"; }

run_script() {
  OUTPUT=$(env \
    PATH="$MOCK_DIR:$PATH" \
    MOCK_FIXTURE_DIR="$FIXTURE_DIR" \
    MOCK_CALL_LOG="$CASE_DIR/calls.log" \
    ROLLBACK_SETTLE_SECONDS=0 \
    "${EXTRA_ENV[@]}" \
    bash "$SCRIPT" --context test-context "$@" 2>&1)
  RC=$?
  printf '%s\n' "$OUTPUT" > "$CASE_DIR/output.log"
}

assert_rc() {
  if [[ "$RC" -eq "$1" ]]; then pass "exit $1"; else fail "expected exit $1, got $RC"; fi
}

assert_output() {
  if grep -qF -- "$2" "$CASE_DIR/output.log"; then pass "$1"; else fail "$1 (output lacks '$2')"; fi
}

refute_output() {
  if grep -qF -- "$2" "$CASE_DIR/output.log"; then fail "$1 (output contains '$2')"; else pass "$1"; fi
}

call_count() {
  grep -cE "^$1( |\$)" "$CASE_DIR/calls.log" 2>/dev/null || true
}

assert_call_count() {
  local got
  got=$(call_count "$3")
  [[ -z "$got" ]] && got=0
  if [[ "$got" -eq "$2" ]]; then
    pass "$1"
  else
    fail "$1 (expected $2 '$3' call(s), got $got)"
  fi
}

assert_no_writes() {
  local writes
  writes=$(grep -cE '^(delete|annotate|create|replace)( |$)' "$CASE_DIR/calls.log" 2>/dev/null || true)
  [[ -z "$writes" ]] && writes=0
  if [[ "$writes" -eq 0 ]]; then pass "no mutating kubectl calls"; else fail "expected no mutating calls, got $writes"; fi
}

assert_delete_before_annotate() {
  local del ann
  del=$(grep -nE '^delete( |$)' "$CASE_DIR/calls.log" | head -1 | cut -d: -f1)
  ann=$(grep -nE '^annotate( |$)' "$CASE_DIR/calls.log" | head -1 | cut -d: -f1)
  if [[ -n "$del" && -n "$ann" && "$del" -lt "$ann" ]]; then
    pass "NudgeConfig delete logged before annotations are cleared"
  else
    fail "expected delete (line ${del:-none}) before annotate (line ${ann:-none})"
  fi
}

annotated_names() {
  grep -E '^annotate( |$)' "$CASE_DIR/calls.log" | awk '{print $3}' | sort
}

assert_annotated() {
  if annotated_names | grep -qx -- "$1"; then pass "cleared marker on $1"; else fail "missing marker clear on $1"; fi
}

assert_not_annotated() {
  if annotated_names | grep -qx -- "$1"; then fail "unexpected marker clear on $1"; else pass "left $1 alone"; fi
}

assert_file_contains_json() {
  local file=$1 filter=$2 expected=$3 desc=$4 got
  got=$(jq -r "$filter" "$file" 2>/dev/null)
  if [[ "$got" == "$expected" ]]; then pass "$desc"; else fail "$desc (expected '$expected', got '$got')"; fi
}

# ---------------------------------------------------------------------------
# 0. Syntax
# ---------------------------------------------------------------------------
printf '== script syntax\n'
if bash -n "$SCRIPT"; then pass "bash -n"; else fail "bash -n"; fi

# ---------------------------------------------------------------------------
# 1. Rollback, migration-created config, live run
# ---------------------------------------------------------------------------
begin_case "live rollback of a created config"
use_config created
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "deleted the NudgeConfig exactly once" 1 delete
assert_call_count "cleared the marker on exactly four builds" 4 annotate
assert_delete_before_annotate
for n in plr-pre-running plr-in-window plr-label-uppercase plr-annotation-event; do
  assert_annotated "$n"
done
for n in plr-pre-completed plr-non-push plr-no-component plr-is-only plr-after-window; do
  assert_not_annotated "$n"
done
assert_output "summary marks the namespace rolled back" "rolled-back"
assert_output "reports the pre-window exclusion" "1 annotated PLR(s) completed before"
assert_output "footer counts requeued builds" "Build PipelineRuns requeued: 4"
assert_output "warns when a requeued component has no build-nudges-ref" "will not nudge: comp2"
if grep -q "test.appstudio.openshift.io/component-nudge-processed" "$CASE_DIR/calls.log"; then
  fail "never touches the integration-service marker"
else
  pass "never touches the integration-service marker"
fi

backup_json=$(compgen -G "$BACKUP_DIR/tenant-a-nudge-config-*.json" | head -1)
if [[ -n "$backup_json" ]]; then
  pass "wrote a NudgeConfig backup"
  assert_file_contains_json "$backup_json" '.metadata.annotations["nudging.konflux-ci.dev/migrated-action"]' "created" "backup preserved migrated-action"
else
  fail "wrote a NudgeConfig backup"
fi
plr_list=$(compgen -G "$BACKUP_DIR/tenant-a-plrs-*.txt" | head -1)
if [[ -n "$plr_list" && "$(wc -l < "$plr_list")" -eq 4 ]]; then
  pass "wrote a four-entry PLR audit list"
else
  fail "wrote a four-entry PLR audit list"
fi

# ---------------------------------------------------------------------------
# 1b. No warning when every requeued component still has build-nudges-ref
# ---------------------------------------------------------------------------
begin_case "no missing-ref warning when all components nudge"
use_config created
use_components components-all-refs.json
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "still requeued four builds" 4 annotate
refute_output "did not warn about missing nudges" "will not nudge"

# ---------------------------------------------------------------------------
# 2. Dry run
# ---------------------------------------------------------------------------
begin_case "dry-run rollback"
use_config created
run_script --rollback --dry-run --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_no_writes
assert_output "previews the delete" "Would DELETE NudgeConfig"
assert_output "lists a selected build" "plr-in-window"
refute_output "does not list the pre-window build" "plr-pre-completed"
assert_output "summary marks dry-run rollback" "dry-run:rollback"
if compgen -G "$BACKUP_DIR/*.json" >/dev/null; then
  fail "dry run must not write a backup"
else
  pass "dry run wrote no backup"
fi

# ---------------------------------------------------------------------------
# 3. Ownership refusals
# ---------------------------------------------------------------------------
begin_case "refuse merged config without --force"
use_config merged
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_no_writes
assert_output "names the reason" "migrated-action=merged"
assert_output "suggests --force" "--force"

begin_case "refuse legacy config without --force"
use_config legacy
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_no_writes
assert_output "names the reason" "no migration markers"

begin_case "refuse owner mismatch without --force"
use_config owner-mismatch
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_no_writes
assert_output "names the owner mismatch" "owner label is 'someone-else'"

# ---------------------------------------------------------------------------
# 4. Forced rollback window derivation
# ---------------------------------------------------------------------------
begin_case "forced merged rollback uses migrated-at"
use_config merged
run_script --rollback --force --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "deleted the merged NudgeConfig" 1 delete
assert_call_count "requeued four builds" 4 annotate
refute_output "did not need --since" "pass --since"

begin_case "forced legacy rollback without a window is refused"
use_config legacy
run_script --rollback --force --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_no_writes
assert_output "asks for --since" "cannot derive the requeue window"
assert_output "names the legacy config rather than a missing one" "legacy or merged config"
refute_output "does not claim the NudgeConfig is absent" "no NudgeConfig, no backup"

begin_case "forced legacy rollback with --since"
use_config legacy
run_script --rollback --force --since 2026-11-01T00:00:00Z --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "deleted the legacy NudgeConfig" 1 delete
assert_call_count "requeued four builds" 4 annotate

# ---------------------------------------------------------------------------
# 5. NudgeConfig already gone (rerun)
# ---------------------------------------------------------------------------
begin_case "rerun with config already deleted and --since"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script --rollback --since 2026-11-01T00:00:00Z --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "no delete when config is absent" 0 delete
assert_call_count "still requeues four builds" 4 annotate
assert_output "reports the config as absent" "NudgeConfig already absent."

begin_case "rerun derives the window from the backup"
use_config none
# The first rollback ran after the in-window builds were created (Nov 2-3).
cp "$FIXTURES/nudgeconfig-created.json" "$BACKUP_DIR/tenant-a-nudge-config-20261104T000000Z.json"
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "no delete when config is absent" 0 delete
assert_call_count "requeues four builds" 4 annotate
assert_output "reads the backup" "Requeue window derived from backup"
assert_output "ends the window at the original rollback time" "Requeue window ends at the original rollback time (2026-11-04T00:00:00Z)"

begin_case "rerun from a backup leaves builds nudged after the rollback alone"
use_config none
use_pipelineruns pipelineruns-post-rollback.json
cp "$FIXTURES/nudgeconfig-created.json" "$BACKUP_DIR/tenant-a-nudge-config-20261104T000000Z.json"
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "requeues only the builds from the migration window" 4 annotate
assert_not_annotated "plr-post-rollback"
assert_output "footer does not count the post-rollback build" "Build PipelineRuns requeued: 4"

begin_case "rerun without a window is refused"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_no_writes
assert_output "asks for --since" "cannot derive the requeue window"

# ---------------------------------------------------------------------------
# 6. Partial failures
# ---------------------------------------------------------------------------
begin_case "annotate failure keeps going and exits 1"
use_config created
EXTRA_ENV=(MOCK_ANNOTATE_FAIL_NAMES=plr-in-window)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_call_count "attempted all four builds" 4 annotate
assert_annotated "plr-pre-running"
assert_output "summary reports the failure" "Cleared 3, failed 1"

begin_case "pruned PipelineRun is reported but not fatal"
use_config created
EXTRA_ENV=(MOCK_ANNOTATE_NOTFOUND_NAMES=plr-in-window)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_output "reports the pruned build" "Pruned: 1"
assert_output "summary counts three requeued" "Requeued 3 PLRs."

begin_case "delete failure leaves annotations untouched"
use_config created
EXTRA_ENV=(MOCK_DELETE_EXIT=1)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 1
assert_call_count "did not clear any marker" 0 annotate
assert_output "explains the abort" "annotations left untouched"

# ---------------------------------------------------------------------------
# 7. Argument validation
# ---------------------------------------------------------------------------
begin_case "argument validation"
run_script --force tenant-a
assert_rc 2
run_script --rollback --since not-a-date tenant-a
assert_rc 2
run_script --rollback --no-backup --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 2
run_script --rollback --since 2999-01-01T00:00:00Z tenant-a
assert_rc 2
assert_no_writes

# ---------------------------------------------------------------------------
# 8. Migration writes the rollback metadata
# ---------------------------------------------------------------------------
begin_case "migration records created metadata"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.metadata.annotations["nudging.konflux-ci.dev/migrated-action"]' "created" "wrote migrated-action=created"
assert_file_contains_json "$written" '.spec.nudges | length' "1" "wrote one nudge entry"
if jq -r '.metadata.annotations["nudging.konflux-ci.dev/migrated-at"]' "$written" \
     | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'; then
  pass "wrote an RFC3339 migrated-at"
else
  fail "wrote an RFC3339 migrated-at"
fi
assert_file_contains_json "$written" '.metadata.labels["nudging.konflux-ci.dev/owner"]' "build-service" "wrote the owner label"

begin_case "re-migration keeps created sticky"
use_config created
use_components components-new-edge.json
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.metadata.annotations["nudging.konflux-ci.dev/migrated-action"]' "created" "kept migrated-action=created"
assert_file_contains_json "$written" '.metadata.annotations["nudging.konflux-ci.dev/migrated-at"]' "2026-11-01T00:00:00Z" "kept the original migrated-at"
assert_file_contains_json "$written" '.spec.nudges | length' "2" "added the new edge"

begin_case "merge into a legacy config records merged"
use_config legacy
use_components components-new-edge.json
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.metadata.annotations["nudging.konflux-ci.dev/migrated-action"]' "merged" "wrote migrated-action=merged"
assert_file_contains_json "$written" '.spec.nudges | length' "2" "added the new edge"

# ---------------------------------------------------------------------------
# 9. Version-aware NudgeConfig shape (STONEINTG-1835)
# ---------------------------------------------------------------------------
begin_case "created config uses {component, version} objects"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.apiVersion' "konflux-ci.dev/v1beta2" "wrote the konflux-ci.dev apiVersion"
assert_file_contains_json "$written" '.spec.nudges[0].from | type' "object" "from is an object"
assert_file_contains_json "$written" '.spec.nudges[0].from.component' "comp1" "from.component"
assert_file_contains_json "$written" '.spec.nudges[0].from.version' "" "from.version is empty (Application model)"
assert_file_contains_json "$written" '.spec.nudges[0].to.component' "comp2" "to.component"
assert_file_contains_json "$written" '.spec.nudges[0].to.version' "" "to.version is empty (Application model)"
assert_file_contains_json "$written" '.spec.nudges[0].mode' "immediate" "mode stays immediate"
if grep -q 'nudgeconfigs.konflux-ci.dev' "$CASE_DIR/calls.log" && ! grep -qE '^(create|replace|delete|annotate).*appstudio' "$CASE_DIR/calls.log"; then
  pass "writes only to nudgeconfigs.konflux-ci.dev (legacy group is read-only)"
else
  fail "writes only to nudgeconfigs.konflux-ci.dev (legacy group is read-only)"
fi

begin_case "dry-run prints readable component names"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script --dry-run tenant-a
assert_rc 0
assert_no_writes
assert_output "prints plain names, not JSON" "+ comp1 → comp2"
refute_output "does not leak raw JSON objects" '"component"'

begin_case "self-nudges, dangling refs and duplicates are filtered"
use_config none
use_components components-filters.json
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "1" "kept exactly one edge"
assert_file_contains_json "$written" '.spec.nudges[0].to.component' "comp2" "kept comp1 → comp2"
assert_output "reports the self-nudge" "Filtered 1 self-nudge"
assert_output "reports the dangling ref" "comp1 → ghost"

begin_case "cycle between components is rejected"
use_config none
use_components components-cycle.json
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_no_writes
assert_output "reports the cycle" "Cycle detected"

begin_case "merge dedupes against existing object-shaped entries"
use_config created
run_script tenant-a
assert_rc 0
assert_output "nothing new to add" "All entries already present"
assert_no_writes

begin_case "pre-STONEINTG-1835 string schema is refused"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true MOCK_SCHEMA=string)
run_script tenant-a
assert_rc 1
assert_no_writes
assert_output "names the stale schema" "still has string from/to"

begin_case "schema printed with the Go type name is accepted"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true MOCK_SCHEMA=goname)
run_script tenant-a
assert_rc 0

begin_case "unrecognised schema is refused"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true MOCK_SCHEMA=unknown)
run_script tenant-a
assert_rc 1
assert_no_writes
assert_output "names the unexpected schema" "Unrecognised NudgeConfig from/to schema"

begin_case "unreadable schema fails closed"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true MOCK_SCHEMA=fail)
run_script tenant-a
assert_rc 1
assert_no_writes
assert_output "explains it could not read the schema" "Cannot read the NudgeConfig schema"

begin_case "dry-run is refused on the stale schema too"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true MOCK_SCHEMA=string)
run_script --dry-run tenant-a
assert_rc 1
assert_output "names the stale schema" "still has string from/to"

begin_case "existing string-shape config is converted in place, relationships kept"
use_config string-shape
use_components components-new-edge.json
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "2" "kept the legacy edge and added the new one"
assert_file_contains_json "$written" '.spec.nudges[0].from | type' "object" "converted from to an object"
assert_file_contains_json "$written" '.spec.nudges[0].from.component' "comp1" "kept the from component"
assert_file_contains_json "$written" '.spec.nudges[0].from.version' "" "from.version is empty"
assert_file_contains_json "$written" '.spec.nudges[0].to.component' "comp2" "kept the to component"
assert_file_contains_json "$written" '.spec.nudges[0].mode' "immediate" "kept the mode"
assert_output "reports the conversion" "1 legacy entries converted"
assert_call_count "one replace" 1 replace

begin_case "string-shape config with nothing new is still converted"
use_config string-shape
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "1" "kept the single relationship"
assert_file_contains_json "$written" '.spec.nudges[0].to.component' "comp2" "kept the to component"
assert_file_contains_json "$written" '.spec.nudges[0].to | type' "object" "converted the to field"

begin_case "dry-run reports the conversion without writing"
use_config string-shape
run_script --dry-run tenant-a
assert_rc 0
assert_no_writes
assert_output "says it would convert the legacy entry" "Would CONVERT 1 legacy string from/to entr"

begin_case "legacy appstudio relationships are copied into a new konflux-ci.dev config"
use_config none
use_appstudio_config
use_components components-new-edge.json
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "3" "copied the legacy edge next to the build-nudges-ref edges"
assert_file_contains_json "$written" '[.spec.nudges[] | select(.from.component=="comp3" and .to.component=="comp2") | .mode] | join(",")' "validated" "kept the legacy mode"
assert_file_contains_json "$written" '[.spec.nudges[] | select(.from.component=="comp3" and .to.component=="comp2") | .to.version] | join(",")' "" "copied edge is version-aware"
assert_output "says it copied the legacy relationships" "copying them"
assert_call_count "never deleted the legacy object" 0 delete

begin_case "legacy appstudio relationships are merged into an existing konflux-ci.dev config"
use_config string-shape
use_appstudio_config
use_components components-new-edge.json
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "3" "converted the existing edge and added both others"
assert_file_contains_json "$written" '[.spec.nudges[] | .from | type] | unique | join(",")' "object" "every from is an object"
assert_call_count "never deleted the legacy object" 0 delete

begin_case "namespace without build-nudges-ref still copies its legacy NudgeConfig"
use_config none
use_appstudio_config
use_components components-no-refs.json
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
run_script tenant-a
assert_rc 0
written="$FIXTURE_DIR/last-written.json"
assert_file_contains_json "$written" '.spec.nudges | length' "1" "wrote the legacy relationship"
assert_file_contains_json "$written" '.spec.nudges[0].from.component' "comp3" "from is the legacy from"

begin_case "oversized edge list does not hit the argv limit"
use_config none
EXTRA_ENV=(MOCK_NC_NOT_FOUND=true)
# A 1500-component chain (1499 edges, ~155 KiB of JSON): passing it through
# --argjson used to fail with "Argument list too long" at the ~128 KiB
# per-argument kernel limit (seen live on rhoai-tenant, 708 edges).
jq -cn '{apiVersion:"appstudio.redhat.com/v1beta1",kind:"ComponentList",items:[
  range(1;1501) as $i |
  {metadata:{name:("big-"+($i|tostring)),namespace:"tenant-a"},
   spec:(if $i < 1500 then {"build-nudges-ref":[("big-"+($i+1|tostring))]} else {} end)}
]}' > "$FIXTURE_DIR/components.json"
run_script --dry-run tenant-a
assert_rc 0
assert_no_writes
assert_output "would create the big edge list" "Would CREATE NudgeConfig in tenant-a with 1499 entries"

begin_case "rollback ignores the schema shape"
use_config created
EXTRA_ENV=(MOCK_SCHEMA=string)
run_script --rollback --backup-dir "$BACKUP_DIR" tenant-a
assert_rc 0
assert_call_count "deleted the NudgeConfig" 1 delete
assert_call_count "never needed to explain the schema" 0 explain
assert_output "deletes konflux-ci.dev/nudgeconfigs" "rolled-back"

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
echo ""
echo "─────────────────────────────────────────────"
echo "passed: $PASS   failed: $FAIL"
if [[ "$FAIL" -gt 0 ]]; then
  echo ""
  echo "failures:"
  printf '  - %s\n' "${FAILURES[@]}"
  exit 1
fi
exit 0
