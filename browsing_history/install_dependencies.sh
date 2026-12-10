#!/bin/bash
#
# install_dependencies.sh (fixed)
#
# Installs the *minimal* runtime needed by systeminfocollect.py:
#   - python3 (>= 3.6)
#   - the python sqlite3 module
#   - the sqlite3 CLI (only for manual troubleshooting; not required)
#
# Supported: ALT Linux (apt-rpm!), RedOS/RED OS, Ubuntu, Debian, Mint,
#            CentOS, AlmaLinux, Rocky, Fedora, openSUSE, Arch.
#
# Design notes / fixes vs the original:
#   * ALT Linux uses apt-get + RPM, *not* yum/dnf -> handled explicitly.
#   * Debian/Ubuntu/Mint: python3 is NOT part of the base image; installed via
#     apt.  We never run `pip install sqlite3` (there is no such PyPI package).
#   * Honours PEP 668 (externally-managed-environment): we do not touch pip.
#   * No `yum update -y` on every host (slow and can reboot-adjacent); only the
#     required packages are installed.
#   * Never aborts on a single failed optional step (`set -e` removed) so that a
#     partially populated repo does not leave the host without python3.
#   * Verifies the sqlite3 import at the end and prints an explicit result.

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }

have() { command -v "$1" >/dev/null 2>&1; }

detect_distro() {
    if   [ -f /etc/altlinux-release ]; then echo alt
    elif [ -f /etc/redos-release ] || [ -f /etc/redos/redos-release ] || grep -qi 'red os' /etc/os-release 2>/dev/null; then echo redos
    elif grep -qi '^ID=astra' /etc/os-release 2>/dev/null || [ -f /etc/astra_version ]; then echo astra
    elif [ -f /etc/almalinux-release ]; then echo almalinux
    elif [ -f /etc/rocky-release ]; then echo rocky
    elif [ -f /etc/centos-release ]; then echo centos
    elif [ -f /etc/fedora-release ]; then echo fedora
    elif [ -f /etc/arch-release ]; then echo arch
    elif grep -qi 'opensuse\|suse' /etc/os-release 2>/dev/null; then echo suse
    elif [ -f /etc/debian_version ]; then
        if grep -qi 'ubuntu' /etc/os-release 2>/dev/null; then echo ubuntu
        elif grep -qi 'linuxmint' /etc/os-release 2>/dev/null; then echo mint
        else echo debian; fi
    else echo unknown
    fi
}

# --------------------------------------------------------------------------- #
# ALT Linux family: apt-get (APT-RPM) + rpm.  Packages:
#   python3, python3-modules-sqlite3, sqlite3
# --------------------------------------------------------------------------- #
install_alt() {
    info "Installing dependencies for ALT Linux (apt-get / RPM)..."
    apt-get update -q || true
    # 'apt-get install' on ALT; -y works on modern ALT apt
    apt-get install -y python3 python3-modules-sqlite3 sqlite3 \
        || apt-get install python3 python3-modules-sqlite3 sqlite3
}

install_deb() {
    info "Installing dependencies for Debian/Ubuntu/Mint (apt)..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q || true
    apt-get install -y --no-install-recommends python3 python3-minimal sqlite3
    # sqlite3 python module can be a separate package on some Debian versions
    apt-get install -y --no-install-recommends python3-sqlite3 libsqlite3-0 2>/dev/null || true
}

install_rpm_dnf() {
    info "Installing dependencies for RPM family (dnf/yum)..."
    local PM=""
    if have dnf; then PM=dnf; elif have yum; then PM=yum; fi
    if [ -z "$PM" ]; then
        error "Neither dnf nor yum found"
        return 1
    fi

    # CentOS 7 (and other EOL EL7 mirrors) moved to vault.centos.org.  Without
    # this the repo has no valid baseurl and python3 cannot be installed.
    if [ -f /etc/centos-release ] && grep -q "release 7" /etc/centos-release 2>/dev/null; then
        # Detect an *active* CentOS mirrorlist that is no longer reachable
        # (CentOS-Vault.repo always mentions vault.centos.org, so check for the
        # uncommented mirrorlist lines in CentOS-Base.repo instead).
        if grep -qs "^mirrorlist=" /etc/yum.repos.d/CentOS-Base.repo 2>/dev/null; then
            warn "CentOS 7 is EOL — switching yum repos to vault.centos.org"
            sed -i \
                -e 's|^mirrorlist=|#mirrorlist=|' \
                -e 's|^#\?baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
                -e 's|^#\?baseurl=https://mirror.centos.org|baseurl=https://vault.centos.org|' \
                /etc/yum.repos.d/CentOS-Base.repo 2>/dev/null || true
            $PM clean all >/dev/null 2>&1 || true
        fi
    fi

    # Do NOT run a full system update.  Install only what is needed.
    $PM install -y python3 python3-libs sqlite sqlite-libs || \
        $PM install -y python3 python3-libs sqlite
    # sqlite3 module ships with python3 on EL8+/Fedora
    $PM install -y python3-sqlite3 2>/dev/null || true
}

