#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"

MODE="print"
NAME="openclaw-gcp"
PROJECT=""
ZONE=""
MACHINE_TYPE="e2-standard-2"
IMAGE_FAMILY="ubuntu-2204-lts"
IMAGE_PROJECT="ubuntu-os-cloud"
DISK_SIZE_GB="40"
TAGS="openclaw"
SCOPES=""
SERVICE_ACCOUNT=""
EXTRA_METADATA=""
STARTUP_SCRIPT_PATH="$REPO_ROOT/infra/gcp/openclaw/startup-openclaw-gateway.sh"
OPENCLAW_TOKEN=""
OPENCLAW_TOKEN_SECRET=""
OPENCLAW_TOKEN_SECRET_VERSION=""
TAILSCALE_AUTHKEY=""
TAILSCALE_AUTHKEY_SECRET=""
TAILSCALE_AUTHKEY_SECRET_VERSION=""
TAILSCALE_HOSTNAME=""

print_usage() {
  cat <<'EOF'
Create a GCE VM for the OpenClaw Gateway using a startup script.

Default behavior is safe: it prints the gcloud command without running it.

Usage:
  scripts/gcp/create-openclaw-gateway-vm.sh [--print | --apply] [options]

Options:
  --apply                       Run the gcloud command (default: --print)
  --print                       Print the gcloud command (default)
  --name <vm-name>              Instance name (default: openclaw-gcp)
  --project <gcp-project-id>    GCP project id (default: from gcloud config if available)
  --zone <zone>                 GCE zone (default: from gcloud config if available)
  --machine-type <type>         Machine type (default: e2-standard-2)
  --disk-size-gb <n>            Boot disk size in GB (default: 40)
  --tags <comma,tags>           Network tags (default: openclaw)
  --service-account <email>     Service account email (default: unset)
  --scopes <scopes>             OAuth scopes (default: unset)
  --metadata <k=v,k=v>          Extra instance metadata (default: unset)
  --openclaw-token <value>      OpenClaw token (raw or op://... 1Password reference)
  --openclaw-token-secret <id>  Secret Manager secret id or resource for OpenClaw token (recommended)
  --openclaw-token-version <v>  Secret version (default: latest)
  --tailscale-authkey <value>   Tailscale auth key (raw or op://... 1Password reference)
  --tailscale-authkey-secret <id>  Secret Manager secret id or resource for Tailscale auth key
  --tailscale-authkey-version <v>  Secret version (default: latest)
  --tailscale-hostname <name>   Optional Tailscale hostname
  --startup-script <path>       Override startup script path
  -h, --help                    Show this help text

Examples:
  # Print the command:
  scripts/gcp/create-openclaw-gateway-vm.sh --project my-proj --zone us-central1-a

  # Actually create the VM:
  scripts/gcp/create-openclaw-gateway-vm.sh --apply --project my-proj --zone us-central1-a

  # Create with optional metadata (secrets in metadata are convenient but not ideal):
  scripts/gcp/create-openclaw-gateway-vm.sh --apply \
    --project my-proj --zone us-central1-a \
    --openclaw-token "op://YOUR_VAULT/OpenClaw Gateway/token" \
    --tailscale-authkey "op://YOUR_VAULT/Tailscale/authkey"

  # Create using Secret Manager (no secret values in instance metadata):
  scripts/gcp/create-openclaw-gateway-vm.sh --apply \
    --project my-proj --zone us-central1-a \
    --service-account openclaw-gateway@my-proj.iam.gserviceaccount.com \
    --openclaw-token-secret openclaw-gateway-token \
    --tailscale-authkey-secret tailscale-authkey
EOF
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

resolve_maybe_op() {
  local value="$1"
  if [[ "$value" == op://* ]]; then
    if ! has_cmd op; then
      echo "1Password CLI 'op' is required to resolve: $value" >&2
      echo "Install: brew install 1password-cli" >&2
      exit 1
    fi

    # Strip trailing newlines so we can safely embed in metadata.
    op read "$value" | tr -d '\r\n'
    return 0
  fi

  echo -n "$value"
}

metadata_append() {
  local key="$1"
  local value="$2"
  if [[ -z "$EXTRA_METADATA" ]]; then
    EXTRA_METADATA="${key}=${value}"
  else
    EXTRA_METADATA="${EXTRA_METADATA},${key}=${value}"
  fi
}

redact_metadata_for_display() {
  local metadata="$1"

  if [[ -z "$metadata" ]]; then
    echo -n ""
    return 0
  fi

  local IFS=','
  # shellcheck disable=SC2206
  local parts=($metadata)
  local out=()
  local part key

  for part in "${parts[@]}"; do
    if [[ "$part" != *"="* ]]; then
      out+=("$part")
      continue
    fi

    key="${part%%=*}"
    case "$key" in
      openclaw-gateway-token|openclaw-token|tailscale-authkey)
        out+=("${key}=REDACTED")
        ;;
      *)
        out+=("$part")
        ;;
    esac
  done

  (IFS=','; echo -n "${out[*]}")
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply)
      MODE="apply"
      shift
      ;;
    --print)
      MODE="print"
      shift
      ;;
    --name)
      NAME="${2:-}"
      shift 2
      ;;
    --project)
      PROJECT="${2:-}"
      shift 2
      ;;
    --zone)
      ZONE="${2:-}"
      shift 2
      ;;
    --machine-type)
      MACHINE_TYPE="${2:-}"
      shift 2
      ;;
    --disk-size-gb)
      DISK_SIZE_GB="${2:-}"
      shift 2
      ;;
    --tags)
      TAGS="${2:-}"
      shift 2
      ;;
    --service-account)
      SERVICE_ACCOUNT="${2:-}"
      shift 2
      ;;
    --scopes)
      SCOPES="${2:-}"
      shift 2
      ;;
    --metadata)
      EXTRA_METADATA="${2:-}"
      shift 2
      ;;
    --openclaw-token)
      OPENCLAW_TOKEN="${2:-}"
      shift 2
      ;;
    --openclaw-token-secret)
      OPENCLAW_TOKEN_SECRET="${2:-}"
      shift 2
      ;;
    --openclaw-token-version)
      OPENCLAW_TOKEN_SECRET_VERSION="${2:-}"
      shift 2
      ;;
    --tailscale-authkey)
      TAILSCALE_AUTHKEY="${2:-}"
      shift 2
      ;;
    --tailscale-authkey-secret)
      TAILSCALE_AUTHKEY_SECRET="${2:-}"
      shift 2
      ;;
    --tailscale-authkey-version)
      TAILSCALE_AUTHKEY_SECRET_VERSION="${2:-}"
      shift 2
      ;;
    --tailscale-hostname)
      TAILSCALE_HOSTNAME="${2:-}"
      shift 2
      ;;
    --startup-script)
      STARTUP_SCRIPT_PATH="${2:-}"
      shift 2
      ;;
    -h|--help)
      print_usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1"
      echo
      print_usage
      exit 1
      ;;
  esac
