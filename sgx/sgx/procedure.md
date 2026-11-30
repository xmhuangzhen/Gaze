# Procedures

- Make preparation
  - /* (changed .gitmodules) */

- Parser
  - ./psw/urts/parser/elfparser
  - /* add m_core_section, m_hash_section. */

- Loader
  - build_sections: (normal path) 
  - example: (build_mage_sections) first skip, then build
  - build_core_sections and build_hash_sections: same way, not skip
  - TODO: the rest muse sections not adding, invoking load_enclave error?
    - 
- Sign_tool 
  - cmd (GENHASH) 
    - build the per-page hash value, write to copied output file
    - TODO: update Makefile, test GENHASH
    
- Source Code Changes
  - 1. /psw/urts/linux/enter_enclave.S /* .section .sgx_core */
  - 2. reserved muse_sections per page hash /* .section .sgx_hash*/ (continuous last section, like mage) 
    
  
- make sdk
  - make sdk_install_pkg
  - install in /data1/cjh
  - source /data1/cjh/sgxsdk/environment


## Current work

- Upd makefile to support GENHASH
- Debug load error
- Test Hash


## Problems

- page_fault_handler

  - reading [sgx_aex_flow](https://notes.sjtu.edu.cn/-CTJLy9kS3iQaPeIYXLaUw) section AEX 

  - where? 

- muse_sections: all except core and hash hash_section

- user include
  - enclave_sections.h, used in sgx_sign_tool
    - placed in common/inc (like mage.h)
    - future develope folder placeholder: sdk/sections
- enclave sign INVALID_ENCLAVE_ERROR error
  - makefile cmd: /data1/cjh/sgxsdk/bin/x64/sgx_sign sign -key Enclave/Enclave_private_test.pem -enclave enclave.so -out enclave.signed.so -config Enclave/Enclave.config.xml
  - open debug options
    - [developer guides page 23](https://download.01.org/intel-sgx/latest/linux-latest/docs/Intel%20SGX%20Developer%20Reference%20for%20Linux%20OS.pdf)
    -  the <DisableDebug> configuration parameter should to 0 in config.xml
    - Debug parameter to 1 in the sgx_create_enclave(…) that creates the enclave.
  - No debugging symbols found in /data1/cjh/enclave-quickstart/sdk/sign_tool/SignTool/sgx_sign
    - rebuild sdk with $DEBUG=1$
    - sdk_install_pkg 
- .sgx_core not found
  - it's in urts (OUTSIDE Enclave)
  - inside enclave EENTER execution chain
    - URTS sets up AEP and issues EENTER
    - tRTS
      - enter_enclave(),do_init_enclave(),  do_oret() sdk/trts/trts_nsp.cpp
      - do_ecall() sdk/trts/trts_ecall.cpp
      - trts_handle_exception() sdk/trts/trts_veh.cpp select the actual action
      - Enclave EEXIT returns to URTS glue, runs sgx_ocall, then re-EENTER to resume


- hash not found
  - makefile.source 
    - sgx_sections:  libsgx_sections.a
    - like mage chagne sdk/Makefile.source, sdk/section/Makefile, sdk/Makefile.opt_lib(not found?)
    - .sgx_hash[get_section elfparser.cpp:82] section [0] : sh_addr = 0, sh_size = 0, sh_offset = 0, sh_name = 0
      - BOM: linux/installer/common/sdk/BOMs
        - copy .a library to target directory
        - [mage commit](https://github.com/donnod/linux-sgx-mage/commit/0ab3292142d8f1a25581548ab7c0ae550c010578#diff-4f035d05f4a53c37900f9154f70405332f8af7ff7caf98f2ac6652ef10288159)
      - --gc-section, unreferenced sections not included in .so

- clean: strange error
  - cmd : make sdk clean
  - error: make -C tlibcxx/ clean sdk/cpprt/linux/libunwind/config/missing: No such file or directory
  - make clean works.

## useful cmd

find ./external -name '*.sh' -print0 | xargs -0 chmod +x

- rebuild SDK and make SampleEnclave
  - make DEBUG=1 sdk_install_pkg >119build.log 2>&1 -j$(nproc) or (1.make sdk,2../linux/installer)
  - ./linux/installer/bin/sgx_linux_...
  - source /data1/cjh/debug/1.20/sgxsdk/environment
  - cd SampleCode/SampleEnclave
  - make >enclave.log 2>&1



