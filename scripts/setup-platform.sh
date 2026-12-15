#!/usr/bin/env bash
# Idempotent provisioning for the devsecops JFrog Project on tomjpd2.
# Entitlements used: Artifactory, Xray (SCA), Projects, Evidence. No AppTrust or Advanced Security.
set -euo pipefail

SID="${JF_SERVER_ID:-tomjpd2}"
PROJECT="devsecops"
BUILD_NAME="devsecops-node-api"

jf_api() {
  jf api --server-id "$SID" "$@"
}

log() { echo "[setup-platform] $*" >&2; }

# --- 1. Project ---
log "Creating project ${PROJECT}..."
if jf_api "/access/api/v1/projects/${PROJECT}" 2>/dev/null | jq -e '.project_key' >/dev/null 2>&1; then
  log "Project ${PROJECT} already exists"
else
  jf_api -X POST /access/api/v1/projects \
    -H "Content-Type: application/json" \
    -d "{
      \"project_key\": \"${PROJECT}\",
      \"display_name\": \"DevSecOps Showcase\",
      \"description\": \"JFrog Platform DevSecOps technical showcase\",
      \"admin_privileges\": {
        \"manage_members\": true,
        \"manage_resources\": true,
        \"manage_security_assets\": true,
        \"index_resources\": true,
        \"allow_ignore_rules\": true
      },
      \"storage_quota_bytes\": 10737418240
    }" || true
fi

# --- 2. Repositories ---
# Repository PUT returns 400 when the key exists, so skip repos that are already there.
repo_exists() {
  jf_api "/artifactory/api/repositories/$1" 2>/dev/null | jq -e '.key' >/dev/null 2>&1
}

create_remote_npm() {
  local key="$1"
  if repo_exists "$key"; then log "Repository ${key} already exists"; return; fi
  jf_api -X PUT "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{
      \"key\": \"${key}\",
      \"rclass\": \"remote\",
      \"packageType\": \"npm\",
      \"url\": \"https://registry.npmjs.org\",
      \"projectKey\": \"${PROJECT}\",
      \"enableNpmSupport\": true
    }"
}

create_remote_docker() {
  local key="$1"
  if repo_exists "$key"; then log "Repository ${key} already exists"; return; fi
  jf_api -X PUT "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{
      \"key\": \"${key}\",
      \"rclass\": \"remote\",
      \"packageType\": \"docker\",
      \"url\": \"https://registry-1.docker.io\",
      \"projectKey\": \"${PROJECT}\",
      \"enableDockerSupport\": true,
      \"dockerApiVersion\": \"V2\"
    }"
}

create_local() {
  local key="$1" pkg="$2"
  if repo_exists "$key"; then log "Repository ${key} already exists"; return; fi
  jf_api -X PUT "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{
      \"key\": \"${key}\",
      \"rclass\": \"local\",
      \"packageType\": \"${pkg}\",
      \"projectKey\": \"${PROJECT}\"
    }"
}

create_virtual() {
  local key="$1" pkg="$2" repos_json="$3"
  if repo_exists "$key"; then log "Repository ${key} already exists"; return; fi
  jf_api -X PUT "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{
      \"key\": \"${key}\",
      \"rclass\": \"virtual\",
      \"packageType\": \"${pkg}\",
      \"projectKey\": \"${PROJECT}\",
      \"repositories\": ${repos_json}
    }"
}

log "Creating repositories..."
create_remote_npm "${PROJECT}-npm-remote"
create_remote_docker "${PROJECT}-docker-remote"
create_local "${PROJECT}-npm-dev-local" "npm"
create_local "${PROJECT}-npm-qa-local" "npm"
create_local "${PROJECT}-npm-prod-local" "npm"
create_local "${PROJECT}-docker-dev-local" "docker"
create_local "${PROJECT}-docker-qa-local" "docker"
create_local "${PROJECT}-docker-prod-local" "docker"
create_virtual "${PROJECT}-npm-virtual" "npm" \
  "[\"${PROJECT}-npm-dev-local\", \"${PROJECT}-npm-remote\"]"
create_virtual "${PROJECT}-docker-virtual" "docker" \
  "[\"${PROJECT}-docker-dev-local\", \"${PROJECT}-docker-remote\"]"

mark_curated() {
  local key="$1"
  log "Marking ${key} curated + indexed..."
  jf_api -X POST "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d '{"curated": true, "xrayIndex": true}' || true
  jf_api "/artifactory/api/repositories/${key}" | jq -c "{key, curated, xrayIndex}"
}

mark_curated "${PROJECT}-npm-remote"
mark_curated "${PROJECT}-docker-remote"

