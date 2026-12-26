#!/bin/bash
# SPDX-License-Identifier: Apache-2.0

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

set -uo pipefail

CONFIG_PATH="${T_CONFIG_PATH:-"/system.json"}"
SOCKET_PATH="/var/run/cuos.sock"
# Written by "/api/trigger redeploy".
REDEPLOY_REQUEST="${T_REDEPLOY_REQUEST:-"/volume/redeploy"}"
REPO_DIR="${T_REPO_DIR:-"/volume/repo"}"
REPO_DIR_SUBDIR=""
STATE_FILE="${T_STATE_FILE:-"/volume/state.json"}"
SIGNING_KEYS_FILE="${T_SIGNING_KEYS_FILE:-"/volume/signing_keys"}"

export SYSTEM_CONFIG_PATH="${SYSTEM_CONFIG_PATH:-"/system.json"}"
export DOCKER_CONTEXT=default

DOCKERCOMPOSE="${T_DOCKERCOMPOSE:-"${SCRIPT_DIR}/docker-compose-host-paths.sh"}"
MERGECONFIGS="${SCRIPT_DIR}/merge-configs.sh"

set_error() {
  echo "Error: $*" >&2
  set_state \
    --arg error "$1" \
    '.iac_error = $error | .iac_error_date = (now | todate)'
}

# What "docker logs cuos-app" shows: one line per step, marked as everywhere in
# CuOS, and errors as they are. No configuration values: the configuration
# carries passwords and tokens.
step() {
  echo "==> $*" >&2
}

report() {
  case "$*" in
    Error:*|Warning:*) echo "$*" >&2 ;;
    *) step "$*" ;;
  esac
}

# The URL $1 as it may be shown: without user, password and query. The host
# comes after the last "@" - a password may hold one, or a "/", unencoded.
display_url() {
  local url="$1" scheme=""
  if [[ "${url}" == *"://"* ]]; then
    scheme="${url%%://*}://"
    url="${url#*://}"
    if [[ "${url}" == *"?"*"@"* ]]; then
      # The "?" can be in the password or the "@" in the query.
      url="<hidden>"
    fi
    url="${url%%\?*}"
    url="${url##*@}"
  fi
  printf '%s\n' "${scheme}${url}"
}

# Text of git without the credentials a URL in it may carry. The configured URL
# is known and replaced as it is; of any other everything up to the last "@" of
# the word goes, and the query.
redact_urls() {
  local line url
  url="$(jq -r '.iac_repo_url // empty' "${CONFIG_PATH}" 2>/dev/null)"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ -n "${url}" ]]; then
      line="${line//"${url}"/"$(display_url "${url}")"}"
    fi
    printf '%s\n' "${line}"
  done | sed -E -e 's#(://)[^[:space:]]*[?][^[:space:]]*@[^[:space:]]*#\1<hidden>#g' \
    -e 's#(://)[^[:space:]]*@#\1#g' -e 's#(://[^[:space:]?]*)\?[^[:space:]'"'"']*#\1#g'
}

# git, its messages without credentials. Only for calls whose output nobody
# reads: it all goes to the log.
git_logged() {
  git "$@" 2>&1 | redact_urls >&2
  return "${PIPESTATUS[0]}"
}

# The trace carries the configuration, so it is off unless someone asks for it:
#   docker exec cuos-app touch /volume/debug-trace
# From the next cycle on, that cycle's trace is in TRACE_FILE - in memory and
# only root's, never in the log. Starting over with every cycle keeps it small.
TRACE_REQUEST="${T_TRACE_REQUEST:-"/volume/debug-trace"}"
TRACE_FILE="${T_TRACE_FILE:-"/tmp/cuos-iac.trace"}"
trace_on_request() {
  set +x
  if [[ -n "${BASH_XTRACEFD:-}" ]]; then
    # Closes the file behind it as well.
    unset BASH_XTRACEFD
  fi
  rm -f "${TRACE_FILE}"
  [[ -e "${TRACE_REQUEST}" ]] || return 0

  local fd
  (umask 077 && : >"${TRACE_FILE}") || return 0
  exec {fd}>>"${TRACE_FILE}"
  step "Tracing this cycle to ${TRACE_FILE}; it contains secrets. Remove ${TRACE_REQUEST} to stop"
  BASH_XTRACEFD="${fd}"
  set -x
}

get_state() {
  jq -r "$@" "${STATE_FILE}"
}
set_state() {
  # disable xtrace in this function
  (
    set +x

    local new_state
    new_state="$(jq \
      "$@" \
      "${STATE_FILE}")" || exit "$?"
    # Whole or not at all: a full disk or a power loss would leave an empty file.
    if ! echo "${new_state}" >"${STATE_FILE}.new"; then
      rm -f "${STATE_FILE}.new"
      report "Error: Could not write ${STATE_FILE}"
      exit 1
    fi
    mv -f "${STATE_FILE}.new" "${STATE_FILE}"
  )
}
# The next two "up" recreate every container. Two, not one: the first may fail
# halfway. Not until one succeeds: a service that never starts would have all the
# others restarted with every cycle.
request_recreate() {
  set_state '.iac_force_recreate = 2'
}

