#!/usr/bin/env bash
#
# Copyright IBM Corp All Rights Reserved
#
# SPDX-License-Identifier: Apache-2.0
#

# Helper function to get list of organizations in a channel
function get_channel_orgs() {
  local channel_name=${1:-${CHANNEL_NAME}}
  
  if [[ -z "$channel_name" ]]; then
    log "Error: Channel name not specified"
    echo ""
    return 1
  fi
  
  # Use existing channel config if available, otherwise fetch it
  local config_file=$(mktemp)
  local cleanup_needed=0
  
  # Try to get channel config
  if ! fetch_channel_config_json ${channel_name} ${config_file} 2>/dev/null; then
    log "Warning: Could not fetch channel config for ${channel_name}, using defaults"
    echo "org1 org2"
    rm -f ${config_file}
    return 0
  fi
  cleanup_needed=1
  
  # Extract all MSP IDs from Application groups
  local existing_msp_ids=$(jq -r '.channel_group.groups.Application.groups | keys[]' ${config_file} 2>/dev/null | grep -E '^Org[0-9]+MSP$' | sort || echo "")
  
  if [[ -z "$existing_msp_ids" ]]; then
    log "Warning: Could not extract MSP IDs from channel config, using defaults"
    if [[ $cleanup_needed -eq 1 ]]; then
      rm -f ${config_file}
    fi
    echo "org1 org2"
    return 0
  fi
  
  # Convert MSP IDs to org names (Org1MSP -> org1)
  local existing_orgs=""
  for msp_id in $existing_msp_ids; do
    local org_name=$(echo "$msp_id" | sed 's/MSP$//' | tr '[:upper:]' '[:lower:]')
    if [[ "$org_name" != "org0" ]]; then
      existing_orgs="${existing_orgs} ${org_name}"
    fi
  done
  existing_orgs=$(echo $existing_orgs | xargs)  # Trim whitespace
  
  # Fallback to default orgs if extraction failed
  if [[ -z "$existing_orgs" ]]; then
    log "Warning: No orgs extracted, falling back to org1 org2"
    existing_orgs="org1 org2"
  fi
  
  if [[ $cleanup_needed -eq 1 ]]; then
    rm -f ${config_file}
  fi
  
  echo $existing_orgs
}

