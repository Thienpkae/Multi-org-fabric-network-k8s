#!/usr/bin/env bash
# Set anchor peer for arbitrary MSP on a channel
# Usage: set_anchor_peer_dynamic <MSP_ID> <CHANNEL_NAME> <ANCHOR_HOST> [ANCHOR_PORT]

function set_anchor_peer_dynamic() {
  local MSP_ID=$1
  local CHANNEL_NAME=$2
  local ANCHOR_PEER_HOST=$3
  local ANCHOR_PEER_PORT=${4:-7051}

  local TMP_DIR=${TEMP_DIR:-"${PWD}/build"}

  # Ensure required environment variables are set
  : ${DOMAIN:?DOMAIN must be set}
  : ${NGINX_HTTPS_PORT:=443}

  # Save original PWD and ensure PATH includes bin directory
  # CRITICAL: Export ORIG_PWD as an environment variable (not just local) so it's available to export_peer_context
  export ORIG_PWD=${PWD}
  local BIN_DIR="${ORIG_PWD}/bin"
  if [[ -d "${BIN_DIR}" ]] && [[ ":$PATH:" != *":${BIN_DIR}:"* ]]; then
    export PATH="${BIN_DIR}:$PATH"
  fi

  # Create a work directory for all temporary files
  local WORK_DIR=$(mktemp -d)
  trap 'rm -rf "${WORK_DIR}"' RETURN

  # ORIG_PWD is already exported above, so export_peer_context can use it
  export_peer_context org1 peer1

  local ORDERER_ADDR="org0-orderer1.${DOMAIN}:${NGINX_HTTPS_PORT}"
  local ORDERER_CAFILE=${TMP_DIR}/channel-msp/ordererOrganizations/org0/orderers/org0-orderer1/tls/signcerts/tls-cert.pem

  local OLD_PWD=${PWD}
  cd "${WORK_DIR}"

  peer channel fetch config config_block.pb -o ${ORDERER_ADDR} -c ${CHANNEL_NAME} --tls --cafile ${ORDERER_CAFILE}

  configtxlator proto_decode --input config_block.pb --type common.Block | jq .data.data[0].payload.data.config > config.json

  jq '.channel_group.groups.Application.groups.'${MSP_ID}'.values += {"AnchorPeers":{"mod_policy": "Admins","value":{"anchor_peers": [{"host": "'${ANCHOR_PEER_HOST}'","port": '${ANCHOR_PEER_PORT}'}]},"version": "0"}}' \
    config.json > modified_config.json

  configtxlator proto_encode --input config.json --type common.Config --output original_config.pb
  configtxlator proto_encode --input modified_config.json --type common.Config --output modified_config.pb
  configtxlator compute_update --channel_id ${CHANNEL_NAME} --original original_config.pb --updated modified_config.pb --output config_update.pb
  configtxlator proto_decode --input config_update.pb --type common.ConfigUpdate --output config_update.json
  echo '{"payload":{"header":{"channel_header":{"channel_id":"'${CHANNEL_NAME}'", "type":2}},"data":{"config_update":'$(cat config_update.json)'}}}' | jq . > anchors_tx.json
  configtxlator proto_encode --input anchors_tx.json --type common.Envelope --output anchors.tx

  # Sign with ALL existing organizations in the channel
  # Extract all organizations from the current channel config
  if [[ ! -f config.json ]]; then
    echo "Error: config.json not found in ${WORK_DIR}"
    return 1
  fi
  
  # Extract all MSP IDs from Application groups
  local existing_msp_ids=$(jq -r '.channel_group.groups.Application.groups | keys[]' config.json 2>/dev/null | grep -E '^Org[0-9]+MSP$' | sort || echo "")
  
  if [[ -z "$existing_msp_ids" ]]; then
    log "Warning: Could not extract MSP IDs from config.json, using defaults"
    existing_msp_ids="Org1MSP Org2MSP"
  fi
  
  log "Found MSP IDs in channel: $existing_msp_ids"
  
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
  
  log "Collecting signatures from existing organizations: $existing_orgs"
  
  # Sign with all existing orgs (must sign from within WORK_DIR where the .pb file is)
  # Important: Each org must sign BEFORE the next one, and all must sign before submitting
  # ORIG_PWD is already exported, so export_peer_context can use it
  for org_name in $existing_orgs; do
    log "Signing anchor peer update with ${org_name} admin"
    export_peer_context ${org_name} peer1
    peer channel signconfigtx -f anchors.tx || {
      log "Error: Failed to sign with ${org_name} admin"
      cd "${OLD_PWD}"
      unset ORIG_PWD
      return 1
    }
    log "Successfully signed with ${org_name}"
  done
  
  log "All signatures collected from $(echo $existing_orgs | wc -w) organizations"

  # submit from Org1 admin
  export_peer_context org1 peer1
  peer channel update -f anchors.tx -o ${ORDERER_ADDR} -c ${CHANNEL_NAME} --tls --cafile ${ORDERER_CAFILE}

  cd "${OLD_PWD}"
  unset ORIG_PWD

  echo "Anchor peer set for ${MSP_ID} on ${CHANNEL_NAME} to ${ANCHOR_PEER_HOST}:${ANCHOR_PEER_PORT}"
}
