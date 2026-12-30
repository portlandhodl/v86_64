; M1 validation: enter long mode from reset and exercise 64-bit instructions.
; Loaded as a 64 KiB BIOS image at 0xF0000; reset entry at 0xFFFF0.
;
; Results are stored as qwords at 0x90000 (via r15); a magic byte 'K' is
; written to the serial port when done.

org 0xF0000

%define RESULTS 0x90000

[bits 16]
start16:
    cli

    ; --- build page tables: PML4 @0x1000, PDPT @0x2000, PD @0x3000 ---
    mov edi, 0x1000
    mov ecx, 0x1000          ; clear 0x1000..0x4FFF (16 KiB)
zero_tables:
    mov dword [edi], 0
    add edi, 4
    dec ecx
    jnz zero_tables

    mov dword [0x1000], 0x2007   ; PML4[0] -> PDPT, present+rw+user
    mov dword [0x2000], 0x3007   ; PDPT[0] -> PD, present+rw+user

    ; PD: 2 MiB pages, identity map 0..256 MiB (user+rw so ring 3 works)
    xor eax, eax
    mov edi, 0x3000
    mov ecx, 128
fill_pd:
    mov edx, eax
    shl edx, 21
    or  edx, 0x87              ; P|RW|US|PS
    mov [edi], edx
    mov dword [edi+4], 0
    inc eax
    add edi, 8
    dec ecx
    jnz fill_pd

    ; PD[256]: 2 MiB page at 0x20000000 (phys 0x200000), with the NX bit set
    mov dword [0x3000 + 256*8], 0x00200087
    mov dword [0x3000 + 256*8 + 4], 0x80000000  ; bit 63 = NX

    ; execute a stub in RAM at phys 0x7000 (retf) so that its page is known to
    ; the jit (entry points recorded), see test 71
    xor ax, ax
    mov es, ax
    mov byte [es:0x7000], 0xCB   ; retf
    call 0x0000:0x7000

    ; --- GDT at 0x800: null, 64-bit code (0x08), data (0x10) ---
    xor eax, eax
    mov edi, 0x800
    mov ecx, 6
zero_gdt:
    mov dword [edi], 0
    add edi, 4
    dec ecx
    jnz zero_gdt
    mov dword [0x808], 0x0000FFFF    ; code64: limit
    mov dword [0x80C], 0x00AF9A00    ; P|S|E|RW, G=1 L=1 D=0
    mov dword [0x810], 0x0000FFFF    ; data: limit
    mov dword [0x814], 0x00CF9200    ; P|S|RW, G=1 D=1

    a32 lgdt [gdt_ptr]           ; 32-bit addressing: label is above 64 KiB

    mov eax, cr4
    or  eax, 1 << 5              ; CR4.PAE
    or  eax, 1 << 9              ; CR4.OSFXSR (SSE state)
    or  eax, 1 << 10             ; CR4.OSXMMEXCPT
    mov cr4, eax

    mov ecx, 0xC0000080          ; IA32_EFER
    rdmsr
    or  eax, 0x100 | 0x800       ; EFER.LME | EFER.NXE
    wrmsr

    mov eax, 0x1000
    mov cr3, eax

    mov eax, cr0
    or  eax, 0x80000001          ; CR0.PE|CR0.PG
    mov cr0, eax

    ; far jump into 64-bit code segment (32-bit operand in 16-bit segment)
[bits 16]
    jmp dword 0x08:longmode

[bits 64]
longmode:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov rsp, 0x80000
    mov r15, RESULTS

    ; ======== test 0: mov r64, imm64 (REX.W B8) ========
    mov rax, 0x1122334455667788
    mov [r15 + 0*8], rax

    ; ======== test 1: mov r8, imm64 + add r64 ========
    mov r8, 0x1111111111111111
    add rax, r8                  ; 0x2233445566778899
    mov [r15 + 1*8], rax

    ; ======== test 2: 32-bit op zero-extends ========
    mov rax, -1
    mov eax, 0x89ABCDEF          ; rax = 0x0000000089ABCDEF
    mov [r15 + 2*8], rax

    ; ======== test 3: add flags + jo ========
    mov rax, 0x7FFFFFFFFFFFFFFF
    add rax, 1                   ; OF=1, SF=1
    mov rax, 0
    jo  t3_of
    mov rax, 0xDEAD
t3_of:
    mov [r15 + 3*8], rax         ; expect 0xDEAD

    ; ======== test 4: sub + js ========
    mov rax, 5
    sub rax, 10                  ; negative
    mov rax, 0
    js  t4_neg
    mov rax, 0xFFFF
t4_neg:
    mov [r15 + 4*8], rax         ; expect 0

    ; ======== test 5/6: 8-bit REX registers (sil, r8b) ========
    mov rsi, 0x4142434445464748
    mov r8, 0xFF
    mov sil, 0x00                ; low byte of rsi
    mov r8b, 0x42
    mov [r15 + 5*8], rsi         ; 0x4142434445464700
    mov [r15 + 6*8], r8          ; 0x42

    ; ======== test 7: RIP-relative load/store ========
    mov rax, 0xCAFEBABEDEADBEEF
    mov [rel scratch], rax
    mov rax, 0
    mov rax, [rel scratch]
    mov [r15 + 7*8], rax

    ; ======== test 8: SIB with r8 base, r9 index ========
    mov r8, 0x90000
    mov r9, 2
    mov rax, 0x0123456789ABCDEF
    mov [r8 + r9*8 + 0x100], rax ; -> 0x90110
    mov rax, 0
    mov rax, [r8 + r9*8 + 0x100]
    mov [r15 + 8*8], rax

    ; ======== test 9/10: push/pop + call/ret ========
    mov rax, 0x1234567890ABCDEF
    push rax
    mov rax, 0
    pop  rax
    mov [r15 + 9*8], rax
    call sub1
    mov [r15 + 10*8], rax        ; expect 0x42

    ; ======== test 11-14: shifts ========
    mov rax, 1
    shl rax, 63
    mov [r15 + 11*8], rax        ; 0x8000000000000000
    shr rax, 60
    mov [r15 + 12*8], rax        ; 8
    mov rax, 0x8000000000000000
    sar rax, 63
    mov [r15 + 13*8], rax        ; -1
    mov rax, 0x0123456789ABCDEF
    mov cl, 8
    shl rax, cl
    mov [r15 + 14*8], rax        ; 0x23456789ABCDEF00

    ; ======== test 15-18: imul/mul/div ========
    mov rax, 0x100000000
    mov rbx, 0x100000000
    imul rax, rbx                ; 2^64 wraps to 0, OF=1
    mov [r15 + 15*8], rax        ; 0
    mov rax, 0x100000000
    mul  rbx                     ; rdx:rax = 2^64 -> rdx=1 rax=0
    mov [r15 + 16*8], rdx        ; 1
    mov rdx, 0
    mov rax, 0x123456789ABCDEF0
    mov rbx, 0x100
    div  rbx
    mov [r15 + 17*8], rax        ; 0x123456789ABCDE
    mov [r15 + 18*8], rdx        ; 0xF0

    ; ======== test 19-21: movsxd / movzx / movsx ========
    mov dword [rel scratch], 0x80000001
    movsxd rax, dword [rel scratch]
    mov [r15 + 19*8], rax        ; 0xFFFFFFFF80000001
    movzx rax, byte [rel scratch]
    mov [r15 + 20*8], rax        ; 1
    movsx rax, byte [rel scratch]
    mov [r15 + 21*8], rax        ; 1

    ; ======== test 22-25: xchg + bswap + inc/dec ========
    mov rax, 0x1111
    mov rbx, 0x2222
    xchg rax, rbx
    mov [r15 + 22*8], rax        ; 0x2222
    mov rax, 0x0123456789ABCDEF
    bswap rax
    mov [r15 + 23*8], rax        ; 0xEFCDAB8967452301
    mov rax, 0xFFFFFFFFFFFFFFFF
    inc rax                      ; 0, ZF=1
    mov rbx, 0
    jz t23_z
    mov rbx, 1
t23_z:
    mov [r15 + 24*8], rbx        ; 0
    mov eax, 0xFFFFFFFF
    inc eax                      ; 32-bit inc in long mode
    mov [r15 + 25*8], rax        ; 0

    ; ======== test 26: lea64 RIP-relative ========
    lea rax, [rel scratch]
    mov rbx, [rel scratch_ptr]   ; absolute address of scratch
    sub rax, rbx
    mov [r15 + 26*8], rax        ; expect 0

    ; ======== test 27: loop (RCX) ========
    mov rcx, 5
    xor rax, rax
t27_loop:
    add rax, 3
    loop t27_loop
    mov [r15 + 27*8], rax        ; 15

    ; ======== test 28: fs base via MSR ========
    mov r10, 0x70000
    mov rax, 0xAABBCCDD
    mov [r10], rax
    mov ecx, 0xC0000100          ; IA32_FS_BASE
    mov eax, 0x70000
    xor edx, edx
    wrmsr
    xor r10d, r10d
    mov rax, fs:[r10]
    mov [r15 + 28*8], rax        ; 0xAABBCCDD

    ; ======== test 29-32: and/or/xor/not/neg ========
    mov rax, 0xFF00FF00FF00FF00
    mov rbx, 0x0FF00FF00FF00FF0
    and rax, rbx
    mov [r15 + 29*8], rax        ; 0x0F000F000F000F00
    mov rbx, 0xF00000000000000F
    or  rax, rbx
    mov [r15 + 30*8], rax        ; 0xFF000F000F000F0F
    xor rax, rax
    not rax
    mov [r15 + 31*8], rax        ; -1
    neg rax
    mov [r15 + 32*8], rax        ; 1

    ; ======== test 33/34: cmp + setcc + cmov ========
    mov rax, 100
    mov rbx, 200
    cmp rax, rbx
    setl al                      ; 1
    movzx rax, al
    mov [r15 + 33*8], rax        ; 1
    mov rax, 10
    cmovl rax, rbx               ; rax = 200
    mov [r15 + 34*8], rax        ; 200

    ; ======== test 35-38: cdqe/cqo, adc/sbb ========
    mov eax, 0x80000000
    cdqe
    mov [r15 + 35*8], rax        ; 0xFFFFFFFF80000000
    cqo                          ; rdx = -1
    mov [r15 + 36*8], rdx
    mov rax, 0xFFFFFFFFFFFFFFFF
    add rax, 1                   ; CF=1
    mov rax, 5
    adc rax, 0                   ; 6
    mov [r15 + 37*8], rax
    mov rax, 0
    stc
    sbb rax, -1                  ; 0 - (-1) - 1 = 0
    mov [r15 + 38*8], rax

    ; ======== test 47-49: cmpxchg16b ========
    mov rax, 0x1111111111111111
    mov rdx, 0x2222222222222222
    mov rbx, 0x3333333333333333
    mov rcx, 0x4444444444444444
    mov r10, 0xAAAA2222BBBB1111
    mov [rel cx16_scratch], r10
    cmpxchg16b [rel cx16_scratch]    ; mismatch: rdx:rax <- mem, ZF=0
    mov [r15 + 47*8], rax            ; 0xAAAA2222BBBB1111
    mov [r15 + 48*8], rdx            ; 0
    ; now rdx:rax match memory: exchange rcx:rbx into memory
    mov rbx, 0x5555555555555555
    mov rcx, 0x6666666666666666
    cmpxchg16b [rel cx16_scratch]
    setz al
    movzx rax, al
    mov [r15 + 49*8], rax            ; 1 (ZF set on exchange)
    mov rax, [rel cx16_scratch]
    mov [r15 + 50*8], rax            ; 0x5555555555555555

    ; ======== test 44/45: demand paging through a #PF handler ========
    ; build the IDT (one entry: vector 14 = #PF, 64-bit interrupt gate)
    mov rdi, 0x6000
    mov ecx, 0x100
    xor eax, eax
.idt_zero:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .idt_zero
    mov rax, pf_handler
    mov rdi, 0x6000 + 14*16
    mov word [rdi], ax                  ; offset 15:0
    mov word [rdi + 2], 0x08            ; selector
    mov byte [rdi + 4], 0x00            ; reserved
    mov byte [rdi + 5], 0x8E            ; P|dpl0|interrupt gate
    shr rax, 16
    mov word [rdi + 6], ax              ; offset 31:16
    shr rax, 16
    mov qword [rdi + 8], rax            ; offset 63:32
    lidt [rel idt_ptr]

    ; the page at phys 0x800000 contains a marker (identity-mapped via 2MiB page)
    mov rax, 0x123456789ABCDEF
    mov [abs 0x800000], rax

    ; fault on the unmapped 0x40000000; the handler maps it and iretq re-runs
    mov rax, [abs 0x40000000]
    mov [r15 + 44*8], rax            ; 0x123456789ABCDEF

    ; ======== test 46: NX fault ========
    ; the 2MiB page at 0x20000000 (phys 0x200000) is mapped NX in the PD; the
    ; #PF handler resumes directly after the "call" (nothing on an NX page can
    ; ever execute)
    mov rax, 0xDEAD
    push after_nx
    jmp 0x20000000                     ; faults on instruction fetch