# --- 3. Stage mapping ---
set_environments() {
  local key="$1" envs_json="$2"
  log "Mapping ${key} -> ${envs_json}"
  jf_api -X POST "/artifactory/api/repositories/${key}" \
    -H "Content-Type: application/json" \
    -d "{\"environments\": ${envs_json}}"
}

set_environments "${PROJECT}-npm-dev-local" '["DEV"]'
set_environments "${PROJECT}-npm-qa-local" '["QA"]'
set_environments "${PROJECT}-npm-prod-local" '["PROD"]'
set_environments "${PROJECT}-docker-dev-local" '["DEV"]'
set_environments "${PROJECT}-docker-qa-local" '["QA"]'
set_environments "${PROJECT}-docker-prod-local" '["PROD"]'

# --- 4. Xray indexing ---
index_repo() {
  local repo="$1"
  log "Indexing repo ${repo}..."
  local cur
  cur=$(jf_api "/xray/api/v1/repos_config/${repo}" 2>/dev/null || echo '{}')
  if echo "$cur" | jq -e '.repo_name' >/dev/null 2>&1; then
    :
  else
    cur=$(echo "$cur" | jq --arg r "$repo" '{repo_name: $r, repo_config: {}}')
  fi
  local payload
  payload=$(echo "$cur" | jq '.repo_config.retention_in_days = 90')
  jf_api -X PUT /xray/api/v1/repos_config \
    -H "Content-Type: application/json" \
    -d "$payload"
}

for repo in \
  "${PROJECT}-npm-remote" "${PROJECT}-npm-dev-local" "${PROJECT}-npm-qa-local" \
  "${PROJECT}-npm-prod-local" "${PROJECT}-npm-virtual" \
  "${PROJECT}-docker-remote" "${PROJECT}-docker-dev-local" \
  "${PROJECT}-docker-qa-local" "${PROJECT}-docker-prod-local" \
  "${PROJECT}-docker-virtual"; do
  index_repo "$repo"
done

log "Indexing build ${BUILD_NAME}..."
CUR=$(jf_api "/xray/api/v1/binMgr/default/builds?projectKey=${PROJECT}")
NEW=$(echo "$CUR" | jq --arg b "$BUILD_NAME" \
  'if (.indexed_builds // []) | index($b) then . else .indexed_builds = ((.indexed_builds // []) + [$b]) end')
jf_api -X PUT "/xray/api/v1/binMgr/default/builds?projectKey=${PROJECT}" \
  -H "Content-Type: application/json" \
  -d "$NEW"

# --- 5. Xray observe-only policy + watches ---
POLICY_NAME="${PROJECT}-observe-only-policy"
REPO_WATCH="${PROJECT}-repo-watch"
BUILD_WATCH="${PROJECT}-build-watch"

if jf_api "/xray/api/v2/policies/${POLICY_NAME}?projectKey=${PROJECT}" 2>/dev/null | jq -e '.name' >/dev/null 2>&1; then
  log "Policy ${POLICY_NAME} already exists"
else
  log "Creating observe-only Xray policy..."
  jf_api -X POST "/xray/api/v2/policies?projectKey=${PROJECT}" \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"${POLICY_NAME}\",
      \"description\": \"Records High+ violations. Observe-only: no blocking actions.\",
      \"type\": \"security\",
      \"rules\": [{
        \"name\": \"high-and-above-observe\",
        \"criteria\": {\"min_severity\": \"High\"},
        \"actions\": {},
        \"priority\": 1
      }]
    }" || jf_api -X POST "/xray/api/v2/policies?projectKey=${PROJECT}" \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"${POLICY_NAME}\",
      \"description\": \"Records High+ violations. Observe-only: notify only.\",
      \"type\": \"security\",
      \"rules\": [{
        \"name\": \"high-and-above-observe\",
        \"criteria\": {\"min_severity\": \"High\"},
        \"actions\": {\"notify_watch_recipients\": true},
        \"priority\": 1
      }]
    }"
fi

create_watch() {
  local name="$1" body="$2"
  if jf_api "/xray/api/v2/watches/${name}?projectKey=${PROJECT}" 2>/dev/null | jq -e '.general_data.name' >/dev/null 2>&1; then
    log "Watch ${name} already exists"
  else
    log "Creating watch ${name}..."
    jf_api -X POST "/xray/api/v2/watches?projectKey=${PROJECT}" \
      -H "Content-Type: application/json" \
      -d "$body"
  fi
}

create_watch "${REPO_WATCH}" "{
  \"general_data\": {
    \"name\": \"${REPO_WATCH}\",
    \"description\": \"DevSecOps repository watch (observe-only)\",
    \"active\": true
  },
  \"project_resources\": {
    \"resources\": [{\"type\": \"all-repos\", \"name\": \"All Repositories\"}]
  },
  \"assigned_policies\": [{\"name\": \"${POLICY_NAME}\", \"type\": \"security\"}]
}"