init_state() {
  # Not "jq .": that is content with an empty file, which stays empty then.
  if ! jq -e 'type == "object"' "${STATE_FILE}" >/dev/null 2>&1; then
    echo "{}" >"${STATE_FILE}"
  fi
  restore_checkout
  set_state '.last_iac_start = (now | todate)'
  if [[ "$(get_state '.iac_state')" != "updating" ]]; then
    set_state '.iac_state = "starting"'
  fi
}

do_update_ca_certificates() {
  if [ -d "/etc/ssl/certs" ]; then
    step "Updating the CA certificates"
    update-ca-certificates --fresh >/dev/null
  fi
}

# The commit this cycle is about. Not HEAD: a refused one never gets there.
candidate_commit=""
# Set while a submodule is missing: the commit is applied, but not recorded, so
# that the next cycle applies it again, with the submodule.
submodules_missing=""

# How many submodules of the checkout $1 have their files.
count_submodules() {
  git -C "$1" submodule status --recursive 2>/dev/null | grep -c '^[^-]'
}

# Submodules at the commits the checkout $1 names. One that cannot be reached
# does not hold up the rest; what needs its files fails by itself.
update_submodules() {
  local path
  submodules_missing=""
  # Docker creates a missing bind source as an empty directory, and git refuses
  # to clone over it.
  while IFS= read -r path; do
    [[ ! -d "$1/${path}" ]] || find "$1/${path}" -mindepth 1 -type d -empty -delete
  done < <(git -C "$1" submodule status 2>/dev/null | sed -n 's/^-[0-9a-f]* //p')

  git_logged -C "$1" submodule --quiet sync --recursive || true
  git_logged -C "$1" submodule --quiet update --init --recursive || true
  git_logged -C "$1" submodule --quiet foreach --recursive 'git fetch --quiet --all' || true
  git_logged -C "$1" submodule --quiet update --init --recursive \
    || {
      submodules_missing=1
      report "Warning: Not every submodule could be fetched. Trying again with the next check."
    }
}

# $1 the URL, $2 the branch or tag, if one is configured. A new checkout in place
# of the one there is, which stays until the new one is complete and verified:
# services have files of it mounted. Returns 2 for a commit that is refused.
git_clone() {
  local repo_url="$1" repo_branch="$2"
  local new_dir="${REPO_DIR}.new" old_dir="${REPO_DIR}.old"
  local branch_args=()
  [[ -z "${repo_branch}" ]] || branch_args=(--branch "${repo_branch}")

  step "Cloning $(display_url "$repo_url")${repo_branch:+, branch ${repo_branch}}"
  if ! rm -rf "${new_dir}" "${old_dir}"; then
    report "Error: Could not remove an earlier checkout beside ${REPO_DIR}."
    return 1
  fi
  if ! git_logged clone --quiet "${branch_args[@]}" "$repo_url" "${new_dir}"; then
    rm -rf "${new_dir}"
    return 1
  fi
  # The default branch of the repository may be one that is gone.
  if ! candidate_commit="$(git -C "${new_dir}" rev-parse --quiet --verify 'HEAD^{commit}')"; then
    report "Error: The repository has no commit on its default branch. Set iac_repo_branch."
    rm -rf "${new_dir}"
    return 1
  fi
  if ! verify_commit "${new_dir}" HEAD; then
    rm -rf "${new_dir}"
    return 2
  fi
  update_submodules "${new_dir}"
  if [[ -n "${submodules_missing}" ]] \
      && (( $(count_submodules "${new_dir}") < $(count_submodules "${REPO_DIR}") )); then
    report "Error: Keeping the checkout: it has a submodule that is out of reach now."
    rm -rf "${new_dir}"
    return 1
  fi

  # Whatever its commit is: the decrypted files are not there yet. Before the
  # swap, or a power loss after it would leave it at that.
  set_state 'del(.iac_commit)'
  if [[ -d "${REPO_DIR}" ]]; then
    # What is mounted from the old checkout is not in the new one.
    request_recreate
    mv -T "${REPO_DIR}" "${old_dir}" || return 1
  fi
  if ! mv -T "${new_dir}" "${REPO_DIR}"; then
    restore_checkout
    return 1
  fi
  # A service may still be writing into it; the next clone tries again.
  rm -rf "${old_dir}" 2>/dev/null || true
  return 0
}

