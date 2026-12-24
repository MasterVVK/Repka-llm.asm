// ============================================================================
// cool.s — --cool T: rests for a board that gets too hot (docs/DESIGN.ru.md)
//
// A long text or a long answer keeps the fast cores busy for minutes, and a
// small cooler does not carry the heat away: the Repka Pi 5 is at 85 C after
// one minute of reading. With --cool T the engine works as fast as the cooler
// allows:
// - Every pass of a layer begins with cool_step: the main thread, between two
//   jobs of the pool. Four times a second it looks at the board's sensors
//   (/sys/class/thermal), of which the hottest counts.
// - Above T each stretch of work is followed by a rest, which grows with the
//   temperature: at T + COOL_SPAN it is as long as the work. The temperature
//   settles a little above T, and no more time is lost than that takes.
// - It never waits for the board to cool down. On a hot day, or with a sensor
//   that is stuck, the rests end at COOL_FAR times the work: slower, not still.
// - The main thread sleeps for a rest as soon as it is worth it (COOL_LEAST).
//   The workers find no job and sleep too (threads.s); reads from a disk go on.
// - Nothing but the time changes: tokens and logits stay the same bit for bit.
// ============================================================================
        .include "constants.s"

        .equ SYS_nanosleep, 101
        .equ COOL_ZONES, 10                     // thermal_zone0 .. 9
        .equ COOL_LOOK,  250000000              // ns from one look at the sensors to the next
        .equ COOL_LEAST, 10000000               // ns: the shortest rest,
        .ifndef COOL_MOST
        .equ COOL_MOST,  2000000000             // the longest one: a client that leaves waits for its end
        .endif
        .equ COOL_SPAN,  4000                   // millidegrees above T: as much rest as work
        .equ COOL_FAR,   3                      // rest for one of work, at most

        .equ CL_T,      0                       // u64 --cool, millidegrees; 0: off
        .equ CL_N,      8                       // u64 sensors
        .equ CL_WAS,    16                      // u64 ns: when the last step ended
        .equ CL_SEEN,   24                      // u64 ns: the last look at the sensors,
        .equ CL_HOT,    32                      // u64 the hottest one then
        .equ CL_OWED,   40                      // u64 ns of rest that were too short
        .equ CL_REST,   48                      // u64 ns rested since the last report,
        .equ CL_TOP,    56                      // u64 the hottest sensor since then
        .equ CL_FD,     64                      // u32 [COOL_ZONES]
        .equ CL_SZ,     (CL_FD + 4 * COOL_ZONES)

        .text
        .global cool_open, cool_begin, cool_step, cool_report, cool_st, cool_from