after_nx:
    add rsp, 8                         ; discard the fake return address
    mov [r15 + 51*8], rax              ; 0xDEAD

    ; ======== test 142-150: pop m64 restart after #PF, xchg r8/rax operand sizes ========
    jmp t142_far                     ; out of line: no room left before 0x1F00
t142_back:

    ; ======== test 52: movq xmm8 <-> r64 (REX.W+R, REX.W+B) ========
    mov rax, 0xDEC0DE1122334455
    movq xmm8, rax
    xor rbx, rbx
    movq rbx, xmm8
    mov [r15 + 52*8], rbx            ; 0xDEC0DE1122334455

    ; ======== test 53: movdqa xmm10, xmm9 + por xmm10, xmm11 (high regs) ========
    movq xmm9, rax
    mov rcx, 0x0000FFFF0000FFFF
    movq xmm11, rcx
    movdqa xmm10, xmm9
    por xmm10, xmm11                 ; xmm10 = 0xDEC0FFFF2233FFFF
    movq rbx, xmm10
    mov [r15 + 53*8], rbx

    ; ======== test 54/55: movdqu to/from memory, psrldq ========
    movq xmm12, rax
    movdqu [rel fx_area], xmm12      ; low qword = 0xDEC0DE1122334455
    mov [rel fx_area + 8], rcx       ; high qword = 0x0000FFFF0000FFFF
    movdqu xmm14, [rel fx_area]
    movq rbx, xmm14
    mov [r15 + 54*8], rbx            ; 0xDEC0DE1122334455
    psrldq xmm14, 8
    movq rbx, xmm14
    mov [r15 + 55*8], rbx            ; 0x0000FFFF0000FFFF

    ; ======== test 56/57: cvtsi2sd/cvtsi2ss with r64 + cvt back ========
    mov rbx, 0x123456789ABC
    cvtsi2sd xmm15, rbx              ; F2 REX.W 0F 2A
    cvttsd2si rdx, xmm15             ; F2 REX.W 0F 2C
    mov [r15 + 56*8], rdx            ; 0x123456789ABC
    mov rbx, -123456
    cvtsi2ss xmm15, rbx              ; F3 REX.W 0F 2A
    cvttss2si rdx, xmm15             ; F3 REX.W 0F 2C
    mov [r15 + 57*8], rdx            ; -123456

    ; ======== test 58: fxsave/fxrstor round trip saves xmm8-15 ========
    mov rax, 0xAAAA5555CCCC3333
    movq xmm14, rax
    fxsave [rel fx_area]
    pxor xmm14, xmm14                ; clobber
    fxrstor [rel fx_area]
    movq rbx, xmm14
    mov [r15 + 58*8], rbx            ; 0xAAAA5555CCCC3333

    ; ======== test 39-43: syscall/sysret round trip + swapgs ========
    ; set up IA32_STAR: kernel cs 0x08, user cs 0x18
    xor eax, eax
    mov edx, 0x00180008          ; star[47:32] = 0x08, star[63:48] = 0x18
    mov ecx, 0xC0000081          ; IA32_STAR
    wrmsr
    ; LSTAR = syscall_handler
    mov ecx, 0xC0000082          ; IA32_LSTAR
    mov eax, syscall_handler
    xor edx, edx
    wrmsr
    ; SFMASK: clear DF on syscall
    mov ecx, 0xC0000084          ; IA32_SFMASK
    mov eax, 0x400
    xor edx, edx
    wrmsr
    ; kernel gs base for swapgs
    mov ecx, 0xC0000102          ; IA32_KERNEL_GS_BASE
    mov eax, 0x1234000
    xor edx, edx
    wrmsr
    ; a marker qword at the kernel gs base
    mov rax, 0xFEEDFACEF00DF00D
    mov [abs 0x1234000], rax
    ; enable EFER.SCE
    mov ecx, 0xC0000080          ; IA32_EFER
    rdmsr
    or  eax, 1                   ; SCE
    wrmsr

    ; ======== test 59/60: SIB with REX.X index r12 (lea), r12 base ========
    ; `lea eax, [rcx + r12*2]` encodes SIB.index=4 with REX.X — r12 IS a valid
    ; index register (field 100 means "no index" only without REX.X)
    mov r12, 8
    xor ecx, ecx
    lea eax, [rcx + r12*2]           ; 0 + 8*2
    mov [r15 + 59*8], rax            ; 0x10
    ; r12 as SIB base via REX.B (base field 4 = rsp/r12)
    mov qword [abs 0x92000], 0xFACE
    mov r12, 0x92000 - 4
    mov rax, [r12 + 4]               ; reads [0x92000], SIB base=r12
    mov [r15 + 60*8], rax            ; 0xFACE

    ; ======== test 61/62: FS/GS/KERNEL_GS MSR addressing sanity ========
    mov ecx, 0xC0000101              ; IA32_GS_BASE
    mov rax, 0xA5A5DEAD
    xor edx, edx
    wrmsr
    rdmsr
    mov [r15 + 61*8], rax            ; 0xA5A5DEAD (read back of gs base)
    ; kernel gs base still holds its marker (separate MSR!):
    mov ecx, 0xC0000102              ; IA32_KERNEL_GS_BASE
    rdmsr
    mov [r15 + 62*8], rax            ; 0x1234000
    ; restore the user gs base (the swapgs test expects it swapped in/out)
    mov ecx, 0xC0000101              ; IA32_GS_BASE
    mov eax, 0x1234000               ; (same marker as the kernel gs base here)
    xor edx, edx
    wrmsr

    ; ======== test 63-66: rep stosq (qword memset on the rep fast path) ========
    ; poison the target buffer first
    lea rdi, [rel stos_buf]
    mov rcx, 16
    mov rax, 0xCCCCCCCCCCCCCCCC
    rep stosq
    mov rax, [rel stos_buf + 8]      ; poisoned value
    mov [r15 + 63*8], rax            ; 0xCCCCCCCCCCCCCCCC
    ; the real check: memset 8 qwords via rep stosq
    lea rdi, [rel stos_buf]
    mov rax, 0x1122334455667788
    mov rcx, 8
    rep stosq
    mov rax, [rel stos_buf + 56]     ; last qword written
    mov [r15 + 64*8], rax            ; 0x1122334455667788
    mov rax, [rel stos_buf + 64]     ; first qword past the range (untouched)
    mov [r15 + 65*8], rax            ; 0xCCCCCCCCCCCCCCCC
    lea rax, [rel stos_buf + 64]     ; rdi must have advanced by 8 qwords
    cmp rdi, rax
    sete al
    movzx rax, al
    mov [r15 + 66*8], rax            ; 1

    ; ======== test 67/68/69: TLB invalidation of a 64-bit mapping after PTE rewrite ========
    ; Build a 4 KiB PT at phys 0x6000 and map linear 0x3FE00000 -> phys 0x800000
    mov dword [abs 0x3000 + 511*8], 0x6007    ; PD[511] -> PT@0x6000 (P|RW|US)
    mov dword [abs 0x3000 + 511*8 + 4], 0
    mov dword [abs 0x6000], 0x00800007        ; PT[0] -> phys 0x800000, 4K
    mov dword [abs 0x6004], 0
    mov rax, [abs 0x3FE00000]                 ; warm TLB, content = marker at phys 0x800000
    mov [r15 + 67*8], rax                     ; 0x123456789ABCDEF
    mov rax, 0x0BADC0DEABAD1234
    mov [abs 0x900000], rax                   ; plant a new marker at phys 0x900000
    mov dword [abs 0x6000], 0x00900007        ; PT[0] now -> phys 0x900000
    mov dword [abs 0x6004], 0
    mov rax, cr3
    mov cr3, rax                              ; flush TLB
    mov rbx, [abs 0x3FE00000]
    mov [r15 + 68*8], rbx                     ; 0x0BADC0DEABAD1234 if flushed
    mov dword [abs 0x6000], 0x00800007
    invlpg [abs 0x3FE00000]                   ; selective invalidate
    mov rbx, [abs 0x3FE00000]
    mov [r15 + 69*8], rbx                     ; 0x123456789ABCDEF again

    ; cpuid 0x80000008: eax[7:0] = physical bits, eax[15:8] = linear bits
    mov eax, 0x80000008
    cpuid
    and eax, 0xFFFF
    mov [r15 + 70*8], rax                     ; 0x3024 (48 linear, 36 physical)

    ; ======== test 71: write to a page with jit entry points through an alias above 4 GiB ========
    ; PML4[1] aliases the low 1 GiB at 0x8000000000. Dirtying the jit page walks
    ; all tlb entries mapping it, including the high one, whose page number does
    ; not fit the tables for the low 4 GiB (and must not be truncated into them).
    mov dword [abs 0x1000 + 1*8], 0x2007
    mov rax, 0x8000007000
    mov rbx, [rax]                            ; warm the high tlb entry
    mov dword [rax + 0x100], 0x71717171
    mov ebx, [abs 0x7100]
    mov [r15 + 71*8], rbx                     ; 0x71717171

    ; ======== test 72-75: mov r, imm forms, in a loop so that they get jitted ========
    mov ecx, 200000
t72_loop:
    mov rax, -1
    mov eax, 0x12345678                       ; zero-extends
    mov rbx, 0x0008000000000123               ; movabs with bit 51
    mov rdx, -1
    mov dx, 0xBEEF
    mov rsi, -1
    mov ah, 0x5A                              ; legacy high byte register
    mov sil, 0x33                             ; REX byte register
    mov r9, -1
    mov r9b, 0x44
    mov r10, 0x100
    bsf r11, r10                              ; 0F BC: must not be taken for mov r, imm
    mov eax, 7
    mov edi, 7
    mov r12d, 9
    cmpxchg r12d, edi                         ; 0F B1 (eax != r12d: eax <- r12d)
    mov r13, rax
    mov eax, 0x12345678
    mov ah, 0x5A
    dec ecx
    jnz t72_loop
    mov [r15 + 77*8], r11                     ; 8
    mov [r15 + 78*8], r13                     ; 9

    mov [r15 + 72*8], rax                     ; 0x5A78 in the low word: 0x12345A78
    mov [r15 + 73*8], rbx
    mov [r15 + 74*8], rdx                     ; 0xFFFFFFFFFFFFBEEF
    mov [r15 + 75*8], rsi                     ; 0xFFFFFFFFFFFFFF33
    mov [r15 + 76*8], r9                      ; 0xFFFFFFFFFFFFFF44

    ; ======== test 79: conditional jumps after cmp/test/add/and, jitted (hot loop) ========
    xor r13, r13
    mov ecx, 200000
