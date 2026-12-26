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

git config --global protocol.file.allow always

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

# From here on the repository says what the device has already, as it is once a
# commit was applied.
cp "${WORK_DIR}/system.before.json" "${WORK_DIR}/src/system.json"
git -C "${WORK_DIR}/src" commit -qam "fifth version"
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
cycle same
recreated() { grep -c -- "--force-recreate" "${UP_LOG}" || true; }

rm -f "${UP_LOG}"
touch "${T_REDEPLOY_REQUEST}"
MOCK_UP_RC=1 cycle redeploy_fails
cycle redeploy_retry
expect "redeploy: a retry recreates the containers as well" "2" recreated
cycle redeploy_over
expect "redeploy: and once it worked, no more" "2" recreated

# Through the command, as a user asks for it.
stub killall 'echo "sleep: no process found" >&2; exit 1'
trigger() { bash "${TEST_DIR}/../api/trigger" redeploy 2>&1; }
expect "trigger redeploy: says so, also while a cycle runs" "Redeploy requested" trigger
expect "trigger redeploy: left a request" "yes" \
  bash -c '[[ -f "$1" ]] && echo yes' _ "${T_REDEPLOY_REQUEST}"
T_REDEPLOY_REQUEST="${WORK_DIR}/no/such/dir/request" \
  expect_rc "trigger redeploy: a request that cannot be left is a failure" 1 trigger

# $1 seconds, with the request there. "woken" if the sleep did not last.
sleep_with_request() {
  timeout 5 bash -c 'source "$1"; isleep "$2" && echo slept || echo woken' _ \
    "${TEST_DIR}/../entrypoint.sh" "$1" 2>&1
}
expect "a request from before the sleep ends it, on a manual device too" "woken" \
  sleep_with_request infinity
rm -f "${T_REDEPLOY_REQUEST}"
mkdir "${T_REDEPLOY_REQUEST}"
expect "what cannot be a request does not keep it awake" "slept" sleep_with_request 0.1
rmdir "${T_REDEPLOY_REQUEST}"

# Offline: what runs has files of the checkout mounted.
mv "${WORK_DIR}/src" "${WORK_DIR}/src.away"
cycle offline
expect "offline: the checkout stays, decrypted files included" "DB=CANARY_FILE" \
  cat "${T_REPO_DIR}/.env"
expect "offline: the cycle failed" "yes" has offline "Error: The update failed: pull repo failed"
mv "${WORK_DIR}/src.away" "${WORK_DIR}/src"
rm -f "${UP_LOG}"
cycle online
expect "online again: no new commit" "yes" has online "==> No new commit"
expect "online again: containers are left alone" "0" recreated

# A checkout that is broken, with the repository within reach.
rm -rf "${T_REPO_DIR}/.git/objects"
cycle broken
expect "a broken checkout is cloned anew" "yes" has broken "==> Cloning"
expect "a new clone of the same commit is decrypted" "DB=CANARY_FILE" cat "${T_REPO_DIR}/.env"
expect "and the containers get its files" "1" recreated

# History rewritten: no fast-forward.
git -C "${WORK_DIR}/src" commit -q --amend --allow-empty -m "fifth, rewritten"
git -C "${WORK_DIR}/src" commit -q --allow-empty -m "sixth version"
cycle rewritten
expect "a rewritten history is followed" "$(git -C "${WORK_DIR}/src" rev-parse HEAD)" \
  git -C "${T_REPO_DIR}" rev-parse HEAD
expect "all of that without a secret" "0 0 0 0" \
  echo "$(canaries redeploy_fails) $(canaries offline) $(canaries broken) $(canaries rewritten)"

in_src() { git -C "${WORK_DIR}/src" "$@"; }
in_repo() { git -C "${T_REPO_DIR}" "$@"; }
# $1 changes to the configuration of the device, as jq.
configure() { jq "$1" "${WORK_DIR}/system.before.json" >"${T_CONFIG_PATH}"; }

expect "a rewritten history does not touch the containers" "1" recreated

GOOD="$(in_src rev-parse HEAD)"
in_src commit -q --allow-empty -m "withdrawn"
cycle withdrawn
in_src reset -q --hard "${GOOD}"
cycle taken_back
expect "a commit taken back is followed" "${GOOD}" in_repo rev-parse HEAD

echo "local" >>"${T_REPO_DIR}/docker-compose.yml"
in_src commit -q --allow-empty -m "elsewhere"
cycle local_change
expect "a local change that is not in the way stays" "1" \
  grep -c local "${T_REPO_DIR}/docker-compose.yml"
