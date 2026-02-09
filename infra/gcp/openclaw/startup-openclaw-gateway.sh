#!/usr/bin/env bash
set -euo pipefail

# GCE startup script for an Ubuntu 22.04 VM running the OpenClaw Gateway behind Tailscale.
#
# Notes:
# - GCE runs startup scripts on every boot. Keep changes idempotent.
# - This script never hard-codes secrets. Provide them via:
#   - Instance metadata (recommended for quick start), OR
#   - Manually via /etc/openclaw/openclaw.env after SSH, OR
#   - (Preferred for production) Secret Manager fetch (see metadata keys below).

export DEBIAN_FRONTEND=noninteractive

log() {
  echo "[openclaw-startup] $*"
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log "error: must run as root"
    exit 1
  fi
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

apt_install() {
  apt-get install -y --no-install-recommends "$@"
}

fetch_gce_metadata() {
  # Example path: instance/attributes/openclaw-gateway-token
  local path="$1"
  curl -fsS -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/${path}" \
    2>/dev/null || true
}

extract_json_string() {
  local field="$1"
  if has_cmd jq; then
    # Secret Manager responses nest base64 data under `.payload.data`.
    # Metadata access token responses have top-level `.access_token`.
    jq -r --arg field "$field" '
      if $field == "data" then (.payload.data // .data // empty)
      else (.[$field] // empty)
      end
    ' 2>/dev/null || true
    return 0
  fi

  # Fallback for minimal images where jq isn't available (best-effort; less robust).
  tr -d '\n' | sed -n "s/.*\"${field}\":\"\\([^\"]*\\)\".*/\\1/p" || true
}

fetch_gce_project_id() {
  fetch_gce_metadata "project/project-id"
}

fetch_gce_sa_access_token() {
  local token_json=""
  token_json="$(
    curl -fsS -H "Metadata-Flavor: Google" \
      "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" \
      2>/dev/null || true
  )"
  if [[ -z "$token_json" ]]; then
    return 1
  fi
  echo "$token_json" | extract_json_string "access_token"
}

resolve_secret_resource() {
  local ref="$1"
  local version="$2"
  local project_id="$3"

  if [[ "$ref" == projects/*/secrets/*/versions/* ]]; then
    echo -n "$ref"
    return 0
  fi

  if [[ "$ref" == projects/*/secrets/* ]]; then
    echo -n "${ref}/versions/${version}"
    return 0
  fi

  echo -n "projects/${project_id}/secrets/${ref}/versions/${version}"
}

fetch_secret_manager_value() {
  local secret_ref="$1"
  local version="${2:-latest}"

  local project_id=""
  project_id="$(fetch_gce_project_id || true)"
  if [[ -z "$project_id" ]]; then
    return 1
  fi

  local access_token=""
  access_token="$(fetch_gce_sa_access_token || true)"
  if [[ -z "$access_token" ]]; then
    return 1
  fi

  local resource=""
  resource="$(resolve_secret_resource "$secret_ref" "$version" "$project_id")"

  local resp=""
  resp="$(
    curl -fsS \
      -H "Authorization: Bearer ${access_token}" \
      "https://secretmanager.googleapis.com/v1/${resource}:access" \
      2>/dev/null || true
  )"

  local data_b64=""
  data_b64="$(echo "$resp" | extract_json_string "data")"
  if [[ -z "$data_b64" ]]; then
    return 1
  fi

  local decoded=""
  decoded="$(echo "$data_b64" | base64 -d 2>/dev/null | tr -d '\r\n' || true)"
  if [[ -z "$decoded" ]]; then
    return 1
  fi

  # Strip newlines since we embed this into env vars / CLI flags.
  echo -n "$decoded"
}

maybe_tailscale_up_from_metadata() {
  local authkey=""
  local hostname=""

  local authkey_secret=""
  local authkey_secret_version=""

  authkey_secret="$(fetch_gce_metadata "instance/attributes/tailscale-authkey-secret")"
  authkey_secret_version="$(fetch_gce_metadata "instance/attributes/tailscale-authkey-secret-version")"

  if [[ -n "$authkey_secret" ]]; then
    authkey="$(fetch_secret_manager_value "$authkey_secret" "${authkey_secret_version:-latest}" || true)"
  fi

  if [[ -z "$authkey" ]]; then
    authkey="$(fetch_gce_metadata "instance/attributes/tailscale-authkey")"
  fi
  hostname="$(fetch_gce_metadata "instance/attributes/tailscale-hostname")"

  if [[ -z "$authkey" ]]; then
    return 1
  fi

  # Ensure the daemon is running (Tailscale's install script usually enables it, but be explicit).
  systemctl enable --now tailscaled >/dev/null 2>&1 || true

  if [[ -n "$hostname" ]]; then
    tailscale up --authkey "$authkey" --hostname "$hostname" --accept-dns=true >/dev/null 2>&1 || true
  else
    tailscale up --authkey "$authkey" --accept-dns=true >/dev/null 2>&1 || true
  fi

  return 0
}

main() {
  require_root

  log "Installing base packages..."
  apt-get update
  apt_install curl ca-certificates gnupg git jq unzip

  if ! has_cmd tailscale; then
    log "Installing Tailscale..."
    curl -fsSL https://tailscale.com/install.sh | sh
  fi

  # Install Node.js (runtime for most npm CLIs). Even if we use Bun as the installer, keep Node present.
  local need_node=1
  if has_cmd node; then
    local major=""
    major="$(node -p 'process.versions.node.split(\".\")[0]' 2>/dev/null || true)"
    if [[ "$major" == "20" ]]; then
      need_node=0
    fi
  fi

  if [[ "$need_node" -eq 1 ]]; then
    log "Installing Node.js 20..."
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
    apt_install nodejs
  fi

  # Bun (installer). Install to a stable system path so systemd can find it without relying on shell profiles.
  export BUN_INSTALL=/opt/bun
  export PATH="${BUN_INSTALL}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  if [[ ! -x "${BUN_INSTALL}/bin/bun" ]]; then
    log "Installing Bun..."
    curl -fsSL https://bun.sh/install | bash
  fi

  # Optional: pin a specific OpenClaw npm version via instance metadata:
  # - openclaw-version=1.2.3
  # Empty means "latest".
  local openclaw_version=""
  openclaw_version="$(fetch_gce_metadata "instance/attributes/openclaw-version")"

  if ! has_cmd openclaw; then
    log "Installing OpenClaw (via Bun global install)..."
    if [[ -n "$openclaw_version" ]]; then
      bun add -g "openclaw@${openclaw_version}"
    else
      bun add -g openclaw
    fi
  fi

  # Optional: onboarding can fail if OpenClaw isn't authenticated yet; keep startup script resilient.
  if has_cmd timeout; then
    timeout 60s openclaw onboard --non-interactive >/dev/null 2>&1 || true
  else
    openclaw onboard --non-interactive >/dev/null 2>&1 || true
  fi

  log "Writing OpenClaw config + systemd unit..."
  install -d -m 0755 /etc/openclaw

  cat >/etc/openclaw/openclaw.config.mjs <<'EOF'
const token = process.env.OPENCLAW_GATEWAY_TOKEN;
if (!token) {
  throw new Error(
    "OPENCLAW_GATEWAY_TOKEN is missing. Set /etc/openclaw/openclaw.env or configure instance metadata / Secret Manager."
  );
}

export default {
  gateway: {
    bind: "loopback",
    auth: {
      mode: "token",
      token,
    },
    tailscale: {
      mode: "serve",
      resetOnExit: true,
    },
  },
};
EOF
  chmod 0644 /etc/openclaw/openclaw.config.mjs

  local has_ts_authkey=0
  if maybe_tailscale_up_from_metadata; then
    has_ts_authkey=1
    log "Attempted 'tailscale up' using instance metadata / Secret Manager."
  else
    log "No tailscale-authkey in instance metadata; run 'sudo tailscale up' once after first SSH."
  fi

  # Wrapper used by systemd to fetch the gateway token on every service start.
  cat >/usr/local/bin/openclaw-gateway-start <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

log() {
  echo "[openclaw-gateway-start] $*" >&2
}

has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

fetch_gce_metadata() {
  local path="$1"
  curl -fsS -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/${path}" \
    2>/dev/null || true
}

extract_json_string() {
  local field="$1"
  if has_cmd jq; then
    jq -r --arg field "$field" '
      if $field == "data" then (.payload.data // .data // empty)
      else (.[$field] // empty)
      end
    ' 2>/dev/null || true
    return 0
  fi

  tr -d '\n' | sed -n "s/.*\"${field}\":\"\\([^\"]*\\)\".*/\\1/p" || true
}

fetch_gce_project_id() {
  fetch_gce_metadata "project/project-id"
}

fetch_gce_sa_access_token() {
  local token_json=""
  token_json="$(
    curl -fsS -H "Metadata-Flavor: Google" \
      "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" \
      2>/dev/null || true
  )"
  if [[ -z "$token_json" ]]; then
    return 1
  fi
  echo "$token_json" | extract_json_string "access_token"
}

resolve_secret_resource() {
  local ref="$1"
  local version="$2"
  local project_id="$3"

  if [[ "$ref" == projects/*/secrets/*/versions/* ]]; then
    echo -n "$ref"
    return 0
  fi

  if [[ "$ref" == projects/*/secrets/* ]]; then
    echo -n "${ref}/versions/${version}"
    return 0
  fi

  echo -n "projects/${project_id}/secrets/${ref}/versions/${version}"
}

fetch_secret_manager_value() {
  local secret_ref="$1"
  local version="${2:-latest}"

  local project_id=""
  project_id="$(fetch_gce_project_id || true)"
  if [[ -z "$project_id" ]]; then
    return 1
  fi

  local access_token=""
  access_token="$(fetch_gce_sa_access_token || true)"
  if [[ -z "$access_token" ]]; then
    return 1
  fi

  local resource=""
  resource="$(resolve_secret_resource "$secret_ref" "$version" "$project_id")"

  local resp=""
  resp="$(
    curl -fsS \
      -H "Authorization: Bearer ${access_token}" \
      "https://secretmanager.googleapis.com/v1/${resource}:access" \
      2>/dev/null || true
  )"

  local data_b64=""
  data_b64="$(echo "$resp" | extract_json_string "data")"
  if [[ -z "$data_b64" ]]; then
    return 1
  fi

  local decoded=""
  decoded="$(echo "$data_b64" | base64 -d 2>/dev/null | tr -d '\r\n' || true)"
  if [[ -z "$decoded" ]]; then
    return 1
  fi

  echo -n "$decoded"
}

read_token_from_env_file() {
  if [[ ! -f /etc/openclaw/openclaw.env ]]; then
    return 1
  fi
  local line=""
  line="$(grep -E '^OPENCLAW_GATEWAY_TOKEN=' /etc/openclaw/openclaw.env 2>/dev/null | head -n 1 || true)"
  if [[ -z "$line" ]]; then
    return 1
  fi
  echo -n "${line#OPENCLAW_GATEWAY_TOKEN=}" | tr -d '\r\n'
}

token=""

secret_ref="$(fetch_gce_metadata "instance/attributes/openclaw-gateway-token-secret")"
secret_ver="$(fetch_gce_metadata "instance/attributes/openclaw-gateway-token-secret-version")"
if [[ -n "$secret_ref" ]]; then
  token="$(fetch_secret_manager_value "$secret_ref" "${secret_ver:-latest}" || true)"
fi

if [[ -z "$token" ]]; then
  token="$(fetch_gce_metadata "instance/attributes/openclaw-gateway-token")"
fi

if [[ -z "$token" ]]; then
  token="$(fetch_gce_metadata "instance/attributes/openclaw-token")"
fi

if [[ -z "$token" ]]; then
  token="$(read_token_from_env_file || true)"
fi

if [[ -z "$token" ]]; then
  log "Missing token. Configure one of:"
  log "  - Secret Manager metadata: openclaw-gateway-token-secret (preferred)"
  log "  - Instance metadata: openclaw-gateway-token/openclaw-token"
  log "  - File: /etc/openclaw/openclaw.env with OPENCLAW_GATEWAY_TOKEN=..."
  # Exit with a "configuration error" code so systemd doesn't restart-loop.
  exit 78
fi

export OPENCLAW_GATEWAY_TOKEN="$token"
exec /usr/bin/env openclaw gateway --config /etc/openclaw/openclaw.config.mjs
EOF
  chmod 0755 /usr/local/bin/openclaw-gateway-start

  cat >/etc/systemd/system/openclaw-gateway.service <<'EOF'
[Unit]
Description=OpenClaw Gateway
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=NODE_ENV=production
Environment=PATH=/opt/bun/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/openclaw-gateway-start
Restart=on-failure
RestartPreventExitStatus=78
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable openclaw-gateway.service

  # If both token + tailscale auth key were provided via metadata/Secret Manager, attempt to start immediately.
  token_configured=0
  if [[ -n "$(fetch_gce_metadata "instance/attributes/openclaw-gateway-token-secret")" ]] || \
    [[ -n "$(fetch_gce_metadata "instance/attributes/openclaw-gateway-token")" ]] || \
    [[ -n "$(fetch_gce_metadata "instance/attributes/openclaw-token")" ]] || \
    [[ -f /etc/openclaw/openclaw.env ]]; then
    token_configured=1
  fi

  if [[ "$token_configured" -eq 1 && "$has_ts_authkey" -eq 1 ]]; then
    log "Starting openclaw-gateway.service (token + tailscale auth configured)..."
    systemctl start openclaw-gateway.service >/dev/null 2>&1 || true
  fi

  log "Done."
}

main "$@"
