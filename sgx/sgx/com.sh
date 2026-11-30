#!/usr/bin/env bash
set -euo pipefail

# Bash runbook converted from experiment notes.
# Usage: bash compile.sh <target>

ROOT="${ROOT:-/data1/work}"
SGX_REPO="${SGX_REPO:-$ROOT/}"
SGX_SDK="${SGX_SDK:-$ROOT/release/sgxsdk}"
SAMPLE_DIR="${SAMPLE_DIR:-$SGX_REPO/SampleCode/SampleEnclave}"
LINUX_REPO="${LINUX_REPO:-/data1/kernel-sgx-driver/linux}"
JOBS="${JOBS:-$(nproc)}"

step() {
    echo
    echo "==> $*"
}

run() {
    echo "+ $*"
    "$@"
}

in_dir() {
    local dir="$1"
    shift
    step "cd $dir && $*"
    (
        cd "$dir"
        "$@"
    )
}

source_sdk_env() {
    # shellcheck disable=SC1090
    source "$SGX_SDK/environment"
}

sync_submodules() {
    in_dir "$SGX_REPO" bash -lc 'git submodule sync && git submodule update --init --recursive'
}

sign_sample_enclave() {
    in_dir "$SAMPLE_DIR" "$SGX_SDK/bin/x64/sgx_sign" sign \
        -key Enclave/Enclave_private_test.pem \
        -enclave enclave.so \
        -out enclave.signed.so \
        -config Enclave/Enclave.config.xml
}

rebuild_urts_linux() {
    in_dir "$SGX_REPO/psw/urts/linux" bash -lc '
        make clean &&
        make &&
        cp ./libsgx_urts.so "$0/release/sgxsdk/sdk_libs/libsgx_urts.so.2" &&
        cp "$0/build/linux/libsgx_enclave_common.a" "$0/release/sgxsdk/sdk_libs/libsgx_enclave_common.a"
    ' "$SGX_REPO"

    # make DEBUG=1
}

rebuild_parser_and_signtool() {
    # in_dir "$SGX_REPO" bash -lc '
    #     make -C psw/urts/parser clean &&
    #     make -C psw/urts/parser SIGN_TOOL=1 DEBUG=1 &&
    #     make -C sdk/sign_tool/SignTool clean &&
    #     make -C sdk/sign_tool/SignTool DEBUG=1 &&
    #     cp build/linux/sgx_sign newsdk/sgxsdk/bin/x64/sgx_sign
    # '
    in_dir "$SGX_REPO" bash -lc '
        make -C psw/urts/parser clean &&
        make -C psw/urts/parser SIGN_TOOL=1 &&
        make -C sdk/sign_tool/SignTool clean &&
        make -C sdk/sign_tool/SignTool &&
        cp build/linux/sgx_sign release/sgxsdk/bin/x64/sgx_sign
    '
}

rerun_sample_app() {
    step "source SDK env + rebuild and run SampleEnclave"
    (
        source_sdk_env
        cd "$SAMPLE_DIR"
        run make clean
        run bash -lc 'make DEBUG=1 >make_process.log 2>&1'
        run bash -lc './app >app.log 2>&1'
    )
}

rerun_sample_app_notify() {
    step "source SDK env + rebuild and run SampleEnclave"
    (
        source_sdk_env
        cd "$SAMPLE_DIR"
        run make clean
        run bash -lc 'make DEBUG=1 >make_process.log 2>&1'
        run bash -lc './app >app_notify.log 2>&1'
    )
}

check_urts_runtime_linking() {
    step "check runtime library loading"
    (
        cd "$SGX_REPO/psw/urts/linux"
        run bash -lc "LD_DEBUG=libs \"$SAMPLE_DIR/app\" >lib.log 2>&1 || true"
    )
    in_dir "$SAMPLE_DIR" ldd ./app
}

rebuild_trts() {
    step "rebuild sdk/trts and copy libsgx_trts.a"
    (
        # source_sdk_env
        cd "$SGX_REPO/sdk/trts"
        run make clean
        # run bash -lc 'make DEBUG=1 > trts.log'
        run bash -lc 'make > trts.log'
        run cp ../../build/linux/libsgx_trts.a "$SGX_SDK/lib64/libsgx_trts.a"
    )
}

rebuild_sections() {
    step "rebuild sdk/section and copy libsgx_sections.a"
    (
        cd "$SGX_REPO/sdk/section"
        run make clean
        # run bash -lc 'make DEBUG=1 > sections.log'
        run bash -lc 'make > sections.log'
        run cp ../../build/linux/libsgx_sections.a "$SGX_SDK/lib64/libsgx_sections.a"
    )
}

disable_aslr() {
    run bash -lc 'echo 0 | sudo tee /proc/sys/kernel/randomize_va_space'
}

kernel_rebuild_sgx_obj() {
    in_dir "$LINUX_REPO" make -j"$JOBS" arch/x86/kernel/cpu/sgx/encl.o
}

kernel_install() {
    in_dir "$LINUX_REPO" make olddefconfig
    in_dir "$LINUX_REPO" make -j"$JOBS"
    in_dir "$LINUX_REPO" sudo make modules_install
    in_dir "$LINUX_REPO" sudo make install
    run sudo update-grub
}

full_debug_cycle() {
    sync_submodules
    rebuild_parser_and_signtool
    rebuild_urts_linux
    sign_sample_enclave
    rerun_sample_app
}

help_msg() {
    cat <<'EOF'
Targets:
  full_debug_cycle        Sync submodules + rebuild sign tool/parser + rebuild uRTS + sign + rerun app
  sync_submodules         git submodule sync/update
  sign_sample_enclave     Sign SampleEnclave/enclave.so
  rebuild_urts_linux      Rebuild psw/urts/linux and copy libsgx_urts.so
  rebuild_parser_signtool Rebuild psw/urts/parser and sdk/sign_tool/SignTool
  rerun_sample_app        Rebuild SampleEnclave app and run (logs: make_process.log/app.log)
  check_urts_link         Collect LD_DEBUG and ldd outputs
  rebuild_trts            Rebuild sdk/trts and copy libsgx_trts.a
    rebuild_sections        Rebuild sdk/section and copy libsgx_sections.a
  disable_aslr            echo 0 > /proc/sys/kernel/randomize_va_space
  kernel_rebuild_sgx_obj  Build arch/x86/kernel/cpu/sgx/encl.o
  kernel_install   olddefconfig + full kernel build + install update-grub
  source_sdk_env          source_sdk_env
  help                    Show this message

Example:
  bash compile.sh full_debug_cycle
EOF
}

target="${1:-help}"
case "$target" in
    full_debug_cycle) full_debug_cycle ;;
    sync_submodules) sync_submodules ;;
    sign_sample_enclave) sign_sample_enclave ;;
    rebuild_urts) rebuild_urts_linux ;;
    rebuild_parser_signtool) rebuild_parser_and_signtool ;;
    rerun_sample_app) rerun_sample_app ;;
    rerun_sample_app_notify) rerun_sample_app_notify;;
    check_urts_link) check_urts_runtime_linking ;;
    source_sdk_env) source_sdk_env;;
    rebuild_trts) rebuild_trts ;;
    rebuild_sections) rebuild_sections ;;
    disable_aslr) disable_aslr ;;
    kernel_rebuild_sgx_obj) kernel_rebuild_sgx_obj ;;
    kernel_install) kernel_install ;;
    help|-h|--help) help_msg ;;
    *)
        echo "Unknown target: $target" >&2
        help_msg
        exit 1
        ;;
esac
