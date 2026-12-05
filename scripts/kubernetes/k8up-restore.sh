#!/usr/bin/env bash
set -euo pipefail

# On-demand K8up PVC Restore Script
# Creates a K8up Restore CR to restore a restic snapshot into a target PVC.

GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

DEFAULT_S3_ENDPOINT="http://192.168.20.12:30188"
DEFAULT_S3_BUCKET="kubernetes-backups"

NAMESPACE=""
PVC_NAME=""
SNAPSHOT=""
RESTORE_FILTER=""
TAGS=""
FORCE=false
WAIT=true
CLEANUP=false
DRY_RUN=false
DELETE_EXTRA=false
TIMEOUT=1800

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] <namespace> <pvc-name>

Restore a K8up restic snapshot into an existing PVC.

Arguments:
  <namespace>           Namespace containing the target PVC
  <pvc-name>            Target PVC name to restore into

Options:
  --snapshot <id>       Restic snapshot ID to restore (default: latest matching /data/<pvc-name> in namespace)
  --filter <path>       Optional restoreFilter path (e.g. /data/<pvc-name>)
  --tags <t1,t2>        Optional comma-separated restic tags to match
  --delete              Delete extra files in target PVC that are absent from the snapshot
  --force               Skip interactive confirmation prompts
  --no-wait             Submit Restore CR and exit without waiting
  --cleanup             Delete the Restore CR after it succeeds
  --timeout <seconds>   Max wait time for restore (default: ${TIMEOUT})
  --dry-run             Print generated Restore CR without applying
  -h, --help            Show this help message

Examples:
  $(basename "$0") audiobookshelf audiobookshelf-config
  $(basename "$0") --snapshot a1b2c3d4 media sonarr-config
  $(basename "$0") --filter /data/sonarr-config media sonarr-config

Notes:
  - Scale down workloads using the PVC before restoring (especially RWO PVCs).
  - After restore, verify files with: ./scripts/kubernetes/pvc-debug.sh <namespace> <pvc-name>