# Interrupted between the two moves of git_clone, there is only the old one.
restore_checkout() {
  if [[ ! -e "${REPO_DIR}" && -d "${REPO_DIR}.old" ]]; then
    mv -T "${REPO_DIR}.old" "${REPO_DIR}"
  fi
}

# $1 the URL, $2 the branch or tag. Moves the checkout to what the repository has
# now, also if its history was rewritten. Returns 0 if it is there, 1 if the
# repository gave no answer, 2 if the commit is refused - the checkout stays then
# -, 3 if only a new clone helps.
fetch_repo() {
  # Not the submodules: one out of reach would fail all of it.
  git_logged -C "$REPO_DIR" fetch --quiet --no-recurse-submodules \
    --prune --prune-tags --force
}
update_checkout() {
  local repo_url="$1" repo_branch="$2"
  local ref commit checkout_args

  if ! fetch_repo; then
    # Out of reach is no reason for a new clone; a checkout that cannot fetch
    # from a repository within reach is.
    git ls-remote --quiet "$repo_url" >/dev/null 2>&1 || return 1
    fetch_repo || return 3
  fi

  local branch="${repo_branch}"
  if [[ -z "${branch}" ]]; then
    # The default branch it was cloned with. Gone means there is another one.
    # Not --short: that is "heads/main" once there is a tag "main".
    branch="$(git -C "$REPO_DIR" symbolic-ref --quiet HEAD)" || return 3
    branch="${branch#refs/heads/}"
  fi
  ref="refs/remotes/origin/${branch}"
  checkout_args=(-B "${branch}" "${ref}")
  if ! git -C "$REPO_DIR" rev-parse --quiet --verify "${ref}^{commit}" >/dev/null; then
    [[ -n "${repo_branch}" ]] || return 3
    ref="refs/tags/${branch}"
    checkout_args=(--detach "${ref}")
  fi
  if ! commit="$(git -C "$REPO_DIR" rev-parse --quiet --verify "${ref}^{commit}")"; then
    report "Error: The repository has no branch or tag '${branch}'."
    return 1
  fi

  candidate_commit="${commit}"
  verify_commit "$REPO_DIR" "${commit}" || return 2

  if [[ "$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" != "${commit}" ]]; then
    # Changes a service made to files of the repository are kept where they are
    # not in the way.
    git -C "$REPO_DIR" checkout --quiet "${checkout_args[@]}" 2>/dev/null \
      || git_logged -C "$REPO_DIR" checkout --quiet --force "${checkout_args[@]}" \
      || return 3
  fi
  update_submodules "$REPO_DIR"
}

# Returns 0 for a commit that is not applied yet, 3 for the one that is, 1 if the
# repository could not be read and 2 if its commit is refused.
clone_or_pull_repo() {
  local repo_url repo_branch rc=3
  repo_url="$(jq -r '.iac_repo_url // empty' "$CONFIG_PATH")"
  repo_branch="$(jq -r '.iac_repo_branch // empty' "$CONFIG_PATH")"
  if [ -z "$repo_url" ]; then
    report "Error: No repo URL provided."
    return 1
  fi

  if [ -d "$REPO_DIR/.git" ]; then
    if [ "$(git -C "$REPO_DIR" config --get remote.origin.url)" == "$repo_url" ]; then
      update_checkout "$repo_url" "$repo_branch"
      rc="$?"
    else
      step "The repository is another one now"
    fi
  fi
  if [[ "${rc}" == "3" ]]; then
    git_clone "$repo_url" "$repo_branch"
    rc="$?"
  fi
  [[ "${rc}" == "0" ]] || return "${rc}"

  local commit
  commit="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" || return 1
  if [[ "$commit" == "$(get_state '.iac_commit')" ]]; then
    step "No new commit, still at ${commit:0:12}"
    return 3
  fi
  step "New commit ${commit:0:12}: $(git -C "$REPO_DIR" log -1 --format=%s 2>/dev/null)"
  return 0
}

