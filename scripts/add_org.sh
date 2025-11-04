#!/usr/bin/env bash
#
# Copyright IBM Corp All Rights Reserved
#
# SPDX-License-Identifier: Apache-2.0
#

function add_org_command_group() {
  local ORG_NAME=$1
  local CHANNEL_NAME=$2
  shift 2
  
  local NUM_PEERS=2
  local MSP_ID=""
  
  # Parse optional arguments
  while [[ $# -gt 0 ]]; do
    case $1 in
      --peers)
        NUM_PEERS="$2"
        shift 2
        ;;
      --msp)
        MSP_ID="$2"
        shift 2
        ;;
      *)
        log "Unknown option: $1"
        print_help
        exit 1
        ;;
    esac
  done
  
  # Validate required arguments
  if [ -z "$ORG_NAME" ] || [ -z "$CHANNEL_NAME" ]; then
    log "Error: ORG_NAME and CHANNEL_NAME are required"
    print_help
    exit 1
  fi
  
  # Set default MSP ID if not provided
  if [ -z "$MSP_ID" ]; then
    # Convert org name to MSP ID (e.g., org3 -> Org3MSP, acme -> AcmeMSP)
    local first_char=${ORG_NAME:0:1}
    local rest=${ORG_NAME:1}
    MSP_ID=$(echo "${first_char^^}${rest}MSP")
  fi
  
  # Validate NUM_PEERS
  if ! [[ "$NUM_PEERS" =~ ^[0-9]+$ ]] || [ "$NUM_PEERS" -lt 1 ]; then
    log "Error: --peers must be a positive integer"
    exit 1
  fi
  
  # Export variables for use in functions
  export NEW_ORG=${ORG_NAME}
  export NEW_ORG_NS=${NS}  # Use same namespace as other orgs (test-network)
  export NEW_CHANNEL_NAME=${CHANNEL_NAME}
  export NEW_ORG_NUM_PEERS=${NUM_PEERS}
  export NEW_ORG_MSP_ID=${MSP_ID}
  
  log "Adding organization \"${NEW_ORG}\" to channel \"${NEW_CHANNEL_NAME}\":"
  log "  MSP ID: ${NEW_ORG_MSP_ID}"
  log "  Number of peers: ${NEW_ORG_NUM_PEERS}"
  
  add_org_to_network
  
  log "🏁 - Organization ${NEW_ORG} has been added to channel ${NEW_CHANNEL_NAME}"
}

function add_org_to_network() {
  push_fn "Adding organization ${NEW_ORG} to network"
  
  # Step 1: Setup infrastructure (namespace, PVC, TLS issuer, configmap)
  setup_new_org_infrastructure
  
  # Step 2: Launch CA and enroll bootstrap user
  launch_new_org_ca
  
  # Step 3: Register/enroll org admin, create peer MSPs
  create_new_org_identities
  
  # Step 4: Launch peers
  launch_new_org_peers
  
  # Step 5: Create channel MSP for new org
  create_new_org_channel_MSP
  
  # Step 6: Add org to channel config
  add_org_to_channel
  
  # Step 7: Join peers to channel
  join_new_org_peers_to_channel
  
  # Step 8: Set anchor peer
  set_new_org_anchor_peer
  
  pop_fn
}

function setup_new_org_infrastructure() {
  push_fn "Setting up infrastructure for ${NEW_ORG}"
  
  # Step 1: Ensure namespace exists (use shared namespace, don't create new one)
  push_fn "Ensuring namespace ${NEW_ORG_NS} exists"
  kubectl get namespace ${NEW_ORG_NS} > /dev/null 2>&1 || kubectl create namespace ${NEW_ORG_NS}
  pop_fn
  
  # Step 2: Determine storage class
  if [ "${CLUSTER_RUNTIME}" == "kind" ]; then
    export STORAGE_CLASS="standard"
  elif [ "${CLUSTER_RUNTIME}" == "k3s" ]; then
    export STORAGE_CLASS="local-path"
  else
    echo "Unknown CLUSTER_RUNTIME ${CLUSTER_RUNTIME}"
    exit 1
  fi
  
  # Step 3: Create PVC from template
  push_fn "Creating PVC for ${NEW_ORG}"
  export ORG=${NEW_ORG}
  export ORG_NS=${NEW_ORG_NS}
  cat ${PWD}/kube/templates/org/pvc.yaml | envsubst | kubectl -n ${NEW_ORG_NS} apply -f -
  unset ORG
  unset ORG_NS
  pop_fn
  
  # Step 4: Initialize TLS cert issuer
  init_new_org_tls_cert_issuer ${NEW_ORG} ${NEW_ORG_NS}
  
  # Step 5: Generate and create configmap
  generate_new_org_config ${NEW_ORG} ${NEW_ORG_NS}
  
  pop_fn
}

function launch_new_org_ca() {
  push_fn "Launching CA for ${NEW_ORG}"
  
  # Apply CA template
  export ORG=${NEW_ORG}
  export ORG_NS=${NEW_ORG_NS}
  apply_template kube/templates/org/ca.yaml ${NEW_ORG_NS}
  
  # Wait for CA deployment to be ready
  kubectl -n ${NEW_ORG_NS} rollout status deploy/${NEW_ORG}-ca
  
  # Small delay to ensure CA is ready to accept connections
  sleep 5
  
  # Enroll bootstrap CA user
  enroll_bootstrap_ECert_CA_user ${NEW_ORG} ${NEW_ORG_NS}
  
  unset ORG
  unset ORG_NS
  
  pop_fn
}

