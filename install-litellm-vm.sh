Here's the clean version with all CRLF stripped. Copy this directly into your file and commit:

```bash
#!/usr/bin/env bash
# =============================================================================
# Script Name : install-litellm-vm.sh
# Author      : grifsecurity-max
# Description : Provisions a Proxmox KVM VM (latest stable Debian), installs
#               Docker, and deploys LiteLLM as an internal AI model proxy.
#               Sized for a small home lab (< 5 users, 1-2 concurrent).
#
# Pattern     : https://community-scripts.org/generator
#
# Usage       : In the Proxmox VE Shell:
#               curl -fsSL https://raw.githubusercontent.com/grifsecurity-max/proxmox/main/install-litellm-vm.sh | bash
#               or:
#               curl -fsSL https://raw.githubusercontent.com/grifsecurity-max/proxmox/main/install-litellm-vm.sh -o /tmp/install-litellm-vm.sh
#               bash /tmp/install-litellm-vm.sh
#
#               Override any variable via environment:
#               VM_ID=9010 VM_IP=192.168.1.200 bash /tmp/install-litellm-vm.sh
#
# Prerequisites:
#   - Proxmox VE host, running as root
#   - A KVM-capable storage pool (local, local-lvm, zfs, etc.)
#   - Outbound internet for the VM to pull packages/images
# =============================================================================

set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# CONFIGURATION
# ─────────────────────────────────────────────────────────────────────────────

VM_ID="${VM_ID:-9001}"
VM_NAME="${VM_NAME:-litellm}"

# Resources (overkill for LiteLLM but keeps the door open for future services)
VM_CORES="${VM_CORES:-2}"
VM_MEMORY="${VM_MEMORY:-2048}"       # MB
VM_DISK="${VM_DISK:-16}"             # GB

# Storage / network
STORAGE_POOL="${STORAGE_POOL:-local}"
VM_BRIDGE="${VM_BRIDGE:-vmbr0}"

# Static IP — leave blank for DHCP
VM_IP="${VM_IP:-}"
VM_NETMASK="${VM_NETMASK:-24}"
VM_GATEWAY="${VM_GATEWAY:-}"
VM_DNS="${VM_DNS:-}"                 # defaults to gateway if blank

# Debian version (latest stable as of writing; bump as Debian releases)
DEBIAN_VERSION="${DEBIAN_VERSION:-12}"
declare -A DEBIAN_CODENAME=( [12]=bookworm [13]=trixie )
DEBIAN_CODENOW="${DEBIAN_CODENAME[$DEBIAN_VERSION]:-bookworm}"
DEBIAN_MIRROR="https://cloud.debian.org/images/cloud/${DEBIAN_CODENOW}/latest"

# LiteLLM
LITELLM_PORT="${LITELLM_PORT:-4000}"
LITELLM_IMAGE="${LITELLM_IMAGE:-ghcr.io/berriai/litellm:main-latest}"
LITELLM_MASTER_KEY="${LITELLM_MASTER_KEY:-$(openssl rand -hex 32)}"

# Provider API keys (optional — skip a provider by leaving blank)
OPENAI_API_KEY="${OPENAI_API_KEY:-}"
ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"
OLLAMA_BASE_URL="${OLLAMA_BASE_URL:-}"

# ─────────────────────────────────────────────────────────────────────────────
# LOGGING
# ─────────────────────────────────────────────────────────────────────────────

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
log_success() { echo -e "${GREEN}[  OK]${NC}  $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_error()   { echo -e "${RED}[FAIL]${NC}  $1" >&2; }
log_step()    { echo -e "\n${CYAN}━━━ $1 ${NC}"; }
die()         { log_error "$1"; exit 1; }

# ─────────────────────────────────────────────────────────────────────────────
# HELPERS
# ─────────────────────────────────────────────────────────────────────────────

SSH_KEY="/root/.ssh/litellm-install"
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o PasswordAuthentication=no)

ssh_vm() {
    # Run a command inside the VM as root
    ssh ${SSH_OPTS[@]} "root@${VM_FINAL_IP}" "$@"
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 0: PRE-FLIGHT
# ─────────────────────────────────────────────────────────────────────────────

preflight() {
    log_step "Pre-flight checks"

    [[ $EUID -ne 0 ]] && die "Run as root on the Proxmox host."

    if qm status "$VM_ID" &>/dev/null; then
        die "VM_ID $VM_ID already exists on this node."
    fi

    # Storage must support images / qcow2
    if ! pvesm status | grep -q "^$STORAGE_POOL "; then
        die "Storage pool '$STORAGE_POOL' not found. Run 'pvesm status'."
    fi

    # Bridge must exist
    ip link show "$VM_BRIDGE" &>/dev/null || die "Bridge '$VM_BRIDGE' not found."

    # KVM available
    [[ -e /dev/kvm ]] || die "/dev/kvm not found. Is KVM enabled in BIOS?"

    # curl for image download
    command -v curl &>/dev/null || die "curl is required on the Proxmox host."

    log_success "All pre-flight checks passed."
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 1: DOWNLOAD DEBIAN CLOUD IMAGE
# ─────────────────────────────────────────────────────────────────────────────

download_debian_image() {
    log_step "Download Debian ${DEBIAN_VERSION} (${DEBIAN_CODENOW}) cloud image"

    local img_dir="/var/lib/vz/images/debian"
    local img_name="debian-${DEBIAN_VERSION}-genericcloud-amd64.qcow2"
    local img_path="${img_dir}/${img_name}"
    local img_url="${DEBIAN_MIRROR}/${img_name}"

    mkdir -p "$img_dir"

    if [[ -f "$img_path" ]]; then
        log_info "Image already present: $img_path"
    else
        log_info "Downloading from $img_url"
        curl -fSL --progress-bar -o "$img_path" "$img_url" \
            || die "Failed to download Debian image. Check connectivity or DEBIAN_VERSION."
        log_info "Downloaded: $(du -h "$img_path" | cut -f1)"
    fi

    DEBIAN_IMG="$img_path"
    DEBIAN_IMG_NAME="$img_name"
    log_success "Debian image ready."
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 2: CREATE VM
# ─────────────────────────────────────────────────────────────────────────────

create_vm() {
    log_step "Create VM ($VM_ID / $VM_NAME)"

    # Generate a throwaway SSH key for cloud-init (so we can get in on first boot)
    if [[ ! -f "$SSH_KEY" ]]; then
        ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -C "litellm-install" -q
        log_info "Generated ephemeral SSH key: $SSH_KEY"
    fi

    # Determine DNS
    local dns="${VM_DNS:-$(grep -oP '(?<=nameserver ).*' /etc/resolv.conf | head -1)}"

    # Create the VM (no disk yet — we import next)
    qm create "$VM_ID" \
        --name "$VM_NAME" \
        --ostype l26 \
        --cores "$VM_CORES" \
        --memory "$VM_MEMORY" \
        --net0 "virtio,bridge=$VM_BRIDGE" \
        --scsihw virtio-scsi-single \
        --boot "order=scsi0" \
        --agent enabled=1 \
        --serial0 socket

    # Import the Debian cloud image as the system disk
    qm importdisk "$VM_ID" "$DEBIAN_IMG" "$STORAGE_POOL" --format qcow2
    qm set "$VM_ID" --scsi0 "${STORAGE_POOL}:vm-${VM_ID}-disk-0"

    # Cloud-init drive
    qm set "$VM_ID" --ide2 "${STORAGE_POOL}:cloudinit"
    qm set "$VM_ID" --ciuser root
    qm set "$VM_ID" --sshkeys "$SSH_KEY.pub"

    # Network via cloud-init
    if [[ -n "$VM_IP" ]]; then
        local gw="${VM_GATEWAY:-$(echo "$VM_IP" | awk -F. '{print $1"."$2"."$3".1"}')}"
        qm set "$VM_ID" --ipconfig0 "ip=${VM_IP}/${VM_NETMASK},gw=${gw}"
        log_info "Static IP: ${VM_IP}/${VM_NETMASK} gw=${gw}"
    else
        qm set "$VM_ID" --ipconfig0 ip=dhcp
        log_info "DHCP."
    fi
    qm set "$VM_ID" --nameserver "$dns"

    # Boot
    qm start "$VM_ID"
    log_success "VM created and started."

    # Clean up the downloaded image (it's imported into the disk now)
    rm -f "$DEBIAN_IMG"
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 3: WAIT FOR SSH
# ─────────────────────────────────────────────────────────────────────────────

wait_for_ssh() {
    log_step "Wait for VM to be reachable via SSH"

    local retries=60
    VM_FINAL_IP=""

    if [[ -n "$VM_IP" ]]; then
        VM_FINAL_IP="$VM_IP"
    else
        # DHCP — poll Proxmox for the assigned IP
        for i in $(seq "$retries"); do
            VM_FINAL_IP=$(qm guest "$VM_ID" ip-config 2>/dev/null | grep -oP 'ip=\K[0-9.]+' | head -1 || true)
            if [[ -n "$VM_FINAL_IP" && "$VM_FINAL_IP" != "127.0.0.1" ]]; then
                break
            fi
            sleep 3
        done
    fi

    [[ -n "$VM_FINAL_IP" ]] || die "Could not determine VM IP after $((retries * 3))s."
    log_info "VM IP: $VM_FINAL_IP"

    # Wait for SSH to accept connections
    for i in $(seq 40); do
        if ssh ${SSH_OPTS[@]} "root@${VM_FINAL_IP}" "echo ready" 2>/dev/null | grep -q "ready"; then
            log_success "SSH is up."
            return 0
        fi
        sleep 3
    done

    die "SSH did not become available. Check: qm console $VM_ID"
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 4: INSTALL DOCKER
# ─────────────────────────────────────────────────────────────────────────────

install_docker() {
    log_step "Install Docker (inside VM)"

    ssh_vm 'bash -s' <<'REMOTE'
set -euo pipefail

apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg lsb-release

install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/debian/gpg" \
    | gpg --dearmor > /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/debian $(lsb_release -cs) stable" \
    > /etc/apt/sources.list.d/docker.list

apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable --now docker

# Sanity check
docker --version
docker info --format '{{.ServerVersion}}' | grep -q '.' && echo "Docker daemon OK"
REMOTE

    log_success "Docker installed."
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 5: DEPLOY LITELLM
# ─────────────────────────────────────────────────────────────────────────────

deploy_litellm() {
    log_step "Deploy LiteLLM container"

    # Build model_list YAML
    local models=""

    if [[ -n "$OPENAI_API_KEY" ]]; then
        models+="  - model_name: gpt-4o
    litellm_params:
      model: openai/gpt-4o
      api_key: os.environ/OPENAI_API_KEY

  - model_name: gpt-4o-mini
    litellm_params:
      model: openai/gpt-4o-mini
      api_key: os.environ/OPENAI_API_KEY

  - model_name: gpt-3.5-turbo
    litellm_params:
      model: openai/gpt-3.5-turbo
      api_key: os.environ/OPENAI_API_KEY
"
    fi

    if [[ -n "$ANTHROPIC_API_KEY" ]]; then
        models+="  - model_name: claude-sonnet
    litellm_params:
      model: anthropic/claude-sonnet-4-20250514
      api_key: os.environ/ANTHROPIC_API_KEY

  - model_name: claude-haiku
    litellm_params:
      model: anthropic/claude-3-haiku-20240307
      api_key: os.environ/ANTHROPIC_API_KEY
"
    fi

    if [[ -n "$OLLAMA_BASE_URL" ]]; then
        models+="  - model_name: local-llama
    litellm_params:
      model: ollama/llama3.1
      api_base: ${OLLAMA_BASE_URL}
"
    fi

    if [[ -z "$models" ]]; then
        log_warn "No API keys provided. Writing a placeholder config."
        models="  - model_name: gpt-4o-mini
    litellm_params:
      model: openai/gpt-4o-mini
      api_key: os.environ/OPENAI_API_KEY
"
    fi

    # Write files into the VM
    ssh_vm "mkdir -p /opt/litellm"

    ssh_vm "cat > /opt/litellm/litellm_config.yaml" <<EOF
model_list:
${models}
litellm_settings:
  max_parallel_requests: 4
  request_timeout: 120
  num_retries: 2

general_settings:
  master_key: "${LITELLM_MASTER_KEY}"
EOF

    ssh_vm "cat > /opt/litellm/.env" <<EOF
OPENAI_API_KEY=${OPENAI_API_KEY}
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY}
EOF

    ssh_vm "chmod 600 /opt/litellm/.env /opt/litellm/litellm_config.yaml"

    # Pull and run the container
    ssh_vm "docker rm -f litellm 2>/dev/null || true"

    ssh_vm "docker run -d \
        --name litellm \
        --restart unless-stopped \
        --env-file /opt/litellm/.env \
        -v /opt/litellm/litellm_config.yaml:/app/litellm_config.yaml \
        -p ${LITELLM_PORT}:${LITELLM_PORT} \
        ${LITELLM_IMAGE} \
        --config /app/litellm_config.yaml \
        --port ${LITELLM_PORT} \
        --host 0.0.0.0"

    # Wait for health
    log_info "Waiting for LiteLLM to become healthy..."
    for i in $(seq 30); do
        local code
        code=$(ssh_vm "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${LITELLM_PORT}/health" 2>/dev/null || echo "000")
        if [[ "$code" == "200" || "$code" == "401" ]]; then
            log_success "LiteLLM is healthy (HTTP $code)."
            return 0
        fi
        sleep 2
    done

    ssh_vm "docker logs --tail 40 litellm" || true
    die "LiteLLM did not become healthy in 60s."
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 6: PROXMOX FIREWALL (optional)
# ─────────────────────────────────────────────────────────────────────────────

configure_firewall() {
    log_step "Proxmox firewall"

    qm set "$VM_ID" --firewall 1

    log_info "VM firewall enabled. Port ${LITELLM_PORT}/tcp is open on the VM NIC."
    log_warn "If your Proxmox datacenter firewall is strict, add an ACCEPT rule:"
    log_warn "  Datacenter → Firewall → Firewall Rules:"
    log_warn "    ACCEPT | TCP | dst ${VM_FINAL_IP:-<vm-ip>}:${LITELLM_PORT}"
    log_success "Firewall configured."
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 7: CLEANUP
# ─────────────────────────────────────────────────────────────────────────────

cleanup() {
    # Remove ephemeral SSH key (optional — keep it if you want to re-run)
    # rm -f "$SSH_KEY" "$SSH_KEY.pub"
    log_info "Ephemeral SSH key kept at $SSH_KEY (delete if not needed)."
}

# ─────────────────────────────────────────────────────────────────────────────
# SUMMARY
# ─────────────────────────────────────────────────────────────────────────────

summary() {
    local ip="${VM_FINAL_IP:-$VM_IP}"

    echo
    echo "╔═══════════════════════════════════════════════════════════════════╗"
    echo "║  ✓  LiteLLM is live — Proxmox VM + Docker                       ║"
    echo "╚═══════════════════════════════════════════════════════════════════╝"
    echo
    echo "  VM          : $VM_ID  ($VM_NAME)"
    echo "  OS          : Debian ${DEBIAN_VERSION} (${DEBIAN_CODENOW})"
    echo "  Address     : ${ip}:${LITELLM_PORT}"
    echo
    echo "  ── Back-end systems point to ──"
    echo "    Base URL  : http://${ip}:${LITELLM_PORT}/v1"
    echo "    API Key   : ${LITELLM_MASTER_KEY}"
    echo
    echo "  Web UI      : http://${ip}:${LITELLM_PORT}/ui"
    echo "  Health      : http://${ip}:${LITELLM_PORT}/health"
    echo
    echo "  ── Day-2 commands (from Proxmox host) ──"
    echo "    qm console $VM_ID                              # serial console"
    echo "    qm ssh $VM_ID                                  # quick SSH"
    echo "    qm status $VM_ID                               # VM status"
    echo
    echo "  ── Inside the VM ──"
    echo "    docker logs -f litellm                         # live logs"
    echo "    docker restart litellm                         # restart"
    echo "    nano /opt/litellm/litellm_config.yaml          # edit models"
    echo
    echo "  ── Update LiteLLM ──"
    echo "    docker pull ${LITELLM_IMAGE}"
    echo "    docker rm -f litellm && re-run the docker run command"
    echo
    echo "  ── Update OS packages ──"
    echo "    apt update && apt upgrade -y && docker system prune -f"
    echo
    echo "╔═══════════════════════════════════════════════════════════════════╗"
    echo "║  Done.                                                            ║"
    echo "╚═══════════════════════════════════════════════════════════════════╝"
}

# ─────────────────────────────────────────────────────────────────────────────
# MAIN
# ─────────────────────────────────────────────────────────────────────────────

main() {
    echo "╔═══════════════════════════════════════════════════════════════════╗"
    echo "║  LiteLLM → Proxmox VM (Debian ${DEBIAN_VERSION} + Docker)                      ║"
    echo "║  Pattern: community-scripts.org                                     ║"
    echo "╚═══════════════════════════════════════════════════════════════════╝"

    preflight
    download_debian_image
    create_vm
    wait_for_ssh
    install_docker
    deploy_litellm
    configure_firewall
    cleanup
    summary
}

main "$@"
```

## Before you commit, verify it's clean

```bash
# Should return nothing (no ^M characters):
cat -A install-litellm-vm.sh | grep '\^M'

# Should show just $ at end of lines, not ^M$:
head -3 install-litellm-vm.sh | cat -A
```

## Add this to your repo to prevent it recurring

```bash
echo "*.sh text eol=lf" > .gitattributes
git add .gitattributes install-litellm-vm.sh
git commit -m "Fix line endings + add .gitattributes"
git push
```

If you're on Windows, also set:

```bash
git config --global core.autocrlf false
```

That stops Git from converting LF → CRLF on checkout on your machine.