decrypt_files() {
  if [[ -n "$(find "$REPO_DIR" -type f -iname \*.enc -print -quit)" ]]; then
    step "Decrypting the encrypted files"
  fi

  IAC_FILE_PASSPHRASE="$(jq -r '.system_file_password // empty' "$CONFIG_PATH")"
  export IAC_FILE_PASSPHRASE

  find "$REPO_DIR" \
    -type f \
    -iname \*.enc \
    -exec "${SCRIPT_DIR}/config-decrypt.sh" "{}" ";"

  export IAC_FILE_PASSPHRASE=

  local exclude_file
  exclude_file="${REPO_DIR}/.git/info/exclude"
  local enc_files
  # Anchored at the repository root, and without the "./" find prints: git
  # matches an exclude pattern against the path from the root, so "./iac/.env"
  # matches nothing at all. Sorted, because find lists in the filesystem's order.
  enc_files="$(cd "$REPO_DIR" && find "." -type f -iname \*.enc | \
    sed -e 's/\.enc$//' -e 's|^\./|/|' | LC_ALL=C sort)"

  # git creates info/ only from its templates, and a clone can be without them.
  mkdir -p "$(dirname "${exclude_file}")"

  # Only the block between the markers is ours to rewrite; whatever else the
  # clone carries in its exclude file stays. An earlier block is removed first.
  local exclude_begin="# BEGIN cuos config-decrypt"
  local exclude_end="# END cuos config-decrypt"
  local kept=""
  if [[ -f "${exclude_file}" ]]; then
    kept="$(sed -e "/^${exclude_begin}\$/,/^${exclude_end}\$/d" "${exclude_file}")"
  fi

  {
    if [[ -n "${kept}" ]]; then
      echo "${kept}"
    fi
    echo "${exclude_begin}"
    if [[ -n "${enc_files}" ]]; then
      echo "${enc_files}"
    fi
    echo "${exclude_end}"
  } >"${exclude_file}"
}

# $1 the checkout, $2 the commit.
verify_commit() {
  local signing_keys
  signing_keys="$(jq -r '(.iac_repo_signing_keys // []) | to_entries[] | "\(.key) \(.value)"' "$CONFIG_PATH")"

  if [[ -z "${signing_keys}" ]]; then
    return 0
  fi

  echo "${signing_keys}" >"${SIGNING_KEYS_FILE}"
  git -C "$1" -c gpg.ssh.allowedSignersFile="${SIGNING_KEYS_FILE}" verify-commit "$2"
  return "$?"
}

cuos_api() {
  local command="$1"
  local json_data="${2:-""}"
  if [[ ! -S $SOCKET_PATH ]]; then
    echo "Socket does not exist: $SOCKET_PATH"
    return 2
  fi
  if [[ "${json_data}" == "-" ]]; then
    json_data="$(cat)"
  fi

  # open file descritor for socat. Input from pipe, Output to stdout
  exec 3> >(socat - UNIX-CONNECT:$SOCKET_PATH)
  local socat_pid="$!"

  # Send a command
  echo "${json_data:-"{}"}" | jq -c --arg command "$command" '.command = $command' >&3
  # wait that socat exists
  wait -f "${socat_pid}"
  # close file descriptor and get return value of socat
  local return_code="$?"
  if [[ "${return_code}" != "0" ]]; then
    echo "socat exited with return code ${return_code}."
    return 1
  fi

  exec 3>&-

  return 0
}

# The configuration this device got from outside: on CuOS the remote layer
# ("cuos config:json"), not /system.json. That one is the remote layer with
# what was set on the device itself (a network configured at the console) over
# it, so it would never equal the repository's while the device overrides a key.
# A configuration-only update restarts this manager before iac_commit is
# recorded, so the commit is applied again after the restart; that second pass
# has to find "no change", or it would restart the manager forever. A CuOS
# without "config:json" is not supported: there the call fails and nothing is
# applied.
# A "local" system has no layers, and its /system.json is what this manager
# wrote.
current_remote_config() {
  if [[ "${SYSTEM_TYPE}" == "cuos" ]]; then
    cuos_api "config:json" | jq -ce '.remote | objects'
  else
    jq -c . "${CONFIG_PATH}"
  fi
}

# $1 and $2 are JSON, $3 an optional key to compare alone. Equal content is
# equal, whatever the order of the keys. Returns 0 if they differ, 1 if not,
# 2 if they could not be compared. The JSON goes in on stdin: as an argument
# it is limited to 128 KiB on Linux, and a custom_ca_certs bundle is more.
json_differs() {
  local rc
  printf '%s\n%s\n' "$1" "$2" | jq -es --arg key "${3:-}" '
    .[0] as $a | .[1] as $b
    | if $key == "" then $a != $b else $a[$key] != $b[$key] end' >/dev/null
  rc="$?"
  case "${rc}" in
    0|1) return "${rc}" ;;
    *) return 2 ;;
  esac
}