create_watch "${BUILD_WATCH}" "{
  \"general_data\": {
    \"name\": \"${BUILD_WATCH}\",
    \"description\": \"DevSecOps build watch (observe-only)\",
    \"active\": true
  },
  \"project_resources\": {
    \"resources\": [{
      \"type\": \"all-builds\",
      \"name\": \"All Builds\",
      \"bin_mgr_id\": \"default\",
      \"build_repo\": \"${PROJECT}-build-info\"
    }]
  },
  \"assigned_policies\": [{\"name\": \"${POLICY_NAME}\", \"type\": \"security\"}]
}"

# --- 5b. Xray gate policy + build watch (blocks on Critical) ---
# Observe-only policy above records High+. This one fails the build on Critical
# only, so the pipeline's promotion step can depend on a clean build scan.
# skip_base_image: findings inherited from the container base image do not fail the
# gate (the team that builds the app cannot fix them). The observe-only policy has no
# skip, so base-image findings are still reported. Needs Base Image Detection (SBOM
# service) and the base image scanned by Xray on the same platform.
GATE_POLICY="${PROJECT}-critical-gate-policy"
GATE_WATCH="${PROJECT}-build-gate-watch"

if jf_api "/xray/api/v2/policies/${GATE_POLICY}?projectKey=${PROJECT}" 2>/dev/null | jq -e '.name' >/dev/null 2>&1; then
  log "Policy ${GATE_POLICY} already exists"
else
  log "Creating Critical gate policy (fail_build)..."
  jf_api -X POST "/xray/api/v2/policies?projectKey=${PROJECT}" \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"${GATE_POLICY}\",
      \"description\": \"Fails the build on Critical vulnerabilities. High and below are reported by the observe-only policy.\",
      \"type\": \"security\",
      \"rules\": [{
        \"name\": \"critical-fail-build\",
        \"criteria\": {\"min_severity\": \"Critical\", \"skip_base_image\": true},
        \"actions\": {\"fail_build\": true},
        \"priority\": 1
      }]
    }"
fi

create_watch "${GATE_WATCH}" "{
  \"general_data\": {
    \"name\": \"${GATE_WATCH}\",
    \"description\": \"Build gate: fail on Critical\",
    \"active\": true
  },
  \"project_resources\": {
    \"resources\": [{
      \"type\": \"all-builds\",
      \"name\": \"All Builds\",
      \"bin_mgr_id\": \"default\",
      \"build_repo\": \"${PROJECT}-build-info\"
    }]
  },
  \"assigned_policies\": [{\"name\": \"${GATE_POLICY}\", \"type\": \"security\"}]
}"

# --- 6. Retention: DEV cleanup policy (created disabled, manual run only) ---
# Deletes DEV-stage npm and Docker packages older than 30 days, always keeping the
# 3 most recent versions. Promoted copies live in QA and PROD repos and are out of
# scope. includedProjects stays empty: a project-level policy (projectKey) rejects it.
# No cron expression, so it only runs when triggered by hand, and it stays
# disabled. Preview first:
#   jf api --server-id "$SID" -X PUT \
#     "/artifactory/api/cleanup/packages/policies/devsecops-dev-cleanup/run?dryRun=true"
CLEANUP_POLICY="${PROJECT}-dev-cleanup"
if jf_api "/artifactory/api/cleanup/packages/policies/${CLEANUP_POLICY}" 2>/dev/null | jq -e '.key' >/dev/null 2>&1; then
  log "Cleanup policy ${CLEANUP_POLICY} already exists"
else
  log "Creating cleanup policy ${CLEANUP_POLICY} (disabled)..."
  jf_api -X POST "/artifactory/api/cleanup/packages/policies/${CLEANUP_POLICY}" \
    -H "Content-Type: application/json" \
    -d "{
      \"key\": \"${CLEANUP_POLICY}\",
      \"description\": \"DEV stage: delete packages older than 30 days, keep the 3 newest versions\",
      \"projectKey\": \"${PROJECT}\",
      \"itemType\": \"package\",
      \"enabled\": false,
      \"skipTrashcan\": false,
      \"searchCriteria\": {
        \"packageTypes\": [\"npm\", \"docker\"],
        \"repos\": [\"${PROJECT}-npm-dev-local\", \"${PROJECT}-docker-dev-local\"],
        \"includedPackages\": [\"**\"],
        \"includedStages\": [\"DEV\"],
        \"includedProjects\": [],
        \"includeAllStages\": false,
        \"createdBeforeInDays\": 30,
        \"keepLastNVersions\": 3
      }
    }" || { log "Cleanup policy create failed; check Artifactory version (7.111+ for *InDays) and scope"; exit 1; }
