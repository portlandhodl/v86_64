; Compiled 64-bit code that jumps between many pages while their mapping and contents
; change, and instructions that cross pages (see jumpcache.js).
;
; Part 1: a chain of PAGES pages that jump to each other, called at three virtual addresses that
; share a page table. Between the rounds, pages are remapped, swapped or written to. Continuing
; with a stale module after that runs the code of another page and gives a wrong hash.
; Part 2: a sequence of instructions is placed at every offset around the end of a page. The two
; pages aren't adjacent in physical memory, and the second one is mapped by the #PF handler.
;
; Part 3: a page that is mapped at two addresses, with different pages after it, and jumps to the
; next page with a relative jump. Compiled code for both pages must not continue with the wrong one.
;
; Results are stored as qwords at 0x90000; 'K' is written to the serial port when done.

org 0xF0000

%define RESULTS 0x90000
%define FAULTS 0x91000
%define DATA 0x92000

%define LOW 0x40000000
%define ABOVE4G 0x180000000
%define HIGH 0xFFFF800000000000

%define PT 0x9000
%define PAGES 64                     ; see jumpcache.js
%define ROUNDS 1500
%define REPEAT 4
%define FRAMES 0x200000              ; physical; two for each page of part 1
%define FUNCTION 0x100               ; offset of the code in each frame

; part 2
%define SPLIT_PAGE 100
%define SPLIT_FRAME1 0x2A0000
%define SPLIT_FRAME2 0x2C0000

; part 3
%define ALIAS_PAGE1 110
%define ALIAS_PAGE2 120
%define ALIAS_FRAMES 0x2D0000        ; the shared page and the two pages after it
%define ALIAS_ROUNDS 20              ; see jumpcache.js
%define ALIAS_COUNT 20000

[bits 16]
start16:
    cli

    ; page tables: PML4 @0x1000, PDPT @0x2000, PD @0x3000 (0..256 MiB)
    mov edi, 0x1000
    mov ecx, 0x2800
zero_tables:
    mov dword [edi], 0
    add edi, 4
    dec ecx
    jnz zero_tables

    mov dword [0x1000], 0x2007
    mov dword [0x2000], 0x3007
    ; the test's page table @0x9000, at LOW, ABOVE4G and HIGH
    mov dword [0x2000 + 1*8], 0x8007
    mov dword [0x2000 + 6*8], 0x8007
    mov dword [0x1000 + 256*8], 0x7007
    mov dword [0x7000], 0x8007
    mov dword [0x8000], 0x9007

    xor eax, eax
    mov edi, 0x3000
    mov ecx, 128
fill_pd:
    mov edx, eax
    shl edx, 21
    or  edx, 0x87
    mov [edi], edx
    inc eax
    add edi, 8
    dec ecx
    jnz fill_pd

    ; GDT at 0x800: null, 64-bit code (0x08), data (0x10)
    xor eax, eax
    mov edi, 0x800
    mov ecx, 6
zero_gdt:
    mov dword [edi], 0
    add edi, 4
    dec ecx
    jnz zero_gdt
    mov dword [0x808], 0x0000FFFF
    mov dword [0x80C], 0x00AF9A00
    mov dword [0x810], 0x0000FFFF
    mov dword [0x814], 0x00CF9200

    a32 lgdt [gdt_ptr]

    mov eax, cr4
    or  eax, 1 << 5              ; CR4.PAE
    mov cr4, eax

    mov ecx, 0xC0000080          ; IA32_EFER
    rdmsr
    or  eax, 0x100               ; EFER.LME
    wrmsr

    mov eax, 0x1000
    mov cr3, eax

    mov eax, cr0
    or  eax, 0x80000001          ; CR0.PE|CR0.PG
    mov cr0, eax

    jmp dword 0x08:longmode

[bits 64]
longmode:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov rsp, 0x80000

    ; IDT at 0x6000: vector 14 -> pf_handler
    mov rax, pf_handler
    mov rdi, 0x6000 + 14*16
    mov word [rdi], ax
    mov word [rdi + 2], 0x08
    mov byte [rdi + 5], 0x8E
    shr rax, 16
    mov word [rdi + 6], ax
    lidt [rel idt_ptr]

    ; part 1: the frames and their mapping
    xor ebx, ebx
