#include "sgx_sections.h"
#include "sgx_error.h"
#include "sgx_tcrypto.h"
#include "mbusafecrt.h"
#include "sgx_trts.h"
#include "rts.h"
#include "arch.h"
#include "trts_inst.h"
#include <string.h>

extern uint64_t *enclave_ptr;
extern uint64_t enclave_ptr_size;
extern uint32_t g_muse_page_shift;

extern uint64_t g_enclave_base;
extern uint64_t g_enclave_size;

/* SI_FLAG_PENDING in arch.h matches EMA pending bit used by sgx-emm (ema_t / sgx_mm_commit_data path). */
uint8_t __attribute__((section(SGX_HASH_SEC_NAME))) sgx_hash_sec_buf[SGX_HASH_SEC_SIZE] __attribute__((used, aligned (MUSE_PAGE_SIZE))) = {};

static uint64_t g_bench_hash_groups;
static uint64_t g_bench_eacceptcopy_pages;
#ifdef SGX_MUSE_BENCH_UNSAFE
static bool g_bench_unsafe_nohash;
#endif

/* Verify-once cache: each 2^k group is SHA-checked on its first fault, then
 * later 4 KiB faults in the same group EACCEPTCOPY without re-hashing.
 * (True whole-group EAUG+accept needs batch-EAUG or a CSSA-safe trampoline;
 * nested probes inside the VEH abort the enclave on this SDK/kernel.) */
static bool g_group_verified_active;
static uint64_t g_group_verified_base;
static uint64_t g_group_verified_size;
static const muse_page_hash_t* g_group_verified_entry;

void sgx_muse_bench_reset_counters(void)
{
    g_bench_hash_groups = 0;
    g_bench_eacceptcopy_pages = 0;
    g_group_verified_active = false;
    g_group_verified_base = 0;
    g_group_verified_size = 0;
    g_group_verified_entry = NULL;
}

void sgx_muse_bench_get_counters(uint64_t* hash_groups, uint64_t* eacceptcopy_pages)
{
    if (hash_groups != NULL)
        *hash_groups = g_bench_hash_groups;
    if (eacceptcopy_pages != NULL)
        *eacceptcopy_pages = g_bench_eacceptcopy_pages;
}

sgx_status_t sgx_muse_bench_set_unsafe_nohash(int enabled)
{
#ifdef SGX_MUSE_BENCH_UNSAFE
    g_bench_unsafe_nohash = enabled != 0;
    return SGX_SUCCESS;
#else
    return enabled ? SGX_ERROR_FEATURE_NOT_SUPPORTED : SGX_SUCCESS;
#endif
}

// extern "C" int printf(const char *fmt, ...);

/* Provided by libsgx_trts (sdk/trts/ema_rt.c).  Thin wrapper that OCALLs into
 * urts -> enclave_modify; bypasses the trusted EMM EMA tree which does not
 * track urts-allocated MUSE pages. */
extern "C" int sgx_mm_modify_ocall(size_t addr, size_t size, int flags_from, int flags_to);

const uint8_t* get_hash_sec_ptr()
{
    return sgx_hash_sec_buf;
}

static bool is_valid_page_shift(uint32_t page_shift)
{
    return page_shift >= SGX_HASH_PAGE_SHIFT_MIN &&
           page_shift <= SGX_HASH_PAGE_SHIFT_RUNTIME_MAX;
}

