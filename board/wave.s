// wave.s: one CPU's load for the search after the PCIe link's errors (AArch64, no libc, a static ELF). What the engine does
// and burn.s does not, each by itself:
//   wave p    work and sleep in turn, at the same moment on every CPU that runs this: SDOT over memory as in burn m s, then
//             WFE until the half period is over. All of them read the same counter (CNTVCT); the half periods are 43, 85,
//             171 and 341 us, 1.4 ms of each in turn. CPU 4 (or 0) waits awake and wakes the others (SEV), as the
//             engine's main thread wakes its workers for a job
//   wave w    64 MiB of memory written without a pause: 32 MiB copied to the other 32 MiB and back
// Runs until a signal ends it, or its parent is gone. It writes nothing but its own buffer.
        .arch   armv8.2-a+dotprod
        .equ    HALF, 32 << 20
        .text
        .global _start
_start: ldr     x20, [sp]               // argc
        cmp     x20, #2
        b.lo    9f
        ldr     x9, [sp, #16]
        ldrb    w20, [x9]               // the letter
        mov     x0, #1                  // PR_SET_PDEATHSIG
        mov     x1, #9                  // SIGKILL
        mov     x2, #0
        mov     x3, #0
        mov     x4, #0
        mov     x8, #167                // prctl
        svc     #0
        adrp    x19, buf
        add     x19, x19, :lo12:buf
        ldr     x21, =HALF
        mov     x9, x19                 // some values, so that the pages are there
        ldr     x10, =0x0123456789abcdef
        lsr     x11, x21, #2            // 2 * HALF / 8
1:      str     x10, [x9], #8
        ror     x10, x10, #7
        subs    x11, x11, #1
        b.ne    1b
        cmp     w20, #'p'
        b.eq    2f
        cmp     w20, #'w'
        b.eq    6f
9:      mov     x0, #2
        mov     x8, #93                 // exit
        svc     #0

2:      sub     sp, sp, #16
        mov     x0, sp
        mov     x1, #0
        mov     x2, #0
        mov     x8, #168                // getcpu
        svc     #0
        ldr     w24, [sp]
        tst     w24, #3
        cset    w24, ne                 // 0: the one that stays awake
        add     x22, x19, x21, lsl #1   // the end
        mov     x9, x19
3:      isb                             // work or sleep?
        mrs     x1, cntvct_el0
        ubfx    x2, x1, #15, #2         // which half period: 2^10 .. 2^13 ticks of 24 MHz
        add     x2, x2, #10
        lsr     x3, x1, x2
        tbnz    x3, #0, 5f
        mov     x12, #8                 // 512 bytes with 48 SDOT for each 64
4:      ldp     q0, q1, [x9]
        ldp     q2, q3, [x9, #32]
        prfm    pldl1strm, [x9, #1024]
        .rept   3
        sdot    v16.4s, v0.16b, v1.16b
        sdot    v17.4s, v1.16b, v2.16b
        sdot    v18.4s, v2.16b, v3.16b
        sdot    v19.4s, v3.16b, v0.16b
        sdot    v20.4s, v0.16b, v2.16b
        sdot    v21.4s, v1.16b, v3.16b
        sdot    v22.4s, v2.16b, v0.16b
        sdot    v23.4s, v3.16b, v1.16b
        sdot    v24.4s, v0.16b, v3.16b
        sdot    v25.4s, v1.16b, v0.16b
        sdot    v26.4s, v2.16b, v1.16b
        sdot    v27.4s, v3.16b, v2.16b
        sdot    v28.4s, v0.16b, v0.16b
        sdot    v29.4s, v1.16b, v1.16b
        sdot    v30.4s, v2.16b, v2.16b
        sdot    v31.4s, v3.16b, v3.16b
        .endr
        add     x9, x9, #64
        subs    x12, x12, #1
        b.ne    4b
        cmp     x9, x22
        csel    x9, x19, x9, hs
        mov     x23, #1                 // it has worked: the next SEV is its to send
        b       3b
5:      cbz     x23, 51f                // the first look of this sleep clears an old event
        mov     x23, #0
        sevl
        wfe
51:     mov     x6, #1                  // the tick at which this half period ends
        lsl     x6, x6, x2
        sub     x7, x6, #1
        orr     x7, x1, x7
        sub     x7, x7, x1
        cbz     w24, 52f
        wfe                             // (woken by a SEV, an interrupt or the kernel's event stream)
        b       3b                      // (at its end, or to sleep on)
52:     isb
        mrs     x1, cntvct_el0
        lsr     x3, x1, x2
        tbnz    x3, #0, 52b
        sev
        b       3b

6:      mov     x9, x19                 // there
        add     x10, x19, x21
        bl      7f
        add     x9, x19, x21            // and back
        mov     x10, x19
        bl      7f
        b       6b
7:      lsr     x11, x21, #7
8:      ldp     q0, q1, [x9]
        ldp     q2, q3, [x9, #32]
        ldp     q4, q5, [x9, #64]
        ldp     q6, q7, [x9, #96]
        prfm    pldl1strm, [x9, #1024]
        stp     q0, q1, [x10]
        stp     q2, q3, [x10, #32]
        stp     q4, q5, [x10, #64]
        stp     q6, q7, [x10, #96]
        add     x9, x9, #128
        add     x10, x10, #128
        subs    x11, x11, #1
        b.ne    8b
        ret
        .ltorg
        .bss
        .balign 4096
buf:    .skip   HALF * 2