# The repository's system.json is the whole of what this device is to be told
# from outside, so it *replaces* the remote layer ("replace": true): a key
# deleted from the repository is gone from the device on the next cycle. Keys
# set on the device stay until the repository changes them.
apply_system_json_if_changed() {
  local repo_system_json="${REPO_DIR}${REPO_DIR_SUBDIR}/system.json"
  if [ ! -f "$repo_system_json" ]; then
    return 1
  fi
  local merged_config
  merged_config="$("${MERGECONFIGS}" "${repo_system_json}" | jq -c .)" || return 1

  local current_config
  if ! current_config="$(current_remote_config)"; then
    report "Error: Could not read the current configuration of the device."
    return 2
  fi

  local need_update_ca_certs=0 differs
  json_differs "${merged_config}" "${current_config}" custom_ca_certs
  case "$?" in
    0) need_update_ca_certs=1 ;;
    1) ;;
    *) report "Error: Could not compare custom_ca_certs with the device's."; return 2 ;;
  esac

  json_differs "${merged_config}" "${current_config}"
  differs="$?"
  if [[ "${differs}" == "2" ]]; then
    report "Error: Could not compare system.json with the device's configuration."
    return 2
  fi

  if [[ "${differs}" == "0" ]]; then
    if [[ "${SYSTEM_TYPE}" == "cuos" ]]; then
      step "Applying the new system.json; if it needs an OS update, the device reboots"
      local update_res
      update_res="$(echo "${merged_config}" | jq '{"config": ., "replace": true}' \
        | cuos_api "update:json" "-")"
      local update_res_err
      update_res_err="$(echo "${update_res}" | jq -r '.err')"
      local update_res_msg
      update_res_msg="$(echo "${update_res}" | jq -r '.message')"
      if [[ "${update_res_err}" != "0" ]]; then
        report "Error: ${update_res_msg}"
        return 2
      fi
    else # assuming local type
      step "Applying the new system.json"
      echo "${merged_config}" | jq . >"${CONFIG_PATH}"
    fi
  else
    # no changes
    return 3
  fi

  # CA certificates might have changed, so we update them
  if [[ "${need_update_ca_certs}" == "1" ]]; then
    do_update_ca_certificates
  fi
  return 0
}

run_docker_compose_build() {
  local compose_file="${REPO_DIR}${REPO_DIR_SUBDIR}/docker-compose.yml"
  if [ ! -f "$compose_file" ]; then
    report "Error: No docker-compose.yml found in repo."
    return 1
  fi
  # resolve symlinks to get the absolute path
  compose_file="$(realpath "$compose_file")"
  if ! "$DOCKERCOMPOSE" -f "$compose_file" config >/dev/null 2>&1; then
    report "Error: Invalid docker-compose file: $compose_file"
    return 1
  fi
  # Run docker-compose with the resolved absolute path
  step "Building the images the services define themselves"
  export COMPOSE_PROJECT_NAME="${IAC_COMPOSE_PROJECT_NAME:-"iac"}"

  "$DOCKERCOMPOSE" -f "$compose_file" build --pull || {
    report "Error: Failed to build images with docker-compose."
    return 1
  }
}

prune_images() {
  docker image prune -a -f --filter "label!=dev.cuos.system" --filter "until=96h" >/dev/null || true
}

# The images just pulled are not in use, and one built long ago counts as old. So
# not after a first failure; but one that lasts may come from a full disk. Once
# per commit: what is deleted here is downloaded again with the next try.
prune_after_failures() {
  [[ "$(get_state '.iac_failures // 0')" != "3" ]] || prune_images
}

run_docker_compose() {
  local compose_file="${REPO_DIR}${REPO_DIR_SUBDIR}/docker-compose.yml"
  if [ ! -f "$compose_file" ]; then
    report "Error: No docker-compose.yml found in repo."
    return 1
  fi
  # resolve symlinks to get the absolute path
  compose_file="$(realpath "$compose_file")"
  if ! "$DOCKERCOMPOSE" -f "$compose_file" config >/dev/null 2>&1; then
    report "Error: Invalid docker-compose file: $compose_file"
    return 1
  fi
  # Run docker-compose with the resolved absolute path
  step "Fetching the service images"
  export COMPOSE_PROJECT_NAME="${IAC_COMPOSE_PROJECT_NAME:-"iac"}"

  "$DOCKERCOMPOSE" -f "$compose_file" pull -q || {
    report "Error: Failed to pull images with docker-compose."
    prune_after_failures
    return 1
  }
  docker_compose_check_digests "$compose_file" || {
    report "Error: Image digest check failed."
    return 1
  }

  local up_args=()
  if [[ "$(get_state '(.iac_force_recreate | numbers) // 0')" -gt 0 ]] \
      && set_state '.iac_force_recreate -= 1'; then
    up_args=(--force-recreate)
  fi

  local up_failed=""
  step "Starting the services"
  "$DOCKERCOMPOSE" \
    -f "$compose_file" \
    up -d \
    "${up_args[@]}" \
    --remove-orphans \
    --pull never \
    || up_failed=1

  docker builder prune --keep-storage 2g -f >/dev/null 2>&1 || true

  if [[ -n "${up_failed}" ]]; then
    report "Error: docker compose could not start every service."
    prune_after_failures
    return 1
  else
    set_state 'del(.iac_force_recreate)'
  fi

  prune_images
}

