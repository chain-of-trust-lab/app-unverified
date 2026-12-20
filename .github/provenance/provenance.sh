#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

readonly CONTEXTS=https://chain-of-trust-lab.github.io/contexts
readonly AGENT_DIR=${PROVENANCE_AGENT_DIR:-/etc/agent}
TIMEOUT=${PROVENANCE_TIMEOUT:-300}
AWAIT_TIMEOUT=${PROVENANCE_AWAIT_TIMEOUT:-3600}
INTERVAL=${PROVENANCE_POLL_INTERVAL:-15}
# the repository controller answers a request within one 30 second pass, so poll the exchange every 5 seconds for a minute
readonly ANSWER_POLL=5
readonly ANSWER_POLLS=$((60 / ANSWER_POLL))

fail() {
  local line
  while IFS= read -r line; do echo "::error::$line" >&2; done <<<"$*"
  exit 1
}

usage() {
  cat >&2 <<'EOF'
  provenance.sh await       <Type> <out.json> [<artifact digest>]   wait up to PROVENANCE_AWAIT_TIMEOUT for a
                                                                    credential that a person issues, then verify it
  provenance.sh predecessor <Type> <out.json> [<artifact digest>]   the same, waiting up to PROVENANCE_TIMEOUT
  provenance.sh chain       <out.json>                              Deploy stage: wait for the approved Chain of
                                                                    Provenance and verify all of it, in order, into
                                                                    a JSON array
  provenance.sh issue       <Type> <predecessor.json> <fields> [<out.json>]
                                                                    build the next credential, offer it to the
                                                                    repository agent and wait for its decision
  provenance.sh digest      <credential.json>                       sha256 of the RFC 8785 canonical JSON
EOF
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

open_agent() {
  [ -s "$AGENT_DIR/url" ] || fail "$AGENT_DIR/url is missing or empty: is this the runner host (not a container job)?"
  [ -r "$AGENT_DIR/admin-api-key" ] || fail "$AGENT_DIR/admin-api-key is not readable by $(id -un)"
  AGENT_URL=$(cat "$AGENT_DIR/url")
  WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/provenance.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
  if [ "${GITHUB_ACTIONS:-}" = true ]; then echo "::add-mask::$(cat "$AGENT_DIR/admin-api-key")"; fi
  (umask 077 && printf 'X-API-Key: %s\n' "$(cat "$AGENT_DIR/admin-api-key")" >"$WORK/headers")
}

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

repository_connection() {
  local connection
  connection=$(agent GET '/connections?alias=repository' \
    | jq -c '[.results[] | select(.state == "active" or .state == "completed")] | max_by(.created_at) // empty')
  [ -n "$connection" ] || fail "the agent has no active connection to the repository agent (run ../network/04.bootstrap)"
  CONNECTION_ID=$(jq -r .connection_id <<<"$connection")
  REPOSITORY_DID=$(jq -r '.their_public_did // empty' <<<"$connection")
  [ -n "$REPOSITORY_DID" ] || fail "the repository connection does not show the repository agent's public DID"
  REPOSITORY_DID="did:sov:${REPOSITORY_DID#did:sov:}"
}

# shellcheck disable=SC2016
readonly JQ_RULES='
def steps: {
  "SourceCommittedCredential":  {step: "commit",          role: "AuthorizedMaintainer", artifact: "SourceRevision"},
  "PackageBuiltCredential":     {step: "build-package",   role: "Builder",         artifact: "Package",         follows: "SourceCommittedCredential",  build: true},
  "PackageTestedCredential":    {step: "test-package",    role: "Tester",          artifact: "Package",         follows: "PackageBuiltCredential"},
  "PackagePublishedCredential": {step: "publish-package", role: "Publisher",       artifact: "Package",         follows: "PackageTestedCredential"},
  "ImageBuiltCredential":       {step: "build-image",     role: "Builder",         artifact: "DeployableImage", follows: "PackagePublishedCredential", build: true},
  "ImageTestedCredential":      {step: "test-image",      role: "Tester",          artifact: "DeployableImage", follows: "ImageBuiltCredential"},
  "ImagePublishedCredential":   {step: "publish-image",   role: "Publisher",       artifact: "DeployableImage", follows: "ImageTestedCredential"},
  "ImageApprovedCredential":    {step: "approve",         role: "Gatekeeper",      artifact: "DeployableImage", follows: "ImagePublishedCredential"},
  "ImageDeployedCredential":    {step: "deploy",          role: "Deployer",        artifact: "DeployableImage", follows: "ImageApprovedCredential"}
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

# one role credential of the Chain of Authority: signed by its issuer, about the holder, for the role, and with the
# scope, which is null for the credential from the organization to an actor
def holds_role($roles; $holder; $role; $issuer; $scope):
  any($roles[]; (.issuer | id_of) == $issuer and signer == $issuer and .credentialSubject.id == $holder
    and .credentialSubject.role == $role and .credentialSubject.scope == $scope);

def check($expected; $roles):
  . as $c | step_type as $t | (.issuer | id_of) as $issuer | steps[$expected] as $rule | .credentialSubject as $s
  | if $t != $expected then "expected a \($expected), got \($t // (types | join(", ")))"
    else
      (if $s.pipelineRun != $run then
        "\($t) \(.id) names another pipeline run: \($s.pipelineRun | tojson), this run is \($run | tojson)" else empty end),
      (if (artifact.type) != $rule.artifact then "\($t) \(.id) is about a \(artifact.type), not a \($rule.artifact)" else empty end),
      (if signer != $issuer then "\($t) \(.id) is signed by \(signer), not by its issuer \($issuer)" else empty end),
      (if holds_role($roles; $issuer; $rule.role; $org; null) | not
       then "\($t) \(.id): the presentation holds no \($rule.role) role credential from the organization \($org) for its issuer \($issuer) that names no repository"
       else empty end),
      (if holds_role($roles; $issuer; $rule.role; $repository; $run.repository) | not
       then "\($t) \(.id): the presentation holds no \($rule.role) role credential from the repository \($repository) for its issuer \($issuer) with scope \($run.repository)"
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

def presentation_errors($expected):
  .by_format.pres.dif as $vp
  | ($vp | roles) as $roles | ($vp | provenance | ordered) as $line
  | (if .verified != "true" then "ACA-Py did not verify the presentation (verified: \(.verified))" else empty end),
    (if ($vp | signer) != $repository then
      "the presentation is signed by \($vp | signer), not by the repository agent \($repository)" else empty end),
    (if holds_role($roles; $repository; "ReleaseCustodian"; $org; $run.repository) | not then
      "the presentation holds no ReleaseCustodian role credential from the organization \($org) for the repository agent \($repository) with scope \($run.repository)"
     else empty end),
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

request() {
  jq -cn --arg connection "$CONNECTION_ID" --arg type "$1" --arg run "$(jq -r .id <<<"$RUN")" \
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
          # ACA-Py 1.6.2 cannot answer a descriptor without constraints.fields, so repository-controller refuses one
          {
            id: "roles",
            schema: [{uri: "\($contexts)/role/v1#RoleCredential"}],
            constraints: {fields: [{path: ["$.credentialSubject.role"], filter: {type: "string"}}]}
          }
        ]}
      }}
    }' | agent POST /present-proof-2.0/send-request | jq -r .pres_ex_id
}

