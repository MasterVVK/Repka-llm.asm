// burn.s: one CPU at full load, as the engine loads it while it reads a prompt (AArch64, no libc, a static ELF): SDOT
// over a buffer of 8 MiB, larger than the caches, 128 of them for each 64 bytes, so some 2 GB/s a CPU from memory too.
// With one argument, whatever it is: no computing, but 64 MiB read again and again, as much as the memory gives. With two:
// these 64 MiB with 48 SDOT for each 64 bytes, so that the vector units and the memory both have about all they can do:
// no load of the engine is heavier than that.
// Runs until a signal ends it, or its parent is gone. It writes nothing but its own buffer.
        .arch   armv8.2-a+dotprod
        .equ    SIZE, 8 << 20
        .equ    LARGE, 64 << 20
        .text
        .global _start
_start: ldr     x20, [sp]               // argc
        mov     x0, #1                  // PR_SET_PDEATHSIG
        mov     x1, #9                  // SIGKILL
        mov     x2, #0
        mov     x3, #0
        mov     x4, #0
        mov     x8, #167                // prctl
        svc     #0
        adrp    x19, buf
        add     x19, x19, :lo12:buf
        mov     x9, x19                 // some values, so that the pages are there
        ldr     x10, =0x0123456789abcdef
        ldr     x11, =SIZE / 8
        ldr     x12, =LARGE / 8
        cmp     x20, #1
        csel    x11, x12, x11, hi
1:      str     x10, [x9], #8
        ror     x10, x10, #7
        subs    x11, x11, #1
        b.ne    1b
        cmp     x20, #2
        b.eq    5f
        ldr     x21, =SIZE / 64
        mov     x22, #8
        b.lo    2f
        ldr     x21, =LARGE / 64
        mov     x22, #3
2:      mov     x9, x19
        mov     x11, x21
3:      ldp     q0, q1, [x9]
        ldp     q2, q3, [x9, #32]
        prfm    pldl1strm, [x9, #1024]
        mov     x12, x22
4:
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
        subs    x12, x12, #1
        b.ne    4b
        add     x9, x9, #64
        subs    x11, x11, #1
        b.ne    3b
        b       2b
5:      mov     x9, x19                 // the memory alone
        ldr     x11, =LARGE / 128
6:      ldp     q0, q1, [x9]
        ldp     q2, q3, [x9, #32]
        ldp     q4, q5, [x9, #64]
        ldp     q6, q7, [x9, #96]
        prfm    pldl1strm, [x9, #1024]
        prfm    pldl1strm, [x9, #1088]
        add     x9, x9, #128
        subs    x11, x11, #1
        b.ne    6b
        b       5b
        .ltorg
        .bss
        .balign 4096
buf:    .skip   LARGE
