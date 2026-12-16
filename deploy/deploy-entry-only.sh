#!/usr/bin/env bash
# Configure ONLY the entry node using an existing AmneziaWG client config for the exit node.
#
# The provided exit .conf is reused as the entry's uplink interface (awg1): its
# PrivateKey, Address, Peer PublicKey/PresharedKey, Endpoint and all obfuscation
# parameters stay untouched. Client traffic is SNATed to the uplink tunnel address,
# so the exit server does not need any changes.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

ENTRY_TARGET="${ENTRY_TARGET:-}"
EXIT_CONFIG="${EXIT_CONFIG:-}"
ENTRY_ENDPOINT="${ENTRY_ENDPOINT:-}"
CLIENT_NAME="${CLIENT_NAME:-client1}"
CLIENT_PORT="${CLIENT_PORT:-443}"
TUNNEL_MTU="${TUNNEL_MTU:-1280}"
DNS_SERVERS="${DNS_SERVERS:-1.1.1.1, 1.0.0.1}"
OUT_DIR="${OUT_DIR:-./out}"
SSH_OPTS="${SSH_OPTS:-}"
SKIP_INSTALL=0
FORCE_INSTALL=0
INSTALL_MODE_ARG=""

ENTRY_SUBNET="${ENTRY_SUBNET:-10.65.65.0/24}"
ENTRY_TUNNEL_IP="${ENTRY_TUNNEL_IP:-10.65.65.1}"
CLIENT_TUNNEL_IP="${CLIENT_TUNNEL_IP:-10.65.65.2}"
# IPv4 tunnel address parsed from the provided exit config (used for SNAT).
EXIT_CLIENT_IP=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 --entry USER@HOST --exit-config FILE [options]

Required:
  --entry USER@HOST       SSH target of entry VPS (only this node is touched)
  --exit-config FILE      Existing AmneziaWG client .conf for the exit node

