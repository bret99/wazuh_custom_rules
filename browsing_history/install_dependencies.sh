#!/bin/bash
#
# install_dependencies.sh
#
# Installs the *minimal* runtime needed by systeminfocollect.py:
#   - python3 (>= 3.6)
#   - the python sqlite3 module
#   - the sqlite3 CLI (only for manual troubleshooting; not required)
#
# Supported: ALT Linux (apt-rpm!), RedOS/RED OS, Ubuntu, Debian, Mint,
#            Astra, CentOS, AlmaLinux, Rocky, Fedora, openSUSE, Arch.
#
# Non-interactive by design: safe to run unattended (cron/Ansible/PSexec-like
# orchestrator) with root privileges and no TTY.
#
# Tested live on: ubuntu:22.04/24.04, debian:12/13, alt:p10/p11,
#                 alrdockerhub/redos:7.3.1, linuxmintd/mint22, rockylinux:9,
#                 almalinux:9, fedora:41, opensuse/leap:15.6, archlinux, centos:7.
#
# Design notes / fixes vs the original repo script:
#   * ALT Linux uses apt-get + RPM, *not* yum/dnf -> handled explicitly.
#   * Debian/Ubuntu/Mint: python3 is NOT part of the base image; installed via
#     apt.  We never run `pip install sqlite3` (there is no such PyPI package).
#   * Honours PEP 668 (externally-managed-environment): we do not touch pip.
#   * No `yum update -y` on every host (slow and reboot-adjacent); only the
#     required packages are installed.
#   * CentOS 7 is EOL -> repos switched to vault.centos.org automatically.
#   * Never aborts on a single failed optional step (`set -e` removed) so that a
#     partially populated repo does not leave the host without python3.
#   * Verifies the sqlite3 import at the end and returns an explicit exit code.

# ---- force fully non-interactive package managers ------------------------- #
export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
export NEEDRESTART_MODE=a                 # Ubuntu 22.04+ needrestart
export UCF_FORCE_CONFFOLD=1               # keep old config files, don't prompt
export ZYPP_LOCK_TIMEOUT=120
export DNF_NODOC=1
export YUM_NODOC=1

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

# APT options that never prompt and keep existing config files.
APT_OPTS="-y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 \
-o Acquire::Retries=3 -o Acquire::ForceIPv4=true"

# Run a command with a hard wall-clock limit when `timeout` is available, so an
# unattended run can never hang forever on a dead/slow mirror.
run_to() {
    local secs="$1"; shift
    if have timeout; then timeout "$secs" "$@"; else "$@"; fi
}

# --------------------------------------------------------------------------- #
# ALT Linux family: apt-get (APT-RPM) + rpm.
#   python3, python3-modules-sqlite3, sqlite3
# --------------------------------------------------------------------------- #
install_alt() {
    info "Installing dependencies for ALT Linux (apt-get / RPM)..."
    run_to 600 apt-get update -q || true
    # shellcheck disable=SC2086
    run_to 900 apt-get install $APT_OPTS python3 python3-modules-sqlite3 sqlite3
}

install_deb() {
    info "Installing dependencies for Debian/Ubuntu/Mint (apt)..."
    run_to 600 apt-get update -q || true
    # python3 might already exist; make sure the sqlite module and CLI are there.
    # shellcheck disable=SC2086
    run_to 900 apt-get install $APT_OPTS --no-install-recommends python3 python3-minimal sqlite3
    # on some Debian builds the module is a separate package
    # shellcheck disable=SC2086
    run_to 300 apt-get install $APT_OPTS --no-install-recommends python3-sqlite3 libsqlite3-0 2>/dev/null || true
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
        if grep -qs "^mirrorlist=" /etc/yum.repos.d/CentOS-Base.repo 2>/dev/null; then
            warn "CentOS 7 is EOL - switching yum repos to vault.centos.org"
            sed -i \
                -e 's|^mirrorlist=|#mirrorlist=|' \
                -e 's|^#\?baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|' \
                -e 's|^#\?baseurl=https://mirror.centos.org|baseurl=https://vault.centos.org|' \
                /etc/yum.repos.d/CentOS-Base.repo 2>/dev/null || true
            $PM clean all >/dev/null 2>&1 || true
        fi
    fi

    # Do NOT run a full system update.  Install only what is needed.
    run_to 1200 $PM install -y python3 python3-libs sqlite sqlite-libs || \
        run_to 1200 $PM install -y python3 python3-libs sqlite
    # sqlite3 module ships with python3 on EL8+/Fedora
    run_to 300 $PM install -y python3-sqlite3 2>/dev/null || true
}

install_arch() {
    info "Installing dependencies for Arch (pacman)..."
    run_to 1200 pacman -Sy --noconfirm --needed python sqlite \
        || run_to 1200 pacman -Syu --noconfirm --needed python sqlite
}

install_suse() {
    info "Installing dependencies for openSUSE (zypper)..."
    run_to 600 zypper --non-interactive --no-gpg-checks refresh || true
    run_to 1200 zypper --non-interactive install python3 python3-base sqlite3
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
    if [ -r /etc/os-release ]; then . /etc/os-release; info "OS: ${PRETTY_NAME:-unknown}"; fi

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
