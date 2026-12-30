; Paging in 64-bit mode: permissions and invalidation of tlb entries, and compiled code on pages that
; are mapped more than once (see paging.js).
;
; Everything the kernel uses is mapped by supervisor pages (needed for SMEP), user code and the pages
; under test are mapped through the page table at PT, at LOW and HIGH.
;
; Results are stored as qwords at 0x90000, the offsets of the labels in the alias page as dwords at
; 0x90100; 'K' is written to the serial port when done.

org 0xF0000

%define RESULTS 0x90000
%define SAVED_RSP 0x91000
%define TSS 0xA000

%define LOW 0x40000000
%define HIGH 0xFFFF800000000000
%define PD 0x8000                    ; shared by LOW and HIGH
%define PT 0x9000
%define PT_READONLY 0xB000           ; pages under a read-only page directory entry

%define ROUNDS 3000                  ; see paging.js

; physical frames
%define DATA_FRAME 0x200000
%define USER_FRAME 0x201000
%define ALIAS_FRAME 0x202000
%define CODE_FRAME 0x203000
%define OTHER_FRAME 0x204000
%define LARGE1 0x400000
%define LARGE2 0x600000

; pages in the page table
%define DATA_PAGE 1
%define USER_PAGE 2                  ; user code
%define USER_PAGE_KERNEL 3           ; the same frame without access for the user
%define ALIAS_PAGE 4                 ; the same frame at two consecutive pages
%define CODE_PAGE 6

[bits 16]
start16:
    cli

    mov edi, 0x1000
    mov ecx, 0x2C00                  ; 0x1000..0xBFFF
zero_tables:
    mov dword [edi], 0
    add edi, 4
    dec ecx
    jnz zero_tables

    mov dword [0x1000], 0x2007
    mov dword [0x2000], 0x3003
    mov dword [0x2000 + 1*8], PD + 7
    mov dword [0x1000 + 256*8], 0x7007
    mov dword [0x7000], PD + 7
    mov dword [PD], PT + 7
    mov dword [PD + 2*8], PT_READONLY + 5
    mov dword [PT_READONLY], DATA_FRAME + 7

    xor eax, eax
    mov edi, 0x3000
    mov ecx, 16
fill_pd:
    mov edx, eax
    shl edx, 21
    or  edx, 0x83
    mov [edi], edx
    inc eax
    add edi, 8
    dec ecx
    jnz fill_pd

    a32 lgdt [gdt_ptr]

    mov eax, 1 << 5                  ; CR4.PAE
    mov cr4, eax
    mov ecx, 0xC0000080              ; IA32_EFER
    rdmsr
    or  eax, 0x100                   ; EFER.LME
    wrmsr
    mov eax, 0x1000
    mov cr3, eax
    mov eax, cr0
    or  eax, 0x80000001              ; CR0.PE|CR0.PG, CR0.WP is clear
    and eax, ~0x10000
    mov cr0, eax

    jmp dword 0x08:longmode

[bits 64]
longmode:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov rsp, 0x80000

    mov rax, pf_handler
    mov edi, 0x6000 + 14*16
    mov word [rdi], ax
    mov word [rdi + 2], 0x08
    mov byte [rdi + 5], 0x8E
    shr rax, 16
    mov word [rdi + 6], ax
    mov rax, syscall_handler
    mov edi, 0x6000 + 0x80*16
    mov word [rdi], ax
    mov word [rdi + 2], 0x08
    mov byte [rdi + 5], 0xEE         ; dpl 3
    shr rax, 16
    mov word [rdi + 6], ax
    lidt [rel idt_ptr]

    ; copy the gdt, as ltr writes to it
    lea rsi, [rel gdt]
    mov edi, 0x800
    mov ecx, gdt_end - gdt
    rep movsb
    mov word [abs 0x900], gdt_end - gdt - 1
    mov qword [abs 0x902], 0x800
    lgdt [abs 0x900]
    mov qword [abs TSS + 4], 0x7F000 ; rsp0
    mov ax, 0x30
    ltr ax

    mov qword [abs PT + USER_PAGE*8], USER_FRAME + 7
    mov qword [abs PT + USER_PAGE_KERNEL*8], USER_FRAME + 3
    mov qword [abs PT + ALIAS_PAGE*8], ALIAS_FRAME + 3
    mov qword [abs PT + ALIAS_PAGE*8 + 8], ALIAS_FRAME + 3

    lea rsi, [rel user_start]
    mov edi, USER_FRAME
    mov ecx, user_end - user_start
    rep movsb
    lea rsi, [rel alias_start]
    mov edi, ALIAS_FRAME
    mov ecx, alias_end - alias_start
    rep movsb

    lea rsi, [rel alias_offsets]
    mov edi, RESULTS + 0x100
    mov ecx, alias_offsets_end - alias_offsets
    rep movsb

    ; copy the test to RAM, code in the rom isn't compiled
    lea rsi, [rel hot_start]
    mov edi, 0x10000
    mov ecx, hot_end - hot_start
    rep movsb
    mov eax, 0x10000
    call rax

    mov dx, 0x3F8
    mov al, 'K'
    out dx, al
