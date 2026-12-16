#!/usr/bin/env bash
# Install AmneziaWG 3.1 stack (kernel module via DKMS + tools, or userspace amneziawg-go).
# Tested on Ubuntu/Debian (also has basic dnf support).
set -euo pipefail

AWG_TOOLS_TAG="${AWG_TOOLS_TAG:-v3.1.20260812}"
AWG_KMOD_TAG="${AWG_KMOD_TAG:-v3.1.20261113-02}"
AWG_GO_TAG="${AWG_GO_TAG:-v3.1.20261116}"
GO_MIN_MINOR=25

MODE="auto" # auto | kernel | userspace
FORCE=0

log()  { printf '\033[1;34m[amneziawg]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[amneziawg]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[amneziawg]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 [--kernel | --userspace] [--force] [--help]

  --kernel     Install kernel module (DKMS) + tools; fail if it cannot be built
  --userspace  Install amneziawg-go + tools (no kernel headers needed)
  --force      Reinstall even if a matching version is already present
  (default)    Try kernel module, fall back to userspace amneziawg-go

Pinned versions:
  tools:        ${AWG_TOOLS_TAG}
  kernel module:${AWG_KMOD_TAG}
  amneziawg-go: ${AWG_GO_TAG}
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kernel)    MODE="kernel"; shift ;;
        --userspace) MODE="userspace"; shift ;;
        --force)     FORCE=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "Unknown argument: $1" ;;
    esac
done

[[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run as root (sudo)."

TOOLS_VERSION="${AWG_TOOLS_TAG#v}"
KMOD_VERSION="${AWG_KMOD_TAG#v}"
GO_VERSION="${AWG_GO_TAG#v}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# ---------------------------------------------------------------------------
# Already installed?
# ---------------------------------------------------------------------------
if [[ $FORCE -eq 0 ]] && command -v awg >/dev/null 2>&1 && \
   awg --version 2>/dev/null | grep -q "v${TOOLS_VERSION}"; then
    if [[ $MODE == "userspace" && -x /usr/bin/amneziawg-go ]]; then
        log "AmneziaWG tools ${TOOLS_VERSION} + userspace amneziawg-go already installed"
        exit 0
    fi
    if [[ $MODE != "userspace" ]] && modinfo amneziawg >/dev/null 2>&1; then
        log "AmneziaWG tools ${TOOLS_VERSION} + kernel module already installed"
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------
install_deps() {
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        log "Installing base packages (apt)"
        apt-get update -qq
        apt-get install -y -qq --no-install-recommends \
            ca-certificates curl build-essential dkms kmod iproute2 iptables tar gzip
        if [[ $MODE != "userspace" ]]; then
            if apt-get install -y -qq --no-install-recommends "linux-headers-$(uname -r)"; then
                return 0
            fi
            warn "Kernel headers for $(uname -r) are not available"
            if [[ $MODE == "kernel" ]]; then
                die "Install linux-headers-$(uname -r) or use --userspace"
            fi
        fi
    elif command -v dnf >/dev/null 2>&1; then
        log "Installing base packages (dnf)"
        dnf install -y -q gcc make curl ca-certificates dkms kmod iproute iptables tar gzip
        if [[ $MODE != "userspace" ]]; then
            if dnf install -y -q "kernel-devel-$(uname -r)" kernel-headers; then
                return 0
            fi
            warn "Kernel headers for $(uname -r) are not available"
            if [[ $MODE == "kernel" ]]; then
                die "Install kernel-devel-$(uname -r) or use --userspace"
            fi
        fi
    else
        die "Unsupported distro: need apt-get or dnf"
    fi
}
install_deps

download_and_extract() {
    local repo="$1" tag="$2" dirname="$3"
    local url="https://github.com/amnezia-vpn/${repo}/archive/refs/tags/${tag}.tar.gz"
    log "Downloading ${repo} ${tag}"
    if ! curl -fsSL --retry 3 --connect-timeout 15 "$url" | tar -xz -C "$TMP_DIR"; then
        warn "Failed to download/extract ${repo} ${tag}"
        return 1
    fi
    if [[ ! -d "$TMP_DIR/$dirname" ]]; then
        warn "Unexpected archive layout for ${repo} ${tag}"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Tools (awg, awg-quick)
# ---------------------------------------------------------------------------
log "Building amneziawg-tools ${AWG_TOOLS_TAG}"
download_and_extract "amneziawg-tools" "$AWG_TOOLS_TAG" "amneziawg-tools-${TOOLS_VERSION}"

SYSTEMDUNITDIR=""
if command -v pkg-config >/dev/null 2>&1; then
    SYSTEMDUNITDIR="$(pkg-config --variable=systemdsystemunitdir systemd 2>/dev/null || true)"
fi
[[ -n "$SYSTEMDUNITDIR" ]] || SYSTEMDUNITDIR="/usr/lib/systemd/system"

make -C "$TMP_DIR/amneziawg-tools-${TOOLS_VERSION}/src" -j"$(nproc)" >/dev/null
make -C "$TMP_DIR/amneziawg-tools-${TOOLS_VERSION}/src" install \
    WITH_WGQUICK=yes WITH_BASHCOMPLETION=yes WITH_SYSTEMDUNITS=yes \
    SYSTEMDUNITDIR="$SYSTEMDUNITDIR" >/dev/null

[[ -x /usr/bin/awg ]] || die "awg was not installed"
[[ -x /usr/bin/awg-quick ]] || die "awg-quick was not installed"

# ---------------------------------------------------------------------------
# Kernel module (DKMS)
# ---------------------------------------------------------------------------
install_kernel_module() {
    local kmod_log="$TMP_DIR/kmod-build.log"
    log "Building AmneziaWG kernel module ${AWG_KMOD_TAG} (DKMS)"
    download_and_extract "amneziawg-linux-kernel-module" "$AWG_KMOD_TAG" "amneziawg-linux-kernel-module-${KMOD_VERSION}" || return 1

    dkms remove -m amneziawg -v 1.0.0 --all >/dev/null 2>&1 || true
    rm -rf /usr/src/amneziawg-1.0.0

    if ! {
        make -C "$TMP_DIR/amneziawg-linux-kernel-module-${KMOD_VERSION}/src" dkms-install &&
        dkms add -m amneziawg -v 1.0.0 &&
        dkms build -m amneziawg -v 1.0.0 &&
        dkms install -m amneziawg -v 1.0.0 --force &&
        depmod -a &&
        modprobe amneziawg
    } >"$kmod_log" 2>&1; then
        warn "Kernel module build failed; last lines of log:"
        tail -n 30 "$kmod_log" >&2 || true
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Userspace fallback (amneziawg-go)
# ---------------------------------------------------------------------------
go_is_new_enough() {
    command -v go >/dev/null 2>&1 || return 1
    local raw major minor
    raw="$(go env GOVERSION 2>/dev/null || true)"
    raw="${raw#go}"
    [[ -n "$raw" ]] || return 1
    major="${raw%%.*}"
    minor="${raw#*.}"; minor="${minor%%.*}"
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 1 || (major == 1 && minor >= GO_MIN_MINOR) ))
}

install_go_toolchain() {
    if go_is_new_enough; then
        return 0
    fi
    local arch go_version
    case "$(uname -m)" in
        x86_64|amd64)   arch="amd64" ;;
        aarch64|arm64)  arch="arm64" ;;
        armv7l|armv7)   arch="armv6l" ;;
        *)              die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
    log "Downloading Go toolchain (>= 1.${GO_MIN_MINOR})"
    go_version="$(curl -fsSL --retry 3 'https://go.dev/VERSION?m=text' | sed -n '1p')"
    [[ -n "$go_version" ]] || die "Failed to resolve latest Go version"
    curl -fsSL --retry 3 "https://go.dev/dl/${go_version}.linux-${arch}.tar.gz" | tar -xz -C "$TMP_DIR"
    export PATH="$TMP_DIR/go/bin:$PATH"
    go version >/dev/null || die "Go toolchain setup failed"
}