echo "# new" >>"${WORK_DIR}/src/docker-compose.yml"
in_src commit -qam "in the same file"
cycle local_conflict
expect "one that is in the way goes" "0" grep -c local "${T_REPO_DIR}/docker-compose.yml"

# git cannot update the branch, but the repository is there.
in_src commit -q --allow-empty -m "locked"
touch "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"
cycle locked
expect "a checkout that cannot fetch is cloned anew" "yes" has locked "==> Cloning"
expect "and is up to date" "$(in_src rev-parse HEAD)" in_repo rev-parse HEAD

# A service that never starts. The others must not pay for it.
rm -f "${UP_LOG}"
touch "${T_REDEPLOY_REQUEST}"
for i in 1 2 3 4; do MOCK_UP_RC=1 cycle "never_${i}"; done
expect "a service that never starts: no recreating without end" "2 of 4" \
  echo "$(recreated) of $(grep -c "" "${UP_LOG}")"
cycle never_over

in_src tag v1
configure '.iac_repo_branch = "v1"'
cycle tag
rm -f "${UP_LOG}"
cycle tag_again
expect "a tag as branch: nothing new, nothing cloned" "yes no" \
  echo "$(has tag_again "==> No new commit") $(has tag_again "==> Cloning")"
expect "a tag as branch: containers are left alone" "0" recreated
in_src commit -q --allow-empty -m "after the tag"
in_src tag -f v1 >/dev/null
cycle tag_moved
expect "a tag that moved is followed" "$(in_src rev-parse HEAD)" in_repo rev-parse HEAD

expect "a tag that moved needs no new clone" "no" has tag_moved "==> Cloning"
in_src tag -d v1 >/dev/null
configure '.iac_repo_branch = "v1"'
cycle tag_gone
expect "a tag that is gone: an error" "yes" \
  has tag_gone "Error: The repository has no branch or tag 'v1'."

configure "del(.iac_repo_branch)"
cycle back_from_tag
in_src tag main
cycle tag_main
rm -f "${UP_LOG}"
configure "del(.iac_repo_branch)"
cycle tag_main_again
expect "a tag named like the default branch: nothing cloned, nothing recreated" "no 0" \
  echo "$(has tag_main_again "==> Cloning") $(recreated)"
in_src tag -d main >/dev/null

configure '.iac_repo_branch = "main"'
cycle back_to_branch
in_src branch -m main other
cycle branch_gone
expect "a configured branch that is gone: an error" "yes" \
  has branch_gone "Error: The repository has no branch or tag 'main'."
configure 'del(.iac_repo_branch)'
in_src commit -q --allow-empty -m "on the new default branch"
cycle new_default
expect "none configured: the new default branch is followed" "$(in_src rev-parse HEAD)" \
  in_repo rev-parse HEAD
in_src branch -m other main
configure .
cycle main_again

# Power loss between the two moves of a new clone.
mv "${T_REPO_DIR}" "${T_REPO_DIR}.old"
mv "${WORK_DIR}/src" "${WORK_DIR}/src.away"
cycle interrupted
expect "a swap that was interrupted: the old checkout is back" "yes" \
  bash -c '[[ -d "$1/.git" ]] && echo yes' _ "${T_REPO_DIR}"
mv "${WORK_DIR}/src.away" "${WORK_DIR}/src"

# A clone at the commit that is there, killed right after the swap.
in_src commit -q --allow-empty -m "before the kill"
cycle before_kill
touch "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"
KEPT="$(in_src rev-parse HEAD)"
in_src commit -q --allow-empty -m "temporary"
bash -c 'source "$1"; decrypt_files() { kill -9 $$; }; init_state; perform_update' _ \
  "${TEST_DIR}/../entrypoint.sh" >/dev/null 2>&1
rm -f "${T_REPO_DIR}/.env"
cycle after_kill
expect "killed after the swap: decrypted by the next cycle" "DB=CANARY_FILE" cat "${T_REPO_DIR}/.env"
in_src reset -q --hard "${KEPT}"
cycle kill_over

# The default branch of the repository is gone, its HEAD still names it.
in_src checkout -q --detach
in_src branch -m main elsewhere
in_src symbolic-ref HEAD refs/heads/main
configure "del(.iac_repo_branch)"
cycle no_head
expect "a clone without a commit does not replace the checkout" "${KEPT}" in_repo rev-parse HEAD
expect "and is an error" "yes" has no_head "Error: The repository has no commit on its default branch"
in_src branch -m elsewhere main
in_src reset -q --hard
configure .
cycle head_again

