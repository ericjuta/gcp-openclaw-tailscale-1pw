# OpenClaw Gateway on GCP (Tailscale-Only)

This runbook provisions a single Ubuntu VM on Google Compute Engine running the OpenClaw Gateway, reachable only over your Tailnet (no public HTTP/HTTPS firewall rules required).

Design choices:
- The gateway binds to loopback and is exposed via Tailscale Serve.
- Bun is used as the installer (`bun add -g openclaw`), but Node.js 20 is still installed as the runtime for the CLI.
- The systemd service fetches the gateway token on every start from (in order): Secret Manager, instance metadata, or `/etc/openclaw/openclaw.env`.

Repo files:
- `infra/gcp/openclaw/startup-openclaw-gateway.sh` (VM startup script; installs deps + systemd unit)
- `scripts/gcp/create-openclaw-gateway-vm.sh` (prints or runs the `gcloud compute instances create ...` command)

## Prereqs (Laptop)

- `gcloud` installed + authenticated:

```bash
gcloud auth login
gcloud config set project YOUR_PROJECT
gcloud config set compute/zone YOUR_ZONE
```

- Optional (recommended): 1Password CLI for pulling secrets at deploy time:

```bash
brew install 1password-cli
op signin
```

## Prereqs (GCP)

- Compute Engine API enabled in your project.
- IAM permissions to create instances (and optionally attach service accounts).

## 1. Create The VM (Recommended: 1Password -> Metadata)

This path is fully non-interactive: the VM can join Tailscale and start the gateway on first boot.

1. Create or identify two 1Password secrets:
   - OpenClaw gateway token
   - Tailscale auth key (an ephemeral key is recommended)

2. Create the VM (the script resolves `op://...` and redacts secrets when printing the command):

```bash
scripts/gcp/create-openclaw-gateway-vm.sh --apply \
  --project YOUR_PROJECT \
  --zone YOUR_ZONE \
  --tailscale-hostname openclaw-gcp \
  --openclaw-token 'op://YOUR_VAULT/OpenClaw Gateway/token' \
  --tailscale-authkey 'op://YOUR_VAULT/Tailscale/authkey'
```

Security note: this stores secrets in *GCE instance metadata*. Convenient, but not ideal. See "Hardening" below for a safer pattern.

## 2. Create The VM (Recommended For Long-Lived: 1Password -> Secret Manager)

This keeps secret *values* out of instance metadata. The VM fetches them from Secret Manager on startup (and the gateway fetches the token again on every service restart).

### Option A (Recommended): Use The Repo Script

This repo includes a helper that sets up Secret Manager + IAM from your laptop:

```bash
scripts/gcp/setup-openclaw-gateway-secrets.sh --apply \
  --project YOUR_PROJECT \
  --openclaw-token 'op://YOUR_VAULT/OpenClaw Gateway/token' \
  --tailscale-authkey 'op://YOUR_VAULT/Tailscale/authkey'
```

It prints the service account email and secret names to feed into VM creation.

### Option B: Manual Commands

1. Enable Secret Manager:

```bash
gcloud services enable secretmanager.googleapis.com --project YOUR_PROJECT
```

2. Create a dedicated service account (recommended):

```bash
gcloud iam service-accounts create openclaw-gateway \
  --project YOUR_PROJECT \
  --display-name "OpenClaw Gateway VM"

SA_EMAIL="openclaw-gateway@YOUR_PROJECT.iam.gserviceaccount.com"
```

3. Create secrets:

```bash
gcloud secrets create openclaw-gateway-token --project YOUR_PROJECT --replication-policy=automatic
gcloud secrets create tailscale-authkey --project YOUR_PROJECT --replication-policy=automatic
```

4. Add secret versions from 1Password:

```bash
op read 'op://YOUR_VAULT/OpenClaw Gateway/token' | tr -d '\r\n' | \
  gcloud secrets versions add openclaw-gateway-token --project YOUR_PROJECT --data-file=-

op read 'op://YOUR_VAULT/Tailscale/authkey' | tr -d '\r\n' | \
  gcloud secrets versions add tailscale-authkey --project YOUR_PROJECT --data-file=-
```

5. Grant the VM service account access to the secrets:

```bash
gcloud secrets add-iam-policy-binding openclaw-gateway-token --project YOUR_PROJECT \
  --member "serviceAccount:${SA_EMAIL}" \
  --role "roles/secretmanager.secretAccessor"

gcloud secrets add-iam-policy-binding tailscale-authkey --project YOUR_PROJECT \
  --member "serviceAccount:${SA_EMAIL}" \
  --role "roles/secretmanager.secretAccessor"
```

