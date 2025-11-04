#!/usr/bin/env bash
#
# Copyright IBM Corp All Rights Reserved
#
# SPDX-License-Identifier: Apache-2.0
#

function logging_init() {
  # Reset the output and debug log files
  printf '' > ${LOG_FILE} > ${DEBUG_FILE}

  # Write all output to the control flow log to STDOUT
  tail -f ${LOG_FILE} &

  # Call the exit handler when we exit.
  trap "exit_fn" EXIT

  # Send stdout and stderr from child programs to the debug log file
  exec 1>>${DEBUG_FILE} 2>>${DEBUG_FILE}

  # There can be a race between the tail starting and the next log statement
  sleep 0.5
}

function exit_fn() {
  rc=$?
  set +x

  # Write an error icon to the current logging statement.
  if [ "0" -ne $rc ]; then
    pop_fn $rc
  fi

  # always remove the log trailer when the process exits.
  pkill -P $$
}

function push_fn() {
  # Output each message on a new line for better readability
  echo "   - $@ ..." >> ${LOG_FILE}
}

function log() {
  echo -e $@ >> ${LOG_FILE}
}

function pop_fn() {
  if [ $# -eq 0 ]; then
    # Replace the last line with success checkmark
    sed -i '$s/\.\.\.$/ ✅/' ${LOG_FILE} 2>/dev/null || echo "✅" >> ${LOG_FILE}
    return
  fi

  local res=$1
  if [ $res -eq 0 ]; then
    sed -i '$s/\.\.\.$/ ✅/' ${LOG_FILE} 2>/dev/null || echo "✅" >> ${LOG_FILE}
  elif [ $res -eq 1 ]; then
    sed -i '$s/\.\.\.$/ ⚠️/' ${LOG_FILE} 2>/dev/null || echo "⚠️" >> ${LOG_FILE}
  elif [ $res -eq 2 ]; then
    sed -i '$s/\.\.\.$/ ☠️/' ${LOG_FILE} 2>/dev/null || echo "☠️" >> ${LOG_FILE}
  elif [ $res -eq 127 ]; then
    sed -i '$s/\.\.\.$/ ☠️/' ${LOG_FILE} 2>/dev/null || echo "☠️" >> ${LOG_FILE}
  else
    sed -i '$s/\.\.\.$//' ${LOG_FILE} 2>/dev/null || echo "" >> ${LOG_FILE}
  fi

  if [ $res -ne 0 ]; then
    tail -${LOG_ERROR_LINES} network-debug.log >> ${LOG_FILE}
  fi
}

# Apply the current environment to a k8s template and apply to the cluster.
function apply_template() {
  # Only echo template details in debug mode, otherwise keep output clean
  if [[ "${DEBUG:-}" == "true" ]]; then
    echo "Applying template $1:" >&2
    cat $1 | envsubst >&2
  fi

  cat $1 | envsubst | kubectl -n $2 apply -f - > /dev/null 2>&1
}

# Derive MSP ID from org name if not provided (e.g., acme -> AcmeMSP)
function to_msp_id() {
  local org=$1
  local first=${org:0:1}
  local rest=${org:1}
  echo "${first^^}${rest}MSP"
}

# Wait for a deployment rollout in a namespace
function wait_rollout() {
  local ns=$1
  local deploy=$2
  kubectl -n ${ns} rollout status deploy/${deploy}
}

# Set the calling context to refer the peer binary to the correct org / peer instance
#
# todo: Expose the output of this function to a target that prints the context to STDOUT.
#
# e.g.:
# bash $ source $(network set-peer-context org1 peer2)
# bash $ peer chaincode list
# bash $ ...
function export_peer_context() {
  local org=$1
  local peer=$2

  # Determine the correct base directory for config
  # Use original PWD if available (when called from within a function that cd'd to temp dir)
  local config_base_dir
  local script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
  local repo_root=$(cd -- "${script_dir}/.." &> /dev/null && pwd)
  
  # Priority 1: Use ORIG_PWD if available and config exists
  if [[ -n "${ORIG_PWD:-}" ]] && [[ -d "${ORIG_PWD}/config/${org}" ]]; then
    config_base_dir="${ORIG_PWD}/config/${org}"
  # Priority 2: Use repo_root if config exists (when called from main directory)
  elif [[ -d "${repo_root}/config/${org}" ]]; then
    config_base_dir="${repo_root}/config/${org}"
  # Priority 3: Use PWD if config exists and we're not in a temp dir
  elif [[ "${PWD}" != /tmp/tmp.* ]] && [[ -d "${PWD}/config/${org}" ]]; then
    config_base_dir="${PWD}/config/${org}"
  # Priority 4: For dynamically added orgs (org3+), use org1 config as fallback
  # Dynamically added orgs don't have their own config directory
  # (Don't log this - it's expected behavior for dynamically added orgs)
  elif [[ -d "${repo_root}/config/org1" ]]; then
    config_base_dir="${repo_root}/config/org1"
  # Priority 5: Use ORIG_PWD/org1 if available
  elif [[ -n "${ORIG_PWD:-}" ]] && [[ -d "${ORIG_PWD}/config/org1" ]]; then
    config_base_dir="${ORIG_PWD}/config/org1"
  # Last resort: use org1 config or fail gracefully
  else
    config_base_dir="${repo_root}/config/org1"
    log "Warning: Using org1 config as last resort for ${org}"
  fi

  export FABRIC_CFG_PATH=${config_base_dir}
  export CORE_PEER_ADDRESS=${org}-${peer}.${DOMAIN}:${NGINX_HTTPS_PORT}
  export CORE_PEER_MSPCONFIGPATH=${TEMP_DIR}/enrollments/${org}/users/${org}admin/msp
  export CORE_PEER_TLS_ROOTCERT_FILE=${TEMP_DIR}/channel-msp/peerOrganizations/${org}/msp/tlscacerts/tlsca-signcert.pem
  
  # Derive MSP ID from org name if not already set
  # For dynamically added orgs, use NEW_ORG_MSP_ID if available (when adding new org)
  local msp_id
  if [[ -n "${NEW_ORG_MSP_ID:-}" ]] && [[ "$org" == "${NEW_ORG:-}" ]]; then
    # Use provided MSP ID for new org being added
    msp_id=${NEW_ORG_MSP_ID}
  elif [[ "$org" =~ ^org[0-9]+$ ]]; then
    # Standard org naming: org1 -> Org1MSP
    local first=${org:0:1}
    local rest=${org:1}
    msp_id=$(echo "${first^^}${rest}MSP")
  else
    # Custom org naming: try to find MSP ID from channel config or use org name
    msp_id=$(to_msp_id ${org})
  fi
  export CORE_PEER_LOCALMSPID=${msp_id}
}

function absolute_path() {
  local relative_path=$1

  local abspath="$( cd "${relative_path}" && pwd )"

  echo $abspath
}
