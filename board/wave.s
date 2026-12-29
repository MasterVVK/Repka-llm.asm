// wave.s: one CPU's load for the search after the PCIe link's errors (AArch64, no libc, a static ELF). What the engine does
// and burn.s does not, each by itself:
//   wave p    work and sleep in turn, at the same moment on every CPU that runs this: SDOT over memory as in burn m s, then
//             WFE until the half period is over. All of them read the same counter (CNTVCT); the half periods are 43, 85,
//             171 and 341 us, 1.4 ms of each in turn. The one that is given a second argument waits awake
//             and wakes the others (SEV), as the engine's main thread wakes its workers for a job: exactly one has to be
//   wave w    64 MiB of memory written without a pause: 32 MiB copied to the other 32 MiB and back
//   wave c    the most that a core itself can do: from 16 KiB in the L1 cache two loads, one SDOT and one FMLA a cycle, never
//             waiting for memory (burn.s goes through memory all the time)
//   wave d    the same in turn with sleep, as in wave p
//   wave b PERIOD WAIT PHASE   wave c in turn with a wait, each by itself to be chosen. PERIOD: m the four half periods of wave p in
//             turn, 0-9 one only, 2^(7 + PERIOD) ticks of 24 MHz: 5.3 us to 2.7 ms. WAIT: s sleep in WFE, as in wave d; y awake,
//             nothing but looks at the counter; h half of the work, evenly: a quarter of a microsecond of wave c, then as long
//             nothing. PHASE: 0 all together; 1 works while those with 0 wait (only with y and h)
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
        mov     x12, #16384 / 8         // those that stay in the L1 cache need no more, and begin at once
        cmp     w20, #'p'
        b.eq    1f
        cmp     w20, #'w'
        csel    x11, x11, x12, eq
1:      str     x10, [x9], #8
        ror     x10, x10, #7
        subs    x11, x11, #1
        b.ne    1b
        fmov    v8.4s, #1.5             // factors that keep the sums of FMLA finite for hours
        fmov    v9.4s, #-0.75
        fmov    v10.4s, #0.5
        fmov    v11.4s, #-1.25
        cmp     w20, #'p'
        b.eq    2f
        cmp     w20, #'w'
        b.eq    6f
        cmp     w20, #'c'
        b.eq    10f
        cmp     w20, #'d'
        b.eq    2f
        cmp     w20, #'b'
        b.ne    9f
        ldr     x0, [sp]                // PERIOD WAIT PHASE, and maybe one more
        cmp     x0, #5
        b.lo    9f
        ldr     x9, [sp, #24]
        ldrb    w25, [x9]
        cmp     w25, #'m'
        mov     w10, #'0' - 7
        sub     w25, w25, w10
        csel    w25, wzr, w25, eq       // 0: all four in turn
        ldr     x9, [sp, #32]
        ldrb    w26, [x9]
        ldr     x9, [sp, #40]
        ldrb    w27, [x9]
        and     x27, x27, #1
        cmp     x0, #6
        cset    w24, lo                 // 0: the one that stays awake and wakes the others
        b       21f
9:      mov     x0, #2
        mov     x8, #93                 // exit
        svc     #0

2:      ldr     x9, [sp]
        cmp     x9, #3
        cset    w24, lo                 // 0: the one that stays awake
        mov     w25, #0
        mov     w26, #'s'
        mov     x27, #0
21:
        add     x22, x19, x21, lsl #1   // the end
        mov     x9, x19
3:      isb                             // work or sleep?
        mrs     x1, cntvct_el0
        ubfx    x2, x1, #15, #2         // which half period: 2^10 .. 2^13 ticks of 24 MHz
        add     x2, x2, #10
        cmp     w25, #0
        csel    x2, x2, x25, eq
        lsr     x3, x1, x2
        eor     x3, x3, x27
        tbnz    x3, #0, 5f
        cmp     w20, #'p'
        b.ne    41f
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
41:     cmp     w26, #'h'
        b.eq    53f
        bl      12f                     // a quarter of a microsecond in the L1 cache
        mov     x23, #1
        b       3b
5:      cmp     w26, #'y'
        b.eq    3b
        cmp     w26, #'h'
        b.eq    53f
        cbz     x23, 51f                // the first look of this sleep clears an old event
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

53:     bl      12f                     // a quarter of a microsecond of work, then as long without
        mrs     x9, cntvct_el0
54:     isb
        mrs     x10, cntvct_el0
        sub     x10, x10, x9
        cmp     x10, #6
        b.lo    54b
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
10:     bl      12f
        b       10b
12:     mov     x10, x19                // 16 KiB: 64 steps of 256 bytes, each 16 loads, 8 SDOT, 8 FMLA. v16-v31 are the sums:
        mov     x11, #64                // eight for each kind, so that none waits for its own last result
13:     ldp     q0, q1, [x10]
        sdot    v16.4s, v0.16b, v1.16b
        fmla    v24.4s, v8.4s, v9.4s
        ldp     q2, q3, [x10, #32]
        sdot    v17.4s, v1.16b, v2.16b
        fmla    v25.4s, v9.4s, v10.4s
        ldp     q4, q5, [x10, #64]
        sdot    v18.4s, v2.16b, v3.16b
        fmla    v26.4s, v10.4s, v11.4s
        ldp     q6, q7, [x10, #96]
        sdot    v19.4s, v3.16b, v4.16b
        fmla    v27.4s, v11.4s, v8.4s
        ldp     q0, q1, [x10, #128]
        sdot    v20.4s, v4.16b, v5.16b
        fmla    v28.4s, v8.4s, v10.4s
        ldp     q2, q3, [x10, #160]
        sdot    v21.4s, v5.16b, v6.16b
        fmla    v29.4s, v9.4s, v11.4s
        ldp     q4, q5, [x10, #192]
        sdot    v22.4s, v6.16b, v7.16b
        fmla    v30.4s, v10.4s, v8.4s
        ldp     q6, q7, [x10, #224]
        sdot    v23.4s, v7.16b, v0.16b
        fmla    v31.4s, v11.4s, v9.4s
        add     x10, x10, #256
        subs    x11, x11, #1
        b.ne    13b
        ret
        .ltorg
        .bss
        .balign 4096
buf:    .skip   HALF * 2