docker_compose_check_digests() {
  local compose_file="$1"
  local unpinned=""

  images=$("$DOCKERCOMPOSE" -f "$compose_file" config | yq -c '.services[]' -)

  while IFS= read -r image; do
    image_name=$(echo "${image}" | yq -r '.image')
    expected_digest=$(echo "${image}" | jq -r '."x-digest" // empty')
    actual_digest=$(docker inspect --format='{{index .RepoDigests 0}}' "${image_name}" 2>/dev/null | cut -d'@' -f2)

    if [[ "$expected_digest" == "null" || -z "$expected_digest" ]]; then
      unpinned+="${unpinned:+, }${image_name}"
    elif [[ "$actual_digest" != "$expected_digest" ]]; then
      report "Error: Digest mismatch for ${image_name}: expected ${expected_digest}, got ${actual_digest}"
      return 1
    fi
  done <<< "$images"
  [[ -z "${unpinned}" ]] || step "Not pinned by digest: ${unpinned}"
  return 0
}

isleep() {
  sleep "$@" &
  local sleep_pid="$!"

  # Asked for before there was a sleep to interrupt. A file on purpose: anything
  # else could not be taken away again, and would keep this from ever sleeping.
  if [[ -f "${REDEPLOY_REQUEST}" && -w "$(dirname "${REDEPLOY_REQUEST}")" ]]; then
    kill "${sleep_pid}"
  fi

  # Being woken is no news: bash would print "Terminated".
  wait -f "${sleep_pid}" 2>/dev/null
}

counter=0

perform_update() {
  set_state '.last_iac_update_check = (now | todate)'

  # Without a commit on record the current one counts as new, now and for every
  # retry, until it got through.
  if [[ -f "${REDEPLOY_REQUEST}" ]]; then
    step "Redeploy requested: applying the current commit from scratch"
    set_state 'del(.iac_commit)'
    request_recreate
    rm -f "${REDEPLOY_REQUEST}"
  fi

  clone_or_pull_repo
  state="$?"
  if [[ "${state}" == "1" ]]; then
    report "Error: Could not clone/pull repo." >&2
    set_state '.iac_state = "pull repo failed"'
    return 1
  elif [[ "${state}" == "2" ]]; then
    report "Error: Could not verify last commit. Skip applying changes." >&2
    set_state '.iac_state = "verification failed"'
    return 1
  fi

  local subdir
  subdir="$(jq -r '.iac_repo_subdir // empty' "$CONFIG_PATH")"
  REPO_DIR_SUBDIR=""
  if [ -n "$subdir" ]; then
    REPO_DIR_SUBDIR="/$subdir"
  fi

  # A system can be repointed without the repository moving: whoever writes a
  # different iac_repo_subdir into the system config - `cuos patch`, the WebUI,
  # a fleet command - has said that another directory of the same commit
  # describes this system from now on. Read the definition again when that
  # happens, exactly as for a new commit. Without this the change takes effect
  # only at the next push: clone_or_pull_repo reports "no new commit" and the
  # branch below never looks at system.json.
  if [[ "${state}" != "0" ]] && \
      [[ "${subdir}" != "$(get_state '.iac_subdir // "%"')" ]]; then
    report "iac_repo_subdir is now '${subdir:-<repo root>}'."
    state=0
  fi

  # repo has update / is new:
  if [[ "${state}" == "0" ]]; then
    decrypt_files

    # Recorded before the definition is applied, not after it. Applying one can
    # end in a reboot - cuos_api "update:json" writes the other slot and
    # restarts the machine - and nothing below here is reached then. A subdir
    # remembered only afterwards therefore names the previous directory for the
    # whole of an update, and a system repointed back to that directory in that
    # window compares equal and is dropped as "no change": it keeps the version
    # it was moved to, silently, until the repository moves.
    # The failure path below takes it back out, so a cycle that did not get
    # through is tried again.
    set_state --arg subdir "${subdir}" '.iac_subdir = $subdir'

    apply_system_json_if_changed
    local system_json_changed="$?"
    local failed=""
    # system json changed
    if [[ "${system_json_changed}" == "0" ]]; then
      run_docker_compose_build || failed="docker build failed"
      # CA certificates or similar changed
      request_recreate
      run_docker_compose || failed="docker compose failed"
    # system json not changed
    elif [[ "${system_json_changed}" == "3" ]]; then
      run_docker_compose_build || failed="docker build failed"
      run_docker_compose || failed="docker compose failed"
      # TODO: detect if bind mounts changed: restart containers
    else
      failed="applying system.json failed"
    fi

    if [[ -z "${failed}" ]]; then
      local commit
      commit="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo "")"
      if [[ -z "${submodules_missing}" ]]; then
        set_state --arg commit "${commit}" '.iac_commit = $commit'
      fi
      set_state '.last_iac_update = (now | todate)'
      counter=0
    else
      set_state '.iac_subdir = "%"'
      set_state --arg failed "${failed}" '.iac_state = $failed'
      return 1
    fi
  else
    # non tagged images may have changed:
    if ! run_docker_compose; then
      set_state '.iac_state = "docker compose failed"'
      return 1
    fi
  fi

  set_state '.iac_state = "running"'
  return 0
}