6. Create the VM (metadata contains only secret ids; the script defaults `--scopes` appropriately):

```bash
scripts/gcp/create-openclaw-gateway-vm.sh --apply \
  --project YOUR_PROJECT \
  --zone YOUR_ZONE \
  --service-account "${SA_EMAIL}" \
  --tailscale-hostname openclaw-gcp \
  --openclaw-token-secret openclaw-gateway-token \
  --tailscale-authkey-secret tailscale-authkey
```

Rotation:
- Update Secret Manager, then `sudo systemctl restart openclaw-gateway` (the wrapper re-fetches the token on each start).

## 3. Create The VM (Manual: No Secrets In Metadata)

Print the `gcloud` command:

```bash
scripts/gcp/create-openclaw-gateway-vm.sh --project YOUR_PROJECT --zone YOUR_ZONE
```

Create the VM:

```bash
scripts/gcp/create-openclaw-gateway-vm.sh --apply --project YOUR_PROJECT --zone YOUR_ZONE
```

## 4. First-Time Tailscale Login (Manual)

If you did not provide `tailscale-authkey` metadata, you must run `tailscale up` once:

```bash
gcloud compute ssh openclaw-gcp --project YOUR_PROJECT --zone YOUR_ZONE
sudo tailscale up
```

## 5. Configure The Gateway Token (Manual)

The `openclaw-gateway` systemd unit is enabled at boot, but it will not run successfully until a token is configured.
If no token is present yet, the wrapper logs a clear "Missing token" message and exits with a configuration error (so systemd will not restart-loop).

On the VM:

```bash
sudo install -d -m 0755 /etc/openclaw
sudo bash -lc 'umask 077; cat >/etc/openclaw/openclaw.env <<EOF
OPENCLAW_GATEWAY_TOKEN=REPLACE_WITH_A_STRONG_TOKEN
EOF'
sudo systemctl restart openclaw-gateway
sudo systemctl status openclaw-gateway --no-pager
```

Troubleshooting logs:

```bash
sudo journalctl -u openclaw-gateway -n 200 --no-pager
```

## 6. Find The URL On Your Tailnet

From any Tailnet device:

1. Find the VM in the Tailscale admin UI and note its MagicDNS name (example: `openclaw-gcp.tail-xyz.ts.net`).
2. Open the HTTPS URL Tailscale exposes for Serve on that device, and authenticate using your OpenClaw token when prompted.

## Optional: Fully Non-Interactive Boot (Metadata)

The startup script supports the following instance metadata keys:
- `openclaw-gateway-token-secret` (preferred) + `openclaw-gateway-token-secret-version` (optional)
- `openclaw-gateway-token` (or `openclaw-token`) (fallback)
- `tailscale-authkey-secret` + `tailscale-authkey-secret-version` (optional)
- `tailscale-authkey` (fallback)
- `tailscale-hostname` (optional)

Example (create VM with both token + auth key so the gateway can start on first boot):

```bash
scripts/gcp/create-openclaw-gateway-vm.sh --apply \
  --project YOUR_PROJECT \
  --zone YOUR_ZONE \
  --metadata "openclaw-gateway-token=REDACTED,tailscale-authkey=REDACTED,tailscale-hostname=openclaw-gcp"
```

Notes:
- Putting secrets in instance metadata is convenient but not ideal. For production, prefer Secret Manager with a minimal-permissions service account and fetch the secret in `infra/gcp/openclaw/startup-openclaw-gateway.sh`.
- The gateway binds to loopback and uses Tailscale Serve per `infra/gcp/openclaw/startup-openclaw-gateway.sh`.

## Troubleshooting

- Startup script logs (Ubuntu on GCE):

```bash
sudo journalctl -u google-startup-scripts.service -n 200 --no-pager
```

- If the gateway never starts:
  - Check `systemctl status openclaw-gateway` for "ConditionPathExists" (missing `/etc/openclaw/openclaw.env`).
  - Check service logs:

```bash
sudo journalctl -u openclaw-gateway -n 200 --no-pager
```

- If Tailscale isn’t connected:

```bash
sudo systemctl status tailscaled --no-pager
sudo tailscale status
```

## Hardening (Recommended Next Step)

If this is long-lived infra, avoid secrets in instance metadata:

- Store the OpenClaw token in Secret Manager.
- Run the VM under a dedicated service account with `roles/secretmanager.secretAccessor` for that one secret.
- Fetch the secret during startup in `infra/gcp/openclaw/startup-openclaw-gateway.sh` (or use the Secret Manager flow above).

## Teardown

```bash
gcloud compute instances delete openclaw-gcp --project YOUR_PROJECT --zone YOUR_ZONE
```