fi


# --- 7. Curation waivers for Docker base image (node:20-alpine) ---
# SANDBOX ONLY. Curation is not part of every customer entitlement; the demo
# pipeline does not depend on it, but this sandbox's curated Docker remote does.
# Official Docker Hub images are cataloged as library/node. Without waivers,
# block-unlicensed / block-immature / block-critical-cves policies block the
# base layer; Docker then reports a misleading "manifest not found" through
# the virtual repo.
ensure_docker_base_waivers() {
  local policy_id="$1"
  local policy_name="$2"
  local condition_id="$3"

  log "Ensuring Docker base-image waivers on ${policy_name}..."
  local cur
  cur=$(jf_api "/xray/api/v1/curation/policies/${policy_id}" 2>/dev/null || echo '{}')

  local payload
  payload=$(echo "$cur" | jq \
    --arg name "$policy_name" \
    --arg cond "$condition_id" \
    --arg reason "DevSecOps demo base image (library/node:20-alpine)" \
    '{
      name: $name,
      scope: "all_repos",
      policy_action: "block",
      condition_id: $cond,
      waiver_request_config: "auto_approved",
      waivers: (
        (.waivers // [])
        | map(select(.id != null) | {id, pkg_type, pkg_name, all_versions, pkg_versions, justification})
        | . + [
            {pkg_type: "Docker", pkg_name: "library/node", all_versions: true, justification: $reason},
            {pkg_type: "Docker", pkg_name: "node", all_versions: true, justification: $reason}
          ]
        | unique_by(.pkg_name)
      )
    }')

  jf_api -X PUT "/xray/api/v1/curation/policies/${policy_id}" \
    -H "Content-Type: application/json" \
    -d "$payload" >/dev/null
}

ensure_docker_base_waivers "6" "block-unlicensed" "8"
ensure_docker_base_waivers "5" "block-immature" "14"
ensure_docker_base_waivers "4" "block-critical-cves" "3"

# Demo-only waiver: the "inject_vulnerable_dependency" CI switch adds minimist@1.2.5
# (Critical CVE-2021-44906). Without a waiver, Curation blocks it at install and the run
# never reaches the Xray build gate. Waives that single version, nothing else.
ensure_npm_demo_waiver() {
  local policy_id="$1" policy_name="$2" condition_id="$3"

  log "Ensuring minimist@1.2.5 demo waiver on ${policy_name}..."
  local cur payload
  cur=$(jf_api "/xray/api/v1/curation/policies/${policy_id}" 2>/dev/null || echo '{}')
  payload=$(echo "$cur" | jq \
    --arg name "$policy_name" \
    --arg cond "$condition_id" \
    --arg reason "Demo: lets the Xray build gate demonstrate a blocked promotion (minimist 1.2.5)" \
    '{
      name: $name,
      scope: "all_repos",
      policy_action: "block",
      condition_id: $cond,
      waiver_request_config: "auto_approved",
      waivers: (
        (.waivers // [])
        | map(select(.id != null) | {id, pkg_type, pkg_name, all_versions, pkg_versions, justification})
        | . + [{pkg_type: "npm", pkg_name: "minimist", all_versions: false, pkg_versions: ["1.2.5"], justification: $reason}]
        | unique_by(.pkg_name)
      )
    }')
  jf_api -X PUT "/xray/api/v1/curation/policies/${policy_id}" \
    -H "Content-Type: application/json" \
    -d "$payload" >/dev/null
}

ensure_npm_demo_waiver "4" "block-critical-cves" "3"


# --- 8. Seed approved base image into docker-dev-local ---
# CI OIDC identities can read dev-local but may not pull uncached images through
# the curated remote. The virtual repo checks dev-local first, so seeding here
# lets jf docker pull/build resolve library/node:20-alpine without Docker Hub.
# Publish linux/amd64 + linux/arm64 so GHA (amd64) and local dev (arm64) both work.
seed_docker_base_image() {
  local registry="${JF_DOCKER_REGISTRY:-tomjpd2.jfrog.io}"
  local source="${registry}/${PROJECT}-docker-remote/library/node:20-alpine"
  local target="${registry}/${PROJECT}-docker-dev-local/library/node:20-alpine"

  log "Seeding multi-arch base image into ${PROJECT}-docker-dev-local..."
  jf docker login "${registry}" >/dev/null 2>&1 || true
  docker buildx imagetools create \
    -t "${target}" "${source}" \
    --platform linux/amd64,linux/arm64
}

seed_docker_base_image

log "Done. Project ${PROJECT} is ready on ${SID}."