Options:
  --entry-endpoint HOST   Public IP or domain of entry used in client config
                          (default: host part of --entry; e.g. vpn.example.com)
  --client-name NAME      Name of the first client profile (default: client1)
  --client-port PORT      UDP port on entry for clients (default: 443)
  --mtu VALUE             MTU for entry interfaces/client (default: 1280)
  --dns "IP, IP"          DNS servers in client config (default: "1.1.1.1, 1.0.0.1")
  --out DIR               Directory for generated client config (default: ./out)
  --skip-install          Do not install/update AmneziaWG on the entry
  --userspace             Install amneziawg-go instead of kernel module
  --kernel                Require kernel module (no fallback)
  --force-install         Reinstall AmneziaWG even if already present
  --ssh-opts "OPTS"       Extra options for ssh/scp, e.g. "-p 2222"
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --entry)           ENTRY_TARGET="${2:?}"; shift 2 ;;
        --exit-config)     EXIT_CONFIG="${2:?}"; shift 2 ;;
        --entry-endpoint)  ENTRY_ENDPOINT="${2:?}"; shift 2 ;;
        --client-name)     CLIENT_NAME="${2:?}"; shift 2 ;;
        --client-port)     CLIENT_PORT="${2:?}"; shift 2 ;;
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
[[ -n "$EXIT_CONFIG" && -r "$EXIT_CONFIG" ]] || die "--exit-config FILE is required and must be readable"
[[ "$CLIENT_NAME" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "Invalid --client-name"
[[ "$CLIENT_PORT" =~ ^[0-9]+$ ]] && (( CLIENT_PORT >= 1 && CLIENT_PORT <= 65535 )) || die "Invalid --client-port"
[[ "$TUNNEL_MTU" =~ ^[0-9]+$ ]] && (( TUNNEL_MTU >= 1200 && TUNNEL_MTU <= 1500 )) || die "Invalid --mtu"

host_from_target() {
    local h="${1##*@}"
    h="${h%%:*}"
    printf '%s' "$h"
}
[[ -n "$ENTRY_ENDPOINT" ]] || ENTRY_ENDPOINT="$(host_from_target "$ENTRY_TARGET")"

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
# Parse the provided exit config and build awg1 config (uplink client)
# ---------------------------------------------------------------------------
EXIT_IFACE_LINES=()
EXIT_PEER_LINES=()
parse_exit_config() {
    local file="$1"
    local line trimmed section="" key val low
    local -a iface=() peer=()
    local peer_count=0 has_priv=0 has_addr=0 has_pub=0 has_ep=0 has_v4=0 orig_allowed=""

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        [[ -z "$trimmed" ]] && continue
        [[ "$trimmed" == \#* ]] && continue

        if [[ "$trimmed" == \[*\] ]]; then
            section="${trimmed#[}"
            section="${section%]}"
            section="${section,,}"
            if [[ "$section" != "interface" && "$section" != "peer" ]]; then
                section="other"
            fi
            if [[ "$section" == "peer" ]]; then
                peer_count=$((peer_count + 1))
            fi
            continue
        fi

        [[ "$line" == *=* ]] || die "Некорректная строка в --exit-config: $trimmed"
        key="${line%%=*}"
        val="${line#*=}"
        key="${key#"${key%%[![:space:]]*}"}"; key="${key%"${key##*[![:space:]]}"}"
        val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
        low="${key,,}"

        if [[ "$section" == "interface" ]]; then
            case "$low" in
                privatekey)
                    has_priv=1
                    iface+=("PrivateKey = $val")
                    ;;
                address)
                    has_addr=1
                    if [[ "$val" =~ ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)(/[0-9]+)? ]]; then
                        has_v4=1
                        [[ -n "$EXIT_CLIENT_IP" ]] || EXIT_CLIENT_IP="${BASH_REMATCH[1]}"
                    fi
                    iface+=("Address = $val")
                    ;;
                dns|mtu|table|saveconfig|preup|postup|predown|postdown|listenport)
                    # Replaced by our own values / not needed on the uplink.
                    ;;
                *)
                    # Keep all AmneziaWG parameters/keys intact.
                    iface+=("$trimmed")
                    ;;
            esac
        elif [[ "$section" == "peer" ]]; then
            case "$low" in
                publickey)
                    has_pub=1
                    peer+=("PublicKey = $val")
                    ;;
                presharedkey)
                    peer+=("PresharedKey = $val")
                    ;;
                endpoint)
                    has_ep=1
                    peer+=("Endpoint = $val")
                    ;;
                allowedips)
                    orig_allowed="$val"
                    ;;
                persistentkeepalive)
                    ;;
                *)
                    peer+=("$trimmed")
                    ;;
            esac
        fi
    done < "$file"

    [[ $peer_count -eq 1 ]] || die "--exit-config должен содержать ровно один [Peer] (найдено: $peer_count)"
    [[ $has_priv -eq 1 ]] || die "В --exit-config нет PrivateKey"
    [[ $has_addr -eq 1 ]] || die "В --exit-config нет Address"
    [[ $has_pub -eq 1 ]]  || die "В --exit-config нет [Peer] PublicKey"
    [[ $has_ep -eq 1 ]]   || die "В --exit-config нет [Peer] Endpoint"
    [[ $has_v4 -eq 1 ]]   || die "В --exit-config нет IPv4-адреса в Address (нужен для SNAT клиентов)"
    if [[ -n "$orig_allowed" && "$orig_allowed" != *"0.0.0.0/0"* ]]; then
        warn "В --exit-config AllowedIPs = ${orig_allowed}; для схемы будет использован 0.0.0.0/0"
    fi

    EXIT_IFACE_LINES=("${iface[@]}")
    EXIT_PEER_LINES=("${peer[@]}")
}

log "Разбираю конфиг exit ($EXIT_CONFIG)"
parse_exit_config "$EXIT_CONFIG"
log "Uplink-адрес entry на стороне exit: ${EXIT_CLIENT_IP}"

# ---------------------------------------------------------------------------
# Preflight & installation on entry
# ---------------------------------------------------------------------------
log "Проверяю SSH-доступ к entry ($ENTRY_TARGET)"
rsh "$ENTRY_TARGET" 'true' || die "Нет SSH-доступа к entry ($ENTRY_TARGET)"

SUDO_ENTRY=""
ENTRY_UID="$(rsh "$ENTRY_TARGET" 'id -u' | tr -d '\r\n')"
if [[ "$ENTRY_UID" == "0" ]]; then
    SUDO_ENTRY=""
else
    rsh "$ENTRY_TARGET" 'sudo -n true' >/dev/null 2>&1 || \
        die "Нужен вход под root или passwordless sudo на $ENTRY_TARGET"
    SUDO_ENTRY="sudo -n "
fi

if [[ $SKIP_INSTALL -eq 1 ]]; then
    log "Проверяю AmneziaWG на entry (--skip-install)"
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}sh -c 'command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1'" || \
        die "AmneziaWG не установлен на $ENTRY_TARGET (запустите без --skip-install)"
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg --version" >&2
else
    log "Устанавливаю AmneziaWG 3.1 на entry"
    remote="/tmp/install-amneziawg.$$.sh"
    scp_to "$SCRIPT_DIR/install-amneziawg.sh" "$ENTRY_TARGET" "$remote"
    args=""
    [[ $FORCE_INSTALL -eq 1 ]] && args="$args --force"
    [[ -n "$INSTALL_MODE_ARG" ]] && args="$args $INSTALL_MODE_ARG"
    if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}bash '$remote'$args"; then
        rsh "$ENTRY_TARGET" "${SUDO_ENTRY}rm -f '$remote'" >/dev/null 2>&1 || true
        die "Ошибка установки AmneziaWG на $ENTRY_TARGET"
    fi
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}rm -f '$remote'" >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# Keys and parameters for the client <-> entry leg
# ---------------------------------------------------------------------------
gen_keypair() {
    local priv_var="$1" pub_var="$2" priv pub
    priv="$(rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg genkey" | tr -d '\r\n')"
    [[ -n "$priv" ]] || die "Не удалось сгенерировать private key на $ENTRY_TARGET"
    pub="$(printf '%s' "$priv" | rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg pubkey" | tr -d '\r\n')"
    [[ -n "$pub" ]] || die "Не удалось вычислить public key на $ENTRY_TARGET"
    printf -v "$priv_var" '%s' "$priv"
    printf -v "$pub_var" '%s' "$pub"
}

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

log "Генерирую ключи и параметры client <-> entry"
ENTRY_FACE_PRIV=""; ENTRY_FACE_PUB=""
CLIENT_PRIV="";     CLIENT_PUB=""
gen_keypair ENTRY_FACE_PRIV ENTRY_FACE_PUB
gen_keypair CLIENT_PRIV     CLIENT_PUB

PSK1="$(rand_key)"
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

cat > "$TMP_DIR/leg1.shared" <<EOF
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

cat > "$TMP_DIR/leg1.client" <<EOF
$(cat "$TMP_DIR/leg1.shared")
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

# ---------------------------------------------------------------------------
# Render configs
# ---------------------------------------------------------------------------
log "Генерирую конфигурации"

# Entry: server for clients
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

# Entry: uplink client to the existing exit (based on provided config)
{
    printf '[Interface]\n'
    printf '%s\n' "${EXIT_IFACE_LINES[@]}"
    printf 'MTU = %s\n' "$TUNNEL_MTU"
    printf 'Table = off\n'
    printf 'PostUp = sysctl -w net.ipv4.ip_forward=1 >/dev/null\n'
    printf 'PostUp = ip rule del from %s table 100 priority 100 2>/dev/null || true\n' "$ENTRY_SUBNET"
    printf 'PostUp = ip rule add from %s table 100 priority 100\n' "$ENTRY_SUBNET"
    printf 'PostUp = ip route replace default dev %%i table 100\n'
    printf 'PostUp = iptables -I FORWARD 1 -i awg0 -o %%i -j ACCEPT\n'
    printf 'PostUp = iptables -I FORWARD 1 -i %%i -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT\n'
    printf 'PostUp = iptables -t nat -A POSTROUTING -s %s -o %%i -j SNAT --to-source %s\n' "$ENTRY_SUBNET" "$EXIT_CLIENT_IP"
    printf 'PostUp = iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu\n'
    printf 'PostDown = iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true\n'
    printf 'PostDown = iptables -t nat -D POSTROUTING -s %s -o %%i -j SNAT --to-source %s 2>/dev/null || true\n' "$ENTRY_SUBNET" "$EXIT_CLIENT_IP"
    printf 'PostDown = iptables -D FORWARD -i %%i -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true\n'
    printf 'PostDown = iptables -D FORWARD -i awg0 -o %%i -j ACCEPT 2>/dev/null || true\n'
    printf 'PostDown = ip route del default dev %%i table 100 2>/dev/null || true\n'
    printf 'PostDown = ip rule del from %s table 100 priority 100 2>/dev/null || true\n' "$ENTRY_SUBNET"
    printf '\n[Peer]\n'
    printf '%s\n' "${EXIT_PEER_LINES[@]}"
    printf 'AllowedIPs = 0.0.0.0/0\n'
    printf 'PersistentKeepalive = 25\n'
} > "$TMP_DIR/entry-awg1.conf"

