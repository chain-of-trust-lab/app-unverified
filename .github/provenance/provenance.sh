#!/usr/bin/env bash
# Provenance credentials of the Delivery Pipeline (https://chain-of-trust-lab.github.io/contexts/provenance/v1).
#
# Every step asks the project agent for the credential its own step follows, verifies it, does its work, and then
# offers the project agent its own credential, linked to the one it verified. The project controller decides what to
# accept and what to show (github.com/chain-of-trust-lab/project-controller). This script runs on the runner host,
# never in a container job: it calls the stage's own agent through /etc/agent/url and /etc/agent/admin-api-key.
#
#   provenance.sh await       <Type> <out.json> [<artifact digest>]   wait up to PROVENANCE_AWAIT_TIMEOUT for a
#                                                                     credential that a person issues, then verify it
#   provenance.sh predecessor <Type> <out.json> [<artifact digest>]   the same, waiting up to PROVENANCE_TIMEOUT
#   provenance.sh chain       <out.json>                              Deploy Gate: wait for the approved chain and
#                                                                     verify all of it, in order, into a JSON array
#   provenance.sh issue       <Type> <predecessor.json> <fields> [<out.json>]
#                                                                     build the next credential, offer it to the
#                                                                     project agent and wait for its decision
#   provenance.sh digest      <credential.json>                       sha256 of the RFC 8785 canonical JSON
#
# <Type> is a step credential type such as PackageBuiltCredential. <artifact digest> (sha256:<hex>) is the digest of
# the artifact the job holds, which the credential must name. <fields> is a JSON object with the step's own fields:
# for a build, the new artifact (id, type, name, digest) and its digests; otherwise result, reportDigest, location,
# registry or environment. The artifact of any other step, the build inputs, step, previousCredential and
# pipelineRun come from the predecessor and the run, so a job cannot get them wrong.
#
# Environment: ORGANIZATION_DID (the trust anchor: role credentials count only if this DID issued them) and the
# GitHub Actions variables of the run. The agent key never reaches the log, the process list or a file outside
# RUNNER_TEMP.
set -euo pipefail

readonly CONTEXTS=https://chain-of-trust-lab.github.io/contexts
readonly AGENT_DIR=${PROVENANCE_AGENT_DIR:-/etc/agent}
TIMEOUT=${PROVENANCE_TIMEOUT:-300}
AWAIT_TIMEOUT=${PROVENANCE_AWAIT_TIMEOUT:-3600}
INTERVAL=${PROVENANCE_POLL_INTERVAL:-15}

fail() {
  local line
  while IFS= read -r line; do echo "::error::$line" >&2; done <<<"$*"
  exit 1
}

usage() {
  sed -n '9,17p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1
}

# the credential digest of provenance/v1: sha256 of the RFC 8785 canonical JSON, proof included. For these
# credentials (strings, objects and arrays only, ASCII keys) jq's sorted compact output is the same bytes.
credential_digest() {
  local hex
  hex=$(jq -cjS . "$1" | sha256)
  echo "sha256:$hex"
}

new_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; else uuidgen | tr 'A-F' 'a-f'; fi
}

# --- the run ---------------------------------------------------------------------------------------------------------

# pipelineRun as every credential of this run must name it. The workflow digest is the sha256 of the workflow file in
# the commit that runs, read from git, so the workspace cannot change it.
pipeline_run() {
  local var workflow commit digest
  for var in GITHUB_SERVER_URL GITHUB_REPOSITORY GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_SHA GITHUB_WORKFLOW_REF GITHUB_WORKSPACE; do
    [ -n "${!var:-}" ] || fail "$var is not set: run this script in a GitHub Actions job"
  done
  workflow=${GITHUB_WORKFLOW_REF#*/*/}
  workflow=${workflow%%@*}
  commit=${GITHUB_WORKFLOW_SHA:-$GITHUB_SHA}
  git -C "$GITHUB_WORKSPACE" cat-file -e "$commit:$workflow" 2>/dev/null \
    || fail "cannot read $workflow at $commit: check out the commit (actions/checkout) before running this script"
  digest=$(git -C "$GITHUB_WORKSPACE" cat-file blob "$commit:$workflow" | sha256)
  jq -cn --arg server "$GITHUB_SERVER_URL" --arg repository "$GITHUB_REPOSITORY" --arg run "$GITHUB_RUN_ID" \
    --arg attempt "$GITHUB_RUN_ATTEMPT" --arg workflow "$workflow" --arg digest "sha256:$digest" '{
      id: "\($server)/\($repository)/actions/runs/\($run)/attempts/\($attempt)",
      repository: "\($server)/\($repository)",
      workflow: $workflow,
      workflowDigest: $digest,
      runId: $run,
      runAttempt: $attempt
    }'
}