receive() {
  local type=$1 expected=$2 digest=$3 deadline=$4 exchange record state reason="" errors line
  local announced=0
  while :; do
    exchange=$(request "$type")
    state=request-sent
    for _ in $(seq 1 "$ANSWER_POLLS"); do
      sleep "$ANSWER_POLL"
      record=$(agent GET "/present-proof-2.0/records/$exchange")
      state=$(jq -r .state <<<"$record")
      case $state in presentation-received | done | abandoned) break ;; esac
    done
    case $state in
      presentation-received) record=$(agent POST "/present-proof-2.0/records/$exchange/verify-presentation" <<<'{}') ;;
      done) ;;
      abandoned) reason=$(jq -r '.error_msg // "no reason given"' <<<"$record") ;;
      *) reason="no answer from the repository agent (exchange $state)" ;;
    esac
    case $state in
      presentation-received | done) break ;;
    esac
    agent DELETE "/present-proof-2.0/records/$exchange" >/dev/null
    if [ "$(date +%s)" -ge "$deadline" ]; then
      fail "no $type for this run from the repository agent: $reason"
    fi
    if [ $announced = 0 ] || [ $((announced % 10)) = 0 ]; then echo "waiting for $type: $reason" >&2; fi
    announced=$((announced + 1))
    sleep "$INTERVAL"
  done

  jq . <<<"$record" >"$WORK/record.json"
  errors=$(jq -r --argjson run "$RUN" --arg org "$ORG" --arg repository "$REPOSITORY_DID" --arg sha "$GITHUB_SHA" \
    --arg digest "$digest" --argjson expected "$expected" \
    "$JQ_RULES presentation_errors(\$expected)" "$WORK/record.json")
  [ -z "$errors" ] || fail "rejected the presentation of exchange $exchange:
$errors"
  line=$(jq "$JQ_RULES .by_format.pres.dif | provenance | ordered" "$WORK/record.json")

  local i count previous link
  count=$(jq length <<<"$line")
  for ((i = 1; i < count; i++)); do
    jq ".[$((i - 1))]" <<<"$line" >"$WORK/previous.json"
    previous=$(credential_digest "$WORK/previous.json")
    link=$(jq -r ".[$i].credentialSubject.previousCredential.credentialDigest" <<<"$line")
    [ "$link" = "$previous" ] \
      || fail "$(jq -r ".[$i].id" <<<"$line"): previousCredential.credentialDigest $link is not the digest $previous of $(jq -r ".[$((i - 1))].id" <<<"$line")"
  done
  printf '%s\n' "$line"
}

cmd_predecessor() {
  local type=$1 out=$2 digest=${3:-} timeout=$4 line
  [[ $digest == "" || $digest =~ ^sha(1:[0-9a-f]{40}|256:[0-9a-f]{64})$ ]] || fail "'$digest' is not a sha256:<hex> digest"
  jq -e --arg t "$type" "$JQ_RULES steps[\$t] != null" -n >/dev/null || fail "unknown credential type $type"
  ORG=$(organization)
  RUN=$(pipeline_run)
  open_agent
  repository_connection
  echo "requesting the $type of $(jq -r .id <<<"$RUN") from the repository agent $REPOSITORY_DID"
  line=$(receive "$type" "[\"$type\"]" "$digest" $(($(date +%s) + timeout)))
  jq '.[0]' <<<"$line" >"$out"
  echo "::group::$type $(jq -r .id "$out") (verified)"
  cat "$out"
  echo "::endgroup::"
  echo "verified $type $(jq -r .id "$out"), issued by $(jq -r '.issuer | if type == "object" then .id else . end' "$out"), digest $(credential_digest "$out")"
}

cmd_chain() {
  local out=$1 line
  ORG=$(organization)
  RUN=$(pipeline_run)
  open_agent
  repository_connection
  echo "requesting the Chain of Provenance of $(jq -r .id <<<"$RUN") from the repository agent $REPOSITORY_DID, once the image is approved"
  line=$(receive ProvenanceCredential "$(jq -cn "$JQ_RULES chain_types")" "" $(($(date +%s) + AWAIT_TIMEOUT)))
  printf '%s\n' "$line" >"$out"
  echo "::group::the Chain of Provenance (verified)"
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
  repository_connection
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
  echo "offered $type $id to the repository agent $REPOSITORY_DID (exchange $EXCHANGE)"

  local deadline=$(($(date +%s) + TIMEOUT))
  while :; do
    sleep 5
    record=$(agent GET "/issue-credential-2.0/records/$EXCHANGE")
    state=$(jq -r .cred_ex_record.state <<<"$record")
    case $state in
      done) break ;;
      abandoned) fail "the repository agent rejected the $type: $(jq -r '.cred_ex_record.error_msg // "no reason given"' <<<"$record")" ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] \
      || fail "no decision on the $type after ${TIMEOUT}s (exchange $state): is the repository controller running?"
  done
  jq '.cred_ex_record.by_format.cred_issue.ld_proof' <<<"$record" >"$WORK/issued.json"
  [ -n "$out" ] && cp "$WORK/issued.json" "$out"
  echo "::group::$type $id (signed and stored by the repository agent)"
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
