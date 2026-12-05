#!/usr/bin/env bash
set -euo pipefail

# On-demand K8up PVC Backup Script
# Creates K8up Backup CR(s) using the cluster's global S3/restic credentials.

GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

DEFAULT_S3_ENDPOINT="http://192.168.20.12:30188"
DEFAULT_S3_BUCKET="kubernetes-backups"

MODE=""
TARGET_NAMESPACE=""
TARGET_NODE=""
WAIT=true
CLEANUP=false
DRY_RUN=false
TIMEOUT=1800

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] <namespace>
       $(basename "$0") [OPTIONS] --node <node-name>
       $(basename "$0") [OPTIONS] --all

Trigger on-demand K8up PVC backups.

Targets (choose one):
  <namespace>           Back up all eligible PVCs in a single namespace
  --node <node-name>    Back up all namespaces with PVCs bound to <node-name>
  --all                 Back up all namespaces with a K8up Schedule

Options:
  --no-wait             Submit Backup CR(s) and exit without waiting
  --cleanup             Delete the on-demand Backup CR after it succeeds
  --timeout <seconds>   Max wait time per backup (default: ${TIMEOUT})
  --dry-run             Print generated Backup CR(s) without applying
  -h, --help            Show this help message

Examples:
  $(basename "$0") audiobookshelf
  $(basename "$0") --node worker-1
  $(basename "$0") --all --cleanup
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)
      [[ $# -lt 2 ]] && { echo -e "${RED}Error:${NC} --node requires a value."; exit 1; }
      MODE="node"
      TARGET_NODE="$2"
      shift 2
      ;;
    --all)
      MODE="all"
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
      if [[ -n "$MODE" ]]; then
        echo -e "${RED}Error:${NC} Multiple targets specified."
        usage
        exit 1
      fi
      MODE="namespace"
      TARGET_NAMESPACE="$1"
      shift
      ;;
  esac
done

if [[ -z "$MODE" ]]; then
  usage
  exit 1
fi

if ! command -v kubectl >/dev/null 2>&1; then
  echo -e "${RED}Error:${NC} kubectl is not installed or not in PATH."
  exit 1
fi

# Resolve S3 backend from an existing K8up Schedule if available
S3_ENDPOINT=$(kubectl get schedules.k8up.io -A -o jsonpath='{.items[0].spec.backend.s3.endpoint}' 2>/dev/null || true)
S3_BUCKET=$(kubectl get schedules.k8up.io -A -o jsonpath='{.items[0].spec.backend.s3.bucket}' 2>/dev/null || true)
S3_ENDPOINT="${S3_ENDPOINT:-$DEFAULT_S3_ENDPOINT}"
S3_BUCKET="${S3_BUCKET:-$DEFAULT_S3_BUCKET}"

NAMESPACES=()

case "$MODE" in
  namespace)
    if ! kubectl get namespace "$TARGET_NAMESPACE" >/dev/null 2>&1; then
      echo -e "${RED}Error:${NC} Namespace '$TARGET_NAMESPACE' not found."
      exit 1
    fi
    NAMESPACES=("$TARGET_NAMESPACE")
    ;;

  all)
    mapfile -t NAMESPACES < <(
      kubectl get schedules.k8up.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' \
        | sort -u
    )
    if [[ ${#NAMESPACES[@]} -eq 0 ]]; then
      echo -e "${RED}Error:${NC} No K8up Schedules found in cluster."
      exit 1
    fi
    ;;

  node)
    if ! kubectl get node "$TARGET_NODE" >/dev/null 2>&1; then
      echo -e "${RED}Error:${NC} Node '$TARGET_NODE' not found."
      exit 1
    fi
    echo -e "${BLUE}🔍 Discovering PVCs bound to node '${TARGET_NODE}'...${NC}"

    # Find PVs pinned to TARGET_NODE via nodeAffinity, map to their bound PVC namespace/name
    mapfile -t NODE_PVCS < <(
      kubectl get pv -o jsonpath='{range .items[*]}{.spec.nodeAffinity.required.nodeSelectorTerms[*].matchExpressions[*].values[*]}{"\t"}{.spec.claimRef.namespace}{"\t"}{.spec.claimRef.name}{"\n"}{end}' \
        | awk -v node="$TARGET_NODE" '$1 ~ "(^| )"node"( |$)" && $2 != "" && $3 != "" { print $2 "\t" $3 }' \
        | sort -u
    )

    if [[ ${#NODE_PVCS[@]} -eq 0 ]]; then
      echo -e "${YELLOW}No PVCs found bound to node '${TARGET_NODE}'.${NC}"
      exit 0
    fi

    declare -A NS_SEEN=()
    echo -e "${BLUE}PVCs on ${TARGET_NODE}:${NC}"
    for entry in "${NODE_PVCS[@]}"; do
      ns="${entry%%$'\t'*}"
      pvc="${entry#*$'\t'}"
      backup_ann=$(kubectl get pvc "$pvc" -n "$ns" -o jsonpath='{.metadata.annotations.k8up\.io/backup}' 2>/dev/null || true)
      if [[ "$backup_ann" == "false" ]]; then
        echo -e "  - ${ns}/${pvc} ${YELLOW}(skipped: k8up.io/backup=false)${NC}"
      else
        echo -e "  - ${ns}/${pvc}"
        NS_SEEN["$ns"]=1
      fi
    done

    mapfile -t NAMESPACES < <(printf '%s\n' "${!NS_SEEN[@]}" | sort)
    if [[ ${#NAMESPACES[@]} -eq 0 ]]; then
      echo -e "${YELLOW}All PVCs on '${TARGET_NODE}' are excluded from backup.${NC}"
      exit 0
    fi
    ;;
esac

echo -e "${BLUE}📦 S3 Backend:${NC} ${S3_ENDPOINT}/${S3_BUCKET}"
echo -e "${BLUE}📋 Target namespaces (${#NAMESPACES[@]}):${NC} ${NAMESPACES[*]}"
echo ""

wait_for_backup() {
  local ns="$1"
  local name="$2"
  local start_ts
  start_ts=$(date +%s)

  echo -e "${BLUE}⏳ Waiting for backup '${name}' in namespace '${ns}'...${NC}"
  while true; do
    local completed_status completed_reason completed_msg
    completed_status=$(kubectl get backup.k8up.io "$name" -n "$ns" \
      -o jsonpath='{.status.conditions[?(@.type=="Completed")].status}' 2>/dev/null || true)
    completed_reason=$(kubectl get backup.k8up.io "$name" -n "$ns" \
      -o jsonpath='{.status.conditions[?(@.type=="Completed")].reason}' 2>/dev/null || true)
    completed_msg=$(kubectl get backup.k8up.io "$name" -n "$ns" \
      -o jsonpath='{.status.conditions[?(@.type=="Completed")].message}' 2>/dev/null || true)

    if [[ "$completed_status" == "True" ]]; then
      if [[ "$completed_reason" == "Succeeded" ]]; then
        echo -e "${GREEN}✅ Backup '${name}' in '${ns}' succeeded.${NC}"
        return 0
      else
        echo -e "${RED}❌ Backup '${name}' in '${ns}' failed (${completed_reason}): ${completed_msg}${NC}"
        echo -e "${YELLOW}Job logs:${NC}"
        kubectl logs -n "$ns" "job/backup-${name}" --tail=100 2>/dev/null || true
        return 1
      fi
    fi

    local now elapsed
    now=$(date +%s)
    elapsed=$((now - start_ts))
    if (( elapsed >= TIMEOUT )); then
      echo -e "${RED}❌ Timed out after ${TIMEOUT}s waiting for backup '${name}' in '${ns}'.${NC}"
      return 1
    fi

    sleep 5
  done
}

FAILED=()
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

for ns in "${NAMESPACES[@]}"; do
  BACKUP_NAME="on-demand-${TIMESTAMP}"

  MANIFEST=$(cat <<EOF
apiVersion: k8up.io/v1
kind: Backup
metadata:
  name: ${BACKUP_NAME}
  namespace: ${ns}
spec:
  podSecurityContext:
    runAsUser: 0
  failedJobsHistoryLimit: 2
  successfulJobsHistoryLimit: 2
  backend:
    s3:
      endpoint: ${S3_ENDPOINT}
      bucket: ${S3_BUCKET}
EOF
)

  if [[ "$DRY_RUN" == true ]]; then
    echo "---"
    echo "$MANIFEST"
    continue
  fi

  echo -e "${BLUE}🚀 Creating Backup '${BACKUP_NAME}' in namespace '${ns}'...${NC}"
  echo "$MANIFEST" | kubectl apply -f -

  if [[ "$WAIT" == true ]]; then
    if wait_for_backup "$ns" "$BACKUP_NAME"; then
      if [[ "$CLEANUP" == true ]]; then
        kubectl delete backup.k8up.io "$BACKUP_NAME" -n "$ns" >/dev/null
        echo -e "${BLUE}🧹 Cleaned up Backup CR '${BACKUP_NAME}' in '${ns}'.${NC}"
      fi
    else
      FAILED+=("${ns}/${BACKUP_NAME}")
    fi
  fi
done

if [[ "$DRY_RUN" == true ]]; then
  exit 0
fi

echo ""
if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo -e "${RED}❌ Failed backups (${#FAILED[@]}):${NC} ${FAILED[*]}"
  exit 1
elif [[ "$WAIT" == true ]]; then
  echo -e "${GREEN}✨ All on-demand backups completed successfully.${NC}"
else
  echo -e "${GREEN}✨ Backup CR(s) submitted. Monitor with:${NC} kubectl get backups.k8up.io -A"
fi
