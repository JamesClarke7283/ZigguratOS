.section .text
.code64
.extern interrupt_handler
.global isr0
isr0:
    pushq $0
    pushq $0
    jmp interrupt_common
.global isr1
isr1:
    pushq $0
    pushq $1
    jmp interrupt_common
.global isr2
isr2:
    pushq $0
    pushq $2
    jmp interrupt_common
.global isr3
isr3:
    pushq $0
    pushq $3
    jmp interrupt_common
.global isr4
isr4:
    pushq $0
    pushq $4
    jmp interrupt_common
.global isr5
isr5:
    pushq $0
    pushq $5
    jmp interrupt_common
.global isr6
isr6:
    pushq $0
    pushq $6
    jmp interrupt_common
.global isr7
isr7:
    pushq $0
    pushq $7
    jmp interrupt_common
.global isr8
isr8:
    pushq $8
    jmp interrupt_common
.global isr9
isr9:
    pushq $0
    pushq $9
    jmp interrupt_common
.global isr10
isr10:
    pushq $10
    jmp interrupt_common
.global isr11
isr11:
    pushq $11
    jmp interrupt_common
.global isr12
isr12:
    pushq $12
    jmp interrupt_common
.global isr13
isr13:
    pushq $13
    jmp interrupt_common
.global isr14
isr14:
    pushq $14
    jmp interrupt_common
.global isr15
isr15:
    pushq $0
    pushq $15
    jmp interrupt_common
.global isr16
isr16:
    pushq $0
    pushq $16
    jmp interrupt_common
.global isr17
isr17:
    pushq $17
    jmp interrupt_common
.global isr18
isr18:
    pushq $0
    pushq $18
    jmp interrupt_common
.global isr19
isr19:
    pushq $0
    pushq $19
    jmp interrupt_common
.global isr20
isr20:
    pushq $0
    pushq $20
    jmp interrupt_common
.global isr21
isr21:
    pushq $21
    jmp interrupt_common
.global isr22
isr22:
    pushq $0
    pushq $22
    jmp interrupt_common
.global isr23
isr23:
    pushq $0
    pushq $23
    jmp interrupt_common
.global isr24
isr24:
    pushq $0
    pushq $24
    jmp interrupt_common
.global isr25
isr25:
    pushq $0
    pushq $25
    jmp interrupt_common
.global isr26
isr26:
    pushq $0
    pushq $26
    jmp interrupt_common
.global isr27
isr27:
    pushq $0
    pushq $27
    jmp interrupt_common
.global isr28
isr28:
    pushq $0
    pushq $28
    jmp interrupt_common
.global isr29
isr29:
    pushq $29
    jmp interrupt_common
.global isr30
isr30:
    pushq $30
    jmp interrupt_common
.global isr31
isr31:
    pushq $0
    pushq $31
    jmp interrupt_common
.global isr32
isr32:
    pushq $0
    pushq $32
    jmp interrupt_common
interrupt_common:
    cld
    pushq %rax
    pushq %rbx
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %rbp
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, %rdi
    movq %rsp, %rbx
    andq $-16, %rsp
    call interrupt_handler
    movq %rbx, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax
    addq $16, %rsp
    iretq
.section .rodata
.global isr_table
isr_table:
    .quad isr0
    .quad isr1
    .quad isr2
    .quad isr3
    .quad isr4
    .quad isr5
    .quad isr6
    .quad isr7
    .quad isr8
    .quad isr9
    .quad isr10
    .quad isr11
    .quad isr12
    .quad isr13
    .quad isr14
    .quad isr15
    .quad isr16
    .quad isr17
    .quad isr18
    .quad isr19
    .quad isr20
    .quad isr21
    .quad isr22
    .quad isr23
    .quad isr24
    .quad isr25
    .quad isr26
    .quad isr27
    .quad isr28
    .quad isr29
    .quad isr30
    .quad isr31
    .quad isr32
.section .note.GNU-stack,"",@progbits
