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


#include "arch.h"
#include "sgx_error.h"
#include "tcs.h"
#include "se_trace.h"
#include "rts.h"
#include "enclave.h"
#include <assert.h>
#include <signal.h>
#include <string.h>
#include <errno.h>
#include "isgx_user.h"
#include <sys/auxv.h>
#include <elf.h>
#include "se_error_internal.h"
#include <stdio.h>
#include <time.h>



typedef struct _ecall_param_t
{
    tcs_t *tcs;
    long   fn;              //long because we need register bandwith align on stack, refer to enter_enclave.h;
    void *ocall_table;
    void *ms;
    CTrustThread *trust_thread;
} ecall_param_t;

#ifdef __x86_64__
#define REG_XIP REG_RIP
#define REG_XAX REG_RAX
#define REG_XBX REG_RBX
#define REG_XSI REG_RSI
#define REG_XDI REG_RDI
#define REG_XBP REG_RBP
/*
 * refer to enter_enclave.h
 * stack high address <-------------
 * |rip|rbp|rbx|r10|r13|r14|r15|r8|rcx|rdx|rsi|rdi|
 *         ^                     ^
 *         | <-rbp               | <-param4
 */
#define ECALL_PARAM (reinterpret_cast<ecall_param_t*>(context->uc_mcontext.gregs[REG_RBP] - 10 * 8))
#else
#define REG_XIP REG_EIP
#define REG_XAX REG_EAX
#define REG_XBX REG_EBX
#define REG_XSI REG_ESI
#define REG_XDI REG_EDI
#define REG_XBP REG_EBP
/*
 * refer to enter_enclave.h
 * stack high address <-------------
 * |param4|param3|param2|param2|param0|eip|ebp|
 *                                            ^
 *                                            | <-ebp
 */
#define ECALL_PARAM (reinterpret_cast<ecall_param_t*>(context->uc_mcontext.gregs[REG_EBP] + 2 * 4))
#endif

extern "C" void *get_aep();
extern "C" void *get_eenterp();
extern "C" void *get_eretp();
static struct sigaction g_old_sigact[_NSIG];
vdso_sgx_enter_enclave_t vdso_sgx_enter_enclave = NULL;
extern "C" int vdso_sgx_enter_enclave_wrapper(unsigned long rdi, unsigned long rsi,
                    unsigned long rdx, unsigned int function,
                    unsigned long r8,  unsigned long r9,
                    struct sgx_enclave_run *run);



void reg_sig_handler();
int do_ecall(const int fn, const void *ocall_table, const void *ms, CTrustThread *trust_thread);
static const uint32_t SGX_PF_EXCEPTION_VECTOR = 14;

/* vDSO user_handler: human-readable context for sgx_urts_vdso_handler traces */
static const char *vdso_enclu_leaf_name(__u32 f)
{
    switch (f) {
    case 0: return "SE_EREPORT";
    case 1: return "SE_EGETKEY";
    case 2: return "SE_EENTER";
    case 3: return "SE_ERESUME";
    case 4: return "SE_EEXIT";
    case 5: return "SE_EACCEPT";
    case 6: return "SE_EMODPE";
    case 7: return "SE_EACCEPTCOPY";
    case 8: return "SE_EVERIFYREPORT2";
    case 9: return "SE_EDECCSSA";
    default: return "SE_?";
    }
}

/* Intel SDM Vol.3: #PF error code; bit15 often used for SGX page-related faults */
static void vdso_pf_error_decode(uint32_t err, char *out, size_t olen)
{
    if (olen < 2) {
        if (olen) out[0] = 0;
        return;
    }
    size_t w = 0;
    w += (size_t)snprintf(out + w, olen - w, "PF_err(0x%x) bits:", err);
    if (w >= olen) return;
    if (err & 0x1u) w += (size_t)snprintf(out + w, olen - w, "P|");
    if (err & 0x2u) w += (size_t)snprintf(out + w, olen - w, "W|");
    if (err & 0x4u) w += (size_t)snprintf(out + w, olen - w, "U|");
    if (err & 0x8u) w += (size_t)snprintf(out + w, olen - w, "Rsvd|");
    if (err & 0x10u) w += (size_t)snprintf(out + w, olen - w, "I|");
    if (err & 0x20u) w += (size_t)snprintf(out + w, olen - w, "PK|");
    if (err & 0x8000u) w += (size_t)snprintf(out + w, olen - w, "SGX|");
    (void)snprintf(out + w, olen - w, " (P=present/legacy W=write U=user I=ifetch)");
}