done

if [[ -z "$PROJECT" ]] && command -v gcloud >/dev/null 2>&1; then
  PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
fi

if [[ -z "$ZONE" ]] && command -v gcloud >/dev/null 2>&1; then
  ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
fi

if [[ -z "$PROJECT" || -z "$ZONE" ]]; then
  echo "Missing required config:"
  echo "  project: ${PROJECT:-<unset>}"
  echo "  zone:    ${ZONE:-<unset>}"
  echo
  echo "Pass --project/--zone explicitly, or set them via:"
  echo "  gcloud config set project <id>"
  echo "  gcloud config set compute/zone <zone>"
  exit 1
fi

if [[ ! -f "$STARTUP_SCRIPT_PATH" ]]; then
  echo "Startup script not found: $STARTUP_SCRIPT_PATH"
  exit 1
fi

if [[ -n "$OPENCLAW_TOKEN" && -n "$OPENCLAW_TOKEN_SECRET" ]]; then
  echo "Pass only one of --openclaw-token or --openclaw-token-secret." >&2
  exit 1
fi

if [[ -n "$TAILSCALE_AUTHKEY" && -n "$TAILSCALE_AUTHKEY_SECRET" ]]; then
  echo "Pass only one of --tailscale-authkey or --tailscale-authkey-secret." >&2
  exit 1
fi

if [[ -n "$OPENCLAW_TOKEN" ]]; then
  if [[ "$EXTRA_METADATA" == *"openclaw-gateway-token="* || "$EXTRA_METADATA" == *"openclaw-token="* ]]; then
    echo "Refusing to set --openclaw-token because --metadata already includes an OpenClaw token key." >&2
    exit 1
  fi
  metadata_append "openclaw-gateway-token" "$(resolve_maybe_op "$OPENCLAW_TOKEN")"
fi