EOF
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --snapshot)
      [[ $# -lt 2 ]] && { echo -e "${RED}Error:${NC} --snapshot requires a value."; exit 1; }
      SNAPSHOT="$2"
      shift 2
      ;;
    --filter)
      [[ $# -lt 2 ]] && { echo -e "${RED}Error:${NC} --filter requires a value."; exit 1; }
      RESTORE_FILTER="$2"
      shift 2
      ;;
    --tags)
      [[ $# -lt 2 ]] && { echo -e "${RED}Error:${NC} --tags requires a value."; exit 1; }
      TAGS="$2"
      shift 2
      ;;
    --delete)
      DELETE_EXTRA=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    --no-wait)
      WAIT=false
      shift
      ;;
    --cleanup)
      CLEANUP=true
      shift
      ;;
    --timeout)
      [[ $# -lt 2 ]] && { echo -e "${RED}Error:${NC} --timeout requires a value."; exit 1; }
      TIMEOUT="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo -e "${RED}Error:${NC} Unknown option: $1"
      usage
      exit 1
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ ${#POSITIONAL[@]} -ne 2 ]]; then
  usage
  exit 1
fi

NAMESPACE="${POSITIONAL[0]}"
PVC_NAME="${POSITIONAL[1]}"

if ! command -v kubectl >/dev/null 2>&1; then
  echo -e "${RED}Error:${NC} kubectl is not installed or not in PATH."
  exit 1
fi

# Validate namespace and PVC
if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  echo -e "${RED}Error:${NC} Namespace '$NAMESPACE' not found."
  exit 1
fi

if ! kubectl get pvc "$PVC_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
  echo -e "${RED}Error:${NC} PVC '$PVC_NAME' not found in namespace '$NAMESPACE'."
  echo -e "${YELLOW}Hint:${NC} Ensure the PVC exists (recreate it via ArgoCD/manifest first if the node was rebuilt)."
  exit 1
fi

# Resolve S3 backend from an existing K8up Schedule if available
S3_ENDPOINT=$(kubectl get schedules.k8up.io -A -o jsonpath='{.items[0].spec.backend.s3.endpoint}' 2>/dev/null || true)
S3_BUCKET=$(kubectl get schedules.k8up.io -A -o jsonpath='{.items[0].spec.backend.s3.bucket}' 2>/dev/null || true)
S3_ENDPOINT="${S3_ENDPOINT:-$DEFAULT_S3_ENDPOINT}"
S3_BUCKET="${S3_BUCKET:-$DEFAULT_S3_BUCKET}"

# Auto-resolve latest snapshot for this exact PVC in this namespace when --snapshot is omitted
SNAPSHOT_DATE=""
if [[ -z "$SNAPSHOT" ]]; then
  EXPECTED_PATH="/data/${PVC_NAME}"
  MATCHED_LINE=$(kubectl get snapshots.k8up.io -n "$NAMESPACE" --sort-by='.spec.date' \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.date}{"\t"}{.spec.paths[*]}{"\n"}{end}' 2>/dev/null \
    | awk -v p="$EXPECTED_PATH" '{ for (i=3; i<=NF; i++) if ($i == p) { last=$1"\t"$2; break } } END { print last }' || true)

  if [[ -z "$MATCHED_LINE" ]]; then
    echo -e "${RED}Error:${NC} No K8up Snapshot found in namespace '${NAMESPACE}' for path '${EXPECTED_PATH}'."
    echo -e "${YELLOW}Hint:${NC} Inspect available snapshots with: kubectl get snapshots.k8up.io -n ${NAMESPACE}"
    exit 1
  fi

  SNAPSHOT="${MATCHED_LINE%%$'\t'*}"
  SNAPSHOT_DATE="${MATCHED_LINE#*$'\t'}"
fi

# Check for running pods currently mounting this PVC
ACTIVE_PODS=$(kubectl get pods -n "$NAMESPACE" \
  --field-selector=status.phase!=Succeeded,status.phase!=Failed \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{" "}{end}{"\n"}{end}' 2>/dev/null \
  | awk -v pvc="$PVC_NAME" '{ for (i=2; i<=NF; i++) if ($i == pvc) { print $1; break } }' || true)

echo -e "${BLUE}📦 S3 Backend:${NC}  ${S3_ENDPOINT}/${S3_BUCKET}"
echo -e "${BLUE}🎯 Target PVC:${NC}  ${NAMESPACE}/${PVC_NAME}"
if [[ -n "$SNAPSHOT_DATE" ]]; then
  echo -e "${BLUE}📸 Snapshot:${NC}    ${SNAPSHOT} (auto-resolved, ${SNAPSHOT_DATE})"
else
  echo -e "${BLUE}📸 Snapshot:${NC}    ${SNAPSHOT}"
fi
echo -e "${BLUE}🧹 Delete extra:${NC} ${DELETE_EXTRA}"
[[ -n "$RESTORE_FILTER" ]] && echo -e "${BLUE}🔎 Filter:${NC}      ${RESTORE_FILTER}"
[[ -n "$TAGS" ]]           && echo -e "${BLUE}🏷️  Tags:${NC}        ${TAGS}"

if [[ -n "$ACTIVE_PODS" ]]; then
  echo ""
  echo -e "${YELLOW}⚠️  Warning: The following active pod(s) are currently mounting '${PVC_NAME}':${NC}"
  while IFS= read -r pod; do
    echo -e "  - ${pod}"
  done <<< "$ACTIVE_PODS"
  echo -e "${YELLOW}Scale down the workload first to avoid RWO mount conflicts or data corruption.${NC}"
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
# Keep CR name DNS-1123 compliant and <= 63 chars
SAFE_PVC=$(echo "$PVC_NAME" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g' | cut -c1-30 | sed 's/-$//')
RESTORE_NAME="on-demand-${SAFE_PVC}-${TIMESTAMP}"

# Build optional YAML blocks
SNAPSHOT_YAML=""
if [[ -n "$SNAPSHOT" ]]; then
  SNAPSHOT_YAML="  snapshot: \"${SNAPSHOT}\""
fi

FILTER_YAML=""
if [[ -n "$RESTORE_FILTER" ]]; then
  FILTER_YAML="  restoreFilter: \"${RESTORE_FILTER}\""
fi

TAGS_YAML=""
if [[ -n "$TAGS" ]]; then
  TAGS_YAML="  tags:"
  IFS=',' read -ra TAG_ARR <<< "$TAGS"
  for t in "${TAG_ARR[@]}"; do
    TAGS_YAML+=$'\n'"    - \"${t}\""
  done
fi

MANIFEST="apiVersion: k8up.io/v1
kind: Restore
metadata:
  name: ${RESTORE_NAME}
  namespace: ${NAMESPACE}
spec:
  podSecurityContext:
    runAsUser: 0
  restoreMethod:
    folder:
      claimName: ${PVC_NAME}"

[[ "$DELETE_EXTRA" == true ]] && MANIFEST+=$'\n'"  delete: true"

[[ -n "$SNAPSHOT_YAML" ]] && MANIFEST+=$'\n'"${SNAPSHOT_YAML}"
[[ -n "$FILTER_YAML" ]]   && MANIFEST+=$'\n'"${FILTER_YAML}"
[[ -n "$TAGS_YAML" ]]     && MANIFEST+=$'\n'"${TAGS_YAML}"

MANIFEST+="
  backend:
    s3:
      endpoint: ${S3_ENDPOINT}
      bucket: ${S3_BUCKET}"

if [[ "$DRY_RUN" == true ]]; then
  echo ""
  echo "$MANIFEST"
  exit 0
fi

if [[ "$FORCE" == false ]]; then
  echo ""
  read -r -p "Proceed with restoring into '${NAMESPACE}/${PVC_NAME}'? [y/N] " reply
  if [[ ! "$reply" =~ ^[Yy]$ ]]; then
    echo -e "${YELLOW}Aborted.${NC}"
    exit 0
  fi
fi

echo ""
echo -e "${BLUE}🚀 Creating Restore '${RESTORE_NAME}' in namespace '${NAMESPACE}'...${NC}"
echo "$MANIFEST" | kubectl apply -f -

if [[ "$WAIT" == false ]]; then
  echo -e "${GREEN}✨ Restore CR submitted. Monitor with:${NC} kubectl get restores.k8up.io -n ${NAMESPACE}"
  exit 0
fi

echo -e "${BLUE}⏳ Waiting for restore '${RESTORE_NAME}' in namespace '${NAMESPACE}'...${NC}"
START_TS=$(date +%s)

while true; do
  completed_status=$(kubectl get restore.k8up.io "$RESTORE_NAME" -n "$NAMESPACE" \
    -o jsonpath='{.status.conditions[?(@.type=="Completed")].status}' 2>/dev/null || true)
  completed_reason=$(kubectl get restore.k8up.io "$RESTORE_NAME" -n "$NAMESPACE" \
    -o jsonpath='{.status.conditions[?(@.type=="Completed")].reason}' 2>/dev/null || true)
  completed_msg=$(kubectl get restore.k8up.io "$RESTORE_NAME" -n "$NAMESPACE" \
    -o jsonpath='{.status.conditions[?(@.type=="Completed")].message}' 2>/dev/null || true)

  if [[ "$completed_status" == "True" ]]; then
    if [[ "$completed_reason" == "Succeeded" ]]; then
      echo -e "${GREEN}✅ Restore '${RESTORE_NAME}' into '${NAMESPACE}/${PVC_NAME}' succeeded.${NC}"
      if [[ "$CLEANUP" == true ]]; then
        kubectl delete restore.k8up.io "$RESTORE_NAME" -n "$NAMESPACE" >/dev/null
        echo -e "${BLUE}🧹 Cleaned up Restore CR '${RESTORE_NAME}'.${NC}"
      fi
      echo ""
      echo -e "${BLUE}💡 Next steps:${NC}"
      echo -e "  1. Verify restored files: ./scripts/kubernetes/pvc-debug.sh ${NAMESPACE} ${PVC_NAME}"
      echo -e "  2. Scale your workload back up."
      exit 0
    else
      echo -e "${RED}❌ Restore '${RESTORE_NAME}' failed (${completed_reason}): ${completed_msg}${NC}"
      echo -e "${YELLOW}Job logs:${NC}"
      kubectl logs -n "$NAMESPACE" "job/restore-${RESTORE_NAME}" --tail=100 2>/dev/null || true
      exit 1
    fi
  fi

  now=$(date +%s)
  elapsed=$((now - START_TS))
  if (( elapsed >= TIMEOUT )); then
    echo -e "${RED}❌ Timed out after ${TIMEOUT}s waiting for restore '${RESTORE_NAME}'.${NC}"
    exit 1
  fi

  sleep 5
done