install_userspace() {
    install_go_toolchain
    log "Building amneziawg-go ${AWG_GO_TAG}"
    download_and_extract "amneziawg-go" "$AWG_GO_TAG" "amneziawg-go-${GO_VERSION}"
    (
        cd "$TMP_DIR/amneziawg-go-${GO_VERSION}"
        CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o amneziawg-go .
        install -m 0755 amneziawg-go /usr/bin/amneziawg-go
    )
    [[ -x /usr/bin/amneziawg-go ]] || die "amneziawg-go was not installed"
}

INSTALLED_MODE=""
if [[ $MODE == "kernel" ]]; then
    install_kernel_module || die "Kernel module build failed"
    INSTALLED_MODE="kernel"
elif [[ $MODE == "userspace" ]]; then
    install_userspace
    INSTALLED_MODE="userspace"
    warn "Userspace amneziawg-go installed. Kernel module is not used."
else
    if install_kernel_module; then
        INSTALLED_MODE="kernel"
    else
        warn "Kernel module build failed, falling back to userspace amneziawg-go"
        dkms remove -m amneziawg -v 1.0.0 --all >/dev/null 2>&1 || true
        install_userspace
        INSTALLED_MODE="userspace"
    fi
fi

if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload || true
fi

# ---------------------------------------------------------------------------
# Verify
# ---------------------------------------------------------------------------
log "Installed AmneziaWG (${INSTALLED_MODE}):"
awg --version
if [[ "$INSTALLED_MODE" == "kernel" ]]; then
    if command -v modinfo >/dev/null 2>&1; then
        modinfo amneziawg 2>/dev/null | grep -E '^(filename|version):' || true
    fi
else
    /usr/bin/amneziawg-go --version || true
fi
log "Done."