.done:
    cli
    hlt
    jmp .done

; Both handlers return to the caller of run_user or run_kernel
pf_handler:
    pop rax                          ; error code
    or eax, 0x100
    mov rsp, [abs SAVED_RSP]
    ret
syscall_handler:
    mov rsp, [abs SAVED_RSP]
    ret

; position independent: only absolute data addresses
hot_start:
    ; ======== 0: with cr0.wp=0, the kernel writes to a page that is read-only for the user
    mov qword [abs PT + DATA_PAGE*8], DATA_FRAME + 5
    mov r8, LOW + DATA_PAGE*0x1000
    call wp_test
    mov [abs RESULTS + 0*8], rbx
    ; ======== 1: the same for a page that is read-only due to the page directory entry
    mov r8, LOW + 0x400000
    call wp_test
    mov [abs RESULTS + 1*8], rbx
    ; ======== 2: in the upper half of the address space
    mov r8, HIGH + 0x400000
    call wp_test
    mov [abs RESULTS + 2*8], rbx

    ; ======== 3: the kernel executes a page of the user after writing to it, with smep and cr0.wp=0
    mov rax, cr4
    or eax, 1 << 20
    mov cr4, rax
    mov qword [abs PT + CODE_PAGE*8], CODE_FRAME + 5
    mov r8, LOW + CODE_PAGE*0x1000
    xor ebx, ebx
    mov ebp, ROUNDS
.smep:
    invlpg [r8]
    mov byte [r8], 0xC3              ; ret
    xor eax, eax
    call run_kernel
    add rbx, rax                     ; 0x111
    dec ebp
    jnz .smep
    mov [abs RESULTS + 3*8], rbx
    mov rax, cr4
    and eax, ~(1 << 20)
    mov cr4, rax

    ; ======== 4: the user executes a page it can't access, whose code has been compiled for another
    ; mapping of the page
    xor ebx, ebx
    mov ebp, 20
.user:
    mov r9, LOW + USER_PAGE*0x1000 + user_loop - user_start
    call run_user
    add rbx, rax                     ; 1
    mov r10, LOW + USER_PAGE_KERNEL*0x1000 + user_loop - user_start
    mov al, [r10]                    ; a tlb entry for the kernel
    mov r9, r10
    call run_user
    add rbx, rax                     ; 0x105
    mov al, [r10]
    mov r9, LOW + USER_PAGE*0x1000 + user_jump - user_start
    call run_user
    add rbx, rax                     ; 0x105
    dec ebp
    jnz .user
    mov [abs RESULTS + 4*8], rbx

    ; ======== 5, 6: invlpg of a large page invalidates all of it
    mov rax, 0x1111
    mov [abs LARGE1 + 0x5000], rax
    mov rax, 0x2222
    mov [abs LARGE2 + 0x5000], rax
    mov r8, LOW + 0x200000
    call large_test
    mov [abs RESULTS + 5*8], rbx
    mov r8, HIGH + 0x200000
    call large_test
    mov [abs RESULTS + 6*8], rbx

    ; ======== 7: jumps to the next page, which is the same physical page
    mov r8, LOW + ALIAS_PAGE*0x1000
    call alias_test
    mov [abs RESULTS + 7*8], rbx
    ; ======== 8: in the upper half of the address space
    mov r8, HIGH + ALIAS_PAGE*0x1000
    call alias_test
    mov [abs RESULTS + 8*8], rbx

    ; ======== 9: the flags after such a jump, if the next page is another physical page by now. The
    ; jump isn't taken before the code is compiled, so that its target isn't an entry point
    lea rsi, [abs ALIAS_FRAME + alias_remap.target - alias_start]
    mov dword [rsi + OTHER_FRAME - ALIAS_FRAME], 0xC3C0940F ; setz al; ret
    mov r8, LOW + ALIAS_PAGE*0x1000
    lea r9, [r8 + alias_remap - alias_start]
    mov ebp, 300000
.warm:
    mov edi, 1
    call r9
    dec ebp
    jnz .warm
    mov qword [abs PT + ALIAS_PAGE*8 + 8], OTHER_FRAME + 3
    invlpg [r8 + 0x1000]
    xor ebx, ebx
    mov ebp, 63
.remap:
    xor eax, eax
    mov edi, ebp
    and edi, 1
    add edi, 100
    call r9                          ; edi == 100
    lea rbx, [rbx*2]
    add rbx, rax
    dec ebp
    jnz .remap
    mov [abs RESULTS + 9*8], rbx
    ret

