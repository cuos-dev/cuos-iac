#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

# Whole update cycles of the entrypoint against a real git repository; docker
# and yq are stubs. What it prints is what "docker logs cuos-app" shows, so no
# secret may be in it. In a directory of its own: the image takes iac/*.sh.

TEST_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
# shellcheck source=lib-test.sh
source "${TEST_DIR}/lib-test.sh"

WORK_DIR="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '${WORK_DIR}'" EXIT
mkdir -p "${WORK_DIR}/bin" "${WORK_DIR}/src"

stub() {
  printf '#!/bin/bash\n%s\n' "$2" >"${WORK_DIR}/bin/$1"
  chmod +x "${WORK_DIR}/bin/$1"
}
stub docker 'exit 0'
# yq -c '.services[]' - lists the services, yq -r '.image' reads one.
stub yq 'if [[ "$1" == "-r" ]]; then jq "$@"; else cat; fi'
stub update-ca-certificates 'echo noise'
stub compose '[[ "$3" != "up" ]] || echo "$*" >>"${UP_LOG}"
[[ "$3" != "up" ]] || exit "${MOCK_UP_RC:-0}"
[[ "$3" != "config" ]] || echo "{\"image\": \"app:1\", \"environment\": {\"DB\": \"CANARY_ENV\"}}"'
export UP_LOG="${WORK_DIR}/up.log"
export PATH="${WORK_DIR}/bin:${PATH}"

export HOME="${WORK_DIR}" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
# The URL carries a token as a user's would; git is pointed at the directory.
git config --global "url.file://${WORK_DIR}/src.insteadOf" \
  "https://user:CANARY_TOKEN@git.example.invalid/iac.git"

git init -q -b main "${WORK_DIR}/src"
echo "services: {}" >"${WORK_DIR}/src/docker-compose.yml"
echo '{"hostname": "h", "fleet_secret": "CANARY_FLEET"}' >"${WORK_DIR}/src/system.json"
echo "DB=CANARY_FILE" | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 \
  -pass pass:CANARY_PASSPHRASE -out "${WORK_DIR}/src/.env.enc"
git -C "${WORK_DIR}/src" add -A
git -C "${WORK_DIR}/src" commit -qm "first version"

export T_CONFIG_PATH="${WORK_DIR}/system.json"
export T_REPO_DIR="${WORK_DIR}/repo"
export T_STATE_FILE="${WORK_DIR}/state.json"
export T_SIGNING_KEYS_FILE="${WORK_DIR}/signing_keys"
export T_DOCKERCOMPOSE="${WORK_DIR}/bin/compose"
export T_TRACE_REQUEST="${WORK_DIR}/debug-trace"
export T_TRACE_FILE="${WORK_DIR}/trace"
export SYSTEM_TYPE="local"
export T_REDEPLOY_REQUEST="${WORK_DIR}/redeploy-request"

jq -n '{iac_repo_url: "https://user:CANARY_TOKEN@git.example.invalid/iac.git",
  iac_repo_branch: "main", system_file_password: "CANARY_PASSPHRASE",
  update_registry_password: "CANARY_REGISTRY"}' >"${T_CONFIG_PATH}"
cp "${T_CONFIG_PATH}" "${WORK_DIR}/system.before.json"

# $1 the log to write. One cycle in a shell of its own.
cycle() {
  bash -c '
    source "$1"
    # The state while the manager waits; afterwards it reads "updating".
    isleep() { [[ -z "${AT_END:-}" ]] || cp "${STATE_FILE}" "${AT_END}"; }
    init_state
    check_update' _ "${TEST_DIR}/../entrypoint.sh" >"${WORK_DIR}/$1" 2>&1
}
canaries() { grep -c CANARY_ "${WORK_DIR}/$1" || true; }
has() { grep -qF -- "$2" "${WORK_DIR}/$1" && echo yes || echo no; }

cycle first
expect "first cycle: no secret in the log" "0" canaries first
expect "first cycle: no trace in the log" "0" grep -c '^+' "${WORK_DIR}/first"
expect "first cycle: names the repository, without the token" "yes" \
  has first "==> Cloning https://git.example.invalid/iac.git, branch main"
expect "first cycle: decrypts" "DB=CANARY_FILE" cat "${T_REPO_DIR}/.env"
expect "first cycle: applies system.json" "CANARY_FLEET" jq -r .fleet_secret "${T_CONFIG_PATH}"
expect "first cycle: names an unpinned image" "yes" has first "==> Not pinned by digest: app:1"
expect "first cycle: ends well" "yes" has first "==> Up to date"
expect "first cycle: says when the next one is" "yes" has first "==> Next check in "
expect "first cycle: the commit is recorded" "$(git -C "${WORK_DIR}/src" rev-parse HEAD)" \
  jq -r .iac_commit "${T_STATE_FILE}"

cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
cycle second
expect "no new commit: says so" "yes" has second "==> No new commit, still at "
expect "no new commit: no secret" "0" canaries second

git -C "${WORK_DIR}/src" commit -q --allow-empty -m "second version"
cycle third
expect "new commit: named with its subject" "yes" has third ": second version"

cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
touch "${T_TRACE_REQUEST}"
git -C "${WORK_DIR}/src" commit -q --allow-empty -m "third version"
cycle traced
expect "trace on request: in its file" "yes" has trace "perform_update"
expect "trace on request: carries the secrets, so the checks here can fail" "yes" \
  has trace "CANARY_PASSPHRASE"
