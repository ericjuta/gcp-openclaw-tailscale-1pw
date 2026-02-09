#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"

MODE="print"
PROJECT=""

SERVICE_ACCOUNT_NAME="openclaw-gateway"
SERVICE_ACCOUNT_EMAIL=""
SERVICE_ACCOUNT_DISPLAY_NAME="OpenClaw Gateway VM"

OPENCLAW_SECRET="openclaw-gateway-token"
TAILSCALE_SECRET="tailscale-authkey"

OPENCLAW_TOKEN=""
TAILSCALE_AUTHKEY=""

print_usage() {
  cat <<'EOF'
Bootstrap Secret Manager + IAM for a hardened OpenClaw Gateway VM.

This script:
- Enables Secret Manager API
- Creates a dedicated VM service account (optional; default)
- Creates two secrets (OpenClaw token + Tailscale auth key)
- Adds secret versions (from raw value or 1Password op:// reference)
- Grants the VM service account `roles/secretmanager.secretAccessor` on both secrets

Default behavior is safe: it prints the gcloud commands without running them.

Usage:
  scripts/gcp/setup-openclaw-gateway-secrets.sh [--print | --apply] [options]

Options:
  --apply                              Run the gcloud commands (default: --print)
  --print                              Print the commands (default)
  --project <gcp-project-id>           GCP project id (default: from gcloud config if available)

  --service-account-name <name>        Service account name to create/use (default: openclaw-gateway)
  --service-account-email <email>      Use an existing service account email (skips creation)

  --openclaw-secret <name>             Secret name for OpenClaw token (default: openclaw-gateway-token)
  --tailscale-secret <name>            Secret name for Tailscale auth key (default: tailscale-authkey)

  --openclaw-token <value|op://...>    Token value or 1Password ref (optional; if omitted, no version is added)
  --tailscale-authkey <value|op://...> Auth key value or 1Password ref (optional; if omitted, no version is added)

  -h, --help                           Show this help

Examples:
  # Print the commands:
  scripts/gcp/setup-openclaw-gateway-secrets.sh --project my-proj \
    --openclaw-token 'op://YOUR_VAULT/OpenClaw Gateway/token' \
    --tailscale-authkey 'op://YOUR_VAULT/Tailscale/authkey'

  # Apply the changes:
  scripts/gcp/setup-openclaw-gateway-secrets.sh --apply --project my-proj \
    --openclaw-token 'op://YOUR_VAULT/OpenClaw Gateway/token' \
    --tailscale-authkey 'op://YOUR_VAULT/Tailscale/authkey'
EOF
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

require_cmd() {
  local cmd="$1"
  local hint="$2"
  if ! has_cmd "$cmd"; then
    echo "Missing required command: $cmd" >&2
    echo "Hint: $hint" >&2
    exit 1
  fi
}

resolve_project_default() {
  if [[ -n "$PROJECT" ]]; then
    return 0
  fi
  if has_cmd gcloud; then
    PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
  fi
}

resolve_sa_email() {
  if [[ -n "$SERVICE_ACCOUNT_EMAIL" ]]; then
    echo -n "$SERVICE_ACCOUNT_EMAIL"
    return 0
  fi
  echo -n "${SERVICE_ACCOUNT_NAME}@${PROJECT}.iam.gserviceaccount.com"
}

print_or_run() {
  if [[ "$MODE" == "apply" ]]; then
    "$@"
    return 0
  fi

  printf '%q ' "$@"
  echo
}

print_or_run_pipe_to_gcloud() {
  # Never echo secret values. Only print the pipeline skeleton in --print mode.
  local secret_ref="$1"
  local project="$2"
  local value="$3"

  if [[ "$MODE" != "apply" ]]; then
    if [[ "$value" == op://* ]]; then
      printf '%q ' op read "$value"
      echo -n " | "
    else
      echo -n "printf 'REDACTED' | "
    fi
    printf '%q ' gcloud secrets versions add "$secret_ref" --project "$project" --data-file=-
    echo
    return 0
  fi

  if [[ "$value" == op://* ]]; then
    require_cmd op "brew install 1password-cli && op signin"
    op read "$value" | tr -d '\r\n' | gcloud secrets versions add "$secret_ref" --project "$project" --data-file=-
  else
    printf '%s' "$value" | tr -d '\r\n' | gcloud secrets versions add "$secret_ref" --project "$project" --data-file=-
  fi
}

main() {
  cd "$REPO_ROOT"
  require_cmd gcloud "Install Google Cloud SDK (gcloud)"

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
      --project)
        PROJECT="${2:-}"
        shift 2
        ;;
      --service-account-name)
        SERVICE_ACCOUNT_NAME="${2:-}"
        shift 2
        ;;
      --service-account-email)
        SERVICE_ACCOUNT_EMAIL="${2:-}"
        shift 2
        ;;
      --openclaw-secret)
        OPENCLAW_SECRET="${2:-}"
        shift 2
        ;;
      --tailscale-secret)
        TAILSCALE_SECRET="${2:-}"
        shift 2
        ;;
      --openclaw-token)
        OPENCLAW_TOKEN="${2:-}"
        shift 2
        ;;
      --tailscale-authkey)
        TAILSCALE_AUTHKEY="${2:-}"
        shift 2
        ;;
      -h|--help)
        print_usage
        exit 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        echo >&2
        print_usage >&2
        exit 1
        ;;
    esac
  done

  resolve_project_default
  if [[ -z "$PROJECT" ]]; then
    echo "Missing required config: --project (or set via 'gcloud config set project ...')." >&2
    exit 1
  fi

  SA_EMAIL="$(resolve_sa_email)"

  echo "Mode:    $MODE"
  echo "Project: $PROJECT"
  echo "SA:      $SA_EMAIL"
  echo "Secrets: $OPENCLAW_SECRET, $TAILSCALE_SECRET"
  echo

  # 1) API enablement
  print_or_run gcloud services enable secretmanager.googleapis.com --project "$PROJECT"

  # 2) Service account (optional)
  if [[ -z "$SERVICE_ACCOUNT_EMAIL" ]]; then
    if gcloud iam service-accounts describe "$SA_EMAIL" --project "$PROJECT" >/dev/null 2>&1; then
      echo "ok: service account exists ($SA_EMAIL)"
    else
      print_or_run gcloud iam service-accounts create "$SERVICE_ACCOUNT_NAME" \
        --project "$PROJECT" \
        --display-name "$SERVICE_ACCOUNT_DISPLAY_NAME"
    fi
  fi

  # 3) Secrets
  if gcloud secrets describe "$OPENCLAW_SECRET" --project "$PROJECT" >/dev/null 2>&1; then
    echo "ok: secret exists ($OPENCLAW_SECRET)"
  else
    print_or_run gcloud secrets create "$OPENCLAW_SECRET" \
      --project "$PROJECT" \
      --replication-policy=automatic
  fi

  if gcloud secrets describe "$TAILSCALE_SECRET" --project "$PROJECT" >/dev/null 2>&1; then
    echo "ok: secret exists ($TAILSCALE_SECRET)"
  else
    print_or_run gcloud secrets create "$TAILSCALE_SECRET" \
      --project "$PROJECT" \
      --replication-policy=automatic
  fi

  # 4) Secret versions
  if [[ -n "$OPENCLAW_TOKEN" ]]; then
    print_or_run_pipe_to_gcloud "$OPENCLAW_SECRET" "$PROJECT" "$OPENCLAW_TOKEN"
  else
    echo "warn: no --openclaw-token provided (skipping secret version add)"
  fi

  if [[ -n "$TAILSCALE_AUTHKEY" ]]; then
    print_or_run_pipe_to_gcloud "$TAILSCALE_SECRET" "$PROJECT" "$TAILSCALE_AUTHKEY"
  else
    echo "warn: no --tailscale-authkey provided (skipping secret version add)"
  fi

  # 5) IAM: allow VM SA to access secrets
  print_or_run gcloud secrets add-iam-policy-binding "$OPENCLAW_SECRET" \
    --project "$PROJECT" \
    --member "serviceAccount:${SA_EMAIL}" \
    --role "roles/secretmanager.secretAccessor"

  print_or_run gcloud secrets add-iam-policy-binding "$TAILSCALE_SECRET" \
    --project "$PROJECT" \
    --member "serviceAccount:${SA_EMAIL}" \
    --role "roles/secretmanager.secretAccessor"

  echo
  echo "Next:"
  echo "  scripts/gcp/create-openclaw-gateway-vm.sh --apply \\"
  echo "    --project ${PROJECT} \\"
  echo "    --zone YOUR_ZONE \\"
  echo "    --service-account ${SA_EMAIL} \\"
  echo "    --tailscale-hostname openclaw-gcp \\"
  echo "    --openclaw-token-secret ${OPENCLAW_SECRET} \\"
  echo "    --tailscale-authkey-secret ${TAILSCALE_SECRET}"
}

main "$@"