/* decimal vector, matches arch/IDT naming */
static const char *vdso_x86_vector_brief(unsigned v)
{
    switch (v) {
    case 0:  return "DE(divide)";
    case 1:  return "DB(debug)";
    case 2:  return "NMI";
    case 3:  return "BP(breakpoint)";
    case 4:  return "OF(overflow)";
    case 5:  return "BR(bound)";
    case 6:  return "UD(invalid-opcode)";
    case 7:  return "NM(dev-notAvail)";
    case 8:  return "DF(double-fault)";
    case 9:  return "CSO(legacy)";
    case 10: return "TS(invalid-TSS)";
    case 11: return "NP(segment-NP)";
    case 12: return "SS(stack)";
    case 13: return "GP(general-protection)";
    case 14: return "PF(page-fault)";
    case 15: return "rsvd(15)";
    case 16: return "MF(x87)";
    case 17: return "AC(align-check)";
    case 18: return "MC(machine-check)";
    case 19: return "XM(SIMD/FP)";
    case 20: return "VE(virtualization)";
    default: return "see-SDM";
    }
}

static void vdso_urts_time_str(char *out, size_t olen)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        (void)snprintf(out, olen, "monotonic_ts=?");
        return;
    }
    (void)snprintf(out, olen, "monotonic_ts=%ld.%09ld", (long)ts.tv_sec, ts.tv_nsec);
}

static const uint32_t DEFAULT_PF_PAGE_SHIFT = SGX_HASH_PAGE_SHIFT_DEFAULT;
static const uint32_t MIN_PF_PAGE_SHIFT = 12;
static const uint32_t MAX_PF_PAGE_SHIFT = SGX_HASH_PAGE_SHIFT_RUNTIME_MAX;

static uint32_t get_pf_page_shift_for_enclave(const CEnclave *enclave)
{
    return enclave != NULL ? enclave->get_muse_page_shift() : DEFAULT_PF_PAGE_SHIFT;
}

static sgx_status_t prepare_enclave_ptr_page(
    CEnclave *enclave,
    uint64_t fault_addr,
    uint32_t page_shift)
{
    if (enclave == NULL ||
        page_shift < MIN_PF_PAGE_SHIFT ||
        page_shift > MAX_PF_PAGE_SHIFT)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }

    const uint64_t page_size = 1ULL << page_shift;
    const uint64_t enclave_start = (uint64_t)(uintptr_t)enclave->get_start_address();
    const uint64_t enclave_size = enclave->get_size();
    if (enclave_start + enclave_size < enclave_start)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }
    const uint64_t enclave_end = enclave_start + enclave_size;
    const uint64_t page_addr = fault_addr & ~(page_size - 1);

    if (page_addr < enclave_start || page_addr >= enclave_end ||
        page_size > enclave_end - page_addr)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }

    void *write_buffer = enclave->get_write_buffer();
    if (write_buffer == NULL || page_size > ENCLAVE_INIT_PTR_BUF_SIZE)
    {
        return SGX_ERROR_INVALID_PARAMETER;
    }

    /* Whole-group accept probes sibling 4 KiB pages under one outer #PF. Those
     * nested faults share the same 2^k group already loaded into enclave_ptr;
     * skip the redundant file read. */
    static CEnclave *s_prepared_enclave = NULL;
    static uint64_t s_prepared_group_addr = 0;
    static uint32_t s_prepared_page_shift = 0;
    if (enclave == s_prepared_enclave &&
        page_addr == s_prepared_group_addr &&
        page_shift == s_prepared_page_shift)
    {
        return SGX_SUCCESS;
    }

    if (enclave->read_file_data_by_rva(
            page_addr - enclave_start,
            write_buffer,
            (size_t)page_size) != SGX_SUCCESS)
    {
        s_prepared_enclave = NULL;
        s_prepared_group_addr = 0;
        s_prepared_page_shift = 0;
        return SGX_ERROR_UNEXPECTED;
    }

    s_prepared_enclave = enclave;
    s_prepared_group_addr = page_addr;
    s_prepared_page_shift = page_shift;
    return SGX_SUCCESS;
}