ensure_start() {
  local subdir
  subdir="$(jq -r '.iac_repo_subdir // empty' "$CONFIG_PATH")"
  REPO_DIR_SUBDIR=""
  if [ -n "$subdir" ]; then
    REPO_DIR_SUBDIR="/$subdir"
  fi

  # An older version left a refused commit in the checkout. One that was applied
  # had been verified, with the keys of that time.
  if [[ "$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" != "$(get_state '.iac_commit')" ]] \
      && ! verify_commit "$REPO_DIR" HEAD; then
    report "Error: Could not verify the commit of the checkout. Not starting it."
    set_state '.iac_state = "verification failed"'
    return 1
  fi

  if ! run_docker_compose; then
    set_state '.iac_state = "docker compose failed"'
    return 1
  else
    set_state '.iac_state = "running"'
    return 0
  fi
}

perform_update_os_if_not_tagged() {
  # poll os update, only needed if digest is empty
  OS_DIGEST="$(jq -r '.os_image_digest // empty' "${CONFIG_PATH}")"
  if [[ "${OS_DIGEST}" == "" && "${SYSTEM_TYPE}" == "cuos" ]]; then
    counter="$((counter + 1))"
    # every 2h:
    if [[ "${counter}" -ge 8 ]]; then
      local answer
      answer="$(cuos_api "update:json" | jq -r '.message // empty' 2>/dev/null)"
      step "Asked for a new OS image: ${answer:-no answer}"
      counter=0
    fi
  fi
}


# Say once which mode commit verification is in. Without this, "switched off"
# and "the key name is misspelled" look identical from the outside: the manager
# runs normally and verify_commit returns success without checking anything.
# Counting works for both shapes the keys may take, a list or a principal map.
signing_status_reported=0
report_signing_status() {
  [[ "${signing_status_reported}" == "0" ]] || return 0
  signing_status_reported=1

  local count message id level
  count="$(jq -r '(.iac_repo_signing_keys // []) | length' "$CONFIG_PATH" 2>/dev/null)"
  [[ "${count}" =~ ^[0-9]+$ ]] || count=0

  if [[ "${count}" -gt 0 ]]; then
    id="cuos:iac:commit_verification_on"
    level="info"
    message="Commit signature verification is on: ${count} allowed signer(s)."
  else
    id="cuos:iac:commit_verification_off"
    level="warning"
    message="Commit signature verification is OFF: no iac_repo_signing_keys in the configuration. Every commit in the IaC repository is applied unchecked."
  fi

  if [[ "${level}" == "warning" ]]; then
    report "Warning: ${message}"
  else
    report "${message}"
  fi
  # A "local" system has nobody to tell.
  [[ -S "${SOCKET_PATH}" ]] || return 0
  jq -n --arg id "${id}" --arg level "${level}" --arg message "${message}" \
    '{id: $id, level: $level, message: $message}' \
    | cuos_api "report" - || true
}

# Seconds as a person reads them.
duration() {
  if (( $1 >= 3600 )); then
    printf '%dh%02dm' "$(( $1 / 3600 ))" "$(( $1 % 3600 / 60 ))"
  else
    printf '%dm%02ds' "$(( $1 / 60 ))" "$(( $1 % 60 ))"
  fi
}

# Remembers how often in a row the update of this commit failed. A new commit
# starts over: it may be the fix.
record_result() {
  local commit
  if [[ "$1" == "0" ]]; then
    set_state 'del(.iac_failures, .iac_failed_commit)'
    return
  fi
  commit="${candidate_commit:-"$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)"}"
  set_state --arg commit "${commit}" '
    .iac_failures = (if .iac_failed_commit == $commit then .iac_failures // 0 else 0 end) + 1
    | .iac_failed_commit = $commit'
}

# $1 how often in a row it failed, $2 the poll interval. Prints the seconds to
# wait: after a failure 5, 15 and 45 minutes, then the poll interval again, so
# that what can never work does not become a loop. Never longer than the poll
# interval, and a manual device ("infinity") is not updated unasked.
next_wait() {
  local failures="$1" interval="$2" wait
  case "${failures}" in
    1) wait=300 ;;
    2) wait=900 ;;
    3) wait=2700 ;;
    *) wait="" ;;
  esac
  if [[ -z "${wait}" || ! "${interval}" =~ ^[0-9]+$ ]]; then
    echo "${interval}"
    return
  fi
  # A registry that was down is not met by a whole fleet at once.
  wait="$(( wait + RANDOM % 60 ))"
  echo "$(( wait < interval ? wait : interval ))"
}