if [[ -n "$OPENCLAW_TOKEN_SECRET" ]]; then
  if [[ "$EXTRA_METADATA" == *"openclaw-gateway-token-secret="* ]]; then
    echo "Refusing to set --openclaw-token-secret because --metadata already includes openclaw-gateway-token-secret." >&2
    exit 1
  fi
  metadata_append "openclaw-gateway-token-secret" "$OPENCLAW_TOKEN_SECRET"
  if [[ -n "$OPENCLAW_TOKEN_SECRET_VERSION" ]]; then
    metadata_append "openclaw-gateway-token-secret-version" "$OPENCLAW_TOKEN_SECRET_VERSION"
  fi
fi

if [[ -n "$TAILSCALE_AUTHKEY" ]]; then
  if [[ "$EXTRA_METADATA" == *"tailscale-authkey="* ]]; then
    echo "Refusing to set --tailscale-authkey because --metadata already includes tailscale-authkey." >&2
    exit 1
  fi
  metadata_append "tailscale-authkey" "$(resolve_maybe_op "$TAILSCALE_AUTHKEY")"
fi

if [[ -n "$TAILSCALE_AUTHKEY_SECRET" ]]; then
  if [[ "$EXTRA_METADATA" == *"tailscale-authkey-secret="* ]]; then
    echo "Refusing to set --tailscale-authkey-secret because --metadata already includes tailscale-authkey-secret." >&2
    exit 1
  fi
  metadata_append "tailscale-authkey-secret" "$TAILSCALE_AUTHKEY_SECRET"
  if [[ -n "$TAILSCALE_AUTHKEY_SECRET_VERSION" ]]; then
    metadata_append "tailscale-authkey-secret-version" "$TAILSCALE_AUTHKEY_SECRET_VERSION"
  fi
fi

if [[ -n "$TAILSCALE_HOSTNAME" ]]; then
  if [[ "$EXTRA_METADATA" == *"tailscale-hostname="* ]]; then
    echo "Refusing to set --tailscale-hostname because --metadata already includes tailscale-hostname." >&2
    exit 1
  fi
  metadata_append "tailscale-hostname" "$TAILSCALE_HOSTNAME"
fi

# Secret Manager access requires an OAuth scope that includes the API.
# We default to cloud-platform if you asked to fetch secrets from Secret Manager.
if [[ -z "$SCOPES" ]]; then
  if [[ -n "$OPENCLAW_TOKEN_SECRET" || -n "$TAILSCALE_AUTHKEY_SECRET" ]]; then
    SCOPES="https://www.googleapis.com/auth/cloud-platform"
  fi
fi

GCLOUD_CMD=(
  gcloud compute instances create "$NAME"
  --project "$PROJECT"
  --zone "$ZONE"
  --machine-type "$MACHINE_TYPE"
  --image-family "$IMAGE_FAMILY"
  --image-project "$IMAGE_PROJECT"
  --boot-disk-size "${DISK_SIZE_GB}GB"
  --metadata-from-file "startup-script=${STARTUP_SCRIPT_PATH}"
)

if [[ -n "$TAGS" ]]; then
  GCLOUD_CMD+=(--tags "$TAGS")
fi

if [[ -n "$SERVICE_ACCOUNT" ]]; then
  GCLOUD_CMD+=(--service-account "$SERVICE_ACCOUNT")
fi

if [[ -n "$SCOPES" ]]; then
  GCLOUD_CMD+=(--scopes "$SCOPES")
fi

if [[ -n "$EXTRA_METADATA" ]]; then
  GCLOUD_CMD+=(--metadata "$EXTRA_METADATA")
fi

echo "Mode:    $MODE"
echo "Project: $PROJECT"
echo "Zone:    $ZONE"
echo

# Print a redacted command so secrets don't land in terminal scrollback/logs.
GCLOUD_CMD_DISPLAY=("${GCLOUD_CMD[@]}")
for ((i = 0; i < ${#GCLOUD_CMD_DISPLAY[@]}; i++)); do
  if [[ "${GCLOUD_CMD_DISPLAY[$i]}" == "--metadata" ]]; then
    GCLOUD_CMD_DISPLAY[$((i + 1))]="$(redact_metadata_for_display "${GCLOUD_CMD_DISPLAY[$((i + 1))]}")"
  fi
done

printf '%q ' "${GCLOUD_CMD_DISPLAY[@]}"
echo

if [[ "$MODE" == "apply" ]]; then
  "${GCLOUD_CMD[@]}"
fi
