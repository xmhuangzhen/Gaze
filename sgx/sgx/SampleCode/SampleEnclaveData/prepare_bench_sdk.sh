#!/usr/bin/env bash
# Rebuild the modified SDK pieces used by the reviewer microbenchmark.
# ENABLE_UNSAFE=1 compiles the explicitly labelled no-hash diagnostic path.
set -euo pipefail

SGX_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SGX_SDK="${SGX_SDK:-$SGX_ROOT/sgxsdk}"
JOBS="${JOBS:-$(nproc)}"
ENABLE_UNSAFE="${ENABLE_UNSAFE:-0}"
SDK_DEBUG="${SDK_DEBUG:-0}"
MAKE_DEBUG=()
[[ "$SDK_DEBUG" == 1 ]] && MAKE_DEBUG=(DEBUG=1)

[[ -f "$SGX_SDK/environment" ]] || {
    echo "error: SGX_SDK=$SGX_SDK has no environment file" >&2
    exit 1
}
# shellcheck disable=SC1090
set +u
source "$SGX_SDK/environment"
set -u

cp "$SGX_ROOT/common/inc/sgx_sections.h" "$SGX_SDK/include/sgx_sections.h"

make -C "$SGX_ROOT/sdk/sign_tool/SignTool" clean
make -C "$SGX_ROOT/sdk/sign_tool/SignTool" "${MAKE_DEBUG[@]}" -j"$JOBS"
cp "$SGX_ROOT/build/linux/sgx_sign" "$SGX_SDK/bin/x64/sgx_sign"

make -C "$SGX_ROOT/sdk/section" clean
make -C "$SGX_ROOT/sdk/section" "${MAKE_DEBUG[@]}" BENCH_UNSAFE="$ENABLE_UNSAFE" -j"$JOBS"
cp "$SGX_ROOT/build/linux/libsgx_sections.a" "$SGX_SDK/lib64/libsgx_sections.a"

make -C "$SGX_ROOT/sdk/trts" clean
make -C "$SGX_ROOT/sdk/trts" "${MAKE_DEBUG[@]}" BENCH_UNSAFE="$ENABLE_UNSAFE" -j"$JOBS"
cp "$SGX_ROOT/build/linux/libsgx_trts.a" "$SGX_SDK/lib64/libsgx_trts.a"

make -C "$SGX_ROOT/psw/urts/linux" clean
make -C "$SGX_ROOT/psw/urts/linux" "${MAKE_DEBUG[@]}" -j"$JOBS"
cp "$SGX_ROOT/psw/urts/linux/libsgx_urts.so" "$SGX_SDK/sdk_libs/libsgx_urts.so.2"
cp "$SGX_ROOT/build/linux/libsgx_enclave_common.a" \
   "$SGX_SDK/sdk_libs/libsgx_enclave_common.a"
cp "$SGX_ROOT/psw/enclave_common/libsgx_enclave_common.so" \
   "$SGX_SDK/sdk_libs/libsgx_enclave_common.so.1"

echo "Prepared benchmark SDK at $SGX_SDK (unsafe diagnostic=$ENABLE_UNSAFE)"