t79_loop:
    mov rax, rcx
    sub rax, 100000
    cmp rax, 7
    jl t79_1
    add r13, 1
t79_1:
    cmp eax, -3
    jbe t79_2
    add r13, 0x100
t79_2:
    test rax, rax
    js t79_3
    add r13, 0x10000
t79_3:
    mov rdx, 0x8000000000000000
    cmp rdx, rax
    jo t79_4
    add r13, 0x1000000
t79_4:
    add rax, -5
    jb t79_5
    mov rdx, 1 << 32
    add r13, rdx
t79_5:
    mov r8d, eax
    and r8d, 0xff
    jle t79_6
    mov rdx, 1 << 40
    add r13, rdx
t79_6:
    dec ecx
    jnz t79_loop
    mov [r15 + 79*8], r13

    ; ======== test 80: imul/shl/shr/sar/setcc/cmovcc, jitted (hot loop) ========
    xor r13, r13
    mov ecx, 100000
    mov rdx, 0x9E3779B97F4A7C15
t80_loop:
    mov rax, rcx
    imul rax, rdx
    mov rbx, rax
    shr rbx, 7
    xor r13, rbx
    mov rbx, rax
    shl rbx, 13
    add r13, rbx
    mov rbx, rax
    sar rbx, 9
    xor r13, rbx
    imul ebx, ecx, -7
    add r13, rbx
    mov r8, rax
    shl r8, 1
    jnc t80_1
    add r13, 3
t80_1:
    mov r9, 5
    mov r10, 9
    mov r11, 0
    cmp ecx, 50000
    cmovl r9, r10
    setge r11b
    add r13, r9
    shl r11, 4
    add r13, r11
    mov r12, -1
    cmp ecx, 0
    cmovl r12d, ecx
    add r13, r12
    dec ecx
    jnz t80_loop
    mov [r15 + 80*8], r13

    ; ======== test 81: rotates, shifts by cl, inc/dec cf, not/neg, movsxd, cdqe/cqo, bswap,
    ; xchg, indirect call/jmp, nops, jitted (hot loop) ========
    xor r13, r13
    mov ecx, 100000
    mov r14, 0x9E3779B97F4A7C15
t81_loop:
    mov rax, rcx
    imul rax, r14
    mov rsi, rax
    mov rbx, rax
    rol rbx, 13
    xor r13, rbx
    mov ebx, eax
    ror ebx, 7
    add r13, rbx
    mov rbx, rax
    shl rbx, cl
    xor r13, rbx
    mov ebx, eax
    shr ebx, cl
    add r13, rbx
    xor r8d, r8d
    cmp rcx, 50000
    inc r8
    adc r13, r8
    mov rbx, rax
    not rbx
    xor r13, rbx
    mov rbx, rax
    neg rbx
    add r13, rbx
    movsxd r9, eax
    add r13, r9
    db 0x44, 0x63, 0xD0                       ; 63 without REX.W: mov r10d, eax
    add r13, r10
    cdqe
    xor r13, rax
    mov rax, rsi
    cqo
    add r13, rdx
    mov rbx, rsi
    bswap rbx
    xor r13, rbx
    mov ebx, esi
    bswap ebx
    add r13, rbx
    mov r11, rsi
    mov r12, rcx
    xchg r11, r12
    add r13, r11
    nop
    db 0x0F, 0x1F, 0x44, 0x00, 0x00           ; nop dword [rax + rax]
    db 0xF3, 0x0F, 0x1E, 0xFA                 ; endbr64
    lea rbx, [rel t81_after_jmp]
    jmp rbx
    hlt
t81_after_jmp:
    mov rax, rsi
    lea rbx, [rel t81_func]
    call rbx
    add r13, rax
    dec ecx
    jnz t81_loop
    mov [r15 + 81*8], r13

    ; ======== test 82: inc at a block start keeps cf for a following adc (hot loop) ========
    xor r13, r13
    mov ecx, 100000
t82_loop:
    mov eax, ecx
    and eax, 1
    jz t82_clear
    stc
    jmp t82_inc
t82_clear:
    clc
    jmp t82_inc
t82_inc:
    inc r8
    adc r13, 0                                ; +1 for odd counts
    inc r9
    cmp r9, 0                                 ; inc's cf is dead here
    dec ecx
    jnz t82_loop
    mov [r15 + 82*8], r13

    ; ======== test 83: adc/sbb, bt*, cmpxchg, xadd, pushf, jitted (hot loop) ========
    xor r13, r13
    mov ecx, 100000
    mov r14, 0x9E3779B97F4A7C15
t83_loop:
    mov rsi, rcx
    imul rsi, r14
    mov rax, rsi
    add rax, rax
    adc r13, rcx
    mov ebx, esi
    sub ebx, ecx
    mov r11, rsi
    sbb r11, 12345
    xor r13, r11
    mov rbx, rsi
    bt rbx, rcx
    adc r13, 0
    bts rbx, 5
    btr rbx, 60
    btc rbx, rcx
    add r13, rbx
    mov [r15 + 120*8], rsi
    bts qword [r15 + 120*8], 7
    btr qword [r15 + 120*8], 63
    add r13, [r15 + 120*8]
    mov [r15 + 120*8], rsi
    mov rax, rcx
    mov rbx, 77
    lock cmpxchg [r15 + 120*8], rbx
    add r13, rax
    add r13, [r15 + 120*8]
    mov rax, rsi
    cmpxchg [r15 + 120*8], rbx
    add r13, [r15 + 120*8]
    mov [r15 + 120*8], rcx
    mov rbx, rsi
    xadd [r15 + 120*8], rbx
    add r13, rbx
    add r13, [r15 + 120*8]
    mov rbx, 3
    mov rdx, rcx
    xadd rdx, rbx
    add r13, rdx
    add r13, rbx
    cmp rcx, 50000
    pushfq
    pop rbx
    and ebx, 0x8D5
    add r13, rbx
    dec ecx
    jnz t83_loop
    mov [r15 + 83*8], r13

    ; ======== test 85: imul cf/of for 32/64-bit, small and large operands, memory
    ; operand at a low address, jitted (hot loop) ========
    xor r13, r13
    mov ecx, 100000
    mov r14, 0x9E3779B97F4A7C15
t85_loop:
    mov eax, ecx
    imul eax, eax, 0x10001       ; overflows once ecx >= 0x8000
    pushfq
    pop rbx
    and ebx, 0x801
    add r13, rbx
    add r13, rax
    mov [r15 + 86*8], rcx
    mov eax, 0x7FFF
    imul eax, [r15 + 86*8]
    seto bl
    movzx ebx, bl
    add r13, rbx
    add r13, rax
    mov rax, rcx
    imul rax, rcx                ; both fit into 32 bits: no overflow
    seto bl
    movzx ebx, bl
    add r13, rbx
    add r13, rax
    mov rax, rcx
    imul rax, r14                ; large operand: overflows
    jno t85_1
    add r13, 7
t85_1:
    add r13, rax
    mov rdx, rcx
    shl rdx, 31                  ; doesn't fit into 32 bits, overflows for large rcx
    imul rdx, rdx, 3
    jc t85_2
    add r13, 11
t85_2:
    add r13, rdx
    mov rdx, rcx
    neg rdx
    imul rdx, [r15 + 86*8]       ; negative * positive, fits
    pushfq
    pop rbx
    and ebx, 0x801
    add r13, rbx
    add r13, rdx
    dec ecx
    jnz t85_loop
    mov [r15 + 85*8], r13
    mov qword [r15 + 86*8], 0

    ; ======== test 87: hot loop whose blocks are on two pages (jumps between them
    ; check the page mapping), jitted ========
    xor r13, r13
    mov ecx, 100000
    jmp t87_a
t87_done:
    mov [r15 + 87*8], r13

    ; ======== test 88: cf around inc/dec after add/sub (dead when cmp follows, live
    ; across mov reg/mem and lea), jitted ========
    xor r13, r13
    mov ecx, 100000
    mov [r15 + 88*8], rcx
t88_loop:
    mov eax, ecx
    add eax, 0xFFFF0000          ; cf set for ecx >= 0x10000
    inc ebx
    cmp ebx, ecx                 ; overwrites cf: the inc's saved cf is dead
    adc r13, 1
    mov edx, ecx
    sub edx, 50000               ; cf set for ecx < 50000
    dec ebx
    mov rax, [r15 + 88*8]        ; can fault: cf must be saved before it
    lea rsi, [rax + 1]
    mov rdi, rsi
    adc r13, rdi
    add r13, rbx
    dec ecx
    jnz t88_loop
    mov [r15 + 88*8], r13

    ; ======== test 89: registers written by string, sse and x87 instructions (which
    ; are interpreter calls in jitted code), jitted (hot loop) ========
    xor r13, r13
    mov ecx, 20000
    lea r12, [r15 + 0x2000]      ; scratch buffer at 0x92000
    fninit
t89_loop:
    mov r14, rcx
    mov rdi, r12
    mov rax, r14
    mov ecx, 4
    rep stosq                    ; rdi, rcx
    add r13, rdi
    add r13, rcx
    mov rsi, r12
    lea rdi, [r12 + 64]
    mov ecx, 32
    rep movsb                    ; rsi, rdi, rcx
    add r13, rsi
    add r13, rdi
    add r13, rcx
    lea rsi, [r12 + 64]
    lodsq                        ; rax, rsi
    add r13, rax
    add r13, rsi
    mov rdi, r12
    mov al, 0x55
    mov ecx, 16
    repne scasb                  ; rdi, rcx
    add r13, rcx
    add r13, rdi
    movq xmm0, r14
    paddq xmm0, xmm0
    movdqu [r12 + 128], xmm0
    movq rbx, xmm0               ; gpr destination
    add r13, rbx
    pmovmskb edx, xmm0
    add r13, rdx
    cvtsi2sd xmm1, r14
    cvttsd2si rsi, xmm1
    add r13, rsi
    mov [r12 + 192], r14
    fild qword [r12 + 192]
    fadd st0, st0
    fistp qword [r12 + 200]
    add r13, [r12 + 200]
    fnstsw ax
    and eax, 0x4700
    add r13, rax
    add r13, [r12 + 128]
    mov rcx, r14
    dec ecx
    jnz t89_loop
    mov [r15 + 89*8], r13
    jmp t81_done
t81_func:
    add rax, 1
    ret
