SECTIONS
{
    .sgx_core ALIGN(0x1000):
    {
        *(.sgx_core*)
        *(.text*)
        *(.nipx*)
    }
    .sgx_eager_data ALIGN(0x1000) :
    {
        KEEP(*(.sgx_eager_data*))
        . = ALIGN(0x1000);
    }
    .sgx_muse_data ALIGN(0x1000) :
    {
        KEEP(*(.sgx_muse_data*))
        . = ALIGN(0x1000);
    }
    .sgx_dumm ALIGN(0x1000) :
    {
        *(.sgx_dumm*)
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