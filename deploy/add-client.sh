#!/usr/bin/env bash
# Add a new client to an existing entry node without recreating the chain.
#
# Reads /etc/amnezia/amneziawg/awg0.conf from entry, assigns the next free
# 10.65.65.x address, creates new keys/PSK/client-side AWG params, appends a
# [Peer] to the server config and applies it live via `awg syncconf`.
set -euo pipefail
umask 077

ENTRY_TARGET="${ENTRY_TARGET:-}"
CLIENT_NAME="${CLIENT_NAME:-}"
ENTRY_ENDPOINT="${ENTRY_ENDPOINT:-}"
CLIENT_PORT="${CLIENT_PORT:-}"
DNS_SERVERS="${DNS_SERVERS:-}"
TUNNEL_MTU="${TUNNEL_MTU:-}"
TEMPLATE="${TEMPLATE:-}"
OUT_DIR="${OUT_DIR:-./out}"
SSH_OPTS="${SSH_OPTS:-}"
FORCE=0

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 --entry USER@HOST --name CLIENT_NAME [options]

Required:
  --entry USER@HOST       SSH target of entry VPS
  --name NAME             Name for the new client (e.g. phone, work-laptop)

Options:
  --template FILE         Existing client .conf: reuse Endpoint host/port, DNS, MTU
  --entry-endpoint HOST   Public IP/domain of entry (default: from template or --entry)
  --client-port PORT      UDP port of entry (default: from template or awg0.conf)
  --dns "IP, IP"          DNS servers (default: from template or "1.1.1.1, 1.0.0.1")
  --mtu VALUE             Client MTU (default: from template, awg0.conf or 1280)
  --out DIR               Directory for generated client config (default: ./out)
  --force                 Overwrite local output file if it already exists
  --ssh-opts "OPTS"       Extra options for ssh/scp, e.g. "-p 2222"
  -h, --help              Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --entry)           ENTRY_TARGET="${2:?}"; shift 2 ;;
        --name)            CLIENT_NAME="${2:?}"; shift 2 ;;
        --template)        TEMPLATE="${2:?}"; shift 2 ;;
        --entry-endpoint)  ENTRY_ENDPOINT="${2:?}"; shift 2 ;;
        --client-port)     CLIENT_PORT="${2:?}"; shift 2 ;;
        --dns)             DNS_SERVERS="${2:?}"; shift 2 ;;
        --mtu)             TUNNEL_MTU="${2:?}"; shift 2 ;;
        --out)             OUT_DIR="${2:?}"; shift 2 ;;
        --force)           FORCE=1; shift ;;
        --ssh-opts)        SSH_OPTS="${2:?}"; shift 2 ;;
        -h|--help)         usage; exit 0 ;;
        *)                 die "Unknown argument: $1" ;;
    esac
done