// never triggered
void sig_handler(int signum, siginfo_t* siginfo, void *priv)
{
    ucontext_t* context = reinterpret_cast<ucontext_t *>(priv);
    unsigned int *xip = reinterpret_cast<unsigned int *>(context->uc_mcontext.gregs[REG_XIP]);
    size_t xax = context->uc_mcontext.gregs[REG_XAX];
#ifndef NDEBUG
    /* `xbx' is only used in assertions. */
    size_t xbx = context->uc_mcontext.gregs[REG_XBX];
#endif
    ecall_param_t *param = ECALL_PARAM;

    //the case of exception on ERESUME or within enclave.
    //We can't distinguish ERESUME exception from exception within enclave. We assume it is the exception within enclave.
    //If it is ERESUME exception, it will raise another exception in ecall and ecall will return error.
    if(xip == get_aep()
            && SE_ERESUME == xax)
    {
#ifndef SE_SIM
        assert(ENCLU == (*xip & 0xffffff));
#endif
        //suppose the exception is within enclave.
        SE_TRACE(SE_TRACE_NOTICE, "exception on ERESUME\n");
        //The ecall looks recursively, but it will not cause infinite call.
        //If exception is raised in trts again and again, the SSA will overflow, and finally it is EENTER exception.
        assert(reinterpret_cast<tcs_t *>(xbx) == param->tcs);
        CEnclave *enclave = param->trust_thread->get_enclave();
        if (signum == SIGSEGV && siginfo != NULL)
        {
            const sgx_status_t prep_ret = prepare_enclave_ptr_page(
                enclave,
                (uint64_t)(uintptr_t)siginfo->si_addr,
                get_pf_page_shift_for_enclave(enclave));
            if (prep_ret != SGX_SUCCESS)
            {
                context->uc_mcontext.gregs[REG_XIP] =
                    reinterpret_cast<greg_t>(get_eretp());
                context->uc_mcontext.gregs[REG_XSI] = prep_ret;
                return;
            }
        }
        if(enclave->get_aex_notify() != true)
        {
            unsigned int ret = enclave->ecall(ECMD_EXCEPT, param->ocall_table, NULL);
            if(SGX_SUCCESS == ret)
            {
                //ERESUME execute
                return;
            }
            //If the exception is caused by enclave lost or internal stack overrun, then return the error code to ecall caller elegantly.
            else if(SGX_ERROR_ENCLAVE_LOST == ret || SGX_ERROR_STACK_OVERRUN == ret)
            {
                //enter_enlcave function will return with ret which is from tRTS;
                context->uc_mcontext.gregs[REG_XIP] = reinterpret_cast<greg_t>(get_eretp());
                context->uc_mcontext.gregs[REG_XSI] = ret;
                return;
            }
            //If we can't fix the exception within enclave, then give the handle to other signal hanlder.
            //Call the previous signal handler. The default signal handler should terminate the application.
            
            enclave->rdunlock();
            CEnclavePool::instance()->unref_enclave(enclave);
        }
        else
        {
            context->uc_mcontext.gregs[REG_XAX] = SE_EENTER;
            context->uc_mcontext.gregs[REG_XDI] = ECMD_EXCEPT;
            // This XSI parameter is not actually used by the exception handler in trts. 
            //But it is just left here for completeness.
            context->uc_mcontext.gregs[REG_XSI] = (size_t)(param->ocall_table);
            return;
        }
    }
    //the case of exception on EENTER instruction.
    else if(xip == get_eenterp()
            && SE_EENTER == xax)
    {
        assert(reinterpret_cast<tcs_t *>(xbx) == param->tcs);
        assert(ENCLU == (*xip & 0xffffff));
        SE_TRACE(SE_TRACE_NOTICE, "exception on EENTER\n");
        //enter_enlcave function will return with SE_ERROR_ENCLAVE_LOST
        context->uc_mcontext.gregs[REG_XIP] = reinterpret_cast<greg_t>(get_eretp());
        context->uc_mcontext.gregs[REG_XSI] = SGX_ERROR_ENCLAVE_LOST;
        return;
    }

    SE_TRACE(SE_TRACE_DEBUG, "NOT enclave signal\n");
    //it is not SE exception. if the old signal handler is default signal handler, we reset signal handler.
    //raise the signal again, and the default signal handler will be called.
    if(SIG_DFL == g_old_sigact[signum].sa_handler)
    {
        signal(signum, SIG_DFL);
        raise(signum);
    }
    //if there is old signal handler, we need transfer the signal to the old signal handler;
    else
    {
        if(!(g_old_sigact[signum].sa_flags & SA_NODEFER))
            sigaddset(&g_old_sigact[signum].sa_mask, signum);

        sigset_t cur_set;
        pthread_sigmask(SIG_SETMASK, &g_old_sigact[signum].sa_mask, &cur_set);

        if(g_old_sigact[signum].sa_flags & SA_SIGINFO)
        {
            g_old_sigact[signum].sa_sigaction(signum, siginfo, priv);
        }
        else
        {
            g_old_sigact[signum].sa_handler(signum);
        }

        pthread_sigmask(SIG_SETMASK, &cur_set, NULL);

        //If the g_old_sigact set SA_RESETHAND, it will break the chain which means
        //g_old_sigact->next_old_sigact will not be called. Our signal handler does not
        //responsable for that. We just follow what os do on SA_RESETHAND.
        if(g_old_sigact[signum].sa_flags & SA_RESETHAND)
            g_old_sigact[signum].sa_handler = SIG_DFL;
    }
}

