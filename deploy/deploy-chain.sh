#!/usr/bin/env bash
# Deploy a two-hop AmneziaWG 3.1 chain: client -> entry -> exit.
#
# The script runs on your admin machine and connects to both VPS nodes over SSH.
# SSH key auth (or ssh-agent) is required; login as root or use passwordless sudo.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

ENTRY_TARGET="${ENTRY_TARGET:-}"
EXIT_TARGET="${EXIT_TARGET:-}"
ENTRY_ENDPOINT="${ENTRY_ENDPOINT:-}"
EXIT_ENDPOINT="${EXIT_ENDPOINT:-}"
CLIENT_NAME="${CLIENT_NAME:-client1}"
CLIENT_PORT="${CLIENT_PORT:-443}"
EXIT_PORT="${EXIT_PORT:-51820}"
TUNNEL_MTU="${TUNNEL_MTU:-1280}"
DNS_SERVERS="${DNS_SERVERS:-1.1.1.1, 1.0.0.1}"
OUT_DIR="${OUT_DIR:-./out}"
SSH_OPTS="${SSH_OPTS:-}"
SKIP_INSTALL=0
FORCE_INSTALL=0
INSTALL_MODE_ARG=""

# Tunnel addressing. Change both sides consistently if you edit these.
ENTRY_SUBNET="${ENTRY_SUBNET:-10.65.65.0/24}"
ENTRY_TUNNEL_IP="${ENTRY_TUNNEL_IP:-10.65.65.1}"
CLIENT_TUNNEL_IP="${CLIENT_TUNNEL_IP:-10.65.65.2}"
EXIT_SUBNET="${EXIT_SUBNET:-10.66.66.0/24}"
EXIT_TUNNEL_IP="${EXIT_TUNNEL_IP:-10.66.66.1}"
ENTRY_UPLINK_IP="${ENTRY_UPLINK_IP:-10.66.66.2}"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 --entry USER@HOST --exit USER@HOST [options]

Required:
  --entry USER@HOST       SSH target of entry VPS (client-facing node)
  --exit  USER@HOST       SSH target of exit VPS (foreign exit node)

Options:
  --entry-endpoint HOST   Public IP/domain of entry (default: host part of --entry)
  --exit-endpoint HOST    Public IP/domain of exit  (default: host part of --exit)
  --client-name NAME      Name of the first client profile (default: client1)
  --client-port PORT      UDP port on entry for clients (default: 443)
  --exit-port PORT        UDP port on exit for entry->exit link (default: 51820)
  --mtu VALUE             MTU for all tunnels/client (default: 1280)
  --dns "IP, IP"          DNS servers in client config (default: "1.1.1.1, 1.0.0.1")
  --out DIR               Directory for generated client config (default: ./out)
  --skip-install          Do not install/update AmneziaWG on the nodes
  --userspace             Install amneziawg-go instead of kernel module
  --kernel                Require kernel module (no fallback to userspace)
  --force-install         Reinstall AmneziaWG even if already present
  --ssh-opts "OPTS"       Extra options for ssh/scp, e.g. "-p 2222"
  -h, --help              Show this help

Environment alternatives:
  ENTRY_TARGET, EXIT_TARGET, ENTRY_ENDPOINT, EXIT_ENDPOINT, CLIENT_NAME,
  CLIENT_PORT, EXIT_PORT, TUNNEL_MTU, DNS_SERVERS, OUT_DIR, SSH_OPTS
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --entry)           ENTRY_TARGET="${2:?}"; shift 2 ;;
        --exit)            EXIT_TARGET="${2:?}"; shift 2 ;;
        --entry-endpoint)  ENTRY_ENDPOINT="${2:?}"; shift 2 ;;
        --exit-endpoint)   EXIT_ENDPOINT="${2:?}"; shift 2 ;;
        --client-name)     CLIENT_NAME="${2:?}"; shift 2 ;;
        --client-port)     CLIENT_PORT="${2:?}"; shift 2 ;;
        --exit-port)       EXIT_PORT="${2:?}"; shift 2 ;;
        --mtu)             TUNNEL_MTU="${2:?}"; shift 2 ;;
        --dns)             DNS_SERVERS="${2:?}"; shift 2 ;;
        --out)             OUT_DIR="${2:?}"; shift 2 ;;
        --skip-install)    SKIP_INSTALL=1; shift ;;
        --userspace)       INSTALL_MODE_ARG="--userspace"; shift ;;
        --kernel)          INSTALL_MODE_ARG="--kernel"; shift ;;
        --force-install)   FORCE_INSTALL=1; shift ;;
        --ssh-opts)        SSH_OPTS="${2:?}"; shift 2 ;;
        -h|--help)         usage; exit 0 ;;
        *)                 die "Unknown argument: $1" ;;
    esac
