#!/usr/bin/env bash
set -euo pipefail

# Unified Kubernetes setup script for Ubuntu/Debian (master or worker)
# - Installs: containerd, kubelet, kubeadm, kubectl
# - Configures: modules, sysctl, swap off, containerd SystemdCgroup
# - Master: kubeadm init + CNI (Calico/Flannel) + prints join command
# - Worker: kubeadm join (from --join or separate flags)

SUDO=""
if [[ $(id -u) -ne 0 ]]; then
  SUDO="sudo"
fi

INFO() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
WARN() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
ERROR() { echo -e "\033[1;31m[ERROR]\033[0m $*"; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || ERROR "Missing required command: $1"
}

ensure_os_supported() {
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
  else
    ERROR "/etc/os-release not found; unsupported OS"
  fi
  case "${ID:-}" in
    ubuntu|debian)
      INFO "Detected Debian-based OS: ${PRETTY_NAME:-$ID}"
      ;;
    *)
      ERROR "Unsupported OS: ${PRETTY_NAME:-$ID}. Only Ubuntu/Debian are supported."
      ;;
  esac
}

ensure_prereqs() {
  INFO "Updating apt and installing base packages"
  $SUDO apt-get update -y
  $SUDO apt-get install -y apt-transport-https ca-certificates curl gnupg lsb-release software-properties-common

  # Kubernetes apt repo (stable v1.28 like existing scripts)
  if [[ ! -f /etc/apt/keyrings/kubernetes-apt-keyring.gpg ]]; then
    INFO "Configuring Kubernetes apt repository"
    $SUDO install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.28/deb/Release.key | $SUDO gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    $SUDO chmod 0644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  fi
  if [[ ! -f /etc/apt/sources.list.d/kubernetes.list ]]; then
    echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.28/deb/ /" | $SUDO tee /etc/apt/sources.list.d/kubernetes.list >/dev/null
  fi

  INFO "Installing kubelet, kubeadm, kubectl"
  $SUDO apt-get update -y
  $SUDO apt-get install -y kubelet kubeadm kubectl
  $SUDO apt-mark hold kubelet kubeadm kubectl || true

  # Disable swap
  INFO "Disabling swap"
  $SUDO sed -i.bak -e '/\sswap\s/s/^/#/' /etc/fstab || true
  $SUDO swapoff -a || true

  # Kernel modules
  INFO "Configuring kernel modules for Kubernetes"
  echo -e "overlay\nbr_netfilter" | $SUDO tee /etc/modules-load.d/containerd.conf >/dev/null
  $SUDO modprobe overlay || true
  $SUDO modprobe br_netfilter || true

  # Sysctl settings
  INFO "Applying sysctl settings for Kubernetes"
  cat <<EOF | $SUDO tee /etc/sysctl.d/kubernetes.conf >/dev/null
net.bridge.bridge-nf-call-ip6tables = 1
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
EOF
  $SUDO sysctl --system >/dev/null

  # containerd install (prefer containerd.io from Docker repo)
  if ! command -v containerd >/dev/null 2>&1; then
    INFO "Installing containerd"
    # Docker repo key (idempotent)
    if [[ ! -f /etc/apt/keyrings/docker.gpg ]]; then
      $SUDO install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg | $SUDO gpg --dearmor -o /etc/apt/keyrings/docker.gpg || true
      $SUDO chmod 0644 /etc/apt/keyrings/docker.gpg || true
    fi
    # Repo (use VERSION_CODENAME, fallback to lsb_release)
    if [[ ! -f /etc/apt/sources.list.d/docker.list ]]; then
      UBUNTU_CODENAME="$(. /etc/os-release && echo ${VERSION_CODENAME:-})"
      if [[ -z "$UBUNTU_CODENAME" ]]; then UBUNTU_CODENAME="$(lsb_release -cs 2>/dev/null || echo stable)"; fi
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $UBUNTU_CODENAME stable" | $SUDO tee /etc/apt/sources.list.d/docker.list >/dev/null || true
    fi
    $SUDO apt-get update -y
    if ! $SUDO apt-get install -y containerd.io; then
      WARN "containerd.io not available; falling back to distro containerd"
      $SUDO apt-get install -y containerd
    fi
  fi

  INFO "Configuring containerd (SystemdCgroup=true)"
  $SUDO mkdir -p /etc/containerd
  if [[ ! -s /etc/containerd/config.toml ]]; then
    $SUDO bash -c 'containerd config default > /etc/containerd/config.toml'
  fi
  $SUDO sed -i 's/^\(\s*SystemdCgroup\s*=\s*\)false/\1true/' /etc/containerd/config.toml
  $SUDO systemctl restart containerd
  $SUDO systemctl enable containerd >/dev/null

  INFO "Enabling kubelet"
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable kubelet >/dev/null

  INFO "Pre-pulling Kubernetes images"
  $SUDO kubeadm config images pull || true
}

install_helm() {
  INFO "Installing Helm (apt)"
  if ! command -v helm >/dev/null 2>&1; then
    curl https://baltocdn.com/helm/signing.asc | gpg --dearmor | $SUDO tee /usr/share/keyrings/helm.gpg >/dev/null
    $SUDO apt-get install -y apt-transport-https
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/helm.gpg] https://baltocdn.com/helm/stable/debian/ all main" | $SUDO tee /etc/apt/sources.list.d/helm-stable-debian.list >/dev/null
    $SUDO apt-get update -y
    $SUDO apt-get install -y helm
  else
    INFO "Helm already installed"
  fi
}