void reg_sig_handler()
{
    if(vdso_sgx_enter_enclave != NULL)
    {
        SE_TRACE(SE_TRACE_DEBUG, "vdso_sgx_enter_enclave exists, we won't use signal handler here\n");
        return;
    }
    int ret = 0;
    struct sigaction sig_act;
    SE_TRACE(SE_TRACE_DEBUG, "signal handler is registered\n");

    memset(&sig_act, 0, sizeof(sig_act));
    sig_act.sa_sigaction = sig_handler;
    sig_act.sa_flags = SA_SIGINFO | SA_NODEFER | SA_RESTART | SA_ONSTACK;

    sigemptyset(&sig_act.sa_mask);
    if(sigprocmask(SIG_SETMASK, NULL, &sig_act.sa_mask))
    {
        SE_TRACE(SE_TRACE_WARNING, "%s\n", strerror(errno));
    }
    else
    {
        sigdelset(&sig_act.sa_mask, SIGSEGV);
        sigdelset(&sig_act.sa_mask, SIGFPE);
        sigdelset(&sig_act.sa_mask, SIGILL);
        sigdelset(&sig_act.sa_mask, SIGBUS);
        sigdelset(&sig_act.sa_mask, SIGTRAP);
    }

    ret = sigaction(SIGSEGV, &sig_act, &g_old_sigact[SIGSEGV]);
    if (0 != ret) abort();
    ret = sigaction(SIGFPE, &sig_act, &g_old_sigact[SIGFPE]);
    if (0 != ret) abort();
    ret = sigaction(SIGILL, &sig_act, &g_old_sigact[SIGILL]);
    if (0 != ret) abort();
    ret = sigaction(SIGBUS, &sig_act, &g_old_sigact[SIGBUS]);
    if (0 != ret) abort();
    ret = sigaction(SIGTRAP, &sig_act, &g_old_sigact[SIGTRAP]);
    if (0 != ret) abort();
}