organization() {
  [ -n "${ORGANIZATION_DID:-}" ] \
    || fail "ORGANIZATION_DID is not set: set the repository variable ORGANIZATION_DID to the organization's did:sov DID, the issuer of the role credentials"
  [[ $ORGANIZATION_DID =~ ^did:sov:[1-9A-HJ-NP-Za-km-z]{21,22}$ ]] \
    || fail "ORGANIZATION_DID '$ORGANIZATION_DID' is not a did:sov DID"
  echo "$ORGANIZATION_DID"
}

# --- the agent -------------------------------------------------------------------------------------------------------

# the key goes into a header file that only this job can read, so it never shows up in a process list or the log
open_agent() {
  [ -s "$AGENT_DIR/url" ] || fail "$AGENT_DIR/url is missing or empty: is this the runner host (not a container job)?"
  [ -r "$AGENT_DIR/admin-api-key" ] || fail "$AGENT_DIR/admin-api-key is not readable by $(id -un)"
  AGENT_URL=$(cat "$AGENT_DIR/url")
  WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/provenance.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
  if [ "${GITHUB_ACTIONS:-}" = true ]; then echo "::add-mask::$(cat "$AGENT_DIR/admin-api-key")"; fi
  (umask 077 && printf 'X-API-Key: %s\n' "$(cat "$AGENT_DIR/admin-api-key")" >"$WORK/headers")
}

# agent METHOD PATH: calls the admin API, with the request body on stdin for anything but GET and DELETE
agent() {
  local method=$1 path=$2 status
  local args=(-sS --max-time 30 -H @"$WORK/headers" -X "$method" -o "$WORK/response" -w '%{http_code}')
  case $method in
    GET | DELETE) ;;
    *) args+=(-H 'Content-Type: application/json' --data-binary @-) ;;
  esac
  status=$(curl "${args[@]}" "$AGENT_URL$path") || fail "cannot reach the agent at $AGENT_URL ($method $path)"
  case $status in
    2??) cat "$WORK/response" ;;
    *) fail "the agent answered $method $path with HTTP $status: $(head -c 500 "$WORK/response")" ;;
  esac
}

own_did() {
  local did
  did=$(agent GET /wallet/did/public | jq -r '.result.did // empty')
  [ -n "$did" ] || fail "the agent has no public DID"
  echo "did:sov:${did#did:sov:}"
}

# the newest active connection to the project agent, which ../network/04.bootstrap names "project"
project_connection() {
  local connection
  connection=$(agent GET '/connections?alias=project' \
    | jq -c '[.results[] | select(.state == "active" or .state == "completed")] | max_by(.created_at) // empty')
  [ -n "$connection" ] || fail "the agent has no active connection to the project agent (run ../network/04.bootstrap)"
  CONNECTION_ID=$(jq -r .connection_id <<<"$connection")
  PROJECT_DID=$(jq -r '.their_public_did // empty' <<<"$connection")
  [ -n "$PROJECT_DID" ] || fail "the project connection does not show the project agent's public DID"
  PROJECT_DID="did:sov:${PROJECT_DID#did:sov:}"
}

# --- the rules of provenance/v1 --------------------------------------------------------------------------------------