t81_done:

    ; ======== test 90/91: sse3 addsubps, addsubpd and lddqu (unaligned) on high xmm regs ========
    movaps xmm9, [rel sse3_data]
    movaps xmm10, [rel sse3_data + 16]
    addsubps xmm9, xmm10             ; [1-0.5, 2+0.5, 3-0.5, 4+0.5]
    movq rbx, xmm9
    mov [r15 + 90*8], rbx            ; 2.5f:0.5f
    lddqu xmm13, [rel sse3_unaligned]
    addsubpd xmm13, xmm13            ; [1.5-1.5, 2.25+2.25]
    psrldq xmm13, 8
    movq rbx, xmm13
    mov [r15 + 91*8], rbx            ; 4.5

    ; ======== test 92-97: ssse3/sse4 in long mode: REX.W forms (pinsrq, pextrq, crc32 r64,
    ; pcmpestri with 64-bit lengths), crc32 with sil (REX byte register), xmm8-13.
    ; Expected values from running the same sequence on a host cpu.
    mov rax, 0x1122334455667788
    mov rcx, 0x99AABBCCDDEEFF00
    pinsrq xmm9, rax, 1               ; 66 REX.W 0F 3A 22
    pinsrq xmm9, rcx, 0
    pextrq r8, xmm9, 1                ; 66 REX.W 0F 3A 16 -> rax
    pextrd r9d, xmm9, 1               ; high dword of rcx, zero-extended
    mov r10, 0xFFFFFFFF12345678
    crc32 r10, rcx                    ; F2 REX.W 0F 38 F1
    mov sil, 0xA5
    mov r11d, 0xDEADBEEF
    crc32 r11d, sil                   ; F2 REX 0F 38 F0 (sil needs REX)
    movq xmm10, rax
    movq xmm11, rcx
    pshufb xmm10, xmm11               ; 66 REX 0F 38 00 on xmm10/11
    movq r12, xmm10
    mov rax, 5
    mov rdx, 0x100000000              ; |rdx| >= 16 only as a 64-bit length
    movdqa xmm12, xmm9
    movdqa xmm13, xmm9
    o64 pcmpestri xmm12, xmm13, 0x18  ; REX.W: lengths from rax/rdx; equal each, negative
    mov r13, rcx
    mov [r15 + 92*8], r8
    mov [r15 + 93*8], r9
    mov [r15 + 94*8], r10
    mov [r15 + 95*8], r11
    mov [r15 + 96*8], r12
    mov [r15 + 97*8], r13

    ; ======== test 98-100: locked 64-bit atomics (cmpxchg incl. 32-bit forms with a dirty rax,
    ; xadd, inc/dec/add/sub/or/and, xchg, cmpxchg16b, bts/btr): checksums of results and flags,
    ; expected values from running the same sequence on a host cpu
    ; atomic-op differential test; m = 16-byte aligned scratch (ATOM), checksum in r14 per group
    ; FOLD x: r14 = r14 * 31 + x ; flags folded via pushfq
%macro FOLD 1
    imul r14, r14, 31
    add r14, %1
%endmacro
%macro FOLDF 0
    pushfq
    pop r13
    and r13d, 0x8D5
    FOLD r13
%endmacro
    mov r12, 0x8000000000000000
    ; ---- group A: cmpxchg qword
    xor r14d, r14d
    lea rdi, [rel ATOM]
    mov qword [rdi], 0
    xor eax, eax
    mov rcx, r12
    lock cmpxchg [rdi], rcx          ; succeeds: [m] = HIGH
    FOLDF
    FOLD rax
    FOLD qword [rdi]
    xor eax, eax
    lock cmpxchg [rdi], rcx          ; fails: rax = HIGH
    FOLDF
    FOLD rax
    FOLD qword [rdi]
    mov rax, 0x0000000100000000
    mov qword [rdi], rax
    xor eax, eax
    lock cmpxchg [rdi], rcx          ; fails only on the upper half
    FOLDF
    FOLD rax
    FOLD qword [rdi]
    mov rax, -1
    mov qword [rdi], 0x12345678
    mov rax, 0xFFFFFFFF12345678
    mov ecx, 0xAAAA
    lock cmpxchg dword [rdi], ecx    ; 32-bit, equal (low half), rax upper half dirty
    FOLDF
    FOLD rax
    FOLD qword [rdi]
    mov rax, 0xFFFFFFFF00000001
    lock cmpxchg dword [rdi], ecx    ; 32-bit, not equal
    FOLDF
    FOLD rax
    FOLD qword [rdi]
    mov rbx, 0x5555
    mov rax, 0xFFFFFFFF00000777
    mov edx, 0x777
    cmpxchg ebx, edx                 ; register destination, 32-bit, not equal
    FOLDF
    FOLD rax
    FOLD rbx
    mov [r15 + 98*8], r14
    ; ---- group B: xadd / inc / dec / add / sub / or / and qword
    xor r14d, r14d
    mov rax, r12
    dec rax
    mov [rdi], rax                   ; HIGH - 1
    mov edx, 1
    lock xadd [rdi], rdx
    FOLDF
    FOLD rdx
    FOLD qword [rdi]
    mov rdx, -1
    lock xadd [rdi], rdx
    FOLDF
    FOLD rdx
    FOLD qword [rdi]
    mov qword [rdi], 1
    lock dec qword [rdi]
    FOLDF
    FOLD qword [rdi]
    lock dec qword [rdi]
    FOLDF
    FOLD qword [rdi]
    lock inc qword [rdi]
    FOLDF
    FOLD qword [rdi]
    mov [rdi], r12
    lock sub qword [rdi], 1
    FOLDF
    FOLD qword [rdi]
    lock add qword [rdi], 1
    FOLDF
    FOLD qword [rdi]
    lock or qword [rdi], 2
    FOLDF
    FOLD qword [rdi]
    lock and qword [rdi], -3
    FOLDF
    FOLD qword [rdi]
    mov edx, 7
    lock xadd dword [rdi + 4], edx
    FOLDF
    FOLD rdx
    FOLD qword [rdi]
    mov [r15 + 99*8], r14
    ; ---- group C: xchg, cmpxchg16b, bts/btr locked
    xor r14d, r14d
    mov rax, 0x1111222233334444
    xchg [rdi], rax
    FOLD rax
    FOLD qword [rdi]
    mov qword [rdi], 5
    mov qword [rdi + 8], 6
    mov eax, 5
    mov edx, 6
    mov ebx, 7
    mov ecx, 8
    lock cmpxchg16b [rdi]            ; equal
    FOLDF
    FOLD rax
    FOLD rdx
    FOLD qword [rdi]
    FOLD qword [rdi + 8]
    mov eax, 1
    mov edx, 2
    lock cmpxchg16b [rdi]            ; not equal
    FOLDF
    FOLD rax
    FOLD rdx
    lock bts qword [rdi], 63
    FOLDF
    FOLD qword [rdi]
    lock btr qword [rdi], 63
    FOLDF
    FOLD qword [rdi]
    mov [r15 + 100*8], r14

    ; ======== test 101-103: movhps, movlhps and movhpd (0F 16) into xmm8-15: these must
    ; write the high qword of the REX-extended register (they used to write past reg_xmm)
    mov rax, 0x0123456789ABCDEF
    mov rcx, 0xFEDCBA9876543210
    movq xmm10, rax
    push rcx
    movhps xmm10, [rsp]               ; REX.R 0F 16 /m
    pop rcx
    pextrq r8, xmm10, 1
    movq xmm2, rcx
    movq xmm15, rax
    movlhps xmm15, xmm2               ; REX.R 0F 16 /r
    pextrq r9, xmm15, 1
    movq r10, xmm15
    xor r9, r10
    mov rdx, 0x0F1E2D3C4B5A6978
    movq xmm8, rcx
    push rdx
    movhpd xmm8, [rsp]                ; 66 REX.R 0F 16 /m
    pop rdx
    pextrq r10, xmm8, 1
    mov [r15 + 101*8], r8
    mov [r15 + 102*8], r9
    mov [r15 + 103*8], r10

    ; ======== test 104: prefetch/prefetchw (0F 0D /r, memory forms) are hints and must not
    ; fault, including on unmapped addresses (chrome's memcpy uses prefetchw unconditionally)
    mov r8, 0x5052454654434821
    lea rsi, [r15 + 104*8]
    prefetch [rsi]                    ; 0F 0D /0
    prefetchw [rsi + 64]              ; 0F 0D /1
    db 0x0F, 0x0D, 0x16               ; 0F 0D /2 [rsi]
    db 0x0F, 0x0D, 0x3E               ; 0F 0D /7 [rsi]
    db 0x41, 0x0F, 0x0D, 0x0C, 0x30   ; REX.B 0F 0D /1 [r8 + rsi]: non-canonical address
    prefetchw [rel $ + 0x100]         ; rip-relative
    mov rax, 0x7FFF00000000
    prefetchw [rax]                   ; unmapped
    mov [r15 + 104*8], r8

    ; ======== test 105: mpx encodings (0F 1A, 0F 1B) are hint nops on cpus without mpx
    mov r9, 0x4D50582D4E4F5021
    lea rsi, [r15 + 105*8]
    db 0x66, 0x0F, 0x1A, 0x06         ; bndmov bnd0, [rsi]
    db 0x66, 0x0F, 0x1A, 0xC1         ; bndmov bnd0, bnd1
    db 0xF3, 0x0F, 0x1A, 0x06         ; bndcl bnd0, [rsi]
    db 0xF2, 0x0F, 0x1A, 0xC0         ; bndcu bnd0, rax
    db 0xF3, 0x0F, 0x1B, 0x06         ; bndmk bnd0, [rsi]
    db 0x0F, 0x1B, 0x06               ; bndstx [rsi], bnd0
    db 0x0F, 0x1A, 0x06               ; bndldx bnd0, [rsi]
    mov [r15 + 105*8], r9

    ; ======== test 106: bt/bts m64, imm8 mask the bit offset to 63 (only register offsets
    ; address a bit string); run hot so that both engines see it ========
    mov ecx, 3
t106_loop:
    xor r8, r8
    mov [rel bt_buf], r8
    mov [rel bt_buf + 8], r8
    bts qword [rel bt_buf], 100      ; sets bit 36 of the first qword
    bt  qword [rel bt_buf], 68       ; bit 4 of the first qword: cf = 0
    adc r8, [rel bt_buf]             ; 1 << 36
    mov r9, [rel bt_buf + 8]         ; 0 (a bit string offset would set bit 36 here)
    shl r9, 1
    add r8, r9
    bt  qword [rel bt_buf], 100      ; bit 36: cf = 1
    adc r8, 0
    dec ecx
    jnz t106_loop
    mov [r15 + 106*8], r8

    ; ======== test 107: a legacy prefix (here lock) after a REX prefix annuls it:
    ; 48 F0 01 06 is lock add dword [rsi], eax ========
    mov rax, 0x12345678FFFFFFFE
    mov [r15 + 107*8], rax
    lea rsi, [r15 + 107*8]
    mov rax, 0x100000003
    db 0x48, 0xF0, 0x01, 0x06

    ; ======== test 108: single-stepping armed by iretq in a hot loop (like a kernel returning
    ; to a ptrace'd task). Each pass returns with TF set to the instruction after a call (an
    ; entry point of compiled code), runs a few instructions (partly on another page) and clears
    ; TF again; the #DB handler counts the traps: 8 per pass (after nop, jmp, add, add, jmp,
    ; pushfq, and, popfq). Compiled code must not run (e.g. through module chaining) while TF
    ; is set ========
    mov rax, db_handler
    mov rdi, 0x6000 + 1*16
    mov word [rdi], ax                  ; offset 15:0
    mov word [rdi + 2], 0x08            ; selector
    mov byte [rdi + 4], 0x00            ; reserved
    mov byte [rdi + 5], 0x8E            ; P|dpl0|interrupt gate
    shr rax, 16
    mov word [rdi + 6], ax              ; offset 31:16
    shr rax, 16
    mov qword [rdi + 8], rax            ; offset 63:32
    mov qword [rel db_count], 0
    xor r13d, r13d                      ; first 40 passes without TF: get the loop compiled
    mov r12d, 40
t108_loop:
    call t108_iret_tf                   ; "returns" here through iretq (with TF if r13d != 0)
    nop
    jmp t108_far
t108_back:
    pushfq
    and qword [rsp], ~0x100
    popfq                               ; traps once more (TF was set when it started)
    dec r12d
    jnz t108_loop
    test r13d, r13d
    jnz t108_stepped
    inc r13d                            ; then 40 passes with TF
    mov r12d, 40
    jmp t108_loop
t108_stepped:
    mov rax, [rel db_count]
    mov [r15 + 108*8], rax
    jmp t108_done
