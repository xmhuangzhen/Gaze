#!/usr/bin/env bash
set -euo pipefail

# Bash runbook converted from experiment notes.
# Usage: bash compile.sh <target>

ROOT="${ROOT:-/data1/cjh}"
SGX_REPO="${SGX_REPO:-$ROOT/enclave-quickstart}"
SAMPLE_DIR="${SAMPLE_DIR:-$SGX_REPO/SampleCode/SampleEnclaveData}"
SGX_SDK="${SGX_SDK:-$ROOT/enclave-quickstart/sgxsdk}"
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
        make DEBUG=1 &&
        cp ./libsgx_urts.so "$0/sgxsdk/sdk_libs/libsgx_urts.so.2" &&
        cp "$0/build/linux/libsgx_enclave_common.a" "$0/sgxsdk/sdk_libs/libsgx_enclave_common.a"
    ' "$SGX_REPO"
}

rebuild_parser_and_signtool() {
    in_dir "$SGX_REPO" bash -lc '
        make -C sdk/sign_tool/SignTool clean &&
        make -C sdk/sign_tool/SignTool DEBUG=1 &&
        cp build/linux/sgx_sign "'"$SGX_SDK"'/bin/x64/sgx_sign"
    '
}

rerun_sample_app() {
    local dur="${SAMPLE_APP_TIMEOUT:-1s}"
    step "source SDK env + rebuild and run SampleEnclaveData (SGX_DEBUG enclave + app symbols; ./app: timeout -s INT ${dur}, SAMPLE_APP_TIMEOUT=0 disables)"
    (
        source_sdk_env
        cd "$SAMPLE_DIR"
        run make clean
        # Intel Sample Makefile uses SGX_DEBUG (not DEBUG): -O0 -g, HW_DEBUG/SIM_DEBUG signed image, App -DDEBUG.
        run bash -lc 'make SGX_DEBUG=1 SGX_PRERELEASE=0 >make_process.log 2>&1'
        if [ "$dur" = "0" ] || [ "$dur" = "off" ]; then
            run bash -lc './app >app.log 2>&1'
        else
            set +e
            run bash -lc "timeout -s INT ${dur} ./app >app.log 2>&1"
            st=$?
            set -e
            if [ "$st" -eq 124 ]; then
                step "app: timeout(124) after ${dur} (sent SIGINT; expected if app used to hang)"
            elif [ "$st" -ne 0 ]; then
                exit "$st"
            fi
        fi
    )
}

rerun_sample_app_notify() {
    local dur="${SAMPLE_APP_TIMEOUT:-1s}"
    step "source SDK env + rebuild and run SampleEnclaveData (SGX_DEBUG enclave + app symbols; log app_notify.log, timeout ${dur})"
    (
        source_sdk_env
        cd "$SAMPLE_DIR"
        run make clean
        run bash -lc 'make SGX_DEBUG=1 SGX_PRERELEASE=0 >make_process.log 2>&1'
        if [ "$dur" = "0" ] || [ "$dur" = "off" ]; then
            run bash -lc './app >app_notify.log 2>&1'
        else
            set +e
            run bash -lc "timeout -s INT ${dur} ./app >app_notify.log 2>&1"
            st=$?
            set -e
            if [ "$st" -eq 124 ]; then
                step "app_notify: timeout(124) after ${dur} (SIGINT)"
            elif [ "$st" -ne 0 ]; then
                exit "$st"
            fi
        fi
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

rebuild_sgx_sections() {
    step "rebuild sdk/section and copy libsgx_sections.a"
    (
        source_sdk_env
        cd "$SGX_REPO"
        run make -C sdk/section clean
        run make -C sdk/section DEBUG=1
        run cp build/linux/libsgx_sections.a "$SGX_SDK/lib64/libsgx_sections.a"
    )
}

rebuild_trts() {
    step "rebuild sdk/section + sdk/trts and copy libsgx_{sections,trts}.a"
    (
        source_sdk_env
        cd "$SGX_REPO"
        run make -C sdk/section clean
        run make -C sdk/section DEBUG=1
        run make -C sdk/trts clean
        run bash -lc 'make -C sdk/trts DEBUG=1 > sdk/trts/trts.log'
        run cp build/linux/libsgx_sections.a "$SGX_SDK/lib64/libsgx_sections.a"
        run cp build/linux/libsgx_trts.a "$SGX_SDK/lib64/libsgx_trts.a"
    )
}

# After editing sdk/trts (e.g. trts_veh.cpp): reinstall libsgx_trts.a, relink sample, run app, show tail of app.log.
rebuild_trts_rerun_sample_app() {
    rebuild_trts
    rerun_sample_app
    step "tail app.log (last 120 lines) — full log: $SAMPLE_DIR/app.log"
    tail -n 120 "$SAMPLE_DIR/app.log"
}

# Rebuild libsgx_enclave_common (psw/enclave_common) and install the static and shared libraries into the tree SDK.
# Shared objects go to sdk_libs so a sourced environment (sdk_libs first in LD_LIBRARY_PATH) picks them over /lib.
rebuild_enclave_common() {
    step "rebuild psw/enclave_common and copy libsgx_enclave_common.{a,so*} to sgxsdk"
    (
        cd "$SGX_REPO"
        run make -C psw/enclave_common clean
        run make -C psw/enclave_common DEBUG=1
        run cp build/linux/libsgx_enclave_common.a "$SGX_SDK/sdk_libs/libsgx_enclave_common.a"
        run cp -a build/linux/libsgx_enclave_common.so* "$SGX_SDK/sdk_libs/"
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
  rebuild_enclave_common  Rebuild psw/enclave_common and copy lib to sgxsdk (sdk_libs: .a + .so*)
  rebuild_parser_signtool Rebuild psw/urts/parser and sdk/sign_tool/SignTool
  rerun_sample_app        Rebuild with SGX_DEBUG=1 and run (logs: make_process.log/app.log)
  rebuild_trts_rerun_sample_app  rebuild_trts + rerun_sample_app + tail app.log
  check_urts_link         Collect LD_DEBUG and ldd outputs
  rebuild_sgx_sections    Rebuild sdk/section and copy libsgx_sections.a
  rebuild_trts            Rebuild sdk/section + sdk/trts and copy both .a files
  disable_aslr            echo 0 > /proc/sys/kernel/randomize_va_space
  kernel_rebuild_sgx_obj  Build arch/x86/kernel/cpu/sgx/encl.o
  kernel_install   olddefconfig + full kernel build + install update-grub
  source_sdk_env          source_sdk_env
  help                    Show this message

Example:
  bash compile.sh full_debug_cycle
  bash compile.sh rebuild_trts_rerun_sample_app
EOF
}

target="${1:-help}"
case "$target" in
    full_debug_cycle) full_debug_cycle ;;
    sync_submodules) sync_submodules ;;
    sign_sample_enclave) sign_sample_enclave ;;
    rebuild_urts_linux) rebuild_urts_linux ;;
    rebuild_enclave_common) rebuild_enclave_common ;;
    rebuild_parser_signtool) rebuild_parser_and_signtool ;;
    rerun_sample_app) rerun_sample_app ;;
    rebuild_trts_rerun_sample_app) rebuild_trts_rerun_sample_app ;;
    rerun_sample_app_notify) rerun_sample_app_notify;;
    check_urts_link) check_urts_runtime_linking ;;
    source_sdk_env) source_sdk_env;;
    rebuild_sgx_sections) rebuild_sgx_sections ;;
    rebuild_trts) rebuild_trts ;;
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