[[ -n "$ENTRY_TARGET" ]] || die "--entry is required (see --help)"
[[ -n "$CLIENT_NAME" ]] || die "--name is required (see --help)"
[[ "$CLIENT_NAME" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "Invalid --name"

host_from_target() {
    local h="${1##*@}"
    h="${h%%:*}"
    printf '%s' "$h"
}

# Defaults from an existing client config (optional)
if [[ -n "$TEMPLATE" ]]; then
    [[ -r "$TEMPLATE" ]] || die "Template not readable: $TEMPLATE"
    t_section=""
    while IFS= read -r t_line || [[ -n "$t_line" ]]; do
        t_line="${t_line%$'\r'}"
        t_trim="${t_line#"${t_line%%[![:space:]]*}"}"
        t_trim="${t_trim%"${t_trim##*[![:space:]]}"}"
        [[ -z "$t_trim" || "$t_trim" == \#* ]] && continue
        if [[ "$t_trim" == \[*\] ]]; then
            t_section="${t_trim#[}"
            t_section="${t_section%]}"
            t_section="${t_section,,}"
            continue
        fi
        [[ "$t_line" == *=* ]] || continue
        t_key="${t_line%%=*}"
        t_val="${t_line#*=}"
        t_key="${t_key#"${t_key%%[![:space:]]*}"}"; t_key="${t_key%"${t_key##*[![:space:]]}"}"
        t_val="${t_val#"${t_val%%[![:space:]]*}"}"; t_val="${t_val%"${t_val##*[![:space:]]}"}"
        t_low="${t_key,,}"
        if [[ "$t_section" == "interface" ]]; then
            case "$t_low" in
                dns) [[ -n "$DNS_SERVERS" ]] || DNS_SERVERS="$t_val" ;;
                mtu) [[ -n "$TUNNEL_MTU" ]] || TUNNEL_MTU="$t_val" ;;
            esac
        elif [[ "$t_section" == "peer" ]]; then
            if [[ "$t_low" == "endpoint" && "$t_val" =~ ^(.+):([0-9]+)$ ]]; then
                [[ -n "$ENTRY_ENDPOINT" ]] || ENTRY_ENDPOINT="${BASH_REMATCH[1]}"
                [[ -n "$CLIENT_PORT" ]] || CLIENT_PORT="${BASH_REMATCH[2]}"
            fi
        fi
    done < "$TEMPLATE"
fi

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

ENTRY_CONF_REMOTE="/etc/amnezia/amneziawg/awg0.conf"
ENTRY_CONF="$TMP_DIR/entry-awg0.conf"
log "Читаю ${ENTRY_CONF_REMOTE} с entry"
if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}cat '${ENTRY_CONF_REMOTE}'" > "$ENTRY_CONF"; then
    die "Не удалось прочитать ${ENTRY_CONF_REMOTE} на $ENTRY_TARGET"
fi
[[ -s "$ENTRY_CONF" ]] || die "Пустой ${ENTRY_CONF_REMOTE} на $ENTRY_TARGET"

# ---------------------------------------------------------------------------
# Parse awg0.conf: shared AWG params, server key, subnet, existing peers
# ---------------------------------------------------------------------------
declare -A USED_IPS=()
declare -A SHARED_KEYS=()
SHARED_LINES=()
ENTRY_PRIV=""
ENTRY_IP=""
ENTRY_PREFIX=""
ENTRY_PORT_FROM_CONF=""
ENTRY_MTU_FROM_CONF=""

awg_key_names=" jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 i1 i2 i3 i4 i5 headerprotectionkey contentpaddingaddition rekeyaftertime rekeytimeout rejectaftertime keepalivetimeout maxhandshakeattempts randomtrailers disablecookies "

e_section=""
while IFS= read -r e_line || [[ -n "$e_line" ]]; do
    e_line="${e_line%$'\r'}"
    e_trim="${e_line#"${e_line%%[![:space:]]*}"}"
    e_trim="${e_trim%"${e_trim##*[![:space:]]}"}"
    [[ -z "$e_trim" || "$e_trim" == \#* ]] && continue
    if [[ "$e_trim" == \[*\] ]]; then
        e_section="${e_trim#[}"
        e_section="${e_section%]}"
        e_section="${e_section,,}"
        continue
    fi
    [[ "$e_line" == *=* ]] || continue
    e_key="${e_line%%=*}"
    e_val="${e_line#*=}"
    e_key="${e_key#"${e_key%%[![:space:]]*}"}"; e_key="${e_key%"${e_key##*[![:space:]]}"}"
    e_val="${e_val#"${e_val%%[![:space:]]*}"}"; e_val="${e_val%"${e_val##*[![:space:]]}"}"
    e_low="${e_key,,}"

    if [[ "$e_section" == "interface" ]]; then
        case "$e_low" in
            privatekey)
                ENTRY_PRIV="$e_val"
                ;;
            address)
                if [[ "$e_val" =~ ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/([0-9]+) ]]; then
                    ENTRY_IP="${BASH_REMATCH[1]}"
                    ENTRY_PREFIX="${BASH_REMATCH[2]}"
                fi
                ;;
            listenport)
                ENTRY_PORT_FROM_CONF="$e_val"
                ;;
            mtu)
                ENTRY_MTU_FROM_CONF="$e_val"
                ;;
            *)
                if [[ "$awg_key_names" == *" $e_low "* ]]; then
                    SHARED_KEYS["$e_low"]=1
                    SHARED_LINES+=("$e_trim")
                fi
                ;;
        esac
    elif [[ "$e_section" == "peer" && "$e_low" == "allowedips" ]]; then
        for ipcidr in ${e_val//,/ }; do
            if [[ "$ipcidr" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/32$ ]]; then
                USED_IPS["${BASH_REMATCH[1]}"]=1
            fi
        done
    fi
done < "$ENTRY_CONF"

[[ -n "$ENTRY_PRIV" ]] || die "В awg0.conf нет PrivateKey"
[[ -n "$ENTRY_IP" && "$ENTRY_PREFIX" == "24" ]] || die "Ожидается IPv4 Address с маской /24 в awg0.conf (найдено: ${ENTRY_IP}/${ENTRY_PREFIX})"
[[ -n "${SHARED_KEYS[s1]:-}" && -n "${SHARED_KEYS[h1]:-}" && -n "${SHARED_KEYS[headerprotectionkey]:-}" ]] || \
    die "awg0.conf не похож на конфиг AmneziaWG 3.1, созданный deploy-chain.sh/deploy-entry-only.sh"

POSIX_PREFIX="${ENTRY_IP%.*}"
NEW_IP=""
for n in $(seq 2 254); do
    candidate="${POSIX_PREFIX}.${n}"
    [[ "$candidate" == "$ENTRY_IP" ]] && continue
    if [[ -z "${USED_IPS[$candidate]:-}" ]]; then
        NEW_IP="$candidate"
        break
    fi
done
[[ -n "$NEW_IP" ]] || die "Нет свободных адресов в ${POSIX_PREFIX}.0/24"

# Endpoint/port/MTU/DNS defaults
[[ -n "$ENTRY_ENDPOINT" ]] || ENTRY_ENDPOINT="$(host_from_target "$ENTRY_TARGET")"
[[ -n "$CLIENT_PORT" ]] || CLIENT_PORT="${ENTRY_PORT_FROM_CONF:-443}"
[[ -n "$TUNNEL_MTU" ]] || TUNNEL_MTU="${ENTRY_MTU_FROM_CONF:-1280}"
[[ -n "$DNS_SERVERS" ]] || DNS_SERVERS="1.1.1.1, 1.0.0.1"
[[ "$CLIENT_PORT" =~ ^[0-9]+$ ]] && (( CLIENT_PORT >= 1 && CLIENT_PORT <= 65535 )) || die "Invalid port: $CLIENT_PORT"
[[ "$TUNNEL_MTU" =~ ^[0-9]+$ ]] && (( TUNNEL_MTU >= 1200 && TUNNEL_MTU <= 1500 )) || die "Invalid MTU: $TUNNEL_MTU"

OUT_FILE="${OUT_DIR}/${CLIENT_NAME}.conf"
if [[ -e "$OUT_FILE" && $FORCE -eq 0 ]]; then
    die "Файл ${OUT_FILE} уже существует. Укажите другое --name или добавьте --force (старый peer на сервере при этом останется)."
fi

# ---------------------------------------------------------------------------
# Generate new keys and client-side AWG params
# ---------------------------------------------------------------------------
log "Генерирую ключи для клиента ${CLIENT_NAME}"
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

CLIENT_PRIV=""; CLIENT_PUB=""
gen_keypair CLIENT_PRIV CLIENT_PUB
PSK="$(rand_key)"
ENTRY_FACE_PUB="$(printf '%s' "$ENTRY_PRIV" | rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg pubkey" | tr -d '\r\n')"
[[ -n "$ENTRY_FACE_PUB" ]] || die "Не удалось вычислить public key entry"

CLIENT_EXTRA=()
add_extra_if_absent() {
    local key="$1" low="$2" line="$3"
    if [[ -z "${SHARED_KEYS[$low]:-}" ]]; then
        CLIENT_EXTRA+=("$line")
    fi
}
add_extra_if_absent Jc jc "Jc = $(rand_between 4 12)"
add_extra_if_absent Jmin jmin "Jmin = $(rand_between 8 24)"
add_extra_if_absent Jmax jmax "Jmax = $(rand_between 60 120)"
add_extra_if_absent RekeyAfterTime rekeyaftertime "RekeyAfterTime = $(rand_between 115 125)"
add_extra_if_absent RekeyTimeout rekeytimeout "RekeyTimeout = $(rand_between 4 6)"
add_extra_if_absent RejectAfterTime rejectaftertime "RejectAfterTime = $(rand_between 175 185)"
add_extra_if_absent KeepaliveTimeout keepalivetimeout "KeepaliveTimeout = $(rand_between 8 12)"
add_extra_if_absent MaxHandshakeAttempts maxhandshakeattempts "MaxHandshakeAttempts = $(rand_between 15 20)"
add_extra_if_absent I1 i1 "I1 = <b 0x000100002112a442><r 12>"
add_extra_if_absent I2 i2 "I2 = <r 2><b 0x0100000100000000000003777777076578616d706c6503636f6d0000010001>"

# ---------------------------------------------------------------------------
# Render client config and updated awg0.conf
# ---------------------------------------------------------------------------
cat > "$TMP_DIR/${CLIENT_NAME}.conf" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${NEW_IP}/32
DNS = ${DNS_SERVERS}
MTU = ${TUNNEL_MTU}
$(printf '%s\n' "${SHARED_LINES[@]}")
$(printf '%s\n' "${CLIENT_EXTRA[@]}")

[Peer]
PublicKey = ${ENTRY_FACE_PUB}
PresharedKey = ${PSK}
Endpoint = ${ENTRY_ENDPOINT}:${CLIENT_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF

cp "$ENTRY_CONF" "$TMP_DIR/entry-awg0-new.conf"
{
    printf '\n[Peer]\n'
    printf 'PublicKey = %s\n' "$CLIENT_PUB"
    printf 'PresharedKey = %s\n' "$PSK"
    printf 'AllowedIPs = %s/32\n' "$NEW_IP"
} >> "$TMP_DIR/entry-awg0-new.conf"

# ---------------------------------------------------------------------------
# Upload updated config and apply live
# ---------------------------------------------------------------------------
remote_tmp="/tmp/awg0.conf.$$"
scp_to "$TMP_DIR/entry-awg0-new.conf" "$ENTRY_TARGET" "$remote_tmp"

if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}install -d -m 700 -o root -g root /etc/amnezia/amneziawg && ${SUDO_ENTRY}cp -a '${ENTRY_CONF_REMOTE}' '${ENTRY_CONF_REMOTE}.bak' 2>/dev/null || true; ${SUDO_ENTRY}install -m 600 -o root -g root '${remote_tmp}' '${ENTRY_CONF_REMOTE}' && ${SUDO_ENTRY}rm -f '${remote_tmp}'"; then
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}rm -f '${remote_tmp}'" >/dev/null 2>&1 || true
    die "Не удалось обновить ${ENTRY_CONF_REMOTE} на $ENTRY_TARGET"
fi

log "Применяю конфиг без разрыва существующих клиентов (awg syncconf)"
if ! rsh "$ENTRY_TARGET" "${SUDO_ENTRY}bash -c 'awg syncconf awg0 <(awg-quick strip ${ENTRY_CONF_REMOTE})'"; then
    rsh "$ENTRY_TARGET" "${SUDO_ENTRY}cp -a '${ENTRY_CONF_REMOTE}.bak' '${ENTRY_CONF_REMOTE}'" >/dev/null 2>&1 || true
    die "awg syncconf завершился с ошибкой; предыдущий конфиг восстановлен"
fi

allowed="$(rsh "$ENTRY_TARGET" "${SUDO_ENTRY}awg show awg0 allowed-ips" || true)"
if ! grep -q "${NEW_IP}/32" <<< "$allowed"; then
    warn "Новый peer ${NEW_IP}/32 не найден в выводе 'awg show awg0 allowed-ips'"
fi

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR" 2>/dev/null || true
cp "$TMP_DIR/${CLIENT_NAME}.conf" "$OUT_FILE"
chmod 600 "$OUT_FILE"

log "Клиент ${CLIENT_NAME} добавлен."
printf '\n' >&2
printf '  IP в тоннеле:   %s\n' "$NEW_IP" >&2
printf '  Endpoint:       %s:%s\n' "$ENTRY_ENDPOINT" "$CLIENT_PORT" >&2
printf '  Конфиг:         %s\n' "$OUT_FILE" >&2
printf '  Сервер сохранён:%s (+ .bak)\n' "$ENTRY_CONF_REMOTE" >&2
if command -v qrencode >/dev/null 2>&1; then
    printf '  QR (PNG):       qrencode -o %q.png < %q\n' "$OUT_DIR/$CLIENT_NAME" "$OUT_FILE" >&2
    printf '  QR (терминал):  qrencode -t ansiutf8 < %q\n' "$OUT_FILE" >&2
else
    printf '  QR: установите qrencode и выполните: qrencode -o %s.png < %s\n' "$OUT_DIR/$CLIENT_NAME" "$OUT_FILE" >&2
fi
