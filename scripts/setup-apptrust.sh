#!/usr/bin/env bash
# OPTIONAL: provisions the AppTrust example on top of the basic pipeline.
# Requires the AppTrust entitlement (not needed for the basic pipeline).
# Run scripts/setup-platform.sh first. Idempotent; never deletes anything.
#
# Creates:
#   - npm QA and PROD repositories, mapped to the QA and PROD stages, so an application
#     version that holds the npm package and the image can be promoted as one unit
#   - lifecycle promote stages DEV -> QA (release into PROD)
#   - the AppTrust application
#   - Unified Policy rules for the evidence the basic pipeline already produces
#   - gates: QA entry in WARNING mode, PROD release in BLOCK mode
set -euo pipefail

SID="${JF_SERVER_ID:-tomjpd2}"
PROJECT="devsecops"
APP_KEY="devsecops-node-api"

jf_api() { jf api --server-id "$SID" "$@"; }
log() { echo "[setup-apptrust] $*" >&2; }

# --- 1. npm QA and PROD repositories (the basic pipeline only promotes the image) ---
repo_exists() { jf_api "/artifactory/api/repositories/$1" 2>/dev/null | jq -e '.key' >/dev/null 2>&1; }

create_stage_repo() {
  local key="$1" env="$2"
  if repo_exists "$key"; then
    log "Repository ${key} already exists"
  else
    log "Creating ${key}..."
    jf_api -X PUT "/artifactory/api/repositories/${key}" \
      -H "Content-Type: application/json" \
      -d "{\"key\": \"${key}\", \"rclass\": \"local\", \"packageType\": \"npm\", \"projectKey\": \"${PROJECT}\"}"
  fi
  jf_api -X POST "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{\"environments\": [\"${env}\"]}"
  jf_api -X POST "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d '{"xrayIndex": true}' >/dev/null
}

create_stage_repo "${PROJECT}-npm-qa-local" "QA"
create_stage_repo "${PROJECT}-npm-prod-local" "PROD"

# --- 2. Lifecycle promote stages ---
log "Setting promote_stages for ${PROJECT}..."
jf_api -X PATCH "/access/api/v2/lifecycle/?project_key=${PROJECT}" \
  -H "Content-Type: application/json" \
  -d "{\"project_key\": \"${PROJECT}\", \"promote_stages\": [\"DEV\", \"QA\"]}" >/dev/null

# --- 3. AppTrust application ---
if jf_api "/apptrust/api/v1/applications/${APP_KEY}" 2>/dev/null | jq -e '.application_key' >/dev/null 2>&1; then
  log "AppTrust application ${APP_KEY} already exists"
else
  log "Creating AppTrust application ${APP_KEY}..."
  jf apptrust app-create "$APP_KEY" \
    --server-id "$SID" \
    --project="$PROJECT" \
    --application-name="DevSecOps Node API" \
    --desc="DevSecOps showcase Node.js API" \
    --business-criticality=high \
    --maturity-level=production
fi

# --- 4. Unified Policy rules: evidence the basic pipeline already attaches ---
# Template 1007 = "evidence with this predicate type exists on the resource".
find_rule_id() {
  jf_api /unifiedpolicy/api/v1/rules 2>/dev/null \
    | jq -r --arg n "$1" '(.items // .)[]? | select(.name == $n) | .id' | head -1
}

ensure_rule() {
  local name="$1" predicate="$2" existing
  existing=$(find_rule_id "$name")
  if [[ -n "$existing" && "$existing" != "null" ]]; then
    log "Rule ${name} already exists"
    echo "$existing"
    return
  fi
  log "Creating rule ${name}..."
  jf_api -X POST /unifiedpolicy/api/v1/rules \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"${name}\",
      \"description\": \"Requires evidence predicate ${predicate}\",
      \"is_custom\": true,
      \"template_id\": \"1007\",
      \"parameters\": [{\"name\": \"predicateType\", \"value\": \"${predicate}\"}]
    }" | jq -r '.id'
}

SLSA_RULE=$(ensure_rule "${PROJECT}-require-slsa-provenance" "https://slsa.dev/provenance/v1" | tail -1)
TEST_RULE=$(ensure_rule "${PROJECT}-require-test-results" "https://jfrog.com/evidence/test-results/v1" | tail -1)

# --- 5. Gates: warn on QA entry, block on PROD release ---
ensure_policy() {
  local name="$1" stage="$2" gate="$3" mode="$4" rule_id="$5"
  if jf_api "/unifiedpolicy/api/v1/policies?projectKey=${PROJECT}" 2>/dev/null \
    | jq -e --arg n "$name" '(.items // .)[]? | select(.name == $n)' >/dev/null 2>&1; then
    log "Policy ${name} already exists"
    return
  fi
  log "Creating policy ${name} (${stage} ${gate}, ${mode})..."
  jf_api -X POST /unifiedpolicy/api/v1/policies \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"${name}\",
      \"description\": \"AppTrust example: ${stage} ${gate} gate in ${mode} mode\",
      \"action\": {\"type\": \"certify_to_gate\", \"stage\": {\"key\": \"${stage}\", \"gate\": \"${gate}\"}},
      \"enabled\": true,
      \"mode\": \"${mode}\",
      \"rule_ids\": [\"${rule_id}\"],
      \"scope\": {\"type\": \"project\", \"project_keys\": [\"${PROJECT}\"]}
    }" >/dev/null
}

ensure_policy "${PROJECT}-qa-entry-slsa-gate"        "QA"   "entry"   "warning" "$SLSA_RULE"
ensure_policy "${PROJECT}-qa-entry-test-gate"        "QA"   "entry"   "warning" "$TEST_RULE"
ensure_policy "${PROJECT}-prod-release-slsa-gate"    "PROD" "release" "block"   "$SLSA_RULE"
ensure_policy "${PROJECT}-prod-release-test-gate"    "PROD" "release" "block"   "$TEST_RULE"

log "Done. AppTrust example ready for project ${PROJECT} on ${SID}."
log "Note: an older ${PROJECT}-prod-release-sarif-gate (warning) may remain from the first version of this demo."