//trust_thread is saved at stack for ocall.
#define enter_enclave __morestack

extern "C" int enter_enclave(const tcs_t *tcs, const long fn, const void *ocall_table, const void *ms, CTrustThread *trust_thread);

extern "C" int stack_sticker(unsigned int proc, sgx_ocall_table_t *ocall_table, void *ms, CTrustThread *trust_thread, tcs_t *tcs);

void* get_vdso_sym(const char* vdso_func_name) 
{
    void *ret = NULL;

    uint8_t* vdso_address = (uint8_t*)getauxval(AT_SYSINFO_EHDR);
    if(vdso_address == NULL)
    {
        return ret;
    }

    auto elf64_header = (Elf64_Ehdr*)vdso_address;
    auto section_header = (Elf64_Shdr*)(vdso_address + elf64_header->e_shoff);
    auto sh_num = elf64_header->e_shnum;
    char* dynstr = 0;
    auto dynsym_header = section_header[0];
    auto found = false;
    auto& section_name_string = section_header[elf64_header->e_shstrndx];

    for (int i = 0; i < sh_num; i++) {
        auto& sc_header = section_header[i];
        auto sc_name = (char*)(vdso_address + section_name_string.sh_offset + sc_header.sh_name);
        if (strcmp(sc_name, ".dynstr") == 0) {
            dynstr = (char*)(vdso_address + sc_header.sh_offset);
        }

        if (strcmp(sc_name, ".dynsym") == 0) {
            dynsym_header = sc_header;
            found = true;
        }

        if(dynstr != NULL && found == true){
            for (unsigned int si = 0; si < (dynsym_header.sh_size/dynsym_header.sh_entsize); si++) {
                    auto &sym = ((Elf64_Sym*)(vdso_address + dynsym_header.sh_offset))[si];
                    auto vdname = dynstr + sym.st_name;
                    if (strcmp(vdname, vdso_func_name) == 0) {
                        ret = (vdso_address + sym.st_value);
                        break;
                    }
            }
            break;
        }
    }

    return ret;
}