// void cool_open(void): --cool: the sensors stay open. None: a message, the end.
cool_open:
        ADR_L   x9, cool_st
        ldr     x10, [x9, #CL_T]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x9
        ADR_L   x0, cool_from                   // --cool-from: this file alone
        ldr     x0, [x0]
        cbz     x0, 2f
        bl      sys_open_ro
        tbnz    x0, #63, 9f
        str     w0, [x19, #CL_FD]
        mov     x0, #1
        str     x0, [x19, #CL_N]
        b       5f
2:      mov     x20, #0
3:      add     w1, w20, #'0'
        ADR_L   x0, cool_digit
        strb    w1, [x0]
        ADR_L   x0, cool_path
        bl      sys_open_ro
        tbnz    x0, #63, 4f                     // (no such zone)
        ldr     x9, [x19, #CL_N]
        add     x10, x19, #CL_FD
        str     w0, [x10, x9, lsl #2]
        add     x9, x9, #1
        str     x9, [x19, #CL_N]
4:      add     x20, x20, #1
        cmp     x20, #COOL_ZONES
        b.lo    3b
5:      ldr     x9, [x19, #CL_N]
        cbz     x9, 9f
        bl      cool_look
        cbz     x0, 9f                          // (nothing that reads as a temperature)
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
9:      mov     x0, #2
        ADR_L   x1, cool_m_none
        bl      write_cstr
        mov     x0, #1
        b       sys_exit_group

// uint64 cool_look(void) -> x0 = the hottest sensor, millidegrees (0: none
// tells one). x19 = cool_st. Leaf, x9-x15.
cool_look:
        sub     sp, sp, #32
        mov     x11, #0
        mov     x12, #0                         // the hottest
        ldr     x13, [x19, #CL_N]
        add     x14, x19, #CL_FD
1:      cmp     x11, x13
        b.hs    5f
        ldr     w0, [x14, x11, lsl #2]
        add     x11, x11, #1
        mov     x1, sp
        mov     x2, #16
        mov     x3, #0                          // (from its start: the value of now)
        SYSCALL SYS_pread64
        cmp     x0, #0
        b.le    1b                              // (a sensor that is switched off)
        mov     x9, sp
        add     x10, x9, x0
        mov     x15, #0
2:      cmp     x9, x10
        b.hs    3f
        ldrb    w1, [x9], #1
        sub     w1, w1, #'0'
        cmp     w1, #9
        b.hi    3f                              // the line's end; below zero: 0
        mov     x2, #10
        madd    x15, x15, x2, x1
        b       2b
3:      cmp     x15, x12
        csel    x12, x15, x12, hi
        b       1b
5:      mov     x0, x12
        add     sp, sp, #32
        ret

// void cool_begin(void): a request begins: the time before it was no work.
cool_begin:
        ADR_L   x9, cool_st
        ldr     x10, [x9, #CL_T]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-16]!
        bl      sys_clock_ns
        ADR_L   x9, cool_st
        str     x0, [x9, #CL_WAS]
        str     xzr, [x9, #CL_OWED]
        ldp     x29, x30, [sp], #16
        ret

// void cool_step(void): the main thread, no job running: a rest if the board
// is hot. Keeps x19-x29.
cool_step:
        ADR_L   x9, cool_st
        ldr     x10, [x9, #CL_T]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x9
        bl      sys_clock_ns
        mov     x20, x0
        ldr     x1, [x19, #CL_SEEN]
        sub     x1, x20, x1
        ldr     x2, =COOL_LOOK
        cmp     x1, x2
        b.lo    2f
        str     x20, [x19, #CL_SEEN]
        bl      cool_look
        str     x0, [x19, #CL_HOT]
        ldr     x1, [x19, #CL_TOP]
        cmp     x0, x1
        csel    x1, x0, x1, hi
        str     x1, [x19, #CL_TOP]
2:      ldr     x1, [x19, #CL_WAS]
        sub     x1, x20, x1                     // the work since the last step
        str     x20, [x19, #CL_WAS]
        mov     x21, #0
        ldr     x2, [x19, #CL_HOT]
        ldr     x3, [x19, #CL_T]
        subs    x2, x2, x3
        b.ls    8f                              // cool enough: nothing is owed
        mov     x3, #(COOL_FAR * COOL_SPAN)
        cmp     x2, x3
        csel    x2, x2, x3, ls
        mul     x1, x1, x2
        mov     x2, #COOL_SPAN
        udiv    x1, x1, x2
        ldr     x21, [x19, #CL_OWED]
        add     x21, x21, x1
        ldr     x2, =COOL_LEAST
        cmp     x21, x2
        b.lo    8f
        ldr     x2, =COOL_MOST
        cmp     x21, x2
        csel    x21, x21, x2, ls
        ldr     x2, =1000000000
        udiv    x3, x21, x2
        msub    x4, x3, x2, x21
        stp     x3, x4, [sp, #48]               // timespec
        add     x0, sp, #48
        mov     x1, #0
        SYSCALL SYS_nanosleep
        bl      sys_clock_ns
        str     x0, [x19, #CL_WAS]
        sub     x0, x0, x20
        ldr     x1, [x19, #CL_REST]
        add     x1, x1, x0
        str     x1, [x19, #CL_REST]
        mov     x21, #0
8:      str     x21, [x19, #CL_OWED]
        ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void cool_report(void): after an answer: how long the engine rested for it.
cool_report:
        ADR_L   x9, cool_st
        ldr     x10, [x9, #CL_REST]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, x9
        mov     x0, #2
        ADR_L   x1, cool_m_r1
        bl      write_cstr
        ldr     d0, [x19, #CL_REST]
        ucvtf   d0, d0
        ldr     x1, =1000000000
        ucvtf   d1, x1
        fdiv    d0, d0, d1
        mov     x0, #2
        bl      write_f64_2dp
        mov     x0, #2
        ADR_L   x1, cool_m_r2
        bl      write_cstr
        ldr     d0, [x19, #CL_TOP]
        ucvtf   d0, d0
        mov     x1, #1000
        ucvtf   d1, x1
        fdiv    d0, d0, d1
        mov     x0, #2
        bl      write_f64_2dp
        mov     x0, #2
        ADR_L   x1, cool_m_r3
        bl      write_cstr
        str     xzr, [x19, #CL_REST]
        str     xzr, [x19, #CL_TOP]
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

        .section .rodata
cool_m_none: .asciz "[asm-llm] --cool: no sensor in /sys/class/thermal, or the file of --cool-from tells no temperature\n"
cool_m_r1: .asciz "[asm-llm] cool   : "
cool_m_r2: .asciz " s of rest, the hottest sensor "
cool_m_r3: .asciz " C\n"

        .data
cool_path: .ascii "/sys/class/thermal/thermal_zone"
cool_digit: .asciz "0/temp"

        .bss
        .balign 8
cool_st: .skip CL_SZ                            // CL_T: --cool
        .balign 8
cool_from: .skip 8                              // --cool-from