t108_iret_tf:
    pop rax                             ; return address
    mov rdx, rsp
    mov ecx, ss
    push rcx
    push rdx
    pushfq
    test r13d, r13d
    jz t108_no_tf
    or qword [rsp], 0x100               ; TF
t108_no_tf:
    mov ecx, cs
    push rcx
    push rax
    iretq
t108_done:

    ; ======== test 109-111: data accesses to non-canonical addresses raise #GP(0), also when
    ; the address aliases (in bits 47:0) a canonical one whose page is in the tlb, in a hot loop
    ; so that both engines see it. PML4[511] aliases the low 1 GiB at 0xFFFFFF8000000000; the
    ; non-canonical 0x0000FF80xxxxxxxx and 0x0001000000xxxxxx differ from it and from a low
    ; page only in bits 63:48. The #GP handler resumes at r10 ========
    mov rax, gp_handler
    mov rdi, 0x6000 + 13*16
    mov word [rdi], ax                  ; offset 15:0
    mov word [rdi + 2], 0x08            ; selector
    mov byte [rdi + 4], 0x00            ; reserved
    mov byte [rdi + 5], 0x8E            ; P|dpl0|interrupt gate
    shr rax, 16
    mov word [rdi + 6], ax              ; offset 31:16
    shr rax, 16
    mov qword [rdi + 8], rax            ; offset 63:32
    mov dword [abs 0x1000 + 511*8], 0x2007
    mov qword [rel gp_count], 0
    mov qword [rel gp_error], 0
    mov rsi, 0xFFFFFF8000000000 + t109_data    ; canonical high-half alias
    mov rdi, 0x0000FF8000000000 + t109_data    ; non-canonical, same bits 47:0
    mov r9, 0x0001000000000000 + t109_data     ; non-canonical, bits 47:0 below 4 GiB
    xor r8d, r8d
    mov ecx, 40
t109_loop:
    add r8, [rsi]                       ; warm the tlb entry of the canonical alias
    lea r10, [rel t109_1]
    add r8, [rdi]                       ; #GP
t109_1:
    lea r10, [rel t109_2]
    mov [rdi], r8                       ; #GP
t109_2:
    lea r10, [rel t109_3]
    add r8, [r9]                        ; #GP
