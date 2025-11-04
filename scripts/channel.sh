#!/usr/bin/env bash
#
# Copyright IBM Corp All Rights Reserved
#
# SPDX-License-Identifier: Apache-2.0
#

function channel_command_group() {
  # set -x

  COMMAND=$1
  shift

  if [ "${COMMAND}" == "create" ]; then
    log "Creating channel \"${CHANNEL_NAME}\":"
    channel_up
    log "🏁 - Channel is ready."

  else
    print_help
    exit 1
  fi
}

function channel_up() {

  register_org_admins
  enroll_org_admins

  create_channel_MSP
  create_genesis_block

  join_channel_orderers
  join_channel_peers
}

function register_org_admins() {
  push_fn "Registering org Admin users"

  register_org_admin org0 org0admin org0adminpw
  register_org_admin org1 org1admin org1adminpw
  register_org_admin org2 org2admin org2adminpw

  pop_fn
}

# Register the org admin user
function register_org_admin() {
  local type=admin
  local org=$1
  local id_name=$2
  local id_secret=$3
  local ca_name=${org}-ca

  echo "Registering org admin ${id_name}"

  fabric-ca-client  register \
    --id.name       ${id_name} \
    --id.secret     ${id_secret} \
    --id.type       ${type} \
    --url           https://${ca_name}.${DOMAIN}:${NGINX_HTTPS_PORT} \
    --tls.certfiles $TEMP_DIR/cas/${ca_name}/tlsca-cert.pem \
    --mspdir        $TEMP_DIR/enrollments/${org}/users/${RCAADMIN_USER}/msp \
    --id.attrs      "hf.Registrar.Roles=client,hf.Registrar.Attributes=*,hf.Revoker=true,hf.GenCRL=true,admin=true:ecert,abac.init=true:ecert"
}

function enroll_org_admins() {
  push_fn "Enrolling org Admin users"

  enroll_org_admin orderer  org0 org0admin org0adminpw
  enroll_org_admin peer     org1 org1admin org1adminpw
  enroll_org_admin peer     org2 org2admin org2adminpw

  pop_fn
}