# A submodule that is there, then out of reach, then back.
git init -q -b main "${WORK_DIR}/sub"
echo one >"${WORK_DIR}/sub/file"
git -C "${WORK_DIR}/sub" add file
git -C "${WORK_DIR}/sub" commit -qm one
in_src submodule --quiet add "file://${WORK_DIR}/sub" sub 2>/dev/null
in_src commit -qm "submodule"
cycle sub_there
expect "a submodule is fetched" "one" cat "${T_REPO_DIR}/sub/file"
echo two >"${WORK_DIR}/sub/file"
git -C "${WORK_DIR}/sub" commit -qam two
git -C "${WORK_DIR}/src/sub" pull -q
in_src commit -qam "submodule: two"
mv "${WORK_DIR}/sub" "${WORK_DIR}/sub.away"
rm -f "${UP_LOG}"
cycle sub_away
expect "out of reach: its files stay, no clone, nothing recreated" "one no 0" \
  echo "$(cat "${T_REPO_DIR}/sub/file") $(has sub_away "==> Cloning") $(recreated)"
touch "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"
in_src commit -q --allow-empty -m "for a clone"
cycle sub_away_clone
expect "out of reach, in a new clone: the checkout with its files stays" "one" \
  cat "${T_REPO_DIR}/sub/file"
rm -f "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"
cycle sub_still_away
mv "${WORK_DIR}/sub.away" "${WORK_DIR}/sub"
cycle sub_back
expect "back: the commit was not recorded, so it is applied with it" "two ${#KEPT}" \
  echo "$(cat "${T_REPO_DIR}/sub/file") $(jq -r '.iac_commit | length' "${T_STATE_FILE}")"
expect "back: applied once more" "yes" has sub_back "==> New commit"
expect "back: recorded" "$(in_src rev-parse HEAD)" jq -r .iac_commit "${T_STATE_FILE}"
# What docker leaves for a bind source that is missing.
rm -rf "${T_REPO_DIR}/.git/modules/sub" "${T_REPO_DIR}/sub"
mkdir -p "${T_REPO_DIR}/sub/data/dir"
cycle sub_dirs
expect "empty directories in its place do not keep it away" "two" cat "${T_REPO_DIR}/sub/file"
in_src rm -qf sub
in_src commit -qm "no submodule"
cycle sub_gone

# A submodule out of reach, with a first install.
in_src update-index --add --cacheinfo "160000,$(in_src rev-parse HEAD),sub"
printf '[submodule "sub"]\n\tpath = sub\n\turl = file:///no/such/sub\n' >"${WORK_DIR}/src/.gitmodules"
in_src add .gitmodules
in_src commit -qm "with a submodule"
rm -rf "${T_REPO_DIR}"
cycle submodule
expect "a submodule out of reach: said, and the rest comes up" "yes yes" \
  echo "$(has submodule "Warning: Not every submodule") $(has submodule "==> Up to date")"
in_src rm -q --cached sub .gitmodules
rm -f "${WORK_DIR}/src/.gitmodules"
in_src commit -qm "without it"
cycle no_submodule

# Signed commits. What is refused never reaches the checkout.
ssh-keygen -q -t ed25519 -N "" -f "${WORK_DIR}/key"
signed() { in_src -c gpg.format=ssh -c user.signingkey="${WORK_DIR}/key" commit -q -S --allow-empty -m "$1"; }
SIGNED=".iac_repo_signing_keys = [\"$(cut -d' ' -f1,2 "${WORK_DIR}/key.pub")\"]"
signed "signed"
configure "${SIGNED}"
cycle signed
SIGNED_COMMIT="$(in_src rev-parse HEAD)"
expect "signed: applied" "yes ${SIGNED_COMMIT}" echo "$(has signed "==> New commit") $(in_repo rev-parse HEAD)"
in_src commit -q --allow-empty -m "unsigned"
configure "${SIGNED}"
cycle unsigned
expect "unsigned: refused" "yes" has unsigned "Error: The update failed: verification failed"
expect "unsigned: not checked out" "${SIGNED_COMMIT}" in_repo rev-parse HEAD
in_src commit -q --amend --allow-empty -m "unsigned, for a new clone"
touch "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"
cycle unsigned_clone
expect "unsigned, in a new clone: the checkout stays, decrypted files included" \
  "${SIGNED_COMMIT} DB=CANARY_FILE" echo "$(in_repo rev-parse HEAD) $(cat "${T_REPO_DIR}/.env")"
