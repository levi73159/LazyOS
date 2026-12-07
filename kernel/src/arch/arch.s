.extern interruptHandler

.section .text
.global loadIDT
loadIDT:
    lidt (%rdi)
    ret

.global asm_loadGDT
asm_loadGDT:
    lgdt (%rdi)
    ret

.global interruptCommon
interruptCommon:

.Lno_swapgs_entry:
    push %rax
    push %rbx
    push %rcx
    push %rdx
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15
    push %rdi
    push %rsi
    push %rbp

    mov $0, %rax
    mov %ds, %ax
    push %rax 

    mov $0x10, %ax
    mov %ax, %ds
    mov %ax, %es

    mov %rsp, %rbx
    mov %rbx, %rdi              # syscallHandler(frame)

    sub $512, %rsp
    and $-16, %rsp
    fxsave64 (%rsp)

    mov %rsp, %rsi
    call interruptHandler

    fxrstor64 (%rsp)
    mov %rbx, %rsp             

    pop %rax
    mov %ax, %ds
    mov %ax, %es

    pop %rbp
    pop %rsi
    pop %rdi
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    add $16, %rsp

.Lno_swapgs_exit:
.global interruptReturn
interruptReturn:
    iretq

.global syscallEntry
.extern user_rsp
.extern kernel_rsp
.extern syscallHandler
syscallEntry:
    mov %rsp, user_rsp(%rip)
    mov kernel_rsp(%rip), %rsp

    # Keep this invocation's user RSP in its kernel-stack syscall frame.
    pushq user_rsp(%rip)

    # saves r11 (rflags)
    push %r11 
    # saves rcx (rip)
    push %rcx 

    push %rax
    push %rbx
    # skip rcx since is saved above
    push %rdx
    push %r8
    push %r9
    push %r10
    # skip r11 since is saved above
    push %r12
    push %r13
    push %r14
    push %r15

    push %rdi
    push %rsi
    push %rbp

    # RBX's original value has already been pushed.
    # Keep the general-register frame address in RBX.
    mov %rsp, %rbx              # RBX is call safe under the x86-64 c calling conventions
    mov %rbx, %rdi              # syscallHandler(frame), 

    # Allocate 512 bytes and align downward to 16 bytes.
    sub $512, %rsp
    and $-16, %rsp
    fxsave64 (%rsp)

    # Second argument: aligned snapshot of the user's SIMD state.
    mov %rsp, %rsi
    call syscallHandler

    fxrstor64 (%rsp)
    mov %rbx, %rsp             # Restore general-register frame position

    # AMD SYSRET can preserve cached SS attributes. Reload a valid
    # kernel data descriptor before restoring the user registers.
    mov $0x10, %ax
    mov %ax, %ss

    pop %rbp
    pop %rsi
    pop %rdi

    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r10
    pop %r9
    pop %r8
    pop %rdx
    pop %rbx
    pop %rax

    pop %rcx 
    pop %r11 

    # Return using this frame's RSP, not the shared entry scratch variable.
    mov (%rsp), %rsp
    sysretq

# Return a validated common Frame to ring 3, including independent RCX/R11.
# RDI = kernel Frame pointer; RSI = aligned, validated FXSAVE64 image.
.global restoreSignalContext
.type restoreSignalContext, @function
restoreSignalContext:
    cli
    mov %rdi, %rdx              # Keep the frame pointer until RDX is restored last.

    # IRETQ consumes RIP, CS, RFLAGS, RSP, SS, in that order.
    pushq $0x1b                # User data selector (SS).
    pushq 128(%rdx)            # Frame.rsp
    pushq 136(%rdx)            # Frame.rflags (sanitized by sigexit).
    pushq $0x23                # User code selector (CS).
    pushq 120(%rdx)            # Frame.rip

    mov $0x1b, %ax
    mov %ax, %ds
    mov %ax, %es
    # Do not reload FS/GS: retain the current thread's TLS bases.
    fxrstor64 (%rsi)

    mov   0(%rdx), %rax
    mov   8(%rdx), %rbx
    mov  16(%rdx), %rcx
    mov  32(%rdx), %rsi
    mov  40(%rdx), %rdi
    mov  48(%rdx), %rbp
    mov  56(%rdx), %r8
    mov  64(%rdx), %r9
    mov  72(%rdx), %r10
    mov  80(%rdx), %r11
    mov  88(%rdx), %r12
    mov  96(%rdx), %r13
    mov 104(%rdx), %r14
    mov 112(%rdx), %r15
    mov  24(%rdx), %rdx
    iretq
.size restoreSignalContext, .-restoreSignalContext

.global enterUserMode
.type enterUserMode, @function # RDI: Frame pointer, RSI: aligned initial SIMD state
enterUserMode:
    cli
    fxrstor64 (%rsi) # Load clean SIMD state before restoring user RSI.

    mov $0x1b, %ax
    mov %ax, %ds
    mov %ax, %es

    mov 0(%rdi), %rax
    mov 8(%rdi), %rbx
    mov 16(%rdi), %rcx
    mov 24(%rdi), %rdx
    mov 32(%rdi), %rsi
    mov 48(%rdi), %rbp
    mov 56(%rdi), %r8
    mov 64(%rdi), %r9
    mov 72(%rdi), %r10
    mov 80(%rdi), %r11
    mov 88(%rdi), %r12
    mov 96(%rdi), %r13
    mov 104(%rdi), %r14
    mov 112(%rdi), %r15
    
    pushq $0x1b # user data selector (SS)
    pushq 128(%rdi) # Frame.rsp
    pushq 136(%rdi) # Frame.rflags
    pushq $0x23 # user code selector (CS)
    pushq 120(%rdi) # Frame.rip

    mov 40(%rdi), %rdi # restore RDI last
    iretq
.size enterUserMode, .-enterUserMode