; r8: address of a page that is read-only for the user
wp_test:
    xor ebx, ebx
    mov ebp, ROUNDS
.loop:
    invlpg [r8]
    mov [r8 + 8], rbp
    mov r9, LOW + USER_PAGE*0x1000 + user_write - user_start
    call run_user
    add rbx, rax                     ; 0x107
    invlpg [r8]
    mov [r8 + 8], rbp
    mov r9, LOW + USER_PAGE*0x1000 + user_read - user_start
    call run_user
    add rbx, rax                     ; rbp
    mov [r8 + 8], rbx                ; read-only tlb entry
    dec ebp
    jnz .loop
    ret

; r8: address of a large page
large_test:
    xor ebx, ebx
    mov ebp, ROUNDS
.loop:
    mov qword [abs PD + 1*8], LARGE1 + 0x83
    invlpg [r8 + 0x1FF000]
    mov rax, [r8 + 0x1000]
    mov rax, [r8 + 0x1FF000]
    add rbx, [r8 + 0x5000]
    mov qword [abs PD + 1*8], LARGE2 + 0x83
    invlpg [r8 + 0x1000]
    mov rax, [r8 + 0x5000]
    imul rax, rax, 3
    add rbx, rax
    dec ebp
    jnz .loop
    ret

; r8: address of the two pages
alias_test:
    xor ebx, ebx
    mov ebp, 40000
.loop:
    mov edi, ebp
    and edi, 7
%macro alias_call 1
    lea rax, [r8 + %1 - alias_start]
    call rax
    sub rax, r8
    imul rbx, rbx, 31
    add rbx, rax
%endmacro
    alias_call alias_jmp
    alias_call alias_jcc
    alias_call alias_jcc_same
    alias_call alias_jcc_flags
    dec ebp
    jnz .loop
    ret

; r8: address, returns rax or 0x100 | the error code of the page fault
run_kernel:
    mov [abs SAVED_RSP], rsp
    call r8
    ret

; r9: address, r8: argument
run_user:
    mov [abs SAVED_RSP], rsp
    push 0x23
    push 0
    push 2
    push 0x2B
    push r9
    iretq
hot_end:

user_start:
user_write:
    mov [r8 + 8], r8
    xor eax, eax
    int 0x80
user_read:
    mov rax, [r8 + 8]
    int 0x80
user_jump:
    mov r9, r10
    jmp r9
    align 64
user_loop:
    mov ecx, 50000
.loop:
    dec ecx
    jnz .loop
    mov eax, 1
    int 0x80
user_end:

; All return the address of the instruction they continue at in rax, and the flags in the upper bits
alias_start:
alias_jmp:
    test edi, edi
    jmp near .target + 0x1000
    ud2
.target:
    lea rax, [rel .target]
    ret
alias_jcc:
    cmp edi, 4
    jb near .target + 0x1000
.not_taken:
    lea rax, [rel .not_taken]
    add rax, 1
    ret
    ud2
.target:
    lea rax, [rel .target]
    ret
alias_jcc_same:
    test edi, 1
    jnz near .target + 0x1000
.target:
    lea rax, [rel .target]
    ret
alias_jcc_flags:
    cmp edi, 5
    jbe near .target + 0x1000
.not_taken:
    lea rax, [rel .not_taken]
    ret
.target:                             ; only reached through the other page
    setb cl
    setz ch
    lea rax, [rel .target]
    movzx ecx, cx
    shl ecx, 16
    lea rax, [rax + rcx]
    ret
alias_remap:
    cmp edi, 100
    jae near .target + 0x1000
    ret
.target:
    cmp edi, 9                       ; overwrites the flags, unlike the code in OTHER_FRAME
    mov eax, 2
    ret
alias_end:

alias_offsets:
    dd alias_jmp.target - alias_start
    dd alias_jcc.not_taken - alias_start
    dd alias_jcc.target - alias_start
    dd alias_jcc_same.target - alias_start
    dd alias_jcc_flags.not_taken - alias_start
    dd alias_jcc_flags.target - alias_start
alias_offsets_end:

align 8
gdt:
    dq 0
    dq 0x00AF9A000000FFFF            ; 0x08: code
    dq 0x00CF92000000FFFF            ; 0x10: data
    dq 0
    dq 0x00CFF2000000FFFF            ; 0x20: user data
    dq 0x00AFFA000000FFFF            ; 0x28: user code
    dq 0x0000890000000067 | TSS << 16 ; 0x30: tss
    dq 0
gdt_end:
gdt_ptr:
    dw gdt_end - gdt - 1
    dd gdt
idt_ptr:
    dw 0xFFF
    dq 0x6000

[bits 16]
    times 0xFFF0 - ($ - $$) db 0x90
reset_vector:
    jmp 0xF000:start16 - 0xF0000
    times 16 - 5 db 0x90