setup_kubeconfig_for_user() {
  local target_user
  target_user="${SUDO_USER:-${USER}}"
  local home_dir
  home_dir="$(getent passwd "$target_user" | cut -d: -f6)"
  if [[ -z "$home_dir" ]]; then home_dir="$HOME"; fi

  INFO "Setting up kubeconfig for user: $target_user"
  $SUDO mkdir -p "$home_dir/.kube"
  $SUDO cp -i /etc/kubernetes/admin.conf "$home_dir/.kube/config"
  $SUDO chown "$(id -u "$target_user")":"$(id -g "$target_user")" "$home_dir/.kube/config"
}

apply_cni() {
  local cni="$1"; shift || true
  case "$cni" in
    calico)
      local calico_version
      calico_version="${CALICO_VERSION:-v3.27.3}"
      INFO "Applying Calico $calico_version CNI"
      kubectl apply -f "https://raw.githubusercontent.com/projectcalico/calico/${calico_version}/manifests/calico.yaml"
      ;;
    flannel)
      INFO "Applying Flannel CNI"
      kubectl apply -f "https://raw.githubusercontent.com/flannel-io/flannel/refs/heads/master/Documentation/kube-flannel.yml"
      ;;
    *)
      ERROR "Unknown CNI '$cni'. Supported: calico, flannel"
      ;;
  esac
}

master_init() {
  local pod_cidr="$1"; shift
  local cni="$1"; shift
  local advertise_address="${1:-}"

  INFO "Initializing control plane"
  local advertise_flag
  advertise_flag=""
  if [[ -n "$advertise_address" ]]; then
    advertise_flag="--apiserver-advertise-address=$advertise_address"
  fi

  $SUDO kubeadm init \
    --pod-network-cidr="$pod_cidr" \
    $advertise_flag \
    --ignore-preflight-errors=NumCPU

  setup_kubeconfig_for_user
  apply_cni "$cni"

  INFO "Generating join command"
  local join_cmd
  join_cmd="$($SUDO kubeadm token create --print-join-command)"
  echo "$join_cmd" | $SUDO tee /root/kubeadm-join.sh >/dev/null
  $SUDO chmod 700 /root/kubeadm-join.sh
  echo
  INFO "Worker join command:"; echo "$join_cmd"
}

worker_join() {
  local join_cmd="$1"; shift || true
  local master="${1:-}"; local token="${2:-}"; local ca_hash="${3:-}"

  if [[ -n "$join_cmd" ]]; then
    INFO "Joining cluster using provided join command"
    $SUDO bash -c "$join_cmd"
    return
  fi

  if [[ -n "$master" && -n "$token" && -n "$ca_hash" ]]; then
    INFO "Constructing join command from parts"
    $SUDO kubeadm join "$master" --token "$token" --discovery-token-ca-cert-hash "$ca_hash"
  else
    ERROR "Missing join info. Provide --join 'kubeadm join ...' or --master/--token/--discovery-token-ca-cert-hash"
  fi
}

usage() {
  cat <<USAGE
Usage:
  $0 master [--pod-cidr CIDR] [--cni calico|flannel] [--advertise-address IP] [--install-helm]
  $0 worker --join "kubeadm join ..." | --master HOST:PORT --token TOKEN --discovery-token-ca-cert-hash HASH

Defaults:
  --pod-cidr 10.10.0.0/16
  --cni calico

Examples:
  $0 master --pod-cidr 10.10.0.0/16 --cni calico --install-helm
  $0 worker --join "kubeadm join 10.0.0.10:6443 --token abc.def --discovery-token-ca-cert-hash sha256:..."
USAGE
}

main() {
  ensure_os_supported

  if [[ $# -lt 1 ]]; then usage; exit 1; fi
  local role="$1"; shift

  local pod_cidr="10.10.0.0/16"
  local cni="calico"
  local advertise_address=""
  local install_helm_flag=false
  local join_cmd=""
  local master="" token="" ca_hash=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pod-cidr) pod_cidr="$2"; shift 2;;
      --cni) cni="$2"; shift 2;;
      --advertise-address) advertise_address="$2"; shift 2;;
      --install-helm) install_helm_flag=true; shift 1;;
      --join) join_cmd="$2"; shift 2;;
      --master) master="$2"; shift 2;;
      --token) token="$2"; shift 2;;
      --discovery-token-ca-cert-hash) ca_hash="$2"; shift 2;;
      -h|--help) usage; exit 0;;
      *) WARN "Unknown argument: $1"; shift;;
    esac
  done

  case "$role" in
    master)
      ensure_prereqs
      master_init "$pod_cidr" "$cni" "$advertise_address"
      if [[ "$install_helm_flag" == true ]]; then install_helm; fi
      ;;
    worker)
      ensure_prereqs
      worker_join "$join_cmd" "$master" "$token" "$ca_hash"
      ;;
    *)
      ERROR "Unknown role '$role'. Use 'master' or 'worker'"
      ;;
  esac
}

main "$@"