# shellcheck disable=SC2016 # jq code, not shell
readonly JQ_RULES='
def steps: {
  "SourceCommittedCredential":  {step: "commit",          role: "AuthorizedMaintainer", artifact: "SourceRevision"},
  "PackageBuiltCredential":     {step: "build-package",   role: "Builder",         artifact: "Package",         follows: "SourceCommittedCredential",  build: true},
  "PackageTestedCredential":    {step: "test-package",    role: "Tester",          artifact: "Package",         follows: "PackageBuiltCredential"},
  "PackagePublishedCredential": {step: "deliver-package", role: "Publisher",       artifact: "Package",         follows: "PackageTestedCredential"},
  "ImageBuiltCredential":       {step: "build-image",     role: "Builder",         artifact: "DeployableImage", follows: "PackagePublishedCredential", build: true},
  "ImageTestedCredential":      {step: "test-image",      role: "Tester",          artifact: "DeployableImage", follows: "ImageBuiltCredential"},
  "ImagePublishedCredential":   {step: "deliver-image",   role: "Publisher",       artifact: "DeployableImage", follows: "ImageTestedCredential"},
  "ImageApprovedCredential":    {step: "approve",         role: "ReleaseApprover", artifact: "DeployableImage", follows: "ImagePublishedCredential"},
  "ImageDeployedCredential":    {step: "deploy",          role: "DeployGate",      artifact: "DeployableImage", follows: "ImageApprovedCredential"}
};
def chain_types: ["SourceCommittedCredential", "PackageBuiltCredential", "PackageTestedCredential",
  "PackagePublishedCredential", "ImageBuiltCredential", "ImageTestedCredential", "ImagePublishedCredential",
  "ImageApprovedCredential"];