static int sgx_urts_vdso_handler(long rdi, long rsi, long rdx, long ursp, long r8, long r9,
            struct sgx_enclave_run *run)
{   
    UNUSED(rdx);
    UNUSED(ursp);
    UNUSED(r8);
    UNUSED(r9);
    if(run->function == SE_ERESUME)
    {
        //need to handle exception here
        __u64 *user_data = (__u64*)run->user_data;
        CTrustThread* trust_thread = reinterpret_cast<CTrustThread *>(user_data[1]);
        void *ocall_table = reinterpret_cast<void *>(user_data[0]);
        if(trust_thread == NULL)
        {
            run->user_data = SGX_ERROR_UNEXPECTED;
            return 0;
        }

        CEnclave *enclave = trust_thread->get_enclave();
        if(enclave == NULL)
        {
            run->user_data = SGX_ERROR_UNEXPECTED;
            return 0;
        }
        char v_ts[64], v_pfd[224];
        vdso_urts_time_str(v_ts, sizeof v_ts);
        if (run->exception_vector == SGX_PF_EXCEPTION_VECTOR) {
            vdso_pf_error_decode((uint32_t)run->exception_error_code, v_pfd, sizeof v_pfd);
        } else {
            v_pfd[0] = 0;
        }
        if (run->exception_vector == SGX_PF_EXCEPTION_VECTOR)
            {
                const uint32_t page_shift = get_pf_page_shift_for_enclave(enclave);
                SE_TRACE(SE_TRACE_WARNING,
                         "[urts vDSO] SE_ERESUME: #PF (MUSE/enclave_ptr prep) "
                         "leaf=%s(0x%x) %s enclaveId=0x%llx tcs=0x%llx fault=0x%llx vector=%s dec=%u %s page_shift=%u\n",
                         vdso_enclu_leaf_name(run->function), (unsigned)run->function, v_ts,
                         (unsigned long long)enclave->get_enclave_id(),
                         (unsigned long long)run->tcs,
                         (unsigned long long)run->exception_addr,
                         vdso_x86_vector_brief((unsigned)run->exception_vector),
                         (unsigned)run->exception_vector, v_pfd, (unsigned)page_shift);
                const sgx_status_t prep_ret = prepare_enclave_ptr_page(
                    enclave, run->exception_addr, page_shift);
                if (prep_ret != SGX_SUCCESS)
                {
                    SE_TRACE(SE_TRACE_WARNING,
                             "[urts vDSO] MUSE block preparation failed; "
                             "fault=0x%llx shift=%u ret=0x%x\n",
                             (unsigned long long)run->exception_addr,
                             (unsigned)page_shift, prep_ret);
                    run->user_data = (__u64)prep_ret;
                    return 0;
                }
            }
        if(enclave->get_aex_notify() != true)
        {
            //directly use the original tcs
            unsigned int ret = do_ecall(ECMD_EXCEPT, ocall_table, NULL, trust_thread);
            SE_TRACE(SE_TRACE_WARNING,
                     "[urts vDSO] do_ecall(ECMD_EXCEPT) ret=0x%x aex=0 %s enclaveId=0x%llx tcs=0x%llx "
                     "vector=%s(%u) fault=0x%llx ex_err=0x%x %s out=%s\n",
                     ret, v_ts,
                     (unsigned long long)enclave->get_enclave_id(), (unsigned long long)run->tcs,
                     vdso_x86_vector_brief((unsigned)run->exception_vector),
                     (unsigned)run->exception_vector,
                     (unsigned long long)run->exception_addr,
                     (unsigned)run->exception_error_code,
                     (run->exception_vector == SGX_PF_EXCEPTION_VECTOR) ? v_pfd : "(N/A)",
                     (SGX_SUCCESS == ret) ? "return SE_ERESUME" : "user_data=ret, return 0");

            if(SGX_SUCCESS == ret)
            {
                return SE_ERESUME;
            }
            else
            {
                //for vDSO handler, we have to return error code to trts 
                //instead of calling old signal handler if registered
                run->user_data = (__u64)ret;
                return 0;
            }
        }
        else
        {
            /* AEX-Notify: kernel delivered AEX; URTS re-enters with SE_EENTER (see sgx_enclave_run) */
            if (run->exception_vector == SGX_PF_EXCEPTION_VECTOR) {
                SE_TRACE(SE_TRACE_WARNING,
                         "[urts vDSO] AEX-NOTIFY: #PF → return SE_EENTER | leaf=%s(0x%x) %s "
                         "enclaveId=0x%llx tcs=0x%llx fault=0x%llx vector=%s(%u) %s\n",
                         vdso_enclu_leaf_name(run->function), (unsigned)run->function, v_ts,
                         (unsigned long long)enclave->get_enclave_id(), (unsigned long long)run->tcs,
                         (unsigned long long)run->exception_addr,
                         vdso_x86_vector_brief((unsigned)run->exception_vector),
                         (unsigned)run->exception_vector, v_pfd);
            } else {
                SE_TRACE(SE_TRACE_DEBUG,
                         "[urts vDSO] AEX-NOTIFY: ex → return SE_EENTER | leaf=%s(0x%x) %s "
                         "enclaveId=0x%llx tcs=0x%llx fault/rip=0x%llx ex_vector=%s(%u) ex_err=0x%x (raw, non-#PF)\n",
                         vdso_enclu_leaf_name(run->function), (unsigned)run->function, v_ts,
                         (unsigned long long)enclave->get_enclave_id(), (unsigned long long)run->tcs,
                         (unsigned long long)run->exception_addr,
                         vdso_x86_vector_brief((unsigned)run->exception_vector),
                         (unsigned)run->exception_vector,
                         (unsigned)run->exception_error_code);
            }
            return SE_EENTER;
        }
    }
    else if(run->function == SE_EEXIT)
    {
        //return 0 for normal enclave ecall return
        //return EENTER after invoking proper ocall with runtime specific convention
        if(rdi == OCMD_ERET)
        {
            run->user_data = (__u64)rsi;
            return 0;
        }
        else
        {
            __u64 *user_data = (__u64*)run->user_data;
            CTrustThread* trust_thread = reinterpret_cast<CTrustThread *>(user_data[1]);
            if(trust_thread == NULL)
            {
                run->user_data = SGX_ERROR_UNEXPECTED;
                return 0;
            }

            sgx_ocall_table_t *ocall_table = reinterpret_cast<sgx_ocall_table_t *>(user_data[0]);
            auto status = stack_sticker((unsigned int )rdi, ocall_table, (void *)rsi,
                trust_thread, trust_thread->get_tcs());
            if(status == (int)SE_ERROR_READ_LOCK_FAIL)
            {
                SE_TRACE(SE_TRACE_WARNING,
                         "ECMD_INIT_ENCLAVE debug: signal path observed SE_ERROR_READ_LOCK_FAIL during OCall return, propagating ENCLAVE_LOST\n");
                run->user_data = SE_ERROR_READ_LOCK_FAIL;
                return 0;
            }
            //move the ocall return result to rsi and set rdi to ECMD_ORET for ocall return to trts
            __asm__ __volatile__("mov $0, %%rsi\n"
                    "movl %0, %%esi\n"
                    "mov %1, %%rdi\n"
                    :
                    :"r"(status),"i"(ECMD_ORET)
                    :"rsi","rdi");
            return SE_EENTER;
        }
    }
    else if(run->function == SE_EENTER)
    {
        //enclave may lose EPC context due to power events
        SE_TRACE(SE_TRACE_WARNING,
                 "ECMD_INIT_ENCLAVE debug: vdso/signal path converted SE_EENTER handling into SGX_ERROR_ENCLAVE_LOST\n");
        run->user_data = SGX_ERROR_ENCLAVE_LOST;
        return 0;
    }
    
