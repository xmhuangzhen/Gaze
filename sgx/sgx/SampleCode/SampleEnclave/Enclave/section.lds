SECTIONS
{
    . = 0xc000;
    .sgx_muse ALIGN(0x1000) :
    {
        /*
        * __user_text_start = .;
        * Enclave/Enclave.o(.text*)
        * Enclave/Enclave_t.o(.text*)
        * __user_text_end = .;
        */
        /* End of .sgx_muse: pad so the section's loaded size (and LMA) end on a 4K boundary. */
        . = ALIGN(0x1000);
        __sgx_muse_end = .;
    }
    .sgx_core ALIGN(0x4000):
    {
        *(.text*)
        *(.nipx*)
    }
} INSERT BEFORE .text;
SECTIONS
{
    .sgx_hash ALIGN(0x1000) :
    {
        __user_text_start = .;
        __user_text_end = .;
    }
} INSERT AFTER .bss;

/* This script collects all user functions into the custom section, while leaving lib functions from SDK in .sgx_core */
/* Usage: Add -Wl,-T,section.lds to the linking options */