# Helper function to get number of peers for an organization
function get_org_peers() {
  local org=$1
  local ns=$(get_org_namespace $org)
  
  # Try to count peer deployments in the namespace
  local peer_count=$(kubectl get deployments -n ${ns} -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n' | grep -E "${org}-peer[0-9]+$" | wc -l)
  
  if [[ ${peer_count} -gt 0 ]]; then
    echo ${peer_count}
  else
    # Default to 2 peers if we can't determine
    echo 2
  fi
}

# Helper function to get namespace for an organization
function get_org_namespace() {
  local org=$1
  
  # Check for standard org namespace variables (ORG1_NS, ORG2_NS, etc.)
  local ns_var=$(echo "${org}" | tr '[:lower:]' '[:upper:]' | sed 's/ORG/ORG_NS/')
  local ns=${!ns_var:-}
  
  if [[ -n "$ns" ]]; then
    echo $ns
    return 0
  fi
  
  # For dynamically added orgs, check if namespace exists or use shared namespace
  if kubectl get namespace ${org} > /dev/null 2>&1; then
    echo ${org}
  else
    # Use shared namespace if it exists (test-network)
    if kubectl get namespace test-network > /dev/null 2>&1; then
      echo "test-network"
    else
      # Fallback to org name
      echo ${org}
    fi
  fi
}

# chaincode "group" commands.  Like "main" for chaincode sub-command group.
function chaincode_command_group() {
  #set -x

  COMMAND=$1
  shift

  if [ "${COMMAND}" == "deploy" ]; then
    log "Deploying chaincode"
    deploy_chaincode $@
    log "🏁 - Chaincode is ready."

  elif [ "${COMMAND}" == "activate" ]; then
    log "Activating chaincode"
    activate_chaincode $@
    log "🏁 - Chaincode is ready."

  elif [ "${COMMAND}" == "package" ]; then
    log "Packaging chaincode"
    package_chaincode $@
    log "🏁 - Chaincode package is ready."

  elif [ "${COMMAND}" == "id" ]; then
    set_chaincode_id $@
    log $CHAINCODE_ID

  elif [ "${COMMAND}" == "launch" ]; then
    log "Launching chaincode services"
    launch_chaincode $@
    log "🏁 - Chaincode services are ready"

  elif [ "${COMMAND}" == "install" ]; then
    log "Installing chaincode for all organizations in channel"
    install_chaincode $@
    log "🏁 - Chaincode is installed"

  elif [ "${COMMAND}" == "approve" ]; then
    log "Approving chaincode for all organizations in channel"
    approve_chaincode $@
    log "🏁 - Chaincode is approved"

  elif [ "${COMMAND}" == "commit" ]; then
    log "Committing chaincode to channel"
    commit_chaincode $@
    log "🏁 - Chaincode is committed"

  elif [ "${COMMAND}" == "invoke" ]; then
    invoke_chaincode $@ 2>> ${LOG_FILE}

  elif [ "${COMMAND}" == "query" ]; then
    query_chaincode $@ >> ${LOG_FILE}

  elif [ "${COMMAND}" == "metadata" ]; then
    query_chaincode_metadata $@ >> ${LOG_FILE}

  else
    print_help
    exit 1
  fi
}

# Convenience routine to "do everything" required to bring up a sample CC.
function deploy_chaincode() {
  local cc_name=$1
  local cc_label=$1
  local cc_folder=$(absolute_path $2)
  local temp_folder=$(mktemp -d)
  local cc_package=${temp_folder}/${cc_name}.tgz

  prepare_chaincode_image ${cc_folder} ${cc_name}
  package_chaincode       ${cc_name} ${cc_label} ${cc_package}

  if [ "${CHAINCODE_BUILDER}" == "ccaas" ]; then
    set_chaincode_id      ${cc_package}
    launch_chaincode      ${cc_name} ${CHAINCODE_ID} ${CHAINCODE_IMAGE} ${CHANNEL_NAME}
  fi

  activate_chaincode      ${cc_name} ${cc_package} ${CHANNEL_NAME}
}

# Prepare a chaincode image for use in a builder package.
# Sets the CHAINCODE_IMAGE environment variable
function prepare_chaincode_image() {
  local cc_folder=$1
  local cc_name=$2

  build_chaincode_image ${cc_folder} ${cc_name}

  if [ "${CLUSTER_RUNTIME}" == "k3s" ]; then
    # For rancher / k3s runtimes, bypass the local container registry and load images directly from the image cache.
    export CHAINCODE_IMAGE=${cc_name}
  else
    # For KIND and k8s-builder environments, publish the image to a local docker registry
    export CHAINCODE_IMAGE=localhost:${LOCAL_REGISTRY_PORT}/${cc_name}
    publish_chaincode_image ${cc_name} ${CHAINCODE_IMAGE}
  fi
}

function build_chaincode_image() {
  local cc_folder=$1
  local cc_name=$2

  push_fn "Building chaincode image ${cc_name}"

  $CONTAINER_CLI build ${CONTAINER_NAMESPACE} -t ${cc_name} ${cc_folder}

  pop_fn
}

# tag a docker image with a new name and publish to a remote container registry
function publish_chaincode_image() {
  local cc_name=$1
  local cc_url=$2
  push_fn "Publishing chaincode image ${cc_url}"

  ${CONTAINER_CLI} tag  ${cc_name} ${cc_url}
  ${CONTAINER_CLI} push ${cc_url}

  pop_fn
}

# Convenience routine to "do everything other than package and launch" a sample CC.
# When debugging a chaincode server, the process must be launched prior to completing
# the chaincode lifecycle at the peer.  This routine provides a route for packaging
# and installing the chaincode out of band, and a single target to complete the peer
# chaincode lifecycle.
function activate_chaincode() {
  local cc_name=$1
  local cc_package=$2
  local channel_name=${3:-${CHANNEL_NAME}}

  set_chaincode_id    ${cc_package}

  install_chaincode   ${cc_package} ${channel_name}
  approve_chaincode   ${cc_name} ${CHAINCODE_ID} ${channel_name}
  commit_chaincode    ${cc_name} ${channel_name}
}

function query_chaincode() {
  local cc_name=$1
  shift

  set -x

  export_peer_context org1 peer1

  peer chaincode query \
    -n  $cc_name \
    -C  $CHANNEL_NAME \
    -c  $@ \
    ${QUERY_EXTRA_ARGS}
}

function query_chaincode_metadata() {
  local cc_name=$1
  shift

  set -x
  local args='{"Args":["org.hyperledger.fabric:GetMetadata"]}'

  log ''
  log 'Org1-Peer1:'
  export_peer_context org1 peer1
  peer chaincode query -n $cc_name -C $CHANNEL_NAME -c $args

  log ''
  log 'Org1-Peer2:'
  export_peer_context org1 peer2
  peer chaincode query -n $cc_name -C $CHANNEL_NAME -c $args
}

function invoke_chaincode() {
  local cc_name=$1
  shift

  export_peer_context org1 peer1

  peer chaincode invoke \
    -n              $cc_name \
    -C              $CHANNEL_NAME \
    -c              $@ \
    --orderer       org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT} \
    --connTimeout   ${ORDERER_TIMEOUT} \
    --tls --cafile  ${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem \
    ${INVOKE_EXTRA_ARGS}

  sleep 2
}

function package_chaincode() {

  if [ "${CHAINCODE_BUILDER}" == "k8s" ]; then
    package_k8s_chaincode $@

  elif [ "${CHAINCODE_BUILDER}" == "ccaas" ]; then
    package_ccaas_chaincode $@

  else
    log "Unknown CHAINCODE_BUILDER ${CHAINCODE_BUILDER}"
    exit 1
  fi
}

# The k8s builder expects EXACTLY an IMMUTABLE image digest referencing a SPECIFIC image layer at a container registry.
function package_k8s_chaincode() {
  local cc_name=$1
  local cc_label=$2
  local cc_archive=$3

  local cc_folder=$(dirname $cc_archive)
  local archive_name=$(basename $cc_archive)

  push_fn "Packaging k8s chaincode ${cc_archive}"

  mkdir -p ${cc_folder}

  # Find the docker image digest associated with the image at the container registry
  local cc_digest=$(${CONTAINER_CLI} inspect --format='{{index .RepoDigests 0}}' ${CHAINCODE_IMAGE} | cut -d'@' -f2)

  cat << IMAGEJSON-EOF > ${cc_folder}/image.json
{
  "name": "${CHAINCODE_IMAGE}",
  "digest": "${cc_digest}"
}
IMAGEJSON-EOF

  cat << METADATAJSON-EOF > ${cc_folder}/metadata.json
{
    "type": "k8s",
    "label": "${cc_label}"
}
METADATAJSON-EOF

  tar -C ${cc_folder} -zcf ${cc_folder}/code.tar.gz image.json
  tar -C ${cc_folder} -zcf ${cc_archive} code.tar.gz metadata.json

  rm ${cc_folder}/code.tar.gz

  pop_fn
}

function package_ccaas_chaincode() {
  local cc_name=$1
  local cc_label=$2
  local cc_archive=$3

  local cc_folder=$(dirname $cc_archive)
  local archive_name=$(basename $cc_archive)

  push_fn "Packaging ccaas chaincode ${cc_label}"

  mkdir -p ${cc_folder}

  # Allow the user to override the service URL for the endpoint.  This allows, for instance,
  # local debugging at the 'host.docker.internal' DNS alias.
  local cc_default_address="{{.peername}}-ccaas-${cc_name}:9999"
  local cc_address=${TEST_NETWORK_CHAINCODE_ADDRESS:-$cc_default_address}

  cat << EOF > ${cc_folder}/connection.json
{
  "address": "${cc_address}",
  "dial_timeout": "10s",
  "tls_required": false
}
EOF

  cat << EOF > ${cc_folder}/metadata.json
{
  "type": "ccaas",
  "label": "${cc_label}"
}
EOF

  tar -C ${cc_folder} -zcf ${cc_folder}/code.tar.gz connection.json
  tar -C ${cc_folder} -zcf ${cc_archive} code.tar.gz metadata.json

  rm ${cc_folder}/code.tar.gz

  pop_fn
}

function launch_chaincode_service() {
  local org=$1
  local peer=$2
  local cc_name=$3
  local cc_id=$4
  local cc_image=$5
  push_fn "Launching chaincode container \"${cc_image}\" for ${org}-${peer}"

  # Get namespace for this org
  local ns=$(get_org_namespace ${org})
  
  # Check if org-specific template exists, otherwise use generic template path
  local template_path="kube/${org}/${org}-cc-template.yaml"
  if [[ ! -f "${template_path}" ]]; then
    # Try generic template if org-specific doesn't exist
    template_path="kube/templates/org/cc-template.yaml"
    if [[ ! -f "${template_path}" ]]; then
      # Fallback: try to find any org's template as a reference
      if [[ -f "kube/org1/org1-cc-template.yaml" ]]; then
        template_path="kube/org1/org1-cc-template.yaml"
      else
        log "Error: No chaincode template found for ${org}"
        pop_fn
        return 1
      fi
    fi
  fi

  # The chaincode endpoint needs to have the generated chaincode ID available in the environment.
  # This could be from a config map, a secret, or by directly editing the deployment spec.  Here we'll keep
  # things simple by using sed to substitute script variables into a yaml template.
  # Replace template variables and also replace hardcoded org1 references with dynamic org name
  # Note: Template has org1{{PEER_NAME}} which becomes org1peer1 when {{PEER_NAME}}=peer1
  # We need to replace org1{{PEER_NAME}} with ${org}{{PEER_NAME}} first, then replace {{PEER_NAME}}
  cat ${template_path} \
    | sed "s,org1{{PEER_NAME}},${org}{{PEER_NAME}},g" \
    | sed "s,org1-{{PEER_NAME}},${org}-{{PEER_NAME}},g" \
    | sed "s,{{CHAINCODE_NAME}},${cc_name},g" \
    | sed "s,{{CHAINCODE_ID}},${cc_id},g" \
    | sed "s,{{CHAINCODE_IMAGE}},${cc_image},g" \
    | sed "s,{{PEER_NAME}},${peer},g" \
    | exec kubectl -n ${ns} apply -f -

  kubectl -n ${ns} rollout status deploy/${org}${peer}-ccaas-${cc_name}

  pop_fn
}

function launch_chaincode() {
  local cc_name=$1
  local cc_id=$2
  local cc_image=$3
  local channel_name=${4:-${CHANNEL_NAME}}

  # Get all organizations in the channel
  local orgs=$(get_channel_orgs ${channel_name})
  
  if [[ -z "$orgs" ]]; then
    log "Error: No organizations found in channel ${channel_name}"
    return 1
  fi
  
  log "Launching chaincode services for organizations: $orgs"
  
  # Launch chaincode service for all peers of all orgs in the channel
  for org in $orgs; do
    local num_peers=$(get_org_peers ${org})
    local peer_num=1
    
    while [ $peer_num -le ${num_peers} ]; do
      local peer_name="peer${peer_num}"
      launch_chaincode_service ${org} ${peer_name} ${cc_name} ${cc_id} ${cc_image}
      peer_num=$((peer_num + 1))
    done
  done
}

function install_chaincode_for() {
  local org=$1
  local peer=$2
  local cc_package=$3
  push_fn "Installing chaincode for org ${org} peer ${peer}"

  export_peer_context $org $peer

  peer lifecycle chaincode install $cc_package ${INSTALL_EXTRA_ARGS}

  pop_fn
}

# Package and install the chaincode, but do not activate.
function install_chaincode() {
  local cc_package=$1
  local channel_name=${2:-${CHANNEL_NAME}}

  # Get all organizations in the channel
  local orgs=$(get_channel_orgs ${channel_name})
  
  if [[ -z "$orgs" ]]; then
    log "Error: No organizations found in channel ${channel_name}"
    return 1
  fi
  
  log "Installing chaincode for organizations: $orgs"
  
  # Install chaincode on all peers of all orgs in the channel
  for org in $orgs; do
    local num_peers=$(get_org_peers ${org})
    local peer_num=1
    
    while [ $peer_num -le ${num_peers} ]; do
      local peer_name="peer${peer_num}"
      install_chaincode_for ${org} ${peer_name} ${cc_package}
      peer_num=$((peer_num + 1))
    done
  done
}

# approve the chaincode package for an org and assign a name
function approve_chaincode() {
  local cc_name=$1
  local cc_id=$2
  local channel_name=${3:-${CHANNEL_NAME}}

  # Get all organizations in the channel
  local orgs=$(get_channel_orgs ${channel_name})
  
  if [[ -z "$orgs" ]]; then
    log "Error: No organizations found in channel ${channel_name}"
    return 1
  fi
  
  log "Approving chaincode ${cc_name} with ID ${cc_id} for organizations: $orgs"
  
  # Each org needs to approve separately
  # Use first peer of each org for approval (typically peer1)
  for org in $orgs; do
    push_fn "Approving chaincode ${cc_name} for ${org}"

    export_peer_context ${org} peer1

    peer lifecycle \
      chaincode approveformyorg \
      --channelID     ${channel_name} \
      --name          ${cc_name} \
      --version       1 \
      --package-id    ${cc_id} \
      --sequence      1 \
      --orderer       org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT} \
      --connTimeout   ${ORDERER_TIMEOUT} \
      --tls --cafile  ${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem \
      ${APPROVE_EXTRA_ARGS}

    pop_fn
  done
}

# commit the named chaincode for an org
# Note: Only needs to be committed once after all orgs have approved
function commit_chaincode() {
  local cc_name=$1
  local channel_name=${2:-${CHANNEL_NAME}}

  # Get all organizations in the channel (for logging/verification)
  local orgs=$(get_channel_orgs ${channel_name})
  
  if [[ -z "$orgs" ]]; then
    log "Error: No organizations found in channel ${channel_name}"
    return 1
  fi
  
  log "Committing chaincode ${cc_name} to channel ${channel_name}"
  log "All organizations should have approved: $orgs"
  
  push_fn "Committing chaincode ${cc_name}"

  # Use first org's peer1 for commit (any org can commit, but all must have approved)
  local first_org=$(echo $orgs | cut -d' ' -f1)
  export_peer_context ${first_org} peer1

  peer lifecycle \
    chaincode commit \
    --channelID     ${channel_name} \
    --name          ${cc_name} \
    --version       1 \
    --sequence      1 \
    --orderer       org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT} \
    --connTimeout   ${ORDERER_TIMEOUT} \
    --tls --cafile  ${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem \
    ${COMMIT_EXTRA_ARGS}

  pop_fn
}

function set_chaincode_id() {
  local cc_package=$1

  cc_sha256=$(shasum -a 256 ${cc_package} | tr -s ' ' | cut -d ' ' -f 1)
  cc_label=$(tar zxfO ${cc_package} metadata.json | jq -r '.label')

  CHAINCODE_ID=${cc_label}:${cc_sha256}
}