    return 0;
}

static void __attribute__((constructor)) vdso_detector(void)
{
#ifdef SE_SIM
    vdso_sgx_enter_enclave = NULL;
#else  
    if(vdso_sgx_enter_enclave == NULL)
    {
        vdso_sgx_enter_enclave = (vdso_sgx_enter_enclave_t)get_vdso_sym("__vdso_sgx_enter_enclave");
    }
#endif
}


int do_ecall(const int fn, const void *ocall_table, const void *ms, CTrustThread *trust_thread)
{
    int status = SGX_ERROR_UNEXPECTED; 

#ifdef SE_SIM
    CEnclave* enclave = trust_thread->get_enclave();
    //check if it is current pid, it is to simulate fork() scenario on HW
    sgx_enclave_id_t eid = enclave->get_enclave_id();
    if((pid_t)(eid >> 32) != getpid())
        return SGX_ERROR_ENCLAVE_LOST;
#endif
    
    tcs_t *tcs = trust_thread->get_tcs();
    
    if(vdso_sgx_enter_enclave == NULL)
    {
        status = enter_enclave(tcs, fn, ocall_table, ms, trust_thread);
    }
    else
    {
        struct sgx_enclave_run run;
        memset(&run, 0, sizeof(run));
        __u64 user_data[2] = {0};
        user_data[0] = (__u64)ocall_table;
        user_data[1] = (__u64)trust_thread;
        run.tcs = (__u64)tcs;
        run.user_handler = (__u64)sgx_urts_vdso_handler;
        run.user_data = (__u64) user_data;
        int ret = vdso_sgx_enter_enclave_wrapper((unsigned long)fn, (unsigned long)ms, (unsigned long)ocall_table, SE_EENTER,
            0, 0, &run);
        if(ret == 0)
        {
            status = (int)run.user_data;
        }
        else
        {
            status = SGX_ERROR_UNEXPECTED;
        }
    }
    
    return status;
}

int do_ocall(const bridge_fn_t bridge, void *ms)
{
    int error = SGX_ERROR_UNEXPECTED;

    error = bridge(ms);

    return error;
}
