#!/bin/bash
# Builds the two private OpenConnect slices from verified upstream sources.
set -euo pipefail

if [[ $# != 1 ]]; then
    echo "Usage: $0 <output directory>" >&2
    exit 2
fi

mkdir -p "$1"
output="$(cd "$1" && pwd)"
script="$(cd "$(dirname "$0")" && pwd)/build-openconnect.sh"
cd "$(dirname "${script}")/.."

openconnect_version=9.21
openssl_version=3.6.5
vpnc_commit=ce9e961bd0f6b867e1c7c35f78f6fb973f6ff101
cache="${PWD}/.build/openconnect-sources"
mkdir -p "${cache}"
openconnect_archive="${cache}/openconnect-${openconnect_version}.tar.gz"
openssl_archive="${cache}/openssl-${openssl_version}.tar.gz"
vpnc_script="${cache}/vpnc-script"
vpnc_license="${cache}/vpnc-COPYING"

fetch_verified() {
    local destination="$1" digest="$2"
    shift 2
    if [[ -f "${destination}" ]] && printf '%s  %s\n' "${digest}" "${destination}" | shasum -a 256 -c --status; then
        return
    fi

    local candidate
    candidate="$(mktemp "${destination}.XXXXXX")"
    for url in "$@"; do
        if curl --fail --silent --show-error --location --connect-timeout 20 --max-time 240 \
            --retry 2 "${url}" -o "${candidate}" &&
            printf '%s  %s\n' "${digest}" "${candidate}" | shasum -a 256 -c --status; then
            mv -f "${candidate}" "${destination}"
            return
        fi
    done
    rm -f "${candidate}"
    echo "Could not download or verify ${destination##*/}" >&2
    return 1
}

fetch_verified "${openconnect_archive}" 5b32369467db6e5f317aa1ed12cfcbb81ed00bdbc765450b6bfcbdc300944a58 \
    "https://deb.debian.org/debian/pool/main/o/openconnect/openconnect_${openconnect_version}.orig.tar.gz" \
    "https://www.infradead.org/openconnect/download/openconnect-${openconnect_version}.tar.gz"
fetch_verified "${openssl_archive}" a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98 \
    "https://github.com/openssl/openssl/releases/download/openssl-${openssl_version}/openssl-${openssl_version}.tar.gz" \
    "https://deb.debian.org/debian/pool/main/o/openssl/openssl_${openssl_version}.orig.tar.gz"
fetch_verified "${vpnc_script}" f0c4d936a382f07711263242699b5e2d85d1ace37136bb78785d352997c17742 \
    "https://gitlab.com/openconnect/vpnc-scripts/-/raw/${vpnc_commit}/vpnc-script"
fetch_verified "${vpnc_license}" 8177f97513213526df2cf6184d8ff986c675afb514d4e68a404010521b880643 \
    "https://gitlab.com/openconnect/vpnc-scripts/-/raw/${vpnc_commit}/COPYING"

scratch="$(mktemp -d -t autoconnect-engine)"
trap 'rm -rf "${scratch}"' EXIT
openconnect_source="${scratch}/openconnect-${openconnect_version}"
openssl_source="${scratch}/openssl-${openssl_version}"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
clang="$(xcrun --sdk macosx --find clang)"
jobs=$(( ( $(sysctl -n hw.logicalcpu) + 1 ) / 2 ))

build_slice() (
    set -euo pipefail
    local architecture="$1" openssl_target="$2" host="$3"
    local ssl_build="${scratch}/ssl-${architecture}"
    local vpn_build="${scratch}/vpn-${architecture}"
    mkdir -p "${ssl_build}" "${vpn_build}"
    unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS LIBS CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
    export SDKROOT="${sdk}" MACOSX_DEPLOYMENT_TARGET=14.0 CC="${clang}"

    cd "${ssl_build}"
    /usr/bin/perl "${openssl_source}/Configure" "${openssl_target}" \
        no-shared no-dso no-engine no-module no-tests --openssldir=/etc/ssl
    /usr/bin/make -s -j"${jobs}" build_libs

    cd "${vpn_build}"
    export CFLAGS="-arch ${architecture} -O2 -Werror=unguarded-availability-new"
    export LDFLAGS="-arch ${architecture}"
    export OPENSSL_CFLAGS="-I${ssl_build}/include -I${openssl_source}/include"
    # GNU libtool would otherwise place the complete OpenSSL archives inside the
    # OpenConnect archive. Pass them to the final Mach-O linker instead.
    export OPENSSL_LIBS="-Wl,${ssl_build}/libssl.a -Wl,${ssl_build}/libcrypto.a -lz -pthread"
    export PKG_CONFIG="${scratch}/no-optional-pkgconfig"
    export LIBXML2_CFLAGS="-I${sdk}/usr/include/libxml2" LIBXML2_LIBS="-lxml2"
    export ZLIB_CFLAGS=" " ZLIB_LIBS="-lz"
    "${openconnect_source}/configure" --build="$(/bin/sh "${openconnect_source}/config.guess")" --host="${host}" \
        --with-openssl --without-gnutls --with-vpnc-script=/usr/bin/false \
        --without-external-browser --without-lz4 --without-libproxy --without-stoken \
        --without-libpcsclite --without-libpskc --without-gssapi --without-java \
        --disable-shared --enable-static --disable-nls --disable-docs ac_cv_func_strchrnul=no
    /usr/bin/make -s -j"${jobs}" openconnect
)

# Source libraries dominate build time. Reuse compiled, universally linked inputs across app
# rebuilds, and rebuild them when the source versions, toolchain or these instructions change.
fingerprint="$(
    {
        shasum -a 256 "${script}" "${openconnect_archive}" "${openssl_archive}"
        xcodebuild -version
    } | shasum -a 256 | cut -d ' ' -f 1
)"
engine_cache="${cache}/engine-${fingerprint}"
if [[ ! -x "${engine_cache}" ]]; then
    tar -xzf "${openconnect_archive}" -C "${scratch}"
    tar -xzf "${openssl_archive}" -C "${scratch}"
    # Configure expects a pkg-config executable. The required link flags above come
    # directly from the macOS SDK, so every optional third-party library is absent.
    cat > "${scratch}/no-optional-pkgconfig" <<'PROBE'
#!/bin/sh
test "$1" = "--atleast-pkgconfig-version"
PROBE
    chmod +x "${scratch}/no-optional-pkgconfig"
    build_slice arm64 darwin64-arm64-cc aarch64-apple-darwin > "${scratch}/arm64.log" 2>&1 &
    arm_pid=$!
    build_slice x86_64 darwin64-x86_64-cc x86_64-apple-darwin > "${scratch}/x86_64.log" 2>&1 &
    intel_pid=$!
    failed=0
    if ! wait "${arm_pid}"; then
        tail -n 65 "${scratch}/arm64.log" >&2
        failed=1
    fi
    if ! wait "${intel_pid}"; then
        tail -n 65 "${scratch}/x86_64.log" >&2
        failed=1
    fi
    if [[ "${failed}" != 0 ]]; then
        exit 1
    fi
    xcrun lipo -create "${scratch}/vpn-arm64/openconnect" "${scratch}/vpn-x86_64/openconnect" \
        -output "${scratch}/AutoConnectOpenConnect"
    mv -f "${scratch}/AutoConnectOpenConnect" "${engine_cache}"
fi

engine_archs="$(xcrun lipo -archs "${engine_cache}")"
for architecture in arm64 x86_64; do
    if [[ " ${engine_archs} " != *" ${architecture} "* ]]; then
        echo "OpenConnect is missing ${architecture} (has: ${engine_archs})." >&2
        exit 1
    fi
done
if ! xcrun otool -arch all -L "${engine_cache}" |
    awk '/compatibility version/ && $1 !~ /^\/(usr\/lib|System\/Library)\// { print; invalid=1 } END { exit invalid }'; then
    echo "OpenConnect unexpectedly links to a non-system library." >&2
    exit 1
fi

install -m 755 "${engine_cache}" "${output}/AutoConnectOpenConnect"
install -m 755 "${vpnc_script}" "${output}/vpnc-script"
mkdir -p "${output}/OpenConnectLicenses"
tar -xOf "${openconnect_archive}" "openconnect-${openconnect_version}/COPYING.LGPL" \
    > "${output}/OpenConnectLicenses/OpenConnect-LGPL.txt"
tar -xOf "${openssl_archive}" "openssl-${openssl_version}/LICENSE.txt" \
    > "${output}/OpenConnectLicenses/OpenSSL-Apache-2.0.txt"
cp "${vpnc_license}" "${output}/OpenConnectLicenses/vpnc-scripts-GPL-2.0.txt"