# Client profile (endpoint may be a domain name)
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
# Upload & start on entry only
# ---------------------------------------------------------------------------
upload_config() {
    local src="$1" base="$2"
    local remote_tmp="/tmp/${base}.conf.$$"
    log "Загружаю ${base}.conf на ${ENTRY_TARGET}"
    scp_to "$src" "$ENTRY_TARGET" "$remote_tmp"
    if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}install -d -m 700 -o root -g root /etc/amnezia/amneziawg && ${SUDO_ENTRY}install -m 600 -o root -g root '$remote_tmp' '/etc/amnezia/amneziawg/${base}.conf' && ${SUDO_ENTRY}rm -f '$remote_tmp'"; then
        die "Не удалось установить ${base}.conf на ${ENTRY_TARGET}"
    fi
}

configure_sysctl() {
    rsh "$ENTRY_TARGET" "printf 'net.ipv4.ip_forward = 1\n' | ${SUDO_ENTRY}tee /etc/sysctl.d/99-amneziawg-chain.conf >/dev/null && ${SUDO_ENTRY}sysctl -q -p /etc/sysctl.d/99-amneziawg-chain.conf"
}

open_ufw() {
    rsh "$ENTRY_TARGET" "if command -v ufw >/dev/null 2>&1 && ${SUDO_ENTRY}ufw status 2>/dev/null | grep -q 'Status: active'; then ${SUDO_ENTRY}ufw allow ${CLIENT_PORT}/udp >/dev/null; fi" || true
}

show_unit_failure() {
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}journalctl -u 'awg-quick@$1' -n 60 --no-pager" >&2 || true
}

wait_handshake() {
    local tries="$1" i hs
    for ((i = 1; i <= tries; i++)); do
        hs="$(rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg show awg1 latest-handshakes 2>/dev/null | awk '{print \$2; exit}'" 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "$hs" && "$hs" != "0" ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

upload_config "$TMP_DIR/entry-awg0.conf" "awg0"
upload_config "$TMP_DIR/entry-awg1.conf" "awg1"
configure_sysctl
open_ufw

log "Запускаю awg-quick@awg1 и awg-quick@awg0 на entry"
if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}systemctl enable awg-quick@awg0 awg-quick@awg1 >/dev/null 2>&1 && ${SUDO_ENTRY}systemctl restart awg-quick@awg1 && ${SUDO_ENTRY}systemctl restart awg-quick@awg0"; then
    show_unit_failure awg1
    show_unit_failure awg0
    die "Не удалось запустить awg-quick на entry"
fi

if wait_handshake 15; then
    log "Туннель entry -> exit установлен (handshake есть)"
else
    warn "Handshake entry -> exit не появился за 15 секунд."
    warn "Проверьте: ${SUDO_ENTRY}awg show awg1 на entry, доступность exit по UDP и время на обоих серверах."
fi

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR" 2>/dev/null || true
OUT_FILE="${OUT_DIR}/${CLIENT_NAME}.conf"
cp "$TMP_DIR/${CLIENT_NAME}.conf" "$OUT_FILE"
chmod 600 "$OUT_FILE"

log "Готово."
printf '\n' >&2
printf '  Entry endpoint: %s:%s (UDP)\n' "$ENTRY_ENDPOINT" "$CLIENT_PORT" >&2
printf '  Клиент:         %s\n' "$OUT_FILE" >&2
printf '\n' >&2
printf '  Проверка на entry: awg show awg0; awg show awg1\n' >&2
if command -v qrencode >/dev/null 2>&1; then
    printf '  QR-код:            qrencode -t ansiutf8 < %q\n' "$OUT_FILE" >&2
fi
