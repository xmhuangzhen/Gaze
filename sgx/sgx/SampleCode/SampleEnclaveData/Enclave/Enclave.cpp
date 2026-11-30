/*
 * Copyright (C) 2011-2021 Intel Corporation. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 *
 *   * Redistributions of source code must retain the above copyright
 *     notice, this list of conditions and the following disclaimer.
 *   * Redistributions in binary form must reproduce the above copyright
 *     notice, this list of conditions and the following disclaimer in
 *     the documentation and/or other materials provided with the
 *     distribution.
 *   * Neither the name of Intel Corporation nor the names of its
 *     contributors may be used to endorse or promote products derived
 *     from this software without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 * "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 * LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 * OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 * SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 * LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 *
 */

#include "Enclave.h"
#include "Enclave_t.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sgx_error.h"
#include "sgx_sections.h"

/*
 * MUSE #PF VEH：仅本 sample 在 Enclave.cpp 实现；Makefile 对 sgx_sections.o 传入 -DSGX_PF_HANDLER_IN_ENCLAVE，
 * 以省略 sdk/section/sgx_sections.cpp 内同符号。其它 sample 仍用 sdk 内默认实现。
 */
// #include "sgx_trts.h"
// #include "sgx_trts_exception.h"

// static int pf_exception_handler(sgx_exception_info_t* info)
// {
//     if (info == NULL || info->exception_valid == 0 ||
//         info->exception_vector != SGX_EXCEPTION_VECTOR_PF)
//     {
//         return EXCEPTION_CONTINUE_SEARCH;
//     }

//     const uint64_t fault_va = info->exinfo.faulting_address;
//     printf("[enclave][Enclave.cpp pf_handler] #PF fault_va=0x%llx\n",
//            (unsigned long long)fault_va);

//     if (sgx_pf_eacceptcopy_from_enclave_ptr(
//             fault_va,
//             SGX_HASH_PAGE_SHIFT_DEFAULT) == SGX_SUCCESS)
//     {
//         printf("[enclave][Enclave.cpp pf_handler] eacceptcopy ok va=0x%llx\n",
//                (unsigned long long)fault_va);
//         return EXCEPTION_CONTINUE_EXECUTION;
//     }

//     printf("[enclave][Enclave.cpp pf_handler] eacceptcopy failed va=0x%llx\n",
//            (unsigned long long)fault_va);
//     return EXCEPTION_CONTINUE_SEARCH;
// }

// sgx_status_t sgx_muse_trusted_register_pf_exception_handler(void)
// {
//     static void* s_pf_handler_token = NULL;

//     if (s_pf_handler_token != NULL)
//     {
//         return SGX_SUCCESS;
//     }

//     s_pf_handler_token = sgx_register_exception_handler(1, pf_exception_handler);
//     if (s_pf_handler_token == NULL)
//     {
//         return SGX_ERROR_OUT_OF_MEMORY;
//     }

//     return SGX_SUCCESS;
// }

extern "C" void register_pf_exception_handler(void)
{
    (void)sgx_muse_trusted_register_pf_exception_handler();
}

#ifndef SGX_BENCH_MODE
#define SGX_BENCH_MODE 3
#endif
#ifndef SGX_BENCH_REGION_MIB
#define SGX_BENCH_REGION_MIB 1
#endif
#ifndef GENHASH_PAGE_SHIFT
#define GENHASH_PAGE_SHIFT 12
#endif

enum {
    k_bench_mode_eager = 0,
    k_bench_mode_edmm = 1,
    k_bench_mode_nohash = 2,
    k_bench_mode_gaze = 3,
    k_bench_page_size = 4096,
    k_bench_hash_group_size = 1 << GENHASH_PAGE_SHIFT,
    k_bench_region_size = SGX_BENCH_REGION_MIB * 1024 * 1024,
    k_bench_region_pages = k_bench_region_size / k_bench_page_size,
};

#if SGX_BENCH_MODE == 0
__attribute__((section(".sgx_eager_data"), aligned(k_bench_page_size), used))
static uint8_t g_bench_region[k_bench_region_size] = {1};
#elif SGX_BENCH_MODE == 2 || SGX_BENCH_MODE == 3
__attribute__((section(".sgx_muse_data"), aligned(k_bench_hash_group_size), used))
static uint8_t g_bench_region[k_bench_region_size] = {1};
#endif

static uint64_t touch_region(volatile uint8_t* region, uint64_t count,
                             uint32_t pattern, uint64_t seed)
{
    uint64_t checksum = 0;
    uint64_t step = (seed | 1ULL) % (uint64_t)k_bench_region_pages;
    if (step == 0)
        step = 1;

    for (uint64_t i = 0; i < count; ++i)
    {
        const uint64_t page = pattern == SGX_BENCH_PATTERN_RANDOM
                                  ? (seed + i * step) % (uint64_t)k_bench_region_pages
                                  : i;
        checksum += region[page * k_bench_page_size];
    }
    return checksum;
}

__attribute__((section(".sgx_core")))
sgx_status_t ecall_bench(uint32_t access_percent, uint32_t pattern, uint64_t seed,
                         sgx_bench_result_t* result)
{
    if (result == NULL || access_percent == 0 || access_percent > 100 ||
        pattern > SGX_BENCH_PATTERN_RANDOM)
        return SGX_ERROR_INVALID_PARAMETER;

    memset(result, 0, sizeof(*result));
    result->region_pages = k_bench_region_pages;
    result->requested_pages =
        ((uint64_t)k_bench_region_pages * access_percent + 99) / 100;

    sgx_muse_bench_reset_counters();
    volatile uint8_t* region = NULL;

#if SGX_BENCH_MODE == 1
    /* The SGX2 heap is reserved in the enclave layout and expanded by the
     * trusted memory manager via EAUG+EACCEPT on first exposure. */
    void* edmm_region = malloc(k_bench_region_size);
    if (edmm_region == NULL)
        return SGX_ERROR_OUT_OF_MEMORY;
    region = (volatile uint8_t*)edmm_region;
#else
    region = g_bench_region;
#endif

#if SGX_BENCH_MODE == 2
    sgx_status_t unsafe_ret = sgx_muse_bench_set_unsafe_nohash(1);
    if (unsafe_ret != SGX_SUCCESS)
        return unsafe_ret;
#else
    (void)sgx_muse_bench_set_unsafe_nohash(0);
#endif

    result->checksum =
        touch_region(region, result->requested_pages, pattern, seed);
    sgx_muse_bench_get_counters(&result->hash_groups,
                                &result->eacceptcopy_count);

#if SGX_BENCH_MODE == 1
    result->eaccept_count = result->requested_pages;
    result->accepted_pages = result->requested_pages;
#elif SGX_BENCH_MODE == 2 || SGX_BENCH_MODE == 3
    result->accepted_pages = result->eacceptcopy_count;
#endif
    return SGX_SUCCESS;
}

/*
 * printf: OCALL-based print for the rest of the enclave (.sgx_core), not in .sgx_muse.
 */
int printf(const char* fmt, ...)
{
    char buf[BUFSIZ] = { '\0' };
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, BUFSIZ, fmt, ap);
    va_end(ap);
    ocall_print_string(buf);
    return (int)strnlen(buf, BUFSIZ - 1) + 1;
}