expect "trace on request: only its owner reads it" "600" stat -c %a "${T_TRACE_FILE}"
expect "trace on request: still no secret in the log" "0" canaries traced
expect "trace on request: nor a trace line" "0" grep -c '^+' "${WORK_DIR}/traced"
rm -f "${T_TRACE_REQUEST}"
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
cycle untraced
expect "trace no longer requested: the file goes" "no" \
  bash -c '[[ -e "$1" ]] && echo yes || echo no' _ "${T_TRACE_FILE}"

# Services that do not start: the cycle failed, and the commit is tried again.
state_of() { jq -r '.iac_state' "${WORK_DIR}/$1.state"; }
applied="$(jq -r .iac_commit "${T_STATE_FILE}")"
git -C "${WORK_DIR}/src" commit -q --allow-empty -m "fourth version"
export AT_END="${WORK_DIR}/up_failed.state"
MOCK_UP_RC=1 cycle up_failed
expect "up fails: the state says so" "docker compose failed" state_of up_failed
expect "up fails: the log does" "yes" \
  has up_failed "Error: The update failed: docker compose failed"
expect "up fails: and not that all is well" "no" has up_failed "==> Up to date"
expect "up fails: the commit does not count as applied" "${applied}" \
  jq -r .iac_commit "${T_STATE_FILE}"
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
export AT_END="${WORK_DIR}/up_again.state"
cycle up_again
expect "up again: the same commit is applied" "yes" has up_again ": fourth version"
expect "up again: running" "running" state_of up_again
expect "up again: recorded" "$(git -C "${WORK_DIR}/src" rev-parse HEAD)" \
  jq -r .iac_commit "${T_STATE_FILE}"
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
export AT_END="${WORK_DIR}/up_later.state"
MOCK_UP_RC=1 cycle up_later
expect "up fails without a new commit: the state says so" "docker compose failed" \
  state_of up_later
unset AT_END
expect "up fails: tried again soon" "yes" \
  bash -c 'grep -qE "Next try in 5m" "$1" && echo yes' _ "${WORK_DIR}/up_later"

# The same commit from scratch, on request.
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
rm -f "${UP_LOG}"
MOCK_UP_RC=0 cycle before_redeploy
expect "no redeploy: the commit is not applied again" "no" has before_redeploy "Applying the new system.json"
expect "a success ends the retries" "yes" has before_redeploy "==> Next check in"
expect "no redeploy: containers are left alone" "0" grep -c -- "--force-recreate" "${UP_LOG}"
touch "${T_REDEPLOY_REQUEST}"
cycle redeploy
expect "redeploy: system.json is applied again" "yes" has redeploy "==> Applying the new system.json"
expect "redeploy: the containers are recreated" "1" grep -c -- "--force-recreate" "${UP_LOG}"
expect "redeploy: once" "no" bash -c '[[ -e "$1" ]] && echo yes || echo no' _ "${T_REDEPLOY_REQUEST}"
expect "redeploy: the commit is on record again" "$(git -C "${WORK_DIR}/src" rev-parse HEAD)" \
  jq -r .iac_commit "${T_STATE_FILE}"

# $1 failures, $2 poll interval; without the jitter.
wait_for() {
  bash -c 'source "$1"; w="$(next_wait "$2" "$3")"; [[ "$w" =~ ^[0-9]+$ && "$w" != "$3" ]] && w=$(( w / 60 ))m; echo "$w"' _ \
    "${TEST_DIR}/../entrypoint.sh" "$1" "$2"
}
expect "wait: no failure" "21600" wait_for 0 21600
expect "wait: first failure" "5m" wait_for 1 21600
expect "wait: second" "15m" wait_for 2 21600
expect "wait: third" "45m" wait_for 3 21600
expect "wait: then the poll interval" "21600" wait_for 4 21600
expect "wait: a poll interval of a minute stays one" "60 60 60 60" \
  echo "$(wait_for 0 60) $(wait_for 1 60) $(wait_for 3 60) $(wait_for 4 60)"
expect "wait: a manual device is not retried" "infinity" wait_for 1 infinity

results() {
  bash -c 'source "$1"; STATE_FILE="$2/results.json"; echo "{}" >"${STATE_FILE}"
    git() { echo "${HEAD_NOW}"; }
    n() { get_state ".iac_failures // 0"; }
    HEAD_NOW=a; record_result 1; record_result 1; printf "%s " "$(n)"
    HEAD_NOW=b; record_result 1; printf "%s " "$(n)"
    record_result 0; n' _ "${TEST_DIR}/../entrypoint.sh" "${WORK_DIR}"
}
expect "failures: counted per commit, gone with a success" "2 1 0" results


# A repository that cannot be reached: git names the URL in its error.
rm -rf "${T_REPO_DIR}"
jq '.iac_repo_url = "file://user:CANARY_TOKEN@/no/such/repo"' \
  "${WORK_DIR}/system.before.json" >"${T_CONFIG_PATH}"
cycle failed
expect "clone fails: said" "yes" has failed "Error: The update failed: pull repo failed"
expect "clone fails: git's reason is there" "yes" has failed "fatal:"
expect "clone fails: no secret" "0" canaries failed

expect "redact_urls: takes user and password out" "fatal: 'https://h/r' not found" \
  bash -c 'source "$1"; redact_urls <<<"fatal: '"'https://u:p@h/r'"' not found"' _ \
  "${TEST_DIR}/../entrypoint.sh"

if [[ -n "${SHOW:-}" ]]; then
  for log in first second third failed; do echo "--- ${log}"; cat "${WORK_DIR}/${log}"; done
fi

summary
