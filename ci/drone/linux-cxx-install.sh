#!/bin/bash
#
# Copyright 2020-2022 Sam Darwin
# Copyright 2021-2024 Alexander Grund
# Distributed under the Boost Software License, Version 1.0.
# (See accompanying file LICENSE_1_0.txt or copy at
#      http://www.boost.org/LICENSE_1_0.txt)

set -e

if curl --retry-all-errors 2>&1 | grep -iq unknown; then
    # --retry-all-errors not available
    curl_extra_options=""
else
    curl_extra_options="--retry-all-errors"
fi

function add_repository {
    name="$1"
    echo -e "\tAdding repository $name"
    for _i in {1..3}; do
        if sudo -E apt-add-repository -y "$name"; then
            return 0;
        fi
        sleep 10
    done
    return 1 # Failed
}

function add_repository_toolchain {
    name="$1"
    echo -e "\tAdding repository $name"
    # an alternative method, if apt-add-repository seems to be unresponsive
    VERSION_CODENAME=$(grep -ioP '^VERSION_CODENAME=\K.+' /etc/os-release || true)
    if [[ -z $VERSION_CODENAME ]]; then
        if grep -i trusty /etc/os-release; then
            VERSION_CODENAME=trusty
        elif grep -i precise /etc/os-release; then
            VERSION_CODENAME=precise
        fi
    fi
    echo "VERSION_CODENAME is ${VERSION_CODENAME}"
    {
        echo "deb http://ppa.launchpad.net/ubuntu-toolchain-r/test/ubuntu ${VERSION_CODENAME} main" 
        echo "# deb-src http://ppa.launchpad.net/ubuntu-toolchain-r/test/ubuntu ${VERSION_CODENAME} main"
    } > "/etc/apt/sources.list.d/ubuntu-toolchain-r-ubuntu-test-${VERSION_CODENAME}.list"
    key_server="keyserver.boost.org"
    echo "Downloading toolchain gpg key via ${key_server}"
    curl ${curl_extra_options} --connect-timeout 15 -sSL --retry "${NET_RETRY_COUNT:-5}" "https://${key_server}/pks/lookup?op=get&search=0x2C277A0A352154E5" | sudo gpg --dearmor -o /etc/apt/trusted.gpg.d/toolchain-r.gpg
}

echo ">>>>> APT: REPOSITORIES..."

if [ "$UBUNTU_TOOLCHAIN_DISABLE" != "true" ]; then
    # add_repository "ppa:ubuntu-toolchain-r/test"
    add_repository_toolchain "ppa:ubuntu-toolchain-r/test"
else
    echo "UBUNTU_TOOLCHAIN_DISABLE is 'true'. Not installing ppa:ubuntu-toolchain-r/test"
fi

if [ -n "${LLVM_OS}" ]; then
    echo ">>>>> APT: INSTALL LLVM repo"
    curl ${curl_extra_options} --connect-timeout 15 -sSL --retry 5 https://apt.llvm.org/llvm-snapshot.gpg.key | sudo gpg --dearmor -o /etc/apt/trusted.gpg.d/llvm-snapshot.gpg
    if [ -n "${LLVM_VER}" ]; then
        llvm_toolchain="llvm-toolchain-${LLVM_OS}-${LLVM_VER}"
    else
        # Snapshot (i.e. trunk) build
        llvm_toolchain="llvm-toolchain-${LLVM_OS}"
    fi
    add_repository "deb https://apt.llvm.org/${LLVM_OS}/ ${llvm_toolchain} main"
fi

if [ -n "${SOURCES}" ]; then
    echo ">>>>> APT: INSTALL PPAs from \$SOURCES..."
    for SOURCE in $SOURCES; do
        add_repository "ppa:$SOURCE"
    done
fi

# Determine the version of a versioned clang compiler installed from APT, e.g. "20" for clang-20.
# B2 (since mid-2026) uses an `llvm-ar` found next to the compiler or in PATH as the archiver for clang.
# The `clang-N` package does not contain it, only `llvm-N` does,
# so without it B2 may pick up an unrelated (e.g. older or wrong-architecture) llvm-ar from PATH.
# Set LLVM_TOOLS_DISABLE=true to opt out.
llvm_tools_ver=""
if [[ "${LLVM_TOOLS_DISABLE:-}" != "true" ]]; then
    for candidate in "${B2_TOOLSET:-}" "${B2_COMPILER:-}" "${CXX:-}"; do
        if [[ "$candidate" =~ ^clang(\+\+)?-([0-9]+(\.[0-9]+)?)$ ]]; then
            llvm_tools_ver="${BASH_REMATCH[2]}"
            break
        fi
    done
    # Only when the matching clang is installed by this script: llvm-N then comes from the same repository
    if [[ -n "$llvm_tools_ver" ]] && [[ " ${PACKAGES} " == *" clang-${llvm_tools_ver} "* ]]; then
        if [[ " ${PACKAGES} " != *" llvm-${llvm_tools_ver} "* ]]; then
            echo "Adding llvm-${llvm_tools_ver} to the packages for the matching llvm-ar"
            PACKAGES="${PACKAGES} llvm-${llvm_tools_ver}"
        fi
    else
        llvm_tools_ver=""
    fi
fi

echo ">>>>> APT: UPDATE..."
sudo -E apt-get -o Acquire::Retries="${NET_RETRY_COUNT:-3}" update

echo ">>>>> APT: INSTALL ${PACKAGES}..."
# shellcheck disable=SC2086
sudo -E DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries="${NET_RETRY_COUNT:-3}" -y -q --no-install-suggests --no-install-recommends install ${PACKAGES}

if [[ -n "$llvm_tools_ver" ]]; then
    llvm_bin="/usr/lib/llvm-${llvm_tools_ver}/bin"
    # Make the unversioned tools of the matching LLVM available in /usr/local/bin which is first in PATH (see functions.star)
    # This shadows any other LLVM installation in PATH, e.g. /usr/local/clang+llvm-*/bin on the Drone images.
    # This is a separate process so modifying PATH here would not have any effect on the build script.
    for tool in llvm-ar llvm-ranlib; do
        if [[ -x "$llvm_bin/$tool" ]]; then
            echo "Linking /usr/local/bin/$tool -> $llvm_bin/$tool"
            sudo mkdir -p /usr/local/bin
            sudo ln -sf "$llvm_bin/$tool" "/usr/local/bin/$tool"
        else
            echo "Warning: $llvm_bin/$tool not found" >&2
        fi
    done
fi
