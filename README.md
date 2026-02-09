# OpenClaw Gateway on GCP (Tailscale + 1Password)

Scripts + runbook to run the OpenClaw Gateway on a single Ubuntu 22.04 Google Compute Engine VM, exposed only via Tailscale.

Highlights:
- Tailscale-only access (gateway binds to loopback and uses Tailscale Serve)
- Bun installs OpenClaw, Node.js 20 is installed as the runtime
- Secrets supported via:
  - Quick start: 1Password -> instance metadata
  - Hardened: 1Password -> GCP Secret Manager -> VM pulls on boot and on each service restart

Start here:
- Runbook: `specs/openclaw/gcp-openclaw-gateway.md`

Repo layout:
- Startup script: `infra/gcp/openclaw/startup-openclaw-gateway.sh`
- VM create helper: `scripts/gcp/create-openclaw-gateway-vm.sh`
- Secret Manager bootstrap helper: `scripts/gcp/setup-openclaw-gateway-secrets.sh`