static sgx_status_t find_hash_entry(
    sgx_hash_section_t* hash_sec,
    uint64_t aligned_page_va,
    const muse_page_hash_t** out_entry)
{
    if (hash_sec == NULL || out_entry == NULL || hash_sec->num_entries == 0)
    {
        // printf("[<sgx_sections.cpp>]Invalid parameter or empty hash section: hash_sec=%p, out_entry=%p, num_entries=%lu\n",
        //        (void*)hash_sec, (void*)out_entry, hash_sec ? hash_sec->num_entries : 0);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    const muse_page_hash_t* entries = sgx_hash_section_entries_const(hash_sec);
    uint64_t offset = 1ULL << (63 - __builtin_clzll(hash_sec->num_entries));
    uint64_t index = 0;
    while (offset > 0)
    {
        // printf("[<sgx_sections.cpp>]find_hash_entry: index=%lu, offset=%lu, entry_va=%p, target_va=%p\n",
        //        index, offset, (void*)entries[index].page_va, (void*)aligned_page_va);
        if (index + offset - 1 < hash_sec->num_entries &&
            entries[index + offset - 1].page_va <= aligned_page_va)
        {
            index += offset;
        }
        offset >>= 1;
    }
    if (index == 0 || entries[index - 1].page_va != aligned_page_va)
    {
        // printf("[<sgx_sections.cpp>]find_hash_entry: Failed to find hash entry for target_va=%p, entries[index - 1].page_va=%p\n", (void*)aligned_page_va, (void*)entries[index - 1].page_va);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    *out_entry = &entries[index - 1];
    return SGX_SUCCESS;
}

static sgx_status_t derive_4k_page_sec_info_flags(
    const sgx_hash_section_t* hash_sec,
    const muse_page_hash_t* entry,
    uint64_t page_va_4k,
    uint64_t* sec_info_flags,
    bool* is_valid_page)
{
    if (hash_sec == NULL || entry == NULL || sec_info_flags == NULL ||
        is_valid_page == NULL ||
        (page_va_4k & (MUSE_PAGE_SIZE - 1)) != 0 ||
        page_va_4k > UINT64_MAX - MUSE_PAGE_SIZE)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }

    uint64_t derived_flags = SI_FLAG_NONE;
    bool has_overlap = false;
    const uint64_t page_end = page_va_4k + MUSE_PAGE_SIZE;
    const uint64_t seg_begin = (uint64_t)entry->seg_idx;
    const uint64_t seg_end = seg_begin + (uint64_t)entry->seg_count;
    if (seg_end < seg_begin || seg_end > hash_sec->num_segs)
        return SGX_ERROR_INVALID_PARAMETER;

    const muse_page_seg_t* segs = sgx_hash_section_segs_const(hash_sec);
    for (uint64_t i = seg_begin; i < seg_end; ++i)
    {
        const muse_page_seg_t* seg = &segs[i];
        if (seg->size == 0)
            continue;
        if (seg->page_va > UINT64_MAX - seg->size)
            return SGX_ERROR_INVALID_PARAMETER;

        const uint64_t seg_end_va = seg->page_va + seg->size;
        if (seg->page_va >= page_end || seg_end_va <= page_va_4k)
            continue;

        if (!has_overlap)
        {
            derived_flags = seg->sec_info_flags;
            has_overlap = true;
        }
        else if (derived_flags != seg->sec_info_flags)
            return SGX_ERROR_INVALID_PARAMETER;
    }

    *sec_info_flags = derived_flags;
    *is_valid_page = has_overlap;
    return SGX_SUCCESS;
}

/*
static bool hash_bitmap_has_page_4k(const sgx_hash_section_t* hash_sec, uint64_t page_va_4k)
{
    if (hash_sec == NULL || hash_sec->bitmap_size == 0 || hash_sec->bitmap_num_pages == 0)
    {
        return false;
    }

    const uint64_t page_idx_4k = page_va_4k >> 12;
    if (page_idx_4k < hash_sec->bitmap_base_page_idx)
    {
        return false;
    }

    const uint64_t bit_idx = page_idx_4k - hash_sec->bitmap_base_page_idx;
    if (bit_idx >= hash_sec->bitmap_num_pages)
    {
        return false;
    }
    if ((bit_idx >> 3U) >= hash_sec->bitmap_size)
    {
        return false;
    }

    const uint8_t* bitmap = sgx_hash_section_bitmap_const(hash_sec);
    return (bitmap[bit_idx >> 3U] & (uint8_t)(1U << (bit_idx & 7U))) != 0;
}
*/

// derive page_va hash and optional sec_info flags
sgx_status_t sgx_hash_derive_page_va_hash(
    uint64_t page_va,
    uint32_t page_shift,
    uint8_t *hash,
    const muse_page_hash_t** out_entry)
{
    sgx_status_t ret = SGX_SUCCESS;

    sgx_hash_section_t* hash_sec = (sgx_hash_section_t*)sgx_hash_sec_buf;
    if (hash == nullptr || !is_valid_page_shift(page_shift)) {
        // printf("[<sgx_sections.cpp>]Invalid parameter: hash=%p, page_shift=%u\n", (void*)hash, page_shift);
        return SGX_ERROR_INVALID_PARAMETER;
    }
    // pf handler logic: skip thorough validation checks

    const uint64_t page_size = 1ULL << page_shift;
    const uint64_t page_mask = ~(page_size - 1);
    const uint64_t aligned_page_va = page_va & page_mask;

    // printf("[<>]page_mask: %lx, page_va: %lx, aligned_page_va: %lx\n", page_mask, page_va, aligned_page_va);

    if ((ret = find_hash_entry(hash_sec, aligned_page_va, out_entry)) != SGX_SUCCESS)
    {
        return ret;
    }
    memcpy_s(hash, SGX_HASH_SIZE, (*out_entry)->hash, SGX_HASH_SIZE);
    return SGX_SUCCESS;
}



// enclave_ptr is untrusted host memory; copy it into trusted memory first.
SE_DECLSPEC_ALIGN(MUSE_PAGE_SIZE) uint8_t trusted_page_copy[ENCLAVE_INIT_PTR_BUF_SIZE] = {0};


static sgx_status_t verify_enclave_ptr_page(uint64_t page_va, uint32_t page_shift, const muse_page_hash_t** out_entry)
{
    if (!is_valid_page_shift(page_shift))
    {
        // printf("[<sgx_sections.cpp>]Invalid page shift: %u\n", page_shift);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    const sgx_hash_section_t* hash_sec =
        (const sgx_hash_section_t*)(const void*)sgx_hash_sec_buf;
    if (hash_sec->format_version != SGX_HASH_FORMAT_VERSION ||
        hash_sec->page_shift != page_shift)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }

    const uint64_t page_size = 1ULL << page_shift;
    if (page_size > UINT32_MAX)
    {
        // printf("[<sgx_sections.cpp>]Page size too large: %lu\n", page_size);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    if (enclave_ptr == NULL || enclave_ptr_size < page_size)
    {
        // printf("[<sgx_sections.cpp>]Invalid enclave_ptr or size: %p, %lu\n", (void*)enclave_ptr, enclave_ptr_size);
        return SGX_ERROR_UNEXPECTED;
    }
    if (!sgx_is_outside_enclave((const void *)enclave_ptr, page_size))
    {
        // printf("[<sgx_sections.cpp>]enclave_ptr points inside enclave: %p\n", (void*)enclave_ptr);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    if (page_size > sizeof(trusted_page_copy))
    {
        // printf("[<sgx_sections.cpp>]Page size exceeds trusted_page_copy buffer: %lu\n", page_size);
        return SGX_ERROR_INVALID_PARAMETER;
    }

    if (memcpy_s(trusted_page_copy, sizeof(trusted_page_copy), (const void *)enclave_ptr, page_size) != 0)
    {
        // printf("[<sgx_sections.cpp>]Failed to copy enclave ptr to trusted buffer\n");
        return SGX_ERROR_UNEXPECTED;
    }
    // printf("[<sgx_sections.cpp>]enclave_ptr: ");
    // for (size_t i = 0; i < 16; i++)
    // {
    //     printf("%02x", enclave_ptr[i]);
    // }
    // printf("\n");

    uint8_t expected_hash[SGX_HASH_SIZE] = {0};
    sgx_status_t ret = sgx_hash_derive_page_va_hash(page_va, page_shift, expected_hash, out_entry);
    if (ret != SGX_SUCCESS)
    {
        // printf("[<sgx_sections.cpp>]Failed to derive expected hash for page_va: 0x%lx, ret: %x\n", page_va, ret);
        return ret;
    }

    sgx_sha256_hash_t actual_hash = {0};
    ret = sgx_sha256_msg(trusted_page_copy, (uint32_t)page_size, &actual_hash);
    if (ret != SGX_SUCCESS)
    {
        // printf("[<sgx_sections.cpp>]Failed to compute SHA256 hash\n");
        return ret;
    }

    if (memcmp(expected_hash, actual_hash, SGX_HASH_SIZE) != 0)
    {
        // printf("[<sgx_sections.cpp>]Hash mismatch for page_va: 0x%lx\n", page_va);
        // printf("[<sgx_sections.cpp>]Expected hash: ");
        // for (size_t i = 0; i < SGX_HASH_SIZE; i++)      {
        //     printf("%02x", expected_hash[i]);
        // }
        // printf("\n");
        // printf("[<sgx_sections.cpp>]Actual hash: ");
        // for (size_t i = 0; i < SGX_HASH_SIZE; i++)      {
        //     printf("%02x", actual_hash[i]);
        // }
        // printf("\n");
        return SGX_ERROR_MAC_MISMATCH;
    }

    return SGX_SUCCESS;
}

static sgx_status_t accept_verified_4k_page(
    const sgx_hash_section_t* hash_sec,
    const muse_page_hash_t* entry,
    uint64_t group_base,
    uint64_t group_size,
    uint64_t page_va_4k,
    bool* accepted)
{
    if (hash_sec == NULL || entry == NULL || accepted == NULL ||
        page_va_4k < group_base)
        return SGX_ERROR_INVALID_PARAMETER;
    *accepted = false;

    uint64_t page_sec_info_flags = SI_FLAG_NONE;
    bool is_valid_page = false;
    sgx_status_t ret = derive_4k_page_sec_info_flags(
        hash_sec, entry, page_va_4k, &page_sec_info_flags, &is_valid_page);
    if (ret != SGX_SUCCESS)
        return ret;
    if (!is_valid_page)
        return SGX_SUCCESS;

    const uint64_t page_off = page_va_4k - group_base;
    if (page_off > group_size || MUSE_PAGE_SIZE > group_size - page_off)
        return SGX_ERROR_INVALID_PARAMETER;

    SE_DECLSPEC_ALIGN(sizeof(sec_info_t)) sec_info_t sec_info;
    memset(&sec_info, 0, sizeof(sec_info));
    sec_info.flags = (si_flags_t)page_sec_info_flags;
    if (do_eacceptcopy(&sec_info, (size_t)(page_va_4k + g_enclave_base),
                       (size_t)(trusted_page_copy + page_off)) != 0)
        return SGX_ERROR_UNEXPECTED;
    g_bench_eacceptcopy_pages++;
    *accepted = true;

    const uint64_t target_mem_attr = page_sec_info_flags & SI_MASK_MEM_ATTRIBUTE;
    if (target_mem_attr == (uint64_t)(SI_FLAG_R | SI_FLAG_X))
    {
        const int from_flags = (int)(SGX_EMA_PAGE_TYPE_REG |
                                     SGX_EMA_PROT_READ |
                                     SGX_EMA_PROT_WRITE |
                                     SGX_EMA_PROT_EXEC);
        const int to_flags = (int)(SGX_EMA_PAGE_TYPE_REG |
                                   SGX_EMA_PROT_READ |
                                   SGX_EMA_PROT_EXEC);
        (void)sgx_mm_modify_ocall((size_t)(page_va_4k + g_enclave_base),
                                  MUSE_PAGE_SIZE, from_flags, to_flags);
    }
    return SGX_SUCCESS;
}

sgx_status_t sgx_pf_eacceptcopy_from_enclave_ptr(uint64_t page_va, uint32_t page_shift)
{
    if (!is_valid_page_shift(page_shift))
        return SGX_ERROR_INVALID_PARAMETER;

    if (g_enclave_base + g_enclave_size < g_enclave_base ||
        page_va < g_enclave_base ||
        page_va >= g_enclave_base + g_enclave_size)
        return SGX_ERROR_INVALID_PARAMETER;

    const uint64_t group_size = 1ULL << page_shift;
    const uint64_t page_rva = page_va - g_enclave_base;
    const uint64_t aligned_page_va = page_rva & ~(group_size - 1);
    const uint64_t fault_page_va = (page_va - g_enclave_base) & ~(MUSE_PAGE_SIZE - 1);
    const sgx_hash_section_t* hash_sec =
        (const sgx_hash_section_t*)(const void*)sgx_hash_sec_buf;

    const muse_page_hash_t* entry = NULL;
    sgx_status_t ret;
    bool hash_verified = false;

    if (g_group_verified_active &&
        g_group_verified_entry != NULL &&
        aligned_page_va == g_group_verified_base &&
        group_size == g_group_verified_size)
    {
        entry = g_group_verified_entry;
    }
    else
    {
#ifdef SGX_MUSE_BENCH_UNSAFE
        if (g_bench_unsafe_nohash)
        {
            uint8_t ignored_hash[SGX_HASH_SIZE] = {0};
            ret = sgx_hash_derive_page_va_hash(
                aligned_page_va, page_shift, ignored_hash, &entry);
        }
        else
#endif
        {
            ret = verify_enclave_ptr_page(aligned_page_va, page_shift, &entry);
            hash_verified = true;
        }
        if (ret != SGX_SUCCESS)
            return ret;

        g_group_verified_active = true;
        g_group_verified_base = aligned_page_va;
        g_group_verified_size = group_size;
        g_group_verified_entry = entry;
    }

    bool fault_page_accepted = false;
    ret = accept_verified_4k_page(
        hash_sec, entry, aligned_page_va, group_size,
        fault_page_va, &fault_page_accepted);
    if (ret != SGX_SUCCESS)
        return ret;
    if (!fault_page_accepted)
        return SGX_ERROR_INVALID_PARAMETER;
    if (hash_verified)
        g_bench_hash_groups++;
    return SGX_SUCCESS;
}

#include "sgx_trts_exception.h"

static int pf_exception_handler(sgx_exception_info_t* info)
{
    if (info == NULL || info->exception_valid == 0 ||
        info->exception_vector != SGX_EXCEPTION_VECTOR_PF)
    {
        return EXCEPTION_CONTINUE_SEARCH;
    }

    // printf("[<sgx_sections.cpp>]PF exception handler invoked! valid: %x, vector: %d\n",
    //        info->exception_valid, info->exception_vector);

    if (sgx_pf_eacceptcopy_from_enclave_ptr(
            info->exinfo.faulting_address,
            g_muse_page_shift) == SGX_SUCCESS)
    {
        // printf("[<sgx_sections.cpp>]PF exception handled by VEH successfully\n");
        return EXCEPTION_CONTINUE_EXECUTION;
    }

    return EXCEPTION_CONTINUE_SEARCH;
}

sgx_status_t sgx_muse_trusted_register_pf_exception_handler(void)
{
    // printf("[<sgx_sections.cpp>]Registering PF exception handler\n");
    static void* s_pf_handler_token = NULL;

    if (s_pf_handler_token != NULL)
    {
        return SGX_SUCCESS;
    }

    s_pf_handler_token = sgx_register_exception_handler(1, pf_exception_handler);
    if (s_pf_handler_token == NULL)
    {
        return SGX_ERROR_OUT_OF_MEMORY;
    }

    return SGX_SUCCESS;
}

void register_pf_exception_handler(void)
{
    (void)sgx_muse_trusted_register_pf_exception_handler();
}