function create_new_org_identities() {
  push_fn "Creating identities for ${NEW_ORG}"
  
  # Step 1: Register org admin
  register_org_admin ${NEW_ORG} ${NEW_ORG}admin ${NEW_ORG}adminpw
  
  # Step 2: Enroll org admin
  enroll_org_admin peer ${NEW_ORG} ${NEW_ORG}admin ${NEW_ORG}adminpw
  
  # Step 3: Create local MSP for all peers
  local peer_num=1
  while [ $peer_num -le ${NEW_ORG_NUM_PEERS} ]; do
    create_peer_local_MSP ${NEW_ORG} peer${peer_num} ${NEW_ORG_NS}
    peer_num=$((peer_num + 1))
  done
  
  pop_fn
}

function launch_new_org_peers() {
  push_fn "Launching peers for ${NEW_ORG}"
  
  # Launch peers
  local peer_num=1
  while [ $peer_num -le ${NEW_ORG_NUM_PEERS} ]; do
    local peer_name="peer${peer_num}"
    push_fn "Launching ${NEW_ORG}-${peer_name}"
    
    # Set environment variables for template substitution
    export ORG=${NEW_ORG}
    export ORG_NS=${NEW_ORG_NS}
    export PEER=${peer_name}
    export MSP_ID=${NEW_ORG_MSP_ID}
    
    # Apply peer template
    apply_template kube/templates/org/peer.yaml ${NEW_ORG_NS}
    
    # Wait for peer deployment to be ready
    kubectl -n ${NEW_ORG_NS} rollout status deploy/${NEW_ORG}-${peer_name}
    
    unset ORG
    unset ORG_NS
    unset PEER
    unset MSP_ID
    
    pop_fn
    peer_num=$((peer_num + 1))
  done
  
  pop_fn
}

function create_new_org_channel_MSP() {
  push_fn "Creating channel MSP for ${NEW_ORG}"
  
  # Create channel MSP using existing function
  create_channel_org_MSP ${NEW_ORG} peer ${NEW_ORG_NS}
  
  pop_fn
}

function add_org_to_channel() {
  push_fn "Adding ${NEW_ORG} to channel ${NEW_CHANNEL_NAME}"
  
  # Create work directory
  local work_dir=$(mktemp -d)
  local original_config=${work_dir}/original_config.json
  local modified_config=${work_dir}/modified_config.json
  local config_tx=${work_dir}/config_update.tx
  
  # Step 1: Fetch current channel config
  # export_peer_context is called inside fetch_channel_config_json
  fetch_channel_config_json ${NEW_CHANNEL_NAME} ${original_config}
  
  # Step 2: Add org to channel config
  local msp_dir=${TEMP_DIR}/channel-msp/peerOrganizations/${NEW_ORG}/msp
  add_org_to_channel_config ${original_config} ${NEW_ORG_MSP_ID} ${msp_dir} ${modified_config}
  
  # Step 3: Create and sign config update transaction
  create_and_sign_config_update ${NEW_CHANNEL_NAME} ${original_config} ${modified_config} ${config_tx}
  
  # Step 4: Submit config update
  submit_config_update ${NEW_CHANNEL_NAME} ${config_tx}
  
  # Cleanup
  rm -rf ${work_dir}
  
  pop_fn
}

function join_new_org_peers_to_channel() {
  push_fn "Joining ${NEW_ORG} peers to channel ${NEW_CHANNEL_NAME}"
  
  # Save original PWD and ensure PATH includes bin directory
  export ORIG_PWD=${PWD}
  local BIN_DIR="${ORIG_PWD}/bin"
  if [[ -d "${BIN_DIR}" ]] && [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
    export PATH="${BIN_DIR}:$PATH"
  fi
  
  local orderer_addr="org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT}"
  local orderer_cafile=${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem
  
  # For peers joining existing channels, they need genesis block (block 0) to initialize ledger
  # Use org1 to fetch genesis block
  export_peer_context org1 peer1
  
  local work_dir=$(mktemp -d)
  local genesis_block=${work_dir}/genesis_block.pb
  
  # Fetch genesis block (block 0) - peers need this to initialize their ledger
  peer channel fetch 0 ${genesis_block} -o ${orderer_addr} -c ${NEW_CHANNEL_NAME} --tls --cafile ${orderer_cafile}
  
  # Join all peers to channel using genesis block
  # After joining, peers will automatically sync subsequent blocks from the orderer
  local peer_num=1
  while [ $peer_num -le ${NEW_ORG_NUM_PEERS} ]; do
    local peer_name="peer${peer_num}"
    push_fn "Joining ${NEW_ORG}-${peer_name} to channel ${NEW_CHANNEL_NAME}"
    
    export_peer_context ${NEW_ORG} ${peer_name}
    
    # Join using genesis block - peer will sync remaining blocks automatically
    peer channel join \
      --blockpath ${genesis_block} \
      --orderer ${orderer_addr} \
      --connTimeout ${ORDERER_TIMEOUT} \
      --tls \
      --cafile ${orderer_cafile}
    
    pop_fn
    peer_num=$((peer_num + 1))
  done
  
  # Cleanup
  rm -rf ${work_dir}
  
  unset ORIG_PWD
  
  pop_fn
}

function set_new_org_anchor_peer() {
  push_fn "Setting anchor peer for ${NEW_ORG}"
  
  # Use the first peer as anchor peer
  local anchor_host="${NEW_ORG}-peer1"
  local anchor_port=7051
  
  # Source the set_anchor_peer_dynamic script
  . scripts/set_anchor_peer_dynamic.sh
  
  # Call the function from set_anchor_peer_dynamic.sh
  set_anchor_peer_dynamic ${NEW_ORG_MSP_ID} ${NEW_CHANNEL_NAME} ${anchor_host} ${anchor_port}
  
  pop_fn
}