def list: if type == "array" then . elif . == null then [] else [.] end;
def id_of: if type == "object" then .id else . end;
def types: .type | list;
def step_type: [types[] | select(steps[.] != null)] | if length == 1 then .[0] else null end;
def artifact: .credentialSubject | {id, type: (.type | list | .[0]), name, digest};
def signer: (.proof | list | .[0].verificationMethod // "") | split("#")[0];
def repository_of: sub(":[A-Za-z0-9_.-]+$"; "");

# the errors of one provenance credential that should be of type $expected, against the role credentials $roles
def check($expected; $roles):
  . as $c | step_type as $t | (.issuer | id_of) as $issuer | steps[$expected] as $rule | .credentialSubject as $s
  | if $t != $expected then "expected a \($expected), got \($t // (types | join(", ")))"
    else
      (if $s.pipelineRun != $run then
        "\($t) \(.id) names another pipeline run: \($s.pipelineRun | tojson), this run is \($run | tojson)" else empty end),
      (if (artifact.type) != $rule.artifact then "\($t) \(.id) is about a \(artifact.type), not a \($rule.artifact)" else empty end),
      (if signer != $issuer then "\($t) \(.id) is signed by \(signer), not by its issuer \($issuer)" else empty end),
      (if any($roles[]; (.issuer | id_of) == $org and .credentialSubject.id == $issuer
            and .credentialSubject.role == $rule.role and .credentialSubject.scope == $run.repository) | not
       then "\($t) \(.id): the presentation holds no \($rule.role) role credential from \($org) for its issuer \($issuer) with scope \($run.repository)"
       else empty end),
      (if $t == "SourceCommittedCredential" and ($s.id != "urn:git:sha1:\($sha)" or $s.name != $run.repository) then
        "\($t) \(.id) is about \($s.id) in \($s.name), not this commit urn:git:sha1:\($sha) in \($run.repository)" else empty end),
      (if $t == "SourceCommittedCredential" and $s.previousCredential != null then
        "\($t) \(.id) must be the first credential of the run" else empty end),
      (if $t == "ImageApprovedCredential" and ($s.decision != "Approved" or $s.environment != "Production") then
        "the image was not approved for Production: decision \($s.decision), environment \($s.environment)" else empty end),
      (if $t == "ImagePublishedCredential" and $s.location != "\($s.name | repository_of)@\($s.digest)" then
        "\($t) \(.id): the location \($s.location) is not the image by its digest" else empty end)
    end;

# the provenance credentials ordered along their previousCredential links, or null if they are not one line
def ordered:
  . as $all | [$all[].id] as $ids
  | if ($ids | unique | length) != ($ids | length) then null
    else [$all[] | select((.credentialSubject.previousCredential.id // null) as $p | any($ids[]; . == $p) | not)] as $starts
    | if ($starts | length) != 1 then null
      else [$starts[0] | recurse(. as $c | $all[] | select(.credentialSubject.previousCredential.id == $c.id))] as $line
      | if ($line | length) == ($all | length) then $line else null end
      end
    end;

def provenance: [.verifiableCredential | list | .[] | select(types | index("ProvenanceCredential"))];
def roles: [.verifiableCredential | list | .[] | select(types | index("RoleCredential"))];

# input: the verify-presentation record. Every error of the presentation against the expected types, in order.
def presentation_errors($expected):
  .by_format.pres.dif as $vp
  | ($vp | roles) as $roles | ($vp | provenance | ordered) as $line
  | (if .verified != "true" then "ACA-Py did not verify the presentation (verified: \(.verified))" else empty end),
    (if ($vp | signer) != $project then
      "the presentation is signed by \($vp | signer), not by the project agent \($project)" else empty end),
    (if $line == null then "the presentation does not hold one linked chain of provenance credentials"
     elif ($line | length) != ($expected | length) then
       "expected \($expected | join(", ")), got \($line | map(step_type // "?") | join(", "))"
     else
       range(0; $line | length) as $i | $line[$i] as $c
       | ($c | check($expected[$i]; $roles)),
         (if $i > 0 then
           $line[$i - 1] as $p
           | if steps[$expected[$i]].build then
               (if $c.credentialSubject.inputs != [$p | artifact] then
                 "\($expected[$i]) \($c.id): inputs must be exactly the \($expected[$i - 1]) artifact" else empty end),
               (if ($c | artifact.id) == ($p | artifact.id) then "\($expected[$i]) \($c.id) must name a new artifact" else empty end)
             elif ($c | artifact) != ($p | artifact) then
               "\($expected[$i]) \($c.id) is about another artifact than the \($expected[$i - 1])"
             else empty end
          else empty end)
     end),
    (if $line != null and $digest != "" and ($line[-1] | artifact.digest) != $digest then
      "\($line[-1] | step_type) \($line[-1].id) names the artifact \($line[-1] | artifact.digest), but this job holds \($digest)"
     else empty end);
'

# --- presentations ---------------------------------------------------------------------------------------------------

# request TYPE: one present-proof v2 DIF request to the project agent, for TYPE credentials of this run plus the role
# credentials of their issuers. Leaves the exchange id in EXCHANGE.
request() {
  local body
  body=$(jq -cn --arg connection "$CONNECTION_ID" --arg type "$1" --arg run "$(jq -r .id <<<"$RUN")" \
    --arg challenge "$(new_uuid)" --arg definition "$(new_uuid)" --arg contexts "$CONTEXTS" '{
      connection_id: $connection,
      auto_verify: false,
      auto_remove: false,
      comment: "\($type) of \($run)",
      presentation_request: {dif: {
        options: {challenge: $challenge, domain: "rest-api-pipeline"},
        presentation_definition: {id: $definition, input_descriptors: [
          {
            id: "provenance",
            schema: [{uri: "\($contexts)/provenance/v1#\($type)"}],
            constraints: {fields: [{path: ["$.credentialSubject.pipelineRun.id"], filter: {const: $run}}]}
          },
          # ACA-Py 1.6.2 cannot answer a descriptor without constraints.fields, so project-controller refuses one
          {
            id: "roles",
            schema: [{uri: "\($contexts)/role/v1#RoleCredential"}],
            constraints: {fields: [{path: ["$.credentialSubject.role"], filter: {type: "string"}}]}
          }
        ]}
      }}
    }')
  EXCHANGE=$(agent POST /present-proof-2.0/send-request <<<"$body" | jq -r .pres_ex_id)
}

# receive TYPE EXPECTED-JSON DIGEST DEADLINE: requests until the project agent presents, verifies the presentation
# and leaves the ordered provenance credentials in $WORK/line.json
receive() {
  local type=$1 expected=$2 digest=$3 deadline=$4 record state reason="" errors
  local announced=0
  while :; do
    request "$type"
    state=request-sent
    # the controller answers within one pass (30 s by default)
    for _ in $(seq 1 12); do
      sleep 5
      record=$(agent GET "/present-proof-2.0/records/$EXCHANGE")
      state=$(jq -r .state <<<"$record")
      case $state in presentation-received | done | abandoned) break ;; esac
    done
    case $state in
      presentation-received) record=$(agent POST "/present-proof-2.0/records/$EXCHANGE/verify-presentation" <<<'{}') ;;
      done) ;; # the agent verified it by itself (auto_verify); the record holds the result
      abandoned) reason=$(jq -r '.error_msg // "no reason given"' <<<"$record") ;;
      *) reason="no answer from the project agent (exchange $state)" ;;
    esac
    case $state in
      presentation-received | done) break ;;
    esac
    agent DELETE "/present-proof-2.0/records/$EXCHANGE" >/dev/null
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "no $type for this run from the project agent: $reason"
    fi
    if [ $announced = 0 ] || [ $((announced % 10)) = 0 ]; then echo "waiting for $type: $reason"; fi
    announced=$((announced + 1))
    sleep "$INTERVAL"
  done

  jq . <<<"$record" >"$WORK/record.json"
  errors=$(jq -r --argjson run "$RUN" --arg org "$ORG" --arg project "$PROJECT_DID" --arg sha "$GITHUB_SHA" \
    --arg digest "$digest" --argjson expected "$expected" \
    "$JQ_RULES presentation_errors(\$expected)" "$WORK/record.json")
  [ -z "$errors" ] || fail "rejected the presentation of exchange $EXCHANGE:
$errors"
  jq "$JQ_RULES .by_format.pres.dif | provenance | ordered" "$WORK/record.json" >"$WORK/line.json"

  # every link: previousCredential names the credential before it by id and digest
  local i count previous link
  count=$(jq length "$WORK/line.json")
  for ((i = 1; i < count; i++)); do
    jq ".[$((i - 1))]" "$WORK/line.json" >"$WORK/previous.json"
    previous=$(credential_digest "$WORK/previous.json")
    link=$(jq -r ".[$i].credentialSubject.previousCredential.credentialDigest" "$WORK/line.json")
    [ "$link" = "$previous" ] \
      || fail "$(jq -r ".[$i].id" "$WORK/line.json"): previousCredential.credentialDigest $link is not the digest $previous of $(jq -r ".[$((i - 1))].id" "$WORK/line.json")"
  done
}

# --- commands --------------------------------------------------------------------------------------------------------

cmd_predecessor() {
  local type=$1 out=$2 digest=${3:-} timeout=$4
  [[ $digest == "" || $digest =~ ^sha(1:[0-9a-f]{40}|256:[0-9a-f]{64})$ ]] || fail "'$digest' is not a sha256:<hex> digest"
  jq -e --arg t "$type" "$JQ_RULES steps[\$t] != null" -n >/dev/null || fail "unknown credential type $type"
  ORG=$(organization)
  RUN=$(pipeline_run)
  open_agent
  project_connection
  echo "requesting the $type of $(jq -r .id <<<"$RUN") from the project agent $PROJECT_DID"
  receive "$type" "[\"$type\"]" "$digest" $(($(date +%s) + timeout))
  jq '.[0]' "$WORK/line.json" >"$out"
  echo "::group::$type $(jq -r .id "$out") (verified)"
  cat "$out"
  echo "::endgroup::"
  echo "verified $type $(jq -r .id "$out"), issued by $(jq -r '.issuer | if type == "object" then .id else . end' "$out"), digest $(credential_digest "$out")"
}

cmd_chain() {
  local out=$1
  ORG=$(organization)
  RUN=$(pipeline_run)
  open_agent
  project_connection
  echo "requesting the chain of $(jq -r .id <<<"$RUN") from the project agent $PROJECT_DID, once the image is approved"
  receive ProvenanceCredential "$(jq -cn "$JQ_RULES chain_types")" "" $(($(date +%s) + AWAIT_TIMEOUT))
  cp "$WORK/line.json" "$out"
  echo "::group::the chain (verified)"
  cat "$out"
  echo "::endgroup::"
  jq -r '.[] | "verified \(.type[-1]) \(.id)"' "$out"
}