# Enroll the admin client to the local certificate storage folder.
function enroll_org_admin() {
  local type=$1
  local org=$2
  local username=$3
  local password=$4

  echo "Enrolling $type org admin $username"

  ENROLLMENTS_DIR=${TEMP_DIR}/enrollments
  ORG_ADMIN_DIR=${ENROLLMENTS_DIR}/${org}/users/${username}

  # skip the enrollment if the admin certificate is available.
  if [ -f "${ORG_ADMIN_DIR}/msp/keystore/key.pem" ]; then
    echo "Found an existing admin enrollment at ${ORG_ADMIN_DIR}"
    return
  fi

  # Determine the CA information and TLS certificate
  CA_NAME=${org}-ca
  CA_DIR=${TEMP_DIR}/cas/${CA_NAME}

  CA_AUTH=${username}:${password}
  CA_HOST=${CA_NAME}.${DOMAIN}
  CA_PORT=${NGINX_HTTPS_PORT}
  CA_URL=https://${CA_AUTH}@${CA_HOST}:${CA_PORT}

  # enroll the org admin
  FABRIC_CA_CLIENT_HOME=${ORG_ADMIN_DIR} fabric-ca-client enroll \
    --url ${CA_URL} \
    --tls.certfiles ${CA_DIR}/tlsca-cert.pem

  # Construct an msp config.yaml
  CA_CERT_NAME=${CA_NAME}-$(echo $DOMAIN | tr -s . -)-${CA_PORT}.pem

  create_msp_config_yaml ${CA_NAME} ${CA_CERT_NAME} ${ORG_ADMIN_DIR}/msp

  # private keys are hashed by name, but we only support one enrollment.
  # test-network examples refer to this as "server.key", which is incorrect.
  # This is the private key used to endorse transactions using the admin's
  # public key.
  mv ${ORG_ADMIN_DIR}/msp/keystore/*_sk ${ORG_ADMIN_DIR}/msp/keystore/key.pem
}

# create an enrollment MSP config.yaml
function create_msp_config_yaml() {
  local ca_name=$1
  local ca_cert_name=$2
  local msp_dir=$3
  echo "Creating msp config ${msp_dir}/config.yaml with cert ${ca_cert_name}"

  cat << EOF > ${msp_dir}/config.yaml
NodeOUs:
  Enable: true
  ClientOUIdentifier:
    Certificate: cacerts/${ca_cert_name}
    OrganizationalUnitIdentifier: client
  PeerOUIdentifier:
    Certificate: cacerts/${ca_cert_name}
    OrganizationalUnitIdentifier: peer
  AdminOUIdentifier:
    Certificate: cacerts/${ca_cert_name}
    OrganizationalUnitIdentifier: admin
  OrdererOUIdentifier:
    Certificate: cacerts/${ca_cert_name}
    OrganizationalUnitIdentifier: orderer
EOF
}

function create_channel_MSP() {
  push_fn "Creating channel MSP"

  create_channel_org_MSP org0 orderer $ORG0_NS
  create_channel_org_MSP org1 peer $ORG1_NS
  create_channel_org_MSP org2 peer $ORG2_NS

  extract_orderer_cert org0 orderer1
  extract_orderer_cert org0 orderer2
  extract_orderer_cert org0 orderer3
  if  [ "${ORDERER_TYPE}" == "bft" ]; then
      extract_orderer_cert org0 orderer4
  fi

  pop_fn
}

function create_channel_org_MSP() {
  local org=$1
  local type=$2
  local ns=$3
  local ca_name=${org}-ca

  ORG_MSP_DIR=${TEMP_DIR}/channel-msp/${type}Organizations/${org}/msp
  mkdir -p ${ORG_MSP_DIR}/cacerts
  mkdir -p ${ORG_MSP_DIR}/tlscacerts

  # extract the CA's signing authority from the CA/cainfo response
  curl -s \
    --cacert ${TEMP_DIR}/cas/${ca_name}/tlsca-cert.pem \
    https://${ca_name}.${DOMAIN}:${NGINX_HTTPS_PORT}/cainfo \
    | jq -r .result.CAChain \
    | base64 -d \
    > ${ORG_MSP_DIR}/cacerts/ca-signcert.pem

  # extract the CA's TLS CA certificate from the cert-manager secret
  kubectl -n $ns get secret ${ca_name}-tls-cert -o json \
    | jq -r .data.\"ca.crt\" \
    | base64 -d \
    > ${ORG_MSP_DIR}/tlscacerts/tlsca-signcert.pem

  # create an MSP config.yaml with the CA's signing certificate
  create_msp_config_yaml ${ca_name} ca-signcert.pem ${ORG_MSP_DIR}
}

# Extract an orderer's signing certificate for inclusion in the channel config block
function extract_orderer_cert() {
  local org=$1
  local orderer=$2
  local ns=$ORG0_NS

  echo "Extracting cert for $org $orderer"

  ORDERER_TLS_DIR=${TEMP_DIR}/channel-msp/ordererOrganizations/${org}/orderers/${org}-${orderer}/tls
  mkdir -p $ORDERER_TLS_DIR/signcerts

  kubectl -n $ns get secret ${org}-${orderer}-tls-cert -o json \
    | jq -r .data.\"tls.crt\" \
    | base64 -d \
    > ${ORDERER_TLS_DIR}/signcerts/tls-cert.pem

  # For the orderer type is BFT, retrieve the enrollment certificate from the pod
  POD_NAME=$(kubectl -n $ns get pods -l app=${org}-${orderer} -o jsonpath="{.items[0].metadata.name}")
  # - Check if the pod exists before proceeding
  if [ -z "$POD_NAME" ]; then
    fatalln "Error: No Pod found with label app=${org}-${orderer} in namespace $ns"
  fi
  # - Copy the enrollment certificate from the pod to the local machine
  kubectl -n $ns cp ${POD_NAME}:var/hyperledger/fabric/organizations/ordererOrganizations/${org}.example.com/orderers/${org}-${orderer}.${org}.example.com/msp/signcerts/cert.pem ${TEMP_DIR}/channel-msp/ordererOrganizations/${org}/orderers/${org}-${orderer}/cert.pem
}

function create_genesis_block() {
  push_fn "Creating channel genesis block"

  # Define the default channel configtx and profile
  local profile="TwoOrgsApplicationGenesis"
  cat ${PWD}/config/org0/configtx-template.yaml | envsubst > ${TEMP_DIR}/configtx.yaml

  # Overwrite configtx and profile for bft orderer
  if  [ "${ORDERER_TYPE}" == "bft" ]; then
    cat ${PWD}/config/org0/bft/configtx-template.yaml | envsubst > ${TEMP_DIR}/configtx.yaml
    profile="ChannelUsingBFT"
  fi

  FABRIC_CFG_PATH=${TEMP_DIR} \
    configtxgen \
      -profile      $profile \
      -channelID    $CHANNEL_NAME \
      -outputBlock  ${TEMP_DIR}/genesis_block.pb

  # configtxgen -inspectBlock ${TEMP_DIR}/genesis_block.pb

  pop_fn
}

function join_channel_orderers() {
  push_fn "Joining orderers to channel ${CHANNEL_NAME}"

  join_channel_orderer org0 orderer1
  join_channel_orderer org0 orderer2
  join_channel_orderer org0 orderer3
  if  [ "${ORDERER_TYPE}" == "bft" ]; then
    join_channel_orderer org0 orderer4
  fi

  # todo: readiness / liveiness equivalent for channel?  Needs a little bit to settle before peers can join.
  sleep 10

  pop_fn
}

# Request from the channel ADMIN api that the orderer joins the target channel
function join_channel_orderer() {
  local org=$1
  local orderer=$2

  # The client certificate presented in this case is the admin user's enrollment key.  This is a stronger assertion
  # of identity than the Docker Compose network, which transmits the orderer node's TLS key pair directly
  osnadmin channel join \
    --orderer-address ${org}-${orderer}-admin.${DOMAIN}:${NGINX_HTTPS_PORT} \
    --ca-file         ${TEMP_DIR}/channel-msp/ordererOrganizations/${org}/orderers/${org}-${orderer}/tls/signcerts/tls-cert.pem \
    --client-cert     ${TEMP_DIR}/enrollments/${org}/users/${org}admin/msp/signcerts/cert.pem \
    --client-key      ${TEMP_DIR}/enrollments/${org}/users/${org}admin/msp/keystore/key.pem \
    --channelID       ${CHANNEL_NAME} \
    --config-block    ${TEMP_DIR}/genesis_block.pb
}

function join_channel_peers() {
  join_org_peers org1
  join_org_peers org2
}

function join_org_peers() {
  local org=$1
  push_fn "Joining ${org} peers to channel ${CHANNEL_NAME}"

  # Join peers to channel
  join_channel_peer $org peer1
  join_channel_peer $org peer2

  pop_fn
}

function join_channel_peer() {
  local org=$1
  local peer=$2

  export_peer_context $org $peer

  peer channel join \
    --blockpath   ${TEMP_DIR}/genesis_block.pb \
    --orderer     org0-orderer1.${DOMAIN} \
    --connTimeout ${ORDERER_TIMEOUT} \
    --tls         \
    --cafile      ${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem
}

# Fetch channel config and return the path to the JSON file
function fetch_channel_config_json() {
  local channel_name=$1
  local output_file=$2
  local orderer_addr=${3:-"org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT}"}
  local orderer_cafile=${4:-"${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem"}

  push_fn "Fetching channel config for ${channel_name}"
  
  # Save original PWD and ensure PATH includes bin directory
  export ORIG_PWD=${PWD}
  local BIN_DIR="${ORIG_PWD}/bin"
  if [[ -d "${BIN_DIR}" ]] && [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
    export PATH="${BIN_DIR}:$PATH"
  fi
  
  # Ensure peer context is set (use org1 peer1 as default)
  export_peer_context org1 peer1
  
  # Create temporary directory for work
  local work_dir=$(mktemp -d)
  local old_pwd=${PWD}
  cd "${work_dir}"
  
  # Fetch config block
  peer channel fetch config config_block.pb -o ${orderer_addr} -c ${channel_name} --tls --cafile ${orderer_cafile}
  
  # Decode to JSON
  configtxlator proto_decode --input config_block.pb --type common.Block | jq .data.data[0].payload.data.config > ${output_file}
  
  cd "${old_pwd}"
  unset ORIG_PWD
  pop_fn
}

# Add org MSP to channel config JSON
function add_org_to_channel_config() {
  local config_json=$1
  local msp_id=$2
  local msp_dir=$3
  local output_json=$4
  
  push_fn "Adding ${msp_id} to channel config"
  
  # Use an existing org as a template (use Org1MSP if available, otherwise first org found)
  local template_msp_id=$(jq -r '.channel_group.groups.Application.groups | keys[0]' ${config_json} 2>/dev/null)
  if [ -z "$template_msp_id" ] || [ "$template_msp_id" == "null" ]; then
    template_msp_id="Org1MSP"
  fi
  
  # Extract template org config
  local template_config=$(mktemp)
  jq --arg msp_id "${template_msp_id}" \
    '.channel_group.groups.Application.groups[$msp_id]' \
    ${config_json} > ${template_config}
  
  # Read the CA certs (use base64 without -w flag for compatibility)
  local ca_cert_base64=$(cat ${msp_dir}/cacerts/ca-signcert.pem | base64 | tr -d '\n')
  
  # Read admin cert
  local org_name=$(echo ${msp_id} | sed 's/MSP$//' | tr '[:upper:]' '[:lower:]')
  local admin_cert=${TEMP_DIR}/enrollments/${org_name}/users/${org_name}admin/msp/signcerts/cert.pem
  
  local admin_cert_base64=""
  if [ -f "$admin_cert" ]; then
    admin_cert_base64=$(cat ${admin_cert} | base64 | tr -d '\n')
  fi
  
  # Create new org config based on template, replacing MSP config and policy MSP references
  # Note: We keep the policy structure intact but need to update the MSP references in policy rules
  # Replace all template MSP ID references with new MSP ID in the entire org config JSON (deep replace)
  jq --arg msp_id "${msp_id}" \
     --arg template_msp_id "${template_msp_id}" \
     --arg ca_cert "${ca_cert_base64}" \
     --arg admin_cert "${admin_cert_base64}" \
     --slurpfile template ${template_config} \
     '.channel_group.groups.Application.groups[$msp_id] = ($template[0] | tostring | gsub($template_msp_id; $msp_id) | fromjson) | 
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.name = $msp_id |
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.root_certs = [$ca_cert] |
      (if ($admin_cert | length > 0) then .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.admins = [$admin_cert] else .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.admins = [] end) |
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.fabric_node_ous.admin_ou_identifier.certificate = $ca_cert |
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.fabric_node_ous.client_ou_identifier.certificate = $ca_cert |
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.fabric_node_ous.peer_ou_identifier.certificate = $ca_cert |
      .channel_group.groups.Application.groups[$msp_id].values.MSP.value.config.fabric_node_ous.orderer_ou_identifier.certificate = $ca_cert' \
    ${config_json} > ${output_json}
  
  # Cleanup
  rm -f ${template_config}
  
  pop_fn
}

# Create and sign config update transaction
function create_and_sign_config_update() {
  local channel_name=$1
  local original_config=$2
  local modified_config=$3
  local output_tx=$4
  
  push_fn "Creating config update transaction"
  
  # Save original PWD and ensure PATH includes bin directory
  export ORIG_PWD=${PWD}
  local BIN_DIR="${ORIG_PWD}/bin"
  if [[ -d "${BIN_DIR}" ]] && [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
    export PATH="${BIN_DIR}:$PATH"
  fi
  
  local work_dir=$(mktemp -d)
  local old_pwd=${PWD}
  cd "${work_dir}"
  
  # Encode configs
  configtxlator proto_encode --input "${original_config}" --type common.Config --output original_config.pb
  configtxlator proto_encode --input "${modified_config}" --type common.Config --output modified_config.pb
  
  # Compute update
  configtxlator compute_update --channel_id "${channel_name}" --original original_config.pb --updated modified_config.pb --output config_update.pb
  
  # Decode update
  configtxlator proto_decode --input config_update.pb --type common.ConfigUpdate --output config_update.json
  
  # Wrap in envelope
  echo '{"payload":{"header":{"channel_header":{"channel_id":"'${channel_name}'", "type":2}},"data":{"config_update":'$(cat config_update.json)'}}}' | jq . > config_update_envelope.json
  
  # Encode envelope
  configtxlator proto_encode --input config_update_envelope.json --type common.Envelope --output ${output_tx}
  
  # Get existing orgs from config
  local existing_msp_ids=$(jq -r '.channel_group.groups.Application.groups | keys[]' ${modified_config} 2>/dev/null || echo "")
  local existing_orgs=""
  for msp_id in $existing_msp_ids; do
    local org_name=$(echo "$msp_id" | sed 's/MSP$//' | tr '[:upper:]' '[:lower:]')
    if [[ "$org_name" != "org0" ]]; then
      existing_orgs="${existing_orgs} ${org_name}"
    fi
  done
  existing_orgs=$(echo $existing_orgs | xargs)
  
  if [[ -z "$existing_orgs" ]]; then
    log "Warning: No orgs extracted, falling back to org1 org2"
    existing_orgs="org1 org2"
  fi
  
  # Sign with all existing orgs
  log "Collecting signatures from existing organizations: $existing_orgs"
  for org_name in $existing_orgs; do
    log "Signing config update with ${org_name} admin"
    export_peer_context ${org_name} peer1
    peer channel signconfigtx -f ${output_tx} || {
      log "Error: Failed to sign with ${org_name} admin"
      cd "${old_pwd}"
      unset ORIG_PWD
      return 1
    }
    log "Successfully signed with ${org_name}"
  done
  
  cd "${old_pwd}"
  unset ORIG_PWD
  pop_fn
}

# Submit config update to channel
function submit_config_update() {
  local channel_name=$1
  local config_tx=$2
  local orderer_addr=${3:-"org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT}"}
  local orderer_cafile=${4:-"${TEMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem"}
  
  push_fn "Submitting config update for channel ${channel_name}"
  
  # Save original PWD and ensure PATH includes bin directory
  export ORIG_PWD=${PWD}
  local BIN_DIR="${ORIG_PWD}/bin"
  if [[ -d "${BIN_DIR}" ]] && [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
    export PATH="${BIN_DIR}:$PATH"
  fi
  
  # Use first available org admin to submit
  export_peer_context org1 peer1
  
  peer channel update -f ${config_tx} -o ${orderer_addr} -c ${channel_name} --tls --cafile ${orderer_cafile}
  
  unset ORIG_PWD
  pop_fn
}