.frame:
    mov edi, ebx
    shl edi, 12
    add edi, FRAMES + FUNCTION
    lea rsi, [rel function]
    mov ecx, function_end - function
    rep movsb
    imul eax, ebx, 7
    inc eax
    mov edi, ebx
    shl edi, 12
    mov [rdi + FRAMES + FUNCTION + function_constant - function], eax
    inc ebx
    cmp ebx, PAGES*2
    jne .frame

    xor ebx, ebx
.map:
    mov eax, ebx
    shl eax, 12
    add eax, FRAMES + 7
    mov [rbx*8 + PT], rax
    inc ebx
    cmp ebx, PAGES
    jne .map

    ; what follows the first page of part 2 in physical memory must not be executed
    mov edi, SPLIT_FRAME1
    mov ecx, 0x2000
    mov al, 0xCC
    rep stosb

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

; rax: hash, rdi: address of this function, ecx: number of pages left
function:
    imul rax, rax, 31
    add rax, strict dword 0x11111111
function_constant equ $ - 4
    add rdi, 0x1000
    dec ecx
    jz .return
    jmp rdi
.return:
    ret
function_end:

; position independent: only absolute data addresses
hot_start:
    xor eax, eax
    xor ebp, ebp                     ; round
.round:
    mov r12d, REPEAT
.repeat:
    mov rdi, LOW + FUNCTION
    mov ecx, PAGES
    call rdi
    mov rdi, ABOVE4G + FUNCTION
    mov ecx, PAGES
    call rdi
    mov rdi, HIGH + FUNCTION
    mov ecx, PAGES
    call rdi
    dec r12d
    jnz .repeat

    imul ebx, ebp, 13
    and ebx, PAGES - 1               ; the page to change
    mov edx, ebp
    and edx, 3
    jz .remap
    dec edx
    jz .write
    dec edx
    jz .flush

    ; swap with the next page
    lea edx, [rbx + 1]
    and edx, PAGES - 1
    mov rsi, [rbx*8 + PT]
    mov r8, [rdx*8 + PT]
    mov [rbx*8 + PT], r8
    mov [rdx*8 + PT], rsi
.flush:
    mov rsi, cr3
    mov cr3, rsi
    jmp .next

.remap:                              ; to the other frame
    xor qword [rbx*8 + PT], PAGES*0x1000
    shl ebx, 12
    mov rsi, LOW
    invlpg [rsi + rbx]
    mov rsi, ABOVE4G
    invlpg [rsi + rbx]
    mov rsi, HIGH
    invlpg [rsi + rbx]
    jmp .next

.write:                              ; through another mapping
    mov rsi, [rbx*8 + PT]
    and rsi, -0x1000
    imul edx, ebp, 0x10001
    mov [rsi + FUNCTION + function_constant - function], edx

.next:
    inc ebp
    cmp ebp, ROUNDS
    jne .round
    mov [abs RESULTS], rax

    ; ======== part 2 ========
    mov rax, 0x0123456789ABCDEF
    mov [abs DATA], rax
    mov qword [abs FAULTS], 0
    xor eax, eax
    mov ebp, 1                       ; number of bytes in the first page