t109_3:
    dec ecx
    jnz t109_loop
    mov rax, [rel gp_count]
    mov [r15 + 109*8], rax
    mov [r15 + 110*8], r8
    mov rax, [rel gp_error]
    mov [r15 + 111*8], rax

    ; ======== test 112-119: natively compiled integer SSE (66 0F EF/EB/DB/D4, 6F, 7F) ========
    ; pxor reg, reg zeroes
    mov rax, 0x1122334455667788
    movq xmm5, rax
    movq xmm6, rax
    pxor xmm5, xmm6
    movq rbx, xmm5
    mov [r15 + 112*8], rbx           ; 0

    ; pxor with a memory operand, result stored back with movdqa (both halves)
    mov rax, 0xA5A5A5A5A5A5A5A5
    mov [rel sse_native_area], rax
    mov [rel sse_native_area + 8], rax
    movdqa xmm7, [rel sse_native_area]      ; both halves = 0xA5...
    mov rax, 0x0F0F0F0F0F0F0F0F
    mov [rel sse_native_area + 16], rax
    mov rax, 0x33CC33CC33CC33CC
    mov [rel sse_native_area + 24], rax
    pxor xmm7, [rel sse_native_area + 16]
    movdqa [rel sse_native_area + 16], xmm7
    mov rbx, [rel sse_native_area + 16]
    mov [r15 + 113*8], rbx           ; 0xAAAAAAAAAAAAAAAA
    mov rbx, [rel sse_native_area + 24]
    mov [r15 + 114*8], rbx           ; 0x6996699669966996

    ; paddq with a carry from the low qword into the high qword
    mov qword [rel sse_native_area], 0x2000
    mov qword [rel sse_native_area + 8], 1
    mov rax, 0xFFFFFFFFFFFFFFF8
    movq xmm13, rax
    paddq xmm13, [rel sse_native_area]
    movdqa [rel sse_native_area + 16], xmm13
    mov rbx, [rel sse_native_area + 16]
    mov [r15 + 115*8], rbx           ; 0x1FF8
    mov rbx, [rel sse_native_area + 24]
    mov [r15 + 116*8], rbx           ; 2

    ; movdqa register to register copy
    movdqa xmm14, xmm13
    movq rbx, xmm14
    mov [r15 + 117*8], rbx           ; 0x1FF8

    ; movdqa load and store crossing a page boundary (and unaligned)
    mov rax, 0x99AABBCCDDEEFF00
    mov [abs 0x92FF8], rax
    mov qword [abs 0x93000], 0
    movdqa xmm14, [abs 0x92FF8]
    movdqa [rel sse_native_area + 16], xmm14
    mov rbx, [rel sse_native_area + 16]
    mov [r15 + 118*8], rbx           ; 0x99AABBCCDDEEFF00
    movdqa [abs 0x92FF8], xmm13      ; store across the page boundary
    mov rbx, [abs 0x93000]
    mov [r15 + 119*8], rbx           ; 0

    ; ======== test 120-126: natively compiled SSE padd/shifts/shuffles/movaps ========
    ; paddd with per-lane wraparound (i32 lanes [0xFFFFFFFF, 1] + [2, 2] = [1, 3])
    mov rax, 0x00000001FFFFFFFF
    movq xmm5, rax                   ; high half zeroed by movq
    mov rax, 0x0000000200000002
    movq xmm6, rax
    paddd xmm5, xmm6
    movq rbx, xmm5
    mov [r15 + 120*8], rbx           ; 0x0000000300000001

    ; psrld by 3 then pslld by 4
    mov rax, 0x123456789ABCDEF0
    movq xmm5, rax
    psrld xmm5, 3
    movq rbx, xmm5
    mov [r15 + 121*8], rbx           ; 0x02468ACF13579BDE
    pslld xmm5, 4
    movq rbx, xmm5
    mov [r15 + 122*8], rbx           ; 0x2468ACF03579BDE0 (per-lane, bits don't cross)

    ; pshufd with imm 0x1B (lanes 3,2,1,0)
    mov rax, 0x1122334455667788
    mov [rel sse_native_area], rax
    mov rax, 0x99AABBCCDDEEFF00
    mov [rel sse_native_area + 8], rax
    movdqa xmm7, [rel sse_native_area]
    pshufd xmm8, xmm7, 0x1B
    movdqa [rel sse_native_area + 16], xmm8
    mov rbx, [rel sse_native_area + 16]
    mov [r15 + 123*8], rbx           ; 0x99AABBCCDDEEFF00
    mov rbx, [rel sse_native_area + 24]
    mov [r15 + 124*8], rbx           ; 0x1122334455667788

    ; punpcklqdq
    mov rax, 0x00000000AAAAAAAA
    movq xmm9, rax                   ; lo = 0xAAAAAAAA, hi = 0
    movq xmm10, rax
    punpcklqdq xmm9, xmm10           ; [lo, lo]
    movq rbx, xmm9
    mov [r15 + 125*8], rbx           ; 0xAAAAAAAA (low qword of [lo, lo])

    ; psrldq by 12
    mov rax, 0x131211100F0E0D0C
    mov [rel sse_native_area + 8], rax
    movdqa xmm11, [rel sse_native_area]
    psrldq xmm11, 12
    movq rbx, xmm11
    mov [r15 + 126*8], rbx           ; 0x0000000013121110

    ; ======== tests 127-141: natively compiled 8/16-bit shifts, cli and
    ; pshufb/palignr, in a hot loop so the jitted paths are validated ========
    mov r10d, 2000
t127_loop:
        ; ======== test 127-135: natively compiled 8/16-bit shifts ========
        ; shl r8 by a count larger than the operand: result 0, cf = 0
        mov bl, 0xFF
        shl bl, 9
        movzx rbx, bl
        mov [r15 + 127*8], rbx           ; 0
        ; cf after shl r8, 4 (bit 4 of 0xFF shifted out)
        mov bl, 0xFF
        shl bl, 4
        setc al
        movzx rbx, bl
        movzx rax, al
        shl rax, 8
        or  rbx, rax                     ; value 0xF0 in the low byte, cf in bit 8
        mov [r15 + 128*8], rbx           ; 0x1F0
        ; shr r16 by 12
        mov bx, 0x8765
        shr bx, 12
        movzx rbx, bx
        mov [r15 + 129*8], rbx           ; 0x8
        ; sar r8 with a count larger than the operand: sign fill, cf = sign
        mov bl, 0x80
        sar bl, 12
        movzx rbx, bl
        setc al
        movzx rax, al
        shl rax, 8
        or  rbx, rax
        mov [r15 + 130*8], rbx           ; 0x1FF
        ; sar r8, 3
        mov bl, 0x70
        sar bl, 3
        movzx rbx, bl
        mov [r15 + 131*8], rbx           ; 0x0E
        ; shl m16 by 20
        mov word [abs 0x92800], 0xABCD
        shl word [abs 0x92800], 20
        movzx rbx, word [abs 0x92800]
        mov [r15 + 132*8], rbx           ; 0
        ; D2: shl r8, cl with cl > 8 (masked to 5 bits)
        mov cl, 35
        mov bl, 0x41
        shl bl, cl
        movzx rbx, bl
        mov [r15 + 133*8], rbx           ; 0x08
        ; D3: shr r16, cl
        mov cl, 1
        mov bx, 0x8000
        shr bx, cl
        movzx rbx, bx
        mov [r15 + 134*8], rbx           ; 0x4000
        ; D0: sar r8, 1
        mov bl, 0xF0
        sar bl, 1
        movzx rbx, bl
        mov [r15 + 135*8], rbx           ; 0xF8

        ; mask all PIC interrupts: user mode runs with IF set below (test 84)
        mov al, 0xFF
        out 0x21, al
        out 0xA1, al

        ; ======== test 136: natively compiled cli (IF cleared at cpl 0, then sti) ========
        cli
        pushfq
        pop rax
        and rax, 0x200
        mov [r15 + 136*8], rax           ; 0 (IF clear)
        sti

        ; ======== test 137-141: natively compiled pshufb/palignr (register source) ========
        ; pshufb: selector = 02 81 0F 00 1F 04 80 06 | 07 08 09 0A 0B 0C 0D 0E,
        ; data = 0x10..0x1F
        mov rax, 0x0680041F000F8102
        mov [abs 0x92800], rax
        mov rax, 0x0E0D0C0B0A090807
        mov [abs 0x92800 + 8], rax
        movdqa xmm5, [abs 0x92800]
        mov rax, 0x1716151413121110
        mov [abs 0x92800 + 16], rax
        mov rax, 0x1F1E1D1C1B1A1918
        mov [abs 0x92800 + 24], rax
        movdqa xmm6, [abs 0x92800 + 16]
        pshufb xmm6, xmm5
        movdqa [abs 0x92800 + 16], xmm6
        mov rbx, [abs 0x92800 + 16]
        mov [r15 + 137*8], rbx
        mov rbx, [abs 0x92800 + 24]
        mov [r15 + 138*8], rbx
        ; palignr: dst = 0x10..0x1F, src = 0x00..0x0F, shift 5
        mov rax, 0x1716151413121110
        mov [abs 0x92800 + 16], rax
        mov rax, 0x1F1E1D1C1B1A1918
        mov [abs 0x92800 + 24], rax
        mov rax, 0x0706050403020100
        mov [abs 0x92800], rax
        mov rax, 0x0F0E0D0C0B0A0908
        mov [abs 0x92800 + 8], rax
        movdqa xmm7, [abs 0x92800 + 16]
        movdqa xmm8, [abs 0x92800]
        palignr xmm7, xmm8, 5
        movdqa [abs 0x92800 + 16], xmm7
        mov rbx, [abs 0x92800 + 16]
        mov [r15 + 139*8], rbx
        ; palignr with shift 17: entirely from the destination
        movdqa xmm7, [abs 0x92800 + 16]
        palignr xmm7, xmm8, 17
        movq rbx, xmm7
        mov [r15 + 140*8], rbx
        ; palignr with shift 40: zero
        palignr xmm7, xmm8, 40
        movq rbx, xmm7
        mov [r15 + 141*8], rbx
    dec r10d
    jnz t127_loop

    ; ======== test 153: movups xmm1, xmm0 in the store form (0F 11 /r, register operand) ========
    mov rax, 0x1122334455667788
    movq xmm0, rax
    pxor xmm1, xmm1
    db 0x0F, 0x11, 0xC1
    movq [r15 + 153*8], xmm1

    ; ======== test 154: palignr by more than 16 shifts in zeros ========
    movq xmm1, rax
    punpcklqdq xmm1, xmm1
    palignr xmm1, xmm0, 24           ; low half: the high half of xmm1, high half: 0
    movhlps xmm2, xmm1
    movq [r15 + 154*8], xmm2

    ; ======== test 155-157: which NaN sse arithmetic returns ========
    xorpd xmm0, xmm0
    divsd xmm0, xmm0                 ; invalid: the default NaN (negative)
    movsd [r15 + 155*8], xmm0
    mov rax, 0x7FF0000000001234      ; signaling NaN as the destination, quiet as the source
    movq xmm0, rax
    mov rax, 0xFFF8000000005678
    movq xmm1, rax
    addsd xmm0, xmm1                 ; the destination, quieted
    movsd [r15 + 156*8], xmm0
    movsd xmm2, xmm1
    mulsd xmm2, [r15 + 156*8]
    movsd [r15 + 157*8], xmm2

    ; ======== test 158: ucomisd flags (unordered, less, equal, greater) ========
    xor ebx, ebx
    mov eax, 1
    cvtsi2sd xmm3, eax
    mov eax, 2
    cvtsi2sd xmm4, eax
%macro t158_flags 2
    ucomisd %1, %2
    pushfq
    pop rax
    and eax, 0x45                    ; zf, pf, cf
    shl rbx, 8
    or rbx, rax
%endmacro
    t158_flags xmm3, xmm1
    t158_flags xmm3, xmm4
    t158_flags xmm3, xmm3
    t158_flags xmm4, xmm3
    mov [r15 + 158*8], rbx

    ; ======== test 159: cvttsd2si, in range and not (the integer indefinite value) ========
    mov rax, 0xC1E0000000000000      ; -2^31
    movq xmm5, rax
    cvttsd2si ebx, xmm5
    cvttsd2si rcx, xmm1              ; NaN
    xor rbx, rcx
    mulsd xmm4, xmm4
    cvttsd2si rcx, xmm4              ; 4
    add rbx, rcx
    mov [r15 + 159*8], rbx

    ; ======== test 160/161: 16-byte memory operand across a page boundary ========
    mov rax, 0x0102030405060708
    mov [abs qword 0x401FFFF8], rax
    mov rax, 0x1112131415161718
    mov [abs qword 0x40200000], rax
    mov dword [abs 0x5008], 0        ; unmap the second page: the #PF handler maps it again
    invlpg [abs 0x40200000]
    pxor xmm5, xmm5
    paddq xmm5, [abs 0x401FFFF8]     ; faults with cr2=0x40200000, then restarts
    movhlps xmm6, xmm5
    paddq xmm5, xmm6
    movq [r15 + 160*8], xmm5         ; the sum of both halves (not added twice)
    movups xmm6, [abs 0x401FFFF8]    ; mapped
    xorps xmm6, [abs 0x401FFFF8 - 8]
    movhlps xmm6, xmm6
    movq [r15 + 161*8], xmm6

    ; ======== test 162: conditions after ucomisd (unordered, less, equal, greater) ========
    xor ebx, ebx
%macro t162_conditions 2
    xor eax, eax
    ucomisd %1, %2
    jna %%not_a
    or eax, 1
%%not_a:
    ucomisd %1, %2
    jnae %%not_ae
    or eax, 2
%%not_ae:
    ucomisd %1, %2
    je %%not_ne
    or eax, 4
%%not_ne:
    ucomisd %1, %2
    jnp %%not_p
    or eax, 8
%%not_p:
    ucomisd %1, %2
    mov ecx, 0
    mov edx, 0
    mov esi, 0
    mov edi, 64
    setbe cl
    setnp dl
    cmovb esi, edi
    mov edi, 0
    adc edi, 0
    shl ecx, 4
    shl edx, 5
    shl edi, 7
    or eax, ecx
    or eax, edx
    or eax, esi
    or eax, edi
    shl rbx, 8
    or rbx, rax
%endmacro
    t162_conditions xmm3, xmm1
    t162_conditions xmm3, xmm4
    t162_conditions xmm3, xmm3
    t162_conditions xmm4, xmm3
    mov [r15 + 162*8], rbx

    ; ======== test 163: code at all offsets around the end of a page, which continues on a page
    ; that isn't physically contiguous ========
    mov edi, 0xA00000                ; the next physical page: int3
    mov ecx, 64
    mov al, 0xCC
    rep stosb
    mov dword [abs 0x5008], 0xC00087 ; 0x40200000 -> phys 0xC00000 (0x401FF000 is at 0x9FF000)
    invlpg [abs 0x40200000]
    xor ebx, ebx
    mov r8d, 1
t163_next_offset:
    call t163_copy
    mov r10d, 4
t163_loop:
    call r9
    imul rbx, rbx, 31
    add rbx, rax
    dec r10d
    jnz t163_loop
    inc r8d
    cmp r8d, t163_code_end - t163_code
    jne t163_next_offset
    mov [r15 + 163*8], rbx

    ; ======== test 164: page fault in the second half of an instruction ========
    mov dword [abs 0x5008], 0xA00087
    invlpg [abs 0x40200000]
    mov r8d, 9
    call t163_copy
    call r9
    call r9
    call r9
    mov dword [abs 0x5008], 0        ; the #PF handler maps it again
    invlpg [abs 0x40200000]
    call r9
    mov [r15 + 164*8], rax
    jmp t165

t163_copy:                           ; copy t163_code to r9 = 0x40200000 - r8
    mov esi, t163_code
    mov edi, 0x40200000
    sub rdi, r8
    mov r9, rdi
    mov ecx, t163_code_end - t163_code
    rep movsb
    ret
t163_code:
    mov ecx, 5
    mov rax, 0x0123456789ABCDEF
.loop:
    lea rax, [rax*2 + rcx + 0x12345678]
    test cl, 1
    jz .even
    xor rax, 0x5A5A5A5A
.even:
    dec ecx
    jnz .loop
    ret
t163_code_end:

    ; ======== test 165: remapping a page that has been read and written ========
    ; (this and the following tests are repeated, as the interpreter only leaves a short loop for
    ; compiled code after some iterations)
t165:
    mov r12d, 500
t165_repeat:
    mov qword [abs 0xA00100], 1
    mov qword [abs 0xC00100], 2
    xor ebx, ebx
    xor r8d, r8d
t165_loop:
    mov eax, 0xA00087
    mov ecx, 0xC00087
    test r8d, 1
    cmovnz eax, ecx
    mov [abs 0x5008], eax
    test r8d, 2
    jz t165_invlpg
    mov rax, cr3
    mov cr3, rax
    jmp t165_flushed
t165_invlpg:
    invlpg [abs 0x40200100]
t165_flushed:
    shl rbx, 4
    add rbx, [abs 0x40200100]
    mov [abs 0x40200108], r8
    mov rax, [abs 0x40200100]        ; the first accesses of a page take the slow path, these don't
    mov [abs 0x40200108], r8
    inc r8d
    cmp r8d, 8
    jne t165_loop
    shl rbx, 4
    add rbx, [abs 0xA00108]
    shl rbx, 4
    add rbx, [abs 0xC00108]
    dec r12d
    jnz t165_repeat
    mov [r15 + 165*8], rbx

    ; ======== test 166: writing to code in a page that is also written as data, directly and
    ; through an alias ========
    mov dword [abs 0x5008], 0xA00087 ; phys 0xB00000 is also at 0x40300000
    invlpg [abs 0x40300000]
    mov r12d, 500
t166_repeat:
    mov rax, 0x0000C300000000B8      ; mov eax, imm32; ret
    mov [abs 0xB00000], rax
    xor ebx, ebx
    mov r8d, 1
t166_loop:
    mov r9d, 0xB00000
    mov r10d, 0x40300000
    test r8d, 2                      ; two times each, as they share an entry of jit_tlb
    cmovnz r9, r10
    mov [r9 + 0x800], r8
    mov [r9 + 1], r8d
    mov r10d, 0xB00000
    call r10
    lea rbx, [rbx + rbx*2]
    add rbx, rax
    call r10
    lea rbx, [rbx + rbx*2]
    add rbx, rax
    add rbx, [r9 + 0x800]
    inc r8d
    cmp r8d, 13
    jne t166_loop
    dec r12d
    jnz t166_repeat
    mov [r15 + 166*8], rbx

    ; ======== test 167: read-modify-write across pages, alternating with one within a page ========
    mov dword [abs 0x5008], 0xC00087
    invlpg [abs 0x40200000]
    mov r12d, 500
t167_repeat:
    mov qword [abs 0x401FFFFC], 0
    mov qword [abs 0x401FFFF0], 0
    mov r8d, 1
    mov rdx, 0x0000000300000001
t167_loop:
    add [abs 0x401FFFFC], rdx
    add [abs 0x401FFFF0], r8
    inc r8d
    cmp r8d, 9
    jne t167_loop
    dec r12d
    jnz t167_repeat
    mov eax, [abs 0xC00000]          ; 24
    shl rax, 8
    add eax, [abs 0x9FFFFC]          ; 8
    shl rax, 8
    add rax, [abs 0x9FFFF0]          ; 36
    mov [r15 + 167*8], rax

    ; ======== test 168: flags after a conditional jump to the next instruction, which is also
    ; reached with the flags of another instruction ========
    xor ebx, ebx
    mov ecx, 3000
t168_loop:
    test cl, 1
    jnz t168_other
    mov rax, rcx
    cmp rax, 5000                    ; cf=1, zf=0
    jz t168_next
t168_next:
    setc dl
    setz dh
    movzx eax, dl
    movzx edx, dh
    lea eax, [rax + rdx*2]
    imul rbx, rbx, 31
    add rbx, rax
    dec ecx
    jnz t168_loop
    mov [r15 + 168*8], rbx
    jmp t168_done
t168_other:
    mov eax, 5
    and eax, 2                       ; cf=0, zf=1
    jmp t168_next
t168_done:

    ; ======== test 169 (out of line, there is no space left before the code at fixed addresses) ========
    jmp t169
t169_done:
    mov [r15 + 169*8], rbx
    jmp t170                         ; tests 170 and 171, out of line too
t170_done:

    ; ======== test 151/152: compatibility-mode code entered from the jit cache after 64-bit
    ; code above 4 GiB (out of line: it needs pages of its own) ========
    jmp t151_far
t151_back:

    ; set DF before the syscall: r11 must carry it, rflags must lose it
    pushfq
    or  qword [rsp], 0x400
    popfq
    syscall
after_syscall1:
    ; we are now at cpl 3 (sysret); rflags were loaded from r11, including IF
    pushfq
    pop rax
    and rax, 0x200
    mov [r15 + 84*8], rax        ; 0x200
    ; immediately syscall back
    syscall
after_syscall2:
    ; we are at cpl 3 again; the third syscall makes the handler write 'K'
    ; from ring 0 and halt
    syscall
after_syscall3:
    ; not reached
    jmp hang

; ---- fallback: reached only when syscalls are not enabled ----
    mov al, 'K'
    mov dx, 0x3F8
    out dx, al
hang:
    hlt
    jmp hang

; ---- syscall handler (ring 0, entered with rcx=return rip, r11=rflags) ----
syscall_handler:
    mov r14, rcx                 ; save the return rip (rcx is clobbered below)
    swapgs                       ; kernel view of the gs base while in the handler
    mov rax, [rel call_count]
    inc rax
    mov [rel call_count], rax
    cmp rax, 1
    je .first
    cmp rax, 2
    je .second

    ; third call: done - write 'K' and halt
    mov al, 'K'
    mov dx, 0x3F8
    out dx, al
.hang:
    hlt
    jmp .hang

.first:
    ; rcx = rip of the instruction after syscall
    mov rax, after_syscall1
    cmp rcx, rax
    sete al
    movzx rax, al
    mov [r15 + 39*8], rax        ; 1
    ; r11 = original rflags (with DF still set)
    mov rax, r11
    and rax, 0x400
    mov [r15 + 40*8], rax        ; 0x400
    ; rflags in the handler have DF masked away by SFMASK
    pushfq
    pop rax
    and rax, 0x400
    mov [r15 + 41*8], rax        ; 0
    ; return to user mode with interrupts enabled
    or r11, 0x200
    swapgs
    mov rcx, r14
    o64 sysret    ; REX.W form: return to a 64-bit segment (plain sysret is the 32-bit compat form)

.second:
    ; entered from cpl 3; gs base is the kernel base (swapped on entry)
    mov rax, gs:[0]
    mov [r15 + 42*8], rax        ; 0xFEEDFACEF00DF00D
    ; gs base is now the kernel base: rdmsr IA32_GS_BASE confirms
    mov ecx, 0xC0000101           ; IA32_GS_BASE
    rdmsr
    shl rdx, 32
    or  rax, rdx
    mov [r15 + 43*8], rax        ; 0x1234000
    swapgs
    mov rcx, r14
    o64 sysret    ; REX.W form (see above)

; ---- #DB handler (test 108): count single-step traps ----
db_handler:
    inc qword [rel db_count]
    iretq

; ---- #GP handler (tests 109-111): count, collect the error codes, resume at r10 ----
gp_handler:
    inc qword [rel gp_count]
    pop rax                             ; error code
    or [rel gp_error], rax
    mov [rsp], r10                      ; rip <- r10
    iretq

; ---- #PF handler: demand-paging for 0x40000000 and 0x40200000, skip for the NX page ----
pf_handler:
    mov r8, cr2
    mov rdx, 0x40000000
    cmp r8, rdx
    je .demand
    mov edx, 0x40200000
    cmp r8, rdx
    je t142_demand
    shr r8, 32
    jnz t151_high_fault          ; test 151: a fetch above 4 GiB from compatibility mode
    ; NX page: store the I/D bit of the error code and resume at a fixed label
    mov r8, [rsp]                ; error code
    shr r8, 4
    and r8, 1
    mov [r15 + 46*8], r8         ; 1
    add rsp, 8                   ; pop error code
    mov r8, after_nx
    mov [rsp], r8                ; rip <- after_nx
    iretq

.demand:
    ; map PDPT[1] -> PD2 @0x5000, PD2[0] -> 2MiB page @phys 0x800000
    mov dword [abs 0x2008], 0x5007   ; P|RW|US
    mov dword [abs 0x5000], 0x800087 ; P|RW|US|PS
    mov dword [abs 0x5004], 0
    ; error code: not-present (bit 0 clear)
    mov rax, [rsp]
    and rax, 1
    xor rax, 1
    mov [r15 + 45*8], rax        ; 1
    add rsp, 8
    iretq                        ; re-executes the faulting instruction

sub1:
    push rbp
    mov rbp, rsp
    mov rax, 0x42
    pop rbp
    ret

scratch: dq 0
scratch_ptr: dq scratch
call_count: dq 0
cx16_scratch: dq 0, 0
bt_buf: dq 0, 0                    ; test 106
db_count: dq 0                     ; test 108
gp_count: dq 0                     ; test 109
gp_error: dq 0                     ; test 111
t109_data: dq 0x0000000101010101   ; test 110

align 16
fx_area: times 64 dq 0             ; 512-byte fxsave area (16-byte aligned)
sse3_data: dd 1.0, 2.0, 3.0, 4.0, 0.5, 0.5, 0.5, 0.5 ; test 90 (16-byte aligned)
    db 0
sse3_unaligned: dq 1.5, 2.25          ; test 91
align 16
ATOM: times 4 dq 0                 ; tests 98-100
stos_buf: times 32 dq 0            ; rep stosq playground

align 16
sse_native_area: times 8 dq 0      ; tests 112-119 (16-byte aligned)

idt_ptr:
    dw 0xFF                      ; 16 entries - 1
    dq 0x6000

gdt_ptr:
    dw 0x17                      ; 3 entries - 1
    dd 0x800

[bits 64]
    ; test 87: t87_a is at the end of one page, t87_b at the start of the next
    times 0x2F00 - ($ - $$) db 0xCC
t87_a:
    add r13, rcx
    imul r13, r13, 3
    jmp t87_b
    times 0x3000 - ($ - $$) db 0xCC
t87_b:
    xor r13, 0x55
    dec ecx
    jnz t87_a
    jmp t87_done

    ; test 108: single-stepped code on another page than its loop
    times 0x3100 - ($ - $$) db 0xCC
t108_far:
    add r9, 1
    add r9, 2
    jmp t108_back

    ; test 142/143: pop m64 restarts cleanly after a #PF on its destination.
    ; The destination page is unmapped: the handler maps it and iretq re-runs
    ; the pop, which must not have moved rsp on the faulting attempt
t142_far:
    mov rax, 0x2222222222222222
    push rax
    mov rax, 0x1111111111111111
    push rax
    mov rbx, rsp
    pop qword [abs 0x40200000]
    mov rcx, rsp
    sub rcx, rbx
    mov [r15 + 142*8], rcx           ; 8 (one slot popped)
    mov rax, [abs 0x40200000]
    mov [r15 + 143*8], rax           ; 0x1111111111111111 (the top of the stack)
    lea rsp, [rbx + 16]              ; drop both values, whatever the pop did

    ; test 144-150: xchg r8, rax (opcode 90 + REX.B) in each operand size
    mov rax, 0x1111111122223333
    mov r8, 0xBBBBBBBBCCCCDDDD
    db 0x49, 0x90                    ; xchg r8, rax
    mov [r15 + 144*8], rax           ; 0xBBBBBBBBCCCCDDDD
    mov [r15 + 145*8], r8            ; 0x1111111122223333
    mov rax, 0x1111111122223333
    mov r8, 0xBBBBBBBBCCCCDDDD
    db 0x41, 0x90                    ; xchg r8d, eax (both zero-extended)
    mov [r15 + 146*8], rax           ; 0x00000000CCCCDDDD
    mov [r15 + 147*8], r8            ; 0x0000000022223333
    mov rax, 0x1111111122223333
    mov r8, 0xBBBBBBBBCCCCDDDD
    db 0x66, 0x41, 0x90              ; xchg r8w, ax (upper 48 bits kept)
    mov [r15 + 148*8], rax           ; 0x111111112222DDDD
    mov [r15 + 149*8], r8            ; 0xBBBBBBBBCCCC3333
    mov rax, 0x1111111122223333
    db 0x66, 0x90                    ; without REX.B it stays a nop
    mov [r15 + 150*8], rax           ; 0x1111111122223333
    jmp t142_back

    ; #PF handler part of test 142: PD2[1] -> 2MiB page @phys 0xA00000 (PD2
    ; was installed by pf_handler.demand)