check_update() {
  trace_on_request
  step "$(date '+%Y-%m-%d %H:%M:%S %Z') Checking for updates"

  if [ ! -f "$CONFIG_PATH" ]; then
    report "Error: $CONFIG_PATH not found, waiting..." >&2
    isleep 10
    exit 1
  fi
  report_signing_status
  if perform_update; then
    record_result 0
    step "Up to date"
  else
    record_result 1
    report "Error: The update failed: $(get_state '.iac_state')"
  fi
  perform_update_os_if_not_tagged
  # TODO: Self update

  POLL_INTERVAL=$(jq -r 'if .iac_manual_updates == true then "infinity"
    else (.iac_poll_interval // 21600 | tostring) end' "$CONFIG_PATH")

  if [[ ! "${POLL_INTERVAL}" =~ ^([1-9][0-9]*|infinity)$ ]]; then
    report "Warning: iac_poll_interval is no number of seconds: ${POLL_INTERVAL}. Using 21600."
    POLL_INTERVAL=21600
  fi

  # randomize the poll interval, to reduce concurrent traffic on update servers:
  if [[ "${POLL_INTERVAL}" != "infinity" && "${POLL_INTERVAL}" -gt 1200 ]]; then
    local poll_rand
    poll_rand="$(( RANDOM % 300 ))"
    POLL_INTERVAL="$(( POLL_INTERVAL - poll_rand ))"
  fi

  local failures next="Next check"
  failures="$(get_state '.iac_failures // 0')"
  POLL_INTERVAL="$(next_wait "${failures}" "${POLL_INTERVAL}")"
  [[ "${failures}" == "0" ]] || next="Next try"

  startup_done

  if [[ "${POLL_INTERVAL}" == "infinity" ]]; then
    step "${next} when an update is triggered (iac_manual_updates)"
    set_state 'del(.iac_next_check)'
  else
    set_state --argjson wait "${POLL_INTERVAL}" '.iac_next_check = (now + $wait | todate)'
    step "${next} in $(duration "${POLL_INTERVAL}")"
  fi

  # if sleep was killed, than force direct os update
  isleep "$POLL_INTERVAL" || counter=999
  set_state '.iac_state = "updating"'
}

# sleep randomly, to reduce concurrent traffic on update servers:
sleep_randomly() {
  local seconds="$(( RANDOM % 180 ))"
  step "First check in ${seconds}s"
  set_state --argjson wait "${seconds}" '.iac_next_check = (now + $wait | todate)'
  isleep "${seconds}"
}

sleep_on_manual_updates() {
  # no sleep if system is updating:
  if [[ ! -d "${REPO_DIR}/.git" || \
      "$(get_state '.iac_state')" == "updating" ]]; then
    return
  fi
  if jq -e '.iac_manual_updates == true' "${CONFIG_PATH}" > /dev/null; then
    ensure_start
    startup_done
    step "Next check when an update is triggered (iac_manual_updates)"
    isleep infinity || counter=999
    set_state '.iac_state = "updating"'
  else
    sleep_randomly
  fi
}

# Start a UNIX socket server that executes /api/trigger for each connection.
# This makes the `trigger` script callable via the socket at ${SOCKET_PATH}.
IAC_SOCKET_PATH="/socket/cuos-iac.sock"

start_socket() {
  mkdir -p "$(dirname "${IAC_SOCKET_PATH}")"
  rm -f "${IAC_SOCKET_PATH}" || true

  # Use fork to handle multiple connections.
  socat UNIX-LISTEN:"${IAC_SOCKET_PATH}",fork,mode=666,unlink-close EXEC:"/api/trigger" &

  IAC_SOCAT_PID="$!"
  # Ensure socat is stopped when the container exits.
  trap 'trap - EXIT; step "Stopping"; kill "${IAC_SOCAT_PID}" 2>/dev/null || true; exit 0' EXIT INT TERM
}

startup_state=0
startup_done() {
  if [[ "${startup_state}" == "0" ]]; then
    startup_state=1
    [[ -S "${SOCKET_PATH}" ]] || return 0
    jq '{"message": ("IaC WebUI reachable via http://"+(.hostname//"<MY IP>")+":8030/ if activated.")}' "${CONFIG_PATH}" | cuos_api "report_app_ready" -
  fi
}


main() {
  trap 'echo "Broken pipe detected!"' PIPE

  step "Starting the IaC manager"
  init_state

  do_update_ca_certificates

  start_socket

  sleep_on_manual_updates

  while true; do
    check_update
  done
}

# Execute main only if script is run, not sourced
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