.split:
    mov r13, LOW + SPLIT_PAGE*0x1000
    call .run_split
    mov r13, ABOVE4G + SPLIT_PAGE*0x1000
    call .run_split
    mov r13, HIGH + SPLIT_PAGE*0x1000
    call .run_split
    inc ebp
    cmp ebp, split_end - split
    jne .split
    mov [abs RESULTS + 8], rax
    mov rax, [abs FAULTS]
    mov [abs RESULTS + 16], rax
    mov qword [abs RESULTS + 24], split_end - split

    ; ======== part 3 ========
    lea rsi, [abs 0x10000 + alias_first - hot_start]
    mov edi, ALIAS_FRAMES + FUNCTION
    mov ecx, alias_first_end - alias_first
    rep movsb
    lea rsi, [abs 0x10000 + alias_next - hot_start]
    mov edi, ALIAS_FRAMES + 0x1000 + FUNCTION
    mov ecx, alias_next_end - alias_next
    rep movsb
    lea rsi, [abs 0x10000 + alias_next - hot_start]
    mov edi, ALIAS_FRAMES + 0x2000 + FUNCTION
    mov ecx, alias_next_end - alias_next
    rep movsb
    mov dword [abs ALIAS_FRAMES + 0x2000 + FUNCTION + alias_constant - alias_next], 0x3333333
    mov qword [abs PT + ALIAS_PAGE1*8], ALIAS_FRAMES + 7
    mov qword [abs PT + ALIAS_PAGE1*8 + 8], ALIAS_FRAMES + 0x1000 + 7
    mov qword [abs PT + ALIAS_PAGE2*8], ALIAS_FRAMES + 7
    mov qword [abs PT + ALIAS_PAGE2*8 + 8], ALIAS_FRAMES + 0x2000 + 7
    mov rsi, cr3
    mov cr3, rsi
    xor eax, eax
    mov ebp, ALIAS_ROUNDS
.alias:
    mov rdi, HIGH + ALIAS_PAGE1*0x1000 + FUNCTION
    mov ecx, ALIAS_COUNT
    call rdi
    mov rdi, HIGH + ALIAS_PAGE2*0x1000 + FUNCTION
    mov ecx, ALIAS_COUNT
    call rdi
    dec ebp
    jnz .alias
    mov [abs RESULTS + 32], rax
    ret

.run_split:
    mov qword [abs PT + SPLIT_PAGE*8], SPLIT_FRAME1 + 7
    mov qword [abs PT + SPLIT_PAGE*8 + 8], SPLIT_FRAME2 + 7
    mov rsi, cr3
    mov cr3, rsi
    lea r14, [r13 + 0x1000]
    sub r14, rbp
    lea rsi, [abs 0x10000 + split - hot_start]
    mov rdi, r14
    mov ecx, split_end - split
    rep movsb
    mov qword [abs PT + SPLIT_PAGE*8 + 8], 0
    invlpg [r13 + 0x1000]
    mov rsi, DATA - 0x1234567
    mov r12d, 3                      ; faults the first time only
.run_split_again:
    call r14
    dec r12d
    jnz .run_split_again
    ret

split:
    mov rbx, 0x1122334455667788
    add rax, rbx
    add rax, [rsi + 0x1234567]
    imul rax, rax, 0x1234567
    mov word [rsi + rsi*0 + 0x1234567 + 8], 0xBEEF
    movzx ebx, word [rsi + 0x1234567 + 8]
    add rax, rbx
    xor al, 0x5A
    xchg rax, rbx
    mov rax, [qword abs DATA]
    lea rax, [rax + rbx*2 + 0x11]
    ret
split_end:

alias_first:                         ; copied to the same offset as alias_next, one page before it
    imul rax, rax, 31
    inc rax
    test cl, 1
    jnz strict near alias_first + 0x1000
    add rax, 2
    jmp strict near alias_first + 0x1000
alias_first_end:
alias_next:
    add rax, strict dword 0x1111111
alias_constant equ $ - 4
    dec ecx
    jnz strict near alias_next - 0x1000
    ret
alias_next_end:
hot_end:

; map the second page of part 2
pf_handler:
    push rax
    inc qword [abs FAULTS]
    mov qword [abs PT + SPLIT_PAGE*8 + 8], SPLIT_FRAME2 + 7
    pop rax
    add rsp, 8                       ; error code
    iretq

idt_ptr:
    dw 0xFFF
    dq 0x6000

gdt_ptr:
    dw 0x17
    dd 0x800

[bits 16]
    times 0xFFF0 - ($ - $$) db 0x90
reset_vector:
    jmp 0xF000:start16 - 0xF0000
    times 16 - 5 db 0x90