t142_demand:
    mov dword [abs 0x5008], 0xA00087 ; P|RW|US|PS
    mov dword [abs 0x500C], 0
    add rsp, 8
    iretq                            ; re-executes the faulting pop

    ; test 151/152: 64-bit code running above 4 GiB (through an alias of the trampoline's page
    ; at 0x1000F5000) returns to compatibility mode (cs 0x18, D=1) with iretq, where a rep
    ; movsb crosses page boundaries. The string instruction restarts itself page by page by
    ; reloading rip from previous_ip, whose upper half only 64-bit code ever writes: once the
    ; compatibility-mode block is entered from the jit cache (second round, JIT_THRESHOLD=1),
    ; a stale upper half would send rip to 0x1000F40xx. That page has no alias, so the #PF
    ; handler counts the fault and resumes at the low 32 bits. Expected: no fault at all.
t151_far:
    ; a 32-bit code segment (0x18) for compatibility mode; the GDT grows to 4 entries
    mov dword [abs 0x818], 0x0000FFFF           ; limit
    mov dword [abs 0x81C], 0x00CF9A00           ; P|S|E|RW, G=1 L=0 D=1
    lgdt [rel t151_gdt_ptr]
    ; PDPT[4] -> PD @0x8000, PD[0] -> PT @0x9000, PT[0xF5] -> phys 0xF5000: only the
    ; trampoline's page is mapped above 4 GiB
    mov rdi, 0x8000
    xor eax, eax
    mov ecx, 0x2000 / 8
    rep stosq
    mov dword [abs 0x2000 + 4*8], 0x8007        ; P|RW|US
    mov dword [abs 0x8000], 0x9007              ; P|RW|US
    mov dword [abs 0x9000 + 0xF5*8], 0xF5007    ; P|RW|US, 4 KiB
    ; source: 0x300 qwords 0x300, 0x2FF, ..., 1 at 0x96000; destination 0x98800 cleared
    mov rdi, 0x96000
    mov ecx, 0x300
t151_fill:
    mov [rdi], rcx
    add rdi, 8
    dec ecx
    jnz t151_fill
    mov rdi, 0x98800
    mov ecx, 0x300
    xor eax, eax
    rep stosq
    mov qword [rel t151_faults], 0
    mov r10d, 3                      ; round 1 compiles the compatibility-mode page, 2 and 3 run it from the cache
t151_loop:
    mov rax, 0x100000000 + t151_tramp
    jmp rax                          ; the trampoline iretqs into t151_compat
t151_back64:                         ; t151_compat far-jumps back here (cs 0x08)
    dec r10d
    jnz t151_loop
    mov rax, [rel t151_faults]
    mov [r15 + 151*8], rax           ; 0: rip never left the low 4 GiB
    xor eax, eax
    mov rsi, 0x98800
    mov ecx, 0x300
t151_sum:
    add rax, [rsi]
    add rsi, 8
    dec ecx
    jnz t151_sum
    mov [r15 + 152*8], rax           ; 0x48180: 0x300 * 0x301 / 2 (the copy ran in full)
    jmp t151_back

    ; #PF handler part of test 151: count the fetch above 4 GiB and resume at its low half
t151_high_fault:
    inc qword [rel t151_faults]
    mov r8, [rsp + 8]                ; rip
    mov r8d, r8d
    mov [rsp + 8], r8
    add rsp, 8                       ; pop the error code
    iretq

t151_faults: dq 0
t151_gdt_ptr:
    dw 0x1F                          ; 4 entries - 1
    dq 0x800

    ; compatibility-mode page (phys 0xF4000, no alias above 4 GiB)
    times 0x4000 - ($ - $$) db 0xCC
[bits 32]
t151_compat:
    mov esi, 0x96000
    mov edi, 0x98800
    mov ecx, 0x1800                  ; crosses 0x97000, 0x99000: restarted page by page
    cld
    rep movsb
    jmp dword 0x08:t151_back64       ; back to 64-bit code

    ; trampoline page (phys 0xF5000), executed through its alias at 0x1000F5000
    times 0x5000 - ($ - $$) db 0xCC