rm -f "${T_REPO_DIR}/.git/refs/remotes/origin/main.lock"

other_key() { sed 's/.*/.iac_repo_signing_keys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]/' <<<""; }
start_only() {
  rm -f "${UP_LOG}"
  bash -c 'source "$1"; init_state; ensure_start' _ "${TEST_DIR}/../entrypoint.sh" >/dev/null 2>&1
  echo "$? $(grep -c "" "${UP_LOG}" 2>/dev/null)"
}
expect "start of a manual device: a signed checkout" "0 1" start_only
configure "$(other_key)"
expect "start of a manual device: applied before its key was replaced" "0 1" start_only
configure "${SIGNED}"
git -C "${T_REPO_DIR}" commit -q --allow-empty -m "left there by an older version"
expect "start of a manual device: a refused one is not started" "1 " start_only
in_src reset -q --hard "${SIGNED_COMMIT}"
configure .
cycle unsigned_over

: >"${T_STATE_FILE}"
cycle empty_state
expect "an empty state file is repaired" "$(git -C "${WORK_DIR}/src" rev-parse HEAD)" \
  jq -r .iac_commit "${T_STATE_FILE}"

jq '.iac_poll_interval = "abc"' "${WORK_DIR}/system.before.json" >"${T_CONFIG_PATH}"
cycle bad_interval
expect "an invalid poll interval: the default" "yes" has bad_interval "Using 21600"
cp "${WORK_DIR}/system.before.json" "${T_CONFIG_PATH}"
expect "the time of the next check is on record" "true" \
  jq '.iac_next_check | fromdate > now' "${T_STATE_FILE}"

shown() { bash -c 'source "$1"; display_url "$2"' _ "${TEST_DIR}/../entrypoint.sh" "$1"; }
expect "display_url: plain" "https://h/a/r.git" shown "https://h/a/r.git"
expect "display_url: an @ in the password" "https://h/r.git" shown "https://u:p@ss@h/r.git"
expect "display_url: a / in the password" "https://h/r.git" shown "https://u:p/ss@h/r.git"
expect "display_url: a token in the query" "https://h/r.git" shown "https://h/r.git?private_token=S"
expect "display_url: scp style has none" "git@h:a/r.git" shown "git@h:a/r.git"

# $1 the configured URL, $2 what git says.
redacted() {
  jq -n --arg url "$1" '{iac_repo_url: $url}' >"${WORK_DIR}/url.json"
  T_CONFIG_PATH="${WORK_DIR}/url.json" bash -c 'source "$1"; redact_urls <<<"$2"' _ \
    "${TEST_DIR}/../entrypoint.sh" "$2"
}
expect "display_url: a ? that may be in the password" "https://<hidden>" shown "https://u:p?ss@h/r.git"
expect "redact_urls: and in what git says" "clone of 'https://<hidden> failed" \
  redacted "" "clone of 'https://u:p?s@h/r' failed"
expect "redact_urls: a password with a space" "fatal: 'https://h/r' is bad" \
  redacted "https://u:p s@h/r" "fatal: 'https://u:p s@h/r' is bad"
expect "redact_urls: another URL, @ and / in the password" "clone of 'https://h/r' failed" \
  redacted "" "clone of 'https://u:p@/s@h/r' failed"
expect "redact_urls: a token in the query" "clone of 'https://h/r' failed" \
  redacted "" "clone of 'https://h/r?token=S' failed"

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
refused_twice() {
  bash -c 'source "$1"; STATE_FILE="$2/results.json"; echo "{}" >"${STATE_FILE}"
    candidate_commit=a; record_result 1; record_result 1; candidate_commit=b; record_result 1
    get_state .iac_failures' _ "${TEST_DIR}/../entrypoint.sh" "${WORK_DIR}"
}
expect "failures: by the commit that was refused, not HEAD" "1" refused_twice
prunes() {
  bash -c 'source "$1"; STATE_FILE="$2/results.json"; prune_images() { echo prune; }
    for n in 0 1 2 3 4 5 9; do echo "{\"iac_failures\": $n}" >"${STATE_FILE}"; prune_after_failures; done | grep -c prune' _ \
    "${TEST_DIR}/../entrypoint.sh" "${WORK_DIR}"
}
expect "a failure that lasts prunes the images once" "1" prunes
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