cmd_issue() {
  local type=$1 predecessor=$2 fields=$3 out=${4:-} issuer link id now credential errors body state record
  jq -e 'type == "object"' >/dev/null <<<"$fields" 2>&1 || fail "the fields must be a JSON object, got: $fields"
  RUN=$(pipeline_run)
  link=$(credential_digest "$predecessor")
  errors=$(jq -rn --arg t "$type" --slurpfile p "$predecessor" --argjson fields "$fields" --argjson run "$RUN" "$JQ_RULES"'
    steps[$t] as $rule | $p[0] as $p
    | if $rule == null or $rule.follows == null then "this pipeline does not issue a \($t)"
      elif ($p | step_type) != $rule.follows then "a \($t) follows a \($rule.follows), not a \($p | step_type)"
      else
        (if $p.credentialSubject.pipelineRun != $run then "the predecessor \($p.id) names another pipeline run" else empty end),
        (if $rule.build then
           (if ([$fields | .id, .type, .name, .digest] | any(. == null)) then
             "a \($t) needs the new artifact in its fields: id, type, name and digest" else empty end),
           (if $fields.type != $rule.artifact then "a \($t) is about a \($rule.artifact), not a \($fields.type)" else empty end),
           (if $fields.id == ($p | artifact.id) then "a \($t) must name a new artifact" else empty end)
         elif ($p | artifact) != ($p | artifact) + ($fields | {id, type, name, digest} | with_entries(select(.value != null))) then
           "the artifact in the fields is not the \($p | step_type) artifact \($p | artifact.id)"
         else empty end)
      end')
  [ -z "$errors" ] || fail "cannot issue the $type:
$errors"

  open_agent
  project_connection
  issuer=$(own_did)
  id="urn:uuid:$(new_uuid)"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  credential=$(jq -n --arg t "$type" --slurpfile p "$predecessor" --argjson fields "$fields" --argjson run "$RUN" \
    --arg link "$link" --arg id "$id" --arg issuer "$issuer" --arg now "$now" --arg contexts "$CONTEXTS" "$JQ_RULES"'
    steps[$t] as $rule | $p[0] as $p
    | (if $rule.build then $fields else ($p | artifact) + $fields end) as $s
    | {
        "@context": ["https://www.w3.org/2018/credentials/v1", "\($contexts)/provenance/v1.jsonld"],
        id: $id,
        type: ["VerifiableCredential", "ProvenanceCredential", $t],
        issuer: $issuer,
        issuanceDate: $now,
        credentialSchema: {id: "\($contexts)/provenance/v1.schema.json", type: "JsonSchemaValidator2018"},
        credentialSubject: (
          {id: $s.id, type: $s.type, name: $s.name, digest: $s.digest, step: $rule.step}
          + (if $rule.build then {inputs: [$p | artifact]} else {} end)
          + ($fields | del(.id, .type, .name, .digest))
          + {previousCredential: {id: $p.id, credentialDigest: $link}, pipelineRun: $run}
        )
      }')
  echo "::group::$type $id (offered)"
  echo "$credential"
  echo "::endgroup::"

  body=$(jq -cn --arg connection "$CONNECTION_ID" --argjson credential "$credential" '{
    connection_id: $connection,
    auto_issue: true,
    auto_remove: false,
    comment: ($credential.type[-1] + " of " + $credential.credentialSubject.pipelineRun.id),
    filter: {ld_proof: {credential: $credential, options: {proofType: "Ed25519Signature2018"}}}
  }')
  EXCHANGE=$(agent POST /issue-credential-2.0/send-offer <<<"$body" | jq -r .cred_ex_id)
  echo "offered $type $id to the project agent $PROJECT_DID (exchange $EXCHANGE)"

  # done: the project controller accepted it and stored the signed credential. abandoned: it sent a problem report.
  local deadline=$(($(date +%s) + TIMEOUT))
  while :; do
    sleep 5
    record=$(agent GET "/issue-credential-2.0/records/$EXCHANGE")
    state=$(jq -r .cred_ex_record.state <<<"$record")
    case $state in
      done) break ;;
      abandoned) fail "the project agent rejected the $type: $(jq -r '.cred_ex_record.error_msg // "no reason given"' <<<"$record")" ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] \
      || fail "no decision on the $type after ${TIMEOUT}s (exchange $state): is the project controller running?"
  done
  jq '.cred_ex_record.by_format.cred_issue.ld_proof' <<<"$record" >"$WORK/issued.json"
  [ -n "$out" ] && cp "$WORK/issued.json" "$out"
  echo "::group::$type $id (signed and stored by the project agent)"
  cat "$WORK/issued.json"
  echo "::endgroup::"
  echo "issued $type $id, digest $(credential_digest "$WORK/issued.json")"
}

case ${1:-} in
  await) [ $# -ge 3 ] && [ $# -le 4 ] || usage; cmd_predecessor "$2" "$3" "${4:-}" "$AWAIT_TIMEOUT" ;;
  predecessor) [ $# -ge 3 ] && [ $# -le 4 ] || usage; cmd_predecessor "$2" "$3" "${4:-}" "$TIMEOUT" ;;
  chain) [ $# -eq 2 ] || usage; cmd_chain "$2" ;;
  issue) [ $# -ge 4 ] && [ $# -le 5 ] || usage; cmd_issue "$2" "$3" "$4" "${5:-}" ;;
  digest) [ $# -eq 2 ] || usage; credential_digest "$2" ;;
  *) usage ;;
esac