install_arch() {
    info "Installing dependencies for Arch (pacman)..."
    pacman -Sy --noconfirm --needed python sqlite \
        || pacman -Syu --noconfirm --needed python sqlite
}

install_suse() {
    info "Installing dependencies for openSUSE (zypper)..."
    zypper --non-interactive refresh || true
    zypper --non-interactive install python3 python3-base sqlite3
}

# --------------------------------------------------------------------------- #
# Optional fallback: compile a private python if the distro has none.
# Deliberately NOT downloading Python by default (slow, needs gcc, risky in
# an air-gapped/regulated environment).  Only used when nothing else worked
# AND the operator opts in with SIC_ALLOW_PYTHON_BUILD=1.
# --------------------------------------------------------------------------- #
python_fallback() {
    if [ "${SIC_ALLOW_PYTHON_BUILD:-0}" != "1" ]; then
        error "python3 is still missing and SIC_ALLOW_PYTHON_BUILD!=1; not building Python from source."
        return 1
    fi
    warn "Building a private Python 3.11 under /opt/python3 (opt-in)..."
    local ver="3.11.9"
    local dir="/opt/python3"
    mkdir -p /tmp/sic-build && cd /tmp/sic-build || return 1
    if have curl; then
        curl -fsSLO "https://www.python.org/ftp/python/${ver}/Python-${ver}.tgz"
    elif have wget; then
        wget -q "https://www.python.org/ftp/python/${ver}/Python-${ver}.tgz"
    else
        error "neither curl nor wget available"; return 1
    fi
    tar xzf "Python-${ver}.tgz" || return 1
    cd "Python-${ver}" || return 1
    ./configure --prefix="$dir" --enable-optimizations --with-ensurepip=install >/dev/null || return 1
    make -j"$(nproc)" >/dev/null 2>&1 && make altinstall >/dev/null 2>&1 || return 1
    ln -sf "$dir/bin/python3.11" /usr/local/bin/python3
    ln -sf "$dir/bin/pip3.11"    /usr/local/bin/pip3
    info "Private Python installed at $dir"
}

verify() {
    info "Verifying installation..."
    local rc=0
    if have python3; then
        info "python3: $(command -v python3) $(python3 --version 2>&1)"
    else
        error "python3: NOT FOUND"; rc=1
    fi
    if have python3 && python3 - <<'PY' 2>/dev/null
import sqlite3, json, glob, hashlib, logging
from datetime import datetime
print("python modules OK")
PY
    then
        info "python modules (sqlite3,json,glob,hashlib,logging,datetime): OK"
    else
        error "python sqlite3 module is missing"; rc=1
    fi
    if have sqlite3; then
        info "sqlite3 CLI: $(sqlite3 --version | cut -d' ' -f1)"
    else
        warn "sqlite3 CLI not found (optional, collector uses the python module)"
    fi
    return $rc
}

main() {
    if [ "$(id -u)" -ne 0 ]; then
        error "Please run as root"; exit 1
    fi

    local distro; distro="$(detect_distro)"
    info "Detected distribution: $distro"
    [ -r /etc/os-release ] && . /etc/os-release && info "OS: ${PRETTY_NAME:-unknown}"

    case "$distro" in
        alt)                 install_alt ;;
        debian|ubuntu|mint|astra) install_deb ;;
        redos|centos|almalinux|rocky|fedora) install_rpm_dnf ;;
        arch)                install_arch ;;
        suse)                install_suse ;;
        *)
            warn "Unknown distribution, trying available package managers..."
            if   have apt-get; then install_deb
            elif have dnf;     then install_rpm_dnf
            elif have yum;     then install_rpm_dnf
            elif have pacman;  then install_arch
            elif have zypper;  then install_suse
            else error "No supported package manager found"; exit 1
            fi
            ;;
    esac

    if ! have python3; then
        warn "python3 still missing after package installation."
        python_fallback || true
    fi

    if verify; then
        info "Dependency installation completed successfully."
        exit 0
    else
        error "Dependency installation completed with errors."
        exit 1
    fi
}

main "$@"