[bits 64]
t151_tramp:
    mov rax, rsp
    push 0x10                        ; ss
    push rax                         ; rsp
    pushfq                           ; rflags
    push 0x18                        ; cs: 32-bit code segment
    push t151_compat                 ; rip
    iretq                            ; to compatibility mode; previous_ip = 0x1000F5xxx

    times 0x6000 - ($ - $$) db 0xCC
t169:
    ; ======== test 169: conditions in later blocks than the instruction that sets the flags ========
%macro t169_case 1+
    mov rax, r8
    mov rdx, r9
    %1
    jz %%a
    jc %%b
    js %%c
    jo %%d
    jl %%d
    lea rbx, [rbx + 1]
    jmp %%join
%%a:
    jbe %%b
    lea rbx, [rbx + 2]
%%b:
    ja %%d
    lea rbx, [rbx + 4]
    jns %%join
    lea rbx, [rbx + 8]
%%c:
    lea rbx, [rbx + 16]
    jle %%join
%%d:
    lea rbx, [rbx + 32]
%%join:
    setbe r10b                       ; all predecessors have the same flags
    setl r11b
    jo %%o
    lea rbx, [rbx + 64]
%%o:
    setc cl
    setp ch
    movzx r10d, r10b
    movzx r11d, r11b
    movzx ecx, cx
    lea r10, [r10 + r11*2]
    lea r10, [r10 + rcx*4]
    imul rbx, rbx, 31
    add rbx, r10
    imul rbx, rbx, 31
    add rbx, rax
%endmacro
%macro t169_sizes 1
    t169_case %1 al, dl
    t169_case %1 ax, dx
    t169_case %1 eax, edx
    t169_case %1 rax, rdx
%endmacro
%macro t169_sizes1 1
    t169_case %1 al
    t169_case %1 ax
    t169_case %1 eax
    t169_case %1 rax
%endmacro
    xor ebx, ebx
    mov edi, 3000
    mov rsi, 0x9E3779B97F4A7C15
    mov r8, rsi
t169_loop:
    imul r8, r8, 0x5851F42D
    add r8, rsi
    mov r9, r8
    ror r9, 29
    test edi, 3
    jnz t169_run
    mov r9, r8                       ; equal operands
    test edi, 4
    jnz t169_run
    mov r8, 1                        ; operands around the overflow
    mov r9, 0x7FFFFFFF7FFF7F7F
    test edi, 8
    jnz t169_run
    xchg r8, r9
t169_run:
    t169_sizes add
    t169_sizes sub
    t169_sizes cmp
    t169_sizes and
    t169_sizes or
    t169_sizes xor
    t169_sizes test
    t169_sizes adc
    t169_sizes sbb
    t169_sizes1 neg
    stc
    t169_sizes1 inc
    t169_sizes1 dec
    t169_case shl eax, 1
    t169_case shr rax, 1
    dec edi
    jnz t169_loop
    jmp t169_done

    ; ======== test 170: page faults at every access of a series with the same base register, which
    ; crosses into a page that is present, not present or read-only. The handler hashes the
    ; address, error code, rip, flags and registers ========
t170:
    mov rax, [abs 0x6000 + 14*16]    ; use another #PF handler
    mov [rel t170_idt], rax
    mov eax, t170_pf
    mov [abs 0x6000 + 14*16], ax
    shr eax, 16
    mov [abs 0x6000 + 14*16 + 6], ax
    mov rax, cr0
    or eax, 0x10000                  ; cr0.wp
    mov cr0, rax
    xor ebx, ebx
    xor ebp, ebp                     ; number of page faults
    mov edi, 9000
t170_loop:
    xor edx, edx
    mov eax, edi
    mov ecx, 3
    div ecx                          ; edx = 0: present, 1: not present, 2: read-only
    mov ecx, [rdx*4 + t170_entries]
    mov [abs 0x5008], ecx
    invlpg [abs 0x40200000]
    mov r8d, eax
    and r8d, 15                      ; the page starts at the r8'th qword of the series (if < 10)
    neg r8
    lea r9, [r8*8 + 0x40200000]
    test eax, 16
    jz t170_aligned
    sub r9, 3                        ; one of the accesses is partly in the page
t170_aligned:
    lea esi, [rdi*8 + rdi]
    cmp esi, 40000                   ; these flags are live until setc
    jz t170_equal
    mov rax, [r9 + 16]               ; the first access isn't the one with the lowest address
    mov [r9 + 24], rdi
    mov rdx, [r9]
    lea rax, [rax + rdx*2]
    jo t170_equal
    movzx edx, byte [r9 + 15]
    lea rax, [rax + rdx*4]
    mov [r9 + 32], rax
    mov edx, [r9 + 44]
    movdqu xmm1, [r9 + 24]
    movdqu [r9 + 48], xmm1
    mov [r9 + 64], dl
    mov r10, [r9 + 72]
    setc cl
    setbe ch
    movzx ecx, cx
    lea rax, [rax + r10]
    lea rax, [rax + rcx*8]
    imul rbx, rbx, 31
    add rbx, rax
    add qword [r9 + 8], 3            ; read-modify-write
    sub dword [r9 + 40], 5
    setc cl
    xor [r9 + 56], cl
    imul rbx, rbx, 31
    add rbx, [r9 + 8]
    ; the same with rsp
    mov r11, rsp
    lea rsp, [r9 + 48]
    cmp edi, 4000
    push rax
    push rdi
    push rbx
    pop rcx
    pop rdx
    pop r10
    setc al
    mov rsp, r11
    lea rcx, [rcx + rdx*2]
    lea rcx, [rcx + r10*4]
    add rcx, rax
    imul rbx, rbx, 31
    add rbx, rcx
t170_equal:
    dec edi
    jnz t170_loop
    imul rbx, rbx, 31
    add rbx, rbp
    mov [r15 + 170*8], rbx

    ; ======== test 171: remapping the page between two accesses with the same base register without
    ; a jump, and a carry flag that is live throughout a long loop ========
    mov dword [abs 0x5008], 0xA00087
    mov qword [abs 0xA00300], 1
    mov qword [abs 0xA00308], 2
    mov qword [abs 0xC00300], 3
    mov qword [abs 0xC00308], 4
    mov r9d, 0x40200300
    xor ebx, ebx
    mov edi, 3000
t171_loop:
    mov dword [abs 0x5008], 0xA00087
    invlpg [r9]
    mov rax, [r9]                    ; 1
    mov rcx, [r9 + 8]                ; 2
    mov dword [abs 0x5008], 0xC00087
    invlpg [r9]
    mov rdx, [r9 + 8]                ; 4
    mov rsi, [r9]                    ; 3
    lea rax, [rax + rcx*8]
    lea rdx, [rdx + rsi*8]
    shl rdx, 8
    add rbx, rax
    add rbx, rdx
    dec edi
    jnz t171_loop
    mov edi, 1000000                 ; long enough to leave the loop when the time slice ends
    xor ecx, ecx
    cmp ecx, 1                       ; cf=1
t171_loop2:
    setc cl
    lea rbx, [rbx + rcx]
    dec edi
    jnz t171_loop2
    mov [r15 + 171*8], rbx

    ; ======== test 172: a write to a read-only page after reads with the same base register that
    ; succeed, and a register changed by an instruction between two accesses that use it ========
    mov dword [abs 0x5008], 0xA00087
    invlpg [r9]
    mov qword [abs 0xA01308], 5
    mov qword [abs 0xA00508], 7
    xor ebx, ebx
    xor ebp, ebp
    mov edi, 3000
t172_loop:
    mov dword [abs 0x5008], 0xA00085
    invlpg [r9]
    mov rax, [r9]                    ; the first access of a page takes the slow path
    mov rax, [r9 + 16]
    test edi, edi
    jz t172_done                     ; never: start a new block
    mov rcx, [r9 + 32]
    mov [r9 + 24], rdi               ; #PF
    mov rdx, [r9 + 24]
    add rbx, rdx
    imul rbx, rbx, 31
    dec edi
    jnz t172_loop
t172_done:
    ; without invlpg, so that the look up of the first succeeds. Long enough that the interpreter
    ; leaves the loop for compiled code
    mov edi, 200000
t172_loop2:
    mov eax, 0x40200500
    xor edx, edx
    mov ecx, 1
    div rcx                          ; run by the interpreter: rax = 0x40200500
    mov rsi, [rax + 8]               ; 7
    mov edx, 0x500980
    mov rcx, 1 << 63
    div rcx                          ; rax = 0xA01300, which is mapped differently
    mov r10, [rax + 8]               ; 5
    lea rsi, [rsi + r10*8]
    imul rbx, rbx, 31
    add rbx, rsi
    dec edi
    jnz t172_loop2
    imul rbx, rbx, 31
    add rbx, rbp                     ; 3000 page faults
    mov [r15 + 172*8], rbx

    mov dword [abs 0x5008], 0xC00087
    invlpg [abs 0x40200000]
    mov rax, cr0
    and eax, ~0x10000
    mov cr0, rax
    mov rax, [rel t170_idt]
    mov [abs 0x6000 + 14*16], rax

    ; ======== test 173: enter with nesting: rsp, rbp and the frame pointers relative to the
    ; original rsp, a byte each ========
    mov r11, rsp
    enter 16, 1
    enter 32, 2
    enter 8, 3
    xor eax, eax
%macro t173_add 1
    mov rcx, r11
    sub rcx, %1
    shl rax, 8
    add rax, rcx
%endmacro
    t173_add [rbp - 24]
    t173_add [rbp - 16]
    t173_add [rbp - 8]
    t173_add [rbp]
    t173_add rbp
    t173_add rsp
    mov rsp, r11
    mov [r15 + 173*8], rax

    ; ======== test 174: loopne and loope, ended by the zero flag or by rcx: number of iterations
    ; and rcx of each, a byte each ========
    xor eax, eax
%macro t174_loop 4                   ; instruction, count, operands of cmp
    mov ecx, %2
    xor edx, edx
%%loop:
    inc edx
    cmp %3, %4
    %1 %%loop
    shl rax, 8
    add rax, rdx
    shl rax, 8
    add rax, rcx
%endmacro
    t174_loop loopne, 5, edx, 3      ; 3, 2
    t174_loop loopne, 5, edx, 9      ; 5, 0
    t174_loop loope, 5, edx, 9       ; 1, 4
    t174_loop loope, 5, edx, edx     ; 5, 0
    mov [r15 + 174*8], rax
    jmp t170_done

t170_pf:
    push rax
    push rcx
    imul rbx, rbx, 31
    add rbx, rax
    imul rbx, rbx, 31
    add rbx, rdx
    mov rax, cr2
    imul rbx, rbx, 31
    add rbx, rax
    mov rax, [rsp + 16]              ; error code
    imul rbx, rbx, 31
    add rbx, rax
    mov rax, [rsp + 24]              ; rip
    sub rax, t170
    imul rbx, rbx, 31
    add rbx, rax
    mov rax, [rsp + 40]              ; rflags
    imul rbx, rbx, 31
    add rbx, rax
    inc ebp
    mov dword [abs 0x5008], 0xA00087
    invlpg [abs 0x40200000]
    pop rcx
    pop rax
    add rsp, 8
    iretq
align 8
t170_idt: dq 0
t170_entries: dd 0xA00087, 0, 0xA00085

[bits 16]
    ; reset vector at file offset 0xFFF0
    times 0xFFF0 - ($ - $$) db 0x90
reset_vector:
    jmp 0xF000:start16 - 0xF0000   ; far jump to the start (cs=0xF000, ip=0)
    times 16 - 5 db 0x90
