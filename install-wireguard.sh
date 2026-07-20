#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# One-click WireGuard server installer.
# Optional environment variables:
# WG_PORT, WG_INTERFACE, WG_SERVER_CIDR, WG_CLIENT_NAME,
# WG_CLIENT_ADDRESS, WG_DNS and WG_ENDPOINT.

WG_PORT="${WG_PORT:-51820}"
WG_INTERFACE="${WG_INTERFACE:-wg0}"
WG_SERVER_CIDR="${WG_SERVER_CIDR:-10.66.66.1/24}"
WG_CLIENT_NAME="${WG_CLIENT_NAME:-client1}"
WG_CLIENT_ADDRESS="${WG_CLIENT_ADDRESS:-10.66.66.2/32}"
WG_DNS="${WG_DNS:-1.1.1.1,8.8.8.8}"
WG_ENDPOINT="${WG_ENDPOINT:-}"
WG_DIR="/etc/wireguard"
CLIENT_DIR="/root/wireguard-clients"

log() { printf '\033[1;32m[WireGuard]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run this script as root."
[[ "${WG_PORT}" =~ ^[0-9]+$ ]] && (( WG_PORT >= 1 && WG_PORT <= 65535 )) ||
  die "WG_PORT must be between 1 and 65535."
[[ "${WG_INTERFACE}" =~ ^[a-zA-Z0-9_=+.-]{1,15}$ ]] ||
  die "Invalid WG_INTERFACE name."
[[ "${WG_CLIENT_NAME}" =~ ^[a-zA-Z0-9_-]+$ ]] ||
  die "WG_CLIENT_NAME may contain only letters, numbers, underscores and hyphens."

install_packages() {
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y wireguard wireguard-tools iptables curl qrencode
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y epel-release 2>/dev/null || true
    dnf install -y wireguard-tools iptables curl qrencode
  elif command -v yum >/dev/null 2>&1; then
    yum install -y epel-release 2>/dev/null || true
    yum install -y wireguard-tools iptables curl qrencode
  else
    die "Only Linux distributions using apt, dnf or yum are supported."
  fi
}

detect_public_ip() {
  local ip
  ip="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  if [[ -z "${ip}" ]]; then
    ip="$(curl -4fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true)"
  fi
  printf '%s' "${ip}"
}

install_packages
command -v wg >/dev/null 2>&1 || die "WireGuard installation failed."

DEFAULT_IF="$(ip -4 route show default | awk 'NR==1 {print $5}')"
[[ -n "${DEFAULT_IF}" ]] || die "Could not detect the default network interface."

if [[ -z "${WG_ENDPOINT}" ]]; then
  WG_ENDPOINT="$(detect_public_ip)"
fi
[[ -n "${WG_ENDPOINT}" ]] ||
  die "Could not detect a public IP. Run again with WG_ENDPOINT set."

SERVER_ADDRESS="${WG_SERVER_CIDR%/*}"
CLIENT_IP="${WG_CLIENT_ADDRESS%/*}"
[[ "${SERVER_ADDRESS}" != "${CLIENT_IP}" ]] ||
  die "The client and server addresses must be different."

mkdir -p "${WG_DIR}" "${CLIENT_DIR}"
chmod 700 "${WG_DIR}" "${CLIENT_DIR}"

SERVER_PRIVATE_KEY="$(wg genkey)"
SERVER_PUBLIC_KEY="$(printf '%s' "${SERVER_PRIVATE_KEY}" | wg pubkey)"
CLIENT_PRIVATE_KEY="$(wg genkey)"
CLIENT_PUBLIC_KEY="$(printf '%s' "${CLIENT_PRIVATE_KEY}" | wg pubkey)"
CLIENT_PRESHARED_KEY="$(wg genpsk)"

cat >"${WG_DIR}/${WG_INTERFACE}.conf" <<EOF
[Interface]
Address = ${WG_SERVER_CIDR}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIVATE_KEY}
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -o ${DEFAULT_IF} -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -o ${DEFAULT_IF} -j MASQUERADE

[Peer]
# ${WG_CLIENT_NAME}
PublicKey = ${CLIENT_PUBLIC_KEY}
PresharedKey = ${CLIENT_PRESHARED_KEY}
AllowedIPs = ${WG_CLIENT_ADDRESS}
EOF

cat >"${CLIENT_DIR}/${WG_CLIENT_NAME}.conf" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIVATE_KEY}
Address = ${WG_CLIENT_ADDRESS}
DNS = ${WG_DNS}

[Peer]
PublicKey = ${SERVER_PUBLIC_KEY}
PresharedKey = ${CLIENT_PRESHARED_KEY}
Endpoint = ${WG_ENDPOINT}:${WG_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

chmod 600 "${WG_DIR}/${WG_INTERFACE}.conf" \
  "${CLIENT_DIR}/${WG_CLIENT_NAME}.conf"

cat >/etc/sysctl.d/99-wireguard-forward.conf <<'EOF'
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null

if command -v firewall-cmd >/dev/null 2>&1 &&
  firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${WG_PORT}/udp"
  firewall-cmd --permanent --add-masquerade
  firewall-cmd --reload
elif command -v ufw >/dev/null 2>&1 &&
  ufw status | grep -q '^Status: active'; then
  ufw allow "${WG_PORT}/udp"
fi

systemctl enable --now "wg-quick@${WG_INTERFACE}"

log "Installation complete."
printf '\nServer status:\n'
wg show "${WG_INTERFACE}"
printf '\nClient config: %s\n' "${CLIENT_DIR}/${WG_CLIENT_NAME}.conf"
if command -v qrencode >/dev/null 2>&1; then
  printf '\nScan this QR code with the WireGuard mobile app:\n'
  qrencode -t ansiutf8 <"${CLIENT_DIR}/${WG_CLIENT_NAME}.conf"
fi
printf '\nRemember to allow UDP port %s in the cloud firewall.\n' "${WG_PORT}"