done

[[ -n "$ENTRY_TARGET" ]] || die "--entry is required (see --help)"
[[ -n "$EXIT_TARGET" ]] || die "--exit is required (see --help)"
[[ "$CLIENT_NAME" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "Invalid --client-name"
for p in "$CLIENT_PORT" "$EXIT_PORT"; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || die "Invalid UDP port: $p"
done
[[ "$TUNNEL_MTU" =~ ^[0-9]+$ ]] && (( TUNNEL_MTU >= 1200 && TUNNEL_MTU <= 1500 )) || die "Invalid MTU: $TUNNEL_MTU"

host_from_target() {
    local h="${1##*@}"
    h="${h%%:*}"
    printf '%s' "$h"
}
[[ -n "$ENTRY_ENDPOINT" ]] || ENTRY_ENDPOINT="$(host_from_target "$ENTRY_TARGET")"
[[ -n "$EXIT_ENDPOINT"  ]] || EXIT_ENDPOINT="$(host_from_target "$EXIT_TARGET")"

SSH_OPTS_ARR=()
if [[ -n "$SSH_OPTS" ]]; then
    read -r -a SSH_OPTS_ARR <<<"$SSH_OPTS"
fi

rsh() {
    local target="$1"; shift
    ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
        ${SSH_OPTS_ARR[@]+"${SSH_OPTS_ARR[@]}"} "$target" "$@"
}
scp_to() {
    local src="$1" target="$2" dst="$3"
    scp -q -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 \
        ${SSH_OPTS_ARR[@]+"${SSH_OPTS_ARR[@]}"} "$src" "$target:$dst"
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ---------------------------------------------------------------------------
# Preflight & installation
# ---------------------------------------------------------------------------
log "Проверяю SSH-доступ к узлам"
rsh "$ENTRY_TARGET" 'true' || die "Нет SSH-доступа к entry ($ENTRY_TARGET)"
rsh "$EXIT_TARGET"  'true' || die "Нет SSH-доступа к exit ($EXIT_TARGET)"

detect_sudo() {
    local target="$1" var="$2" uid
    uid="$(rsh "$target" 'id -u' | tr -d '\r\n')"
    if [[ "$uid" == "0" ]]; then
        printf -v "$var" '%s' ""
    else
        rsh "$target" 'sudo -n true' >/dev/null 2>&1 || \
            die "Нужен вход под root или passwordless sudo на $target"
        printf -v "$var" '%s' "sudo -n "
    fi
}
SUDO_ENTRY=""
SUDO_EXIT=""
detect_sudo "$ENTRY_TARGET" SUDO_ENTRY
detect_sudo "$EXIT_TARGET" SUDO_EXIT

install_on() {
    local target="$1" sudo="$2"
    if [[ $SKIP_INSTALL -eq 1 ]]; then
        log "Проверяю AmneziaWG на $target (--skip-install)"
        rsh "$target" "${sudo}sh -c 'command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1'" || \
            die "AmneziaWG не установлен на $target (запустите без --skip-install)"
        rsh "$target" "${sudo}awg --version" >&2
        return 0
    fi
    log "Устанавливаю AmneziaWG 3.1 на $target"
    local remote="/tmp/install-amneziawg.$$.sh"
    scp_to "$SCRIPT_DIR/install-amneziawg.sh" "$target" "$remote"
    local args=""
    [[ $FORCE_INSTALL -eq 1 ]] && args="$args --force"
    [[ -n "$INSTALL_MODE_ARG" ]] && args="$args $INSTALL_MODE_ARG"
    if ! rsh "$target" "${sudo}bash '$remote'$args"; then
        rsh "$target" "${sudo}rm -f '$remote'" >/dev/null 2>&1 || true
        die "Ошибка установки AmneziaWG на $target"
    fi
    rsh "$target" "${sudo}rm -f '$remote'" >/dev/null 2>&1 || true
}

install_on "$EXIT_TARGET"  "$SUDO_EXIT"
install_on "$ENTRY_TARGET" "$SUDO_ENTRY"

# ---------------------------------------------------------------------------
# Collect remote facts
# ---------------------------------------------------------------------------
get_wan_if() {
    local target="$1" iface
    iface="$(rsh "$target" "ip -4 route show default | awk '{print \$5; exit}'" | tr -d '\r\n')"
    [[ -n "$iface" ]] || die "Не удалось определить внешний интерфейс на $target"
    printf '%s' "$iface"
}
EXIT_WAN="$(get_wan_if "$EXIT_TARGET")"

# ---------------------------------------------------------------------------
# Keys (generated by awg on the nodes)
# ---------------------------------------------------------------------------
gen_keypair() {
    local target="$1" sudo="$2" priv_var="$3" pub_var="$4"
    local priv pub
    priv="$(rsh "$target" "${sudo}awg genkey" | tr -d '\r\n')"
    [[ -n "$priv" ]] || die "Не удалось сгенерировать private key на $target"
    pub="$(printf '%s' "$priv" | rsh "$target" "${sudo}awg pubkey" | tr -d '\r\n')"
    [[ -n "$pub" ]] || die "Не удалось вычислить public key на $target"
    printf -v "$priv_var" '%s' "$priv"
    printf -v "$pub_var" '%s' "$pub"
}

log "Генерирую ключи"
ENTRY_FACE_PRIV=""; ENTRY_FACE_PUB=""
CLIENT_PRIV="";     CLIENT_PUB=""
EXIT_PRIV="";       EXIT_PUB=""
ENTRY_UP_PRIV="";   ENTRY_UP_PUB=""

gen_keypair "$ENTRY_TARGET" "$SUDO_ENTRY" ENTRY_FACE_PRIV ENTRY_FACE_PUB
gen_keypair "$ENTRY_TARGET" "$SUDO_ENTRY" CLIENT_PRIV     CLIENT_PUB
gen_keypair "$EXIT_TARGET"  "$SUDO_EXIT"  EXIT_PRIV       EXIT_PUB
gen_keypair "$ENTRY_TARGET" "$SUDO_ENTRY" ENTRY_UP_PRIV   ENTRY_UP_PUB

# ---------------------------------------------------------------------------
# Random AWG 3.1 parameters
# ---------------------------------------------------------------------------
rand_between() {
    local lo="$1" hi="$2" r
    r="$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n')"
    printf '%s' "$(( lo + r % (hi - lo + 1) ))"
}
rand_key() {
    head -c 32 /dev/urandom | base64 | tr -d '\r\n'
}
make_h_range() {
    local idx="$1" base hi
    base=$(( 1000000 + idx * 500000000 + $(rand_between 0 1000000) ))
    hi=$(( base + $(rand_between 1000 99999) ))
    printf '%s-%s' "$base" "$hi"
}

# Generates two files per link:
#   <tag>.shared - parameters that must match on both sides
#   <tag>.client - shared + client-side AWG 3.1 parameters
make_leg_params() {
    local tag="$1" dir="$2"
    local s1 s2 s3 s4 h1 h2 h3 h4 hpk jc jmin jmax

    s1="$(rand_between 24 140)"
    s3="$(rand_between 24 140)"
    s4="$(rand_between 24 80)"
    while :; do
        s2="$(rand_between 24 140)"
        (( s2 != s1 + 56 )) && break
    done

    h1="$(make_h_range 0)"
    h2="$(make_h_range 1)"
    h3="$(make_h_range 2)"
    h4="$(make_h_range 3)"
    hpk="$(rand_key)"

    jc="$(rand_between 4 12)"
    jmin="$(rand_between 8 24)"
    jmax="$(rand_between 60 120)"

    cat > "$dir/${tag}.shared" <<EOF
S1 = ${s1}
S2 = ${s2}
S3 = ${s3}
S4 = ${s4}
H1 = ${h1}
H2 = ${h2}
H3 = ${h3}
H4 = ${h4}
HeaderProtectionKey = ${hpk}
RandomTrailers = on
DisableCookies = on
EOF

    cat > "$dir/${tag}.client" <<EOF
$(cat "$dir/${tag}.shared")
Jc = ${jc}
Jmin = ${jmin}
Jmax = ${jmax}
RekeyAfterTime = $(rand_between 115 125)
RekeyTimeout = $(rand_between 4 6)
RejectAfterTime = $(rand_between 175 185)
KeepaliveTimeout = $(rand_between 8 12)
MaxHandshakeAttempts = $(rand_between 15 20)
I1 = <b 0x000100002112a442><r 12>
I2 = <r 2><b 0x0100000100000000000003777777076578616d706c6503636f6d0000010001>
EOF
}

make_leg_params "leg1" "$TMP_DIR"   # client <-> entry
make_leg_params "leg2" "$TMP_DIR"   # entry  <-> exit

PSK1="$(rand_key)"   # client <-> entry
PSK2="$(rand_key)"   # entry  <-> exit

# ---------------------------------------------------------------------------
# Render configs
# ---------------------------------------------------------------------------
log "Генерирую конфигурации"

# Exit node: server for the entry -> exit link
cat > "$TMP_DIR/exit-awg0.conf" <<EOF
[Interface]
Address = ${EXIT_TUNNEL_IP}/24
ListenPort = ${EXIT_PORT}
PrivateKey = ${EXIT_PRIV}
MTU = ${TUNNEL_MTU}
$(cat "$TMP_DIR/leg2.shared")
PostUp = sysctl -w net.ipv4.ip_forward=1 >/dev/null
PostUp = iptables -I FORWARD 1 -i %i ! -o %i -j ACCEPT
PostUp = iptables -I FORWARD 1 -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -s ${EXIT_SUBNET} -o ${EXIT_WAN} -j MASQUERADE
PostUp = iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
PostDown = iptables -t nat -D POSTROUTING -s ${EXIT_SUBNET} -o ${EXIT_WAN} -j MASQUERADE 2>/dev/null || true
PostDown = iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
PostDown = iptables -D FORWARD -i %i ! -o %i -j ACCEPT 2>/dev/null || true

[Peer]
PublicKey = ${ENTRY_UP_PUB}
PresharedKey = ${PSK2}
AllowedIPs = ${ENTRY_UPLINK_IP}/32
EOF

# Entry node: server for clients
cat > "$TMP_DIR/entry-awg0.conf" <<EOF
[Interface]
Address = ${ENTRY_TUNNEL_IP}/24
ListenPort = ${CLIENT_PORT}
PrivateKey = ${ENTRY_FACE_PRIV}
MTU = ${TUNNEL_MTU}
$(cat "$TMP_DIR/leg1.shared")

[Peer]
PublicKey = ${CLIENT_PUB}
PresharedKey = ${PSK1}
AllowedIPs = ${CLIENT_TUNNEL_IP}/32
EOF

# Entry node: uplink client for the entry -> exit link
cat > "$TMP_DIR/entry-awg1.conf" <<EOF
[Interface]
Address = ${ENTRY_UPLINK_IP}/32
PrivateKey = ${ENTRY_UP_PRIV}
MTU = ${TUNNEL_MTU}
Table = off
$(cat "$TMP_DIR/leg2.client")
PostUp = sysctl -w net.ipv4.ip_forward=1 >/dev/null
PostUp = ip rule del from ${ENTRY_SUBNET} table 100 priority 100 2>/dev/null || true
PostUp = ip rule add from ${ENTRY_SUBNET} table 100 priority 100
PostUp = ip route replace default dev %i table 100
PostUp = iptables -I FORWARD 1 -i awg0 -o %i -j ACCEPT
PostUp = iptables -I FORWARD 1 -i %i -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -s ${ENTRY_SUBNET} -o %i -j MASQUERADE
PostUp = iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
PostDown = iptables -t nat -D POSTROUTING -s ${ENTRY_SUBNET} -o %i -j MASQUERADE 2>/dev/null || true
PostDown = iptables -D FORWARD -i %i -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
PostDown = iptables -D FORWARD -i awg0 -o %i -j ACCEPT 2>/dev/null || true
PostDown = ip route del default dev %i table 100 2>/dev/null || true
PostDown = ip rule del from ${ENTRY_SUBNET} table 100 priority 100 2>/dev/null || true

[Peer]
PublicKey = ${EXIT_PUB}
PresharedKey = ${PSK2}
Endpoint = ${EXIT_ENDPOINT}:${EXIT_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

# Client profile (for AmneziaWG 3.1-compatible client)
cat > "$TMP_DIR/${CLIENT_NAME}.conf" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_TUNNEL_IP}/32
DNS = ${DNS_SERVERS}
MTU = ${TUNNEL_MTU}
$(cat "$TMP_DIR/leg1.client")

[Peer]
PublicKey = ${ENTRY_FACE_PUB}
PresharedKey = ${PSK1}
Endpoint = ${ENTRY_ENDPOINT}:${CLIENT_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF

# ---------------------------------------------------------------------------
# Upload & start
# ---------------------------------------------------------------------------
upload_config() {
    local target="$1" sudo="$2" src="$3" base="$4"
    local remote_tmp="/tmp/${base}.conf.$$"
    log "Загружаю ${base}.conf на ${target}"
    scp_to "$src" "$target" "$remote_tmp"
    if ! rsh "$target" "${sudo}install -d -m 700 -o root -g root /etc/amnezia/amneziawg && ${sudo}install -m 600 -o root -g root '$remote_tmp' '/etc/amnezia/amneziawg/${base}.conf' && ${sudo}rm -f '$remote_tmp'"; then
        die "Не удалось установить ${base}.conf на $target"
    fi
}

configure_sysctl() {
    local target="$1" sudo="$2"
    rsh "$target" "printf 'net.ipv4.ip_forward = 1\n' | ${sudo}tee /etc/sysctl.d/99-amneziawg-chain.conf >/dev/null && ${sudo}sysctl -q -p /etc/sysctl.d/99-amneziawg-chain.conf"
}

open_ufw() {
    local target="$1" sudo="$2" port="$3"
    rsh "$target" "if command -v ufw >/dev/null 2>&1 && ${sudo}ufw status 2>/dev/null | grep -q 'Status: active'; then ${sudo}ufw allow ${port}/udp >/dev/null; fi" || true
}

show_unit_failure() {
    local target="$1" sudo="$2" unit="$3"
    rsh "$target" "${sudo}journalctl -u '${unit}' -n 60 --no-pager" >&2 || true
}

wait_handshake() {
    local target="$1" sudo="$2" iface="$3" tries="$4" i hs
    for ((i = 1; i <= tries; i++)); do
        hs="$(rsh "$target" "${sudo}awg show ${iface} latest-handshakes 2>/dev/null | awk '{print \$2; exit}'" 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "$hs" && "$hs" != "0" ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

upload_config "$EXIT_TARGET" "$SUDO_EXIT" "$TMP_DIR/exit-awg0.conf" "awg0"
configure_sysctl "$EXIT_TARGET" "$SUDO_EXIT"
open_ufw "$EXIT_TARGET" "$SUDO_EXIT" "$EXIT_PORT"

upload_config "$ENTRY_TARGET" "$SUDO_ENTRY" "$TMP_DIR/entry-awg0.conf" "awg0"
upload_config "$ENTRY_TARGET" "$SUDO_ENTRY" "$TMP_DIR/entry-awg1.conf" "awg1"
configure_sysctl "$ENTRY_TARGET" "$SUDO_ENTRY"
open_ufw "$ENTRY_TARGET" "$SUDO_ENTRY" "$CLIENT_PORT"

log "Запускаю awg-quick@awg0 на exit"
if ! rsh "$EXIT_TARGET" "${SUDO_EXIT}systemctl enable awg-quick@awg0 >/dev/null 2>&1 && ${SUDO_EXIT}systemctl restart awg-quick@awg0"; then
    show_unit_failure "$EXIT_TARGET" "$SUDO_EXIT" "awg-quick@awg0"
    die "Не удалось запустить awg-quick@awg0 на exit"
fi

log "Запускаю awg-quick@awg1 и awg-quick@awg0 на entry"
if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}systemctl enable awg-quick@awg0 awg-quick@awg1 >/dev/null 2>&1 && ${SUDO_ENTRY}systemctl restart awg-quick@awg1 && ${SUDO_ENTRY}systemctl restart awg-quick@awg0"; then
    show_unit_failure "$ENTRY_TARGET" "$SUDO_ENTRY" "awg-quick@awg1"
    show_unit_failure "$ENTRY_TARGET" "$SUDO_ENTRY" "awg-quick@awg0"
    die "Не удалось запустить awg-quick на entry"
fi

if wait_handshake "$ENTRY_TARGET" "$SUDO_ENTRY" "awg1" 15; then
    log "Туннель entry -> exit установлен (handshake есть)"
else
    warn "Handshake entry -> exit не появился за 15 секунд."
    warn "Проверьте: ${SUDO_ENTRY}awg show awg1 на entry и firewall/порт ${EXIT_PORT}/udp на exit."
fi

# ---------------------------------------------------------------------------
# Save client profile
# ---------------------------------------------------------------------------
mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR" 2>/dev/null || true
OUT_FILE="${OUT_DIR}/${CLIENT_NAME}.conf"
cp "$TMP_DIR/${CLIENT_NAME}.conf" "$OUT_FILE"
chmod 600 "$OUT_FILE"

log "Готово."
printf '\n' >&2
printf '  Entry:  %s:%s (UDP)\n' "$ENTRY_ENDPOINT" "$CLIENT_PORT" >&2
printf '  Exit:   %s:%s (UDP, только для entry)\n' "$EXIT_ENDPOINT" "$EXIT_PORT" >&2
printf '  Клиент: %s\n' "$OUT_FILE" >&2
printf '\n' >&2
printf '  Проверка на entry:  awg show awg0; awg show awg1\n' >&2
printf '  Проверка на exit:   awg show awg0\n' >&2
if command -v qrencode >/dev/null 2>&1; then
    printf '  QR-код:             qrencode -t ansiutf8 < %q\n' "$OUT_FILE" >&2
fi
