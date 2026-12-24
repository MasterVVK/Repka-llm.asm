// ============================================================================
// xshare.s — --xs-share: --xs-mem is for the experts and the talk together
// (docs/DESIGN.ru.md)
//
// A talk takes memory as it grows: its positions in the K and V cache, and the
// rows that a prompt and the passes of an answer hold until the request is over
// (main.s: rows_back). With --xs-mem for the experts alone all of that has to be
// set aside for the longest talk, --ctx, and lies idle in a short one. Here the
// experts have whatever the talk does not need. Before a prompt is run and as an
// answer grows the slots are cut down (xs_room): the experts that were used the
// longest ago go. After a request its rows are back, and when the next one is of
// a shorter talk the end of the cache is (talks.s: tk_rows_back): the slots grow
// again, and what is read next, or by --xs-idle, takes them. With --talks what the
// other talks hold, their positions and snapshots, is taken from the experts too.
//
// No result depends on it, only which experts are in memory. All of it is the
// main thread's, between two jobs of the pool.
// ============================================================================
        .include "constants.s"

        .equ XT_STEP,   8                       // slots come and go so many at a time (a power of 2)
        .equ XT_AHEAD,  128                     // positions of an answer provided for at a time
        .equ XT_PASS,   8                       // a pass writes fewer, from its first one on
        .equ XT_KEPT,   64                      // main.s: ROWS_KEPT
        .equ XT_LONG,   (3072 + XT_KEPT)        // a prompt's tokens that have rows at once, at most:
                                                // 1.5 RUN_TOKENS and those

        .equ XT_MEM,    0                       // xt_st: bytes for both (xs_open)
        .equ XT_MIN,    8                       //   the slots that the experts need at least
        .equ XT_KVT,    16                      //   bytes of a position in the caches
        .equ XT_RQ,     24                      //   of the rows of a prompt's token
        .equ XT_RA,     32                      //   of an answer's
        .equ XT_N,      40                      //   the request: its prompt's tokens (then the
                                                //   whole talk's), how many of a prompt's have
        .equ XT_ROWS,   48                      //   rows at once
        .equ XT_OTH,    56                      //   what the other talks hold, in positions
        .equ XT_MAX,    64                      //   the arena's slots, 0: not on
        .equ XT_LOST,   72                      //   experts that lost theirs for this request
        .equ XT_SZ,     80

        .text
        .global xt_open, xt_begin, xt_more, xt_end, xt_report, xt_st, xs_opt_share, xs_talk_to
        .global xt_talks, xt_parked

// uint64 xt_open(uint64 slots x0, uint64 least x1) -> x0 = the slots to start
// with, x1 = those that there always are (xs_open: x0 as many as --xs-mem holds,
// x1 what the experts need at least): without --xs-share x0 both times. The end
// when the longest talk would leave too few.
xt_open:
        ADR_L   x9, xs_opt_share
        ldr     x9, [x9]
        cbnz    x9, 1f
        mov     x1, x0
        ret
1:      stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        ADR_L   x19, xt_st
        ADR_L   x20, g_ctx
        str     x0, [x19, #XT_MAX]
        add     x1, x1, #(XT_STEP - 1)          // whole steps, unless all experts have a
        and     x1, x1, #~(XT_STEP - 1)         // slot
        cmp     x1, x0
        csel    x1, x1, x0, lo
        str     x1, [x19, #XT_MIN]
        ldr     x2, [x20, #CTX_MAX_SEQ]
        ADR_L   x3, g_kv_sz                     // the K cache, and V's
        ldr     x3, [x3]
        udiv    x3, x3, x2
        lsl     x3, x3, #1
        ADR_L   x9, qsa_pk                      // and the blocks' keys of the layers with
        ldr     x10, [x20, #CTX_N_ALL]          // an indexer (qsa.s)
3:      ldr     x11, [x9], #8
        add     x12, x3, #(QSA_D * 4 / QSA_B)
        cmp     x11, #0
        csel    x3, x12, x3, ne
        subs    x10, x10, #1
        b.ne    3b
        str     x3, [x19, #XT_KVT]
        ldr     x4, [x20, #CTX_IS_Q4]           // the streams (v7)
        cmp     x4, #0
        mov     x4, #HC
        csel    x4, x4, xzr, ne
        add     x4, x4, #2                      // the residual, the experts' inputs
        ldr     x5, [x20, #CTX_DIM]
        lsl     x6, x5, #2
        mul     x7, x4, x6
        str     x7, [x19, #XT_RA]
        ldr     x8, [x20, #CTX_N_USED]          // a prompt's tokens: the experts' outputs
        madd    x7, x8, x6, x7                  // and the inputs quantized, dim * 5 / 4
        add     x7, x7, x5
        add     x7, x7, x5, lsr #2
        str     x7, [x19, #XT_RQ]
        bl      xt_least
        mov     x0, #0
        mov     x1, #XT_KEPT
        bl      xt_rest
        ldr     x1, [x19, #XT_MIN]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// void xt_least(void): the end when the longest talk beside XT_OTH would leave too
// few slots
xt_least:
        stp     x29, x30, [sp, #-16]!
        ADR_L   x9, g_ctx
        ldr     x0, [x9, #CTX_MAX_SEQ]
        mov     x9, #XT_LONG
        cmp     x0, x9
        csel    x1, x0, x9, lo
        sub     x2, x0, x1
        bl      xt_left
        ADR_L   x9, xt_st
        ldr     x9, [x9, #XT_MIN]
        cmp     x0, x9
        b.lt    1f
        ldp     x29, x30, [sp], #16
        ret
1:      mov     x0, #2
        ADR_L   x1, xt_m_small
        bl      write_cstr
        mov     x0, #1
        b       sys_exit_group

// void xt_talks(void): after talk_init: with several talks the longest one may have
// all their snapshots beside it (talks.s: tk_fit)
xt_talks:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MAX]
        cbz     x10, 1f
        ADR_L   x10, tk_n
        ldr     x10, [x10]
        cmp     x10, #1
        b.ls    1f
        ADR_L   x11, tk_cost
        ldr     x11, [x11, #8]
        mul     x10, x10, x11
        str     x10, [x9, #XT_OTH]
        stp     x29, x30, [sp, #-16]!
        bl      xt_least
        ldp     x29, x30, [sp], #16
        ADR_L   x9, xt_st
        str     xzr, [x9, #XT_OTH]              // (none yet)
1:      ret

// int64 xt_left(uint64 p x0, uint64 q x1, uint64 a x2) -> x0 = the slots that a
// talk of p positions with the rows of q tokens of a prompt and a of an answer
// leaves beside the others, below 0 when it needs more than there is. Leaf, x9-x13.
xt_left:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MEM]
        ldp     x11, x12, [x9, #XT_KVT]
        ldr     x13, [x9, #XT_RA]
        msub    x10, x0, x11, x10
        msub    x10, x1, x12, x10
        msub    x10, x2, x13, x10
        ldr     x13, [x9, #XT_OTH]
        msub    x10, x13, x11, x10
        ADR_L   x9, xs_st
        ldr     x9, [x9, #XS_EB]
        sdiv    x0, x10, x9
        ret

// uint64 xt_slots(p, q, a, as xt_left's) -> x0 = the slots that the experts get
// beside it, in whole steps, XT_MIN to XT_MAX. x9-x13.
xt_slots:
        ADR_L   x9, g_ctx                       // (not past the longest talk)
        ldr     x9, [x9, #CTX_MAX_SEQ]
        cmp     x0, x9
        csel    x0, x0, x9, lo
        cmp     x1, x9
        csel    x1, x1, x9, lo
        stp     x29, x30, [sp, #-16]!
        bl      xt_left
        and     x0, x0, #~(XT_STEP - 1)
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MIN]
        cmp     x0, x10
        csel    x0, x0, x10, gt
        ldr     x10, [x9, #XT_MAX]
        cmp     x0, x10
        csel    x0, x0, x10, lo
        ldp     x29, x30, [sp], #16
        ret

// uint64 xt_rest(uint64 p x0, uint64 kept x1) -> x0 = the slots between two
// requests, in a talk of p positions with rows of kept tokens: all but what a
// short question and the start of its answer take
xt_rest:
        mov     x2, #XT_AHEAD
        add     x1, x1, x2
        add     x0, x0, x2, lsl #1
        b       xt_slots

// void xt_begin(uint64 start x0, uint64 n x1, uint64 run x2, uint64 kept x3):
// before a prompt of n tokens is run from start on: the experts have what it, the
// answer's first tokens and the other talks leave. run: the tokens it runs at a
// time, at most; kept: the first ones, whose rows may be there from before.
xt_begin:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MAX]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, x1
        cmp     x0, x3                          // those of the run, past the kept ones
        csel    x10, x0, x3, hi
        subs    x10, x1, x10
        csel    x10, x10, xzr, hi
        cmp     x10, x2
        csel    x10, x10, x2, lo
        add     x10, x10, x3
        stp     x1, x10, [x9, #XT_N]
        bl      talk_others
        ADR_L   x9, xt_st
        str     x0, [x9, #XT_OTH]
        mov     x0, x19
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32

// void xt_more(uint64 p x0): the answer has reached position p: memory for
// XT_AHEAD more (xs_talk_to: the last position that a pass may start at then)
xt_more:
        add     x0, x0, #XT_AHEAD
        ADR_L   x9, xs_talk_to
        str     x0, [x9]
        add     x0, x0, #XT_PASS
        ADR_L   x9, g_ctx
        ldr     x9, [x9, #CTX_MAX_SEQ]
        cmp     x0, x9
        csel    x0, x0, x9, lo
        ADR_L   x9, xt_st
        ldp     x2, x1, [x9, #XT_N]
        subs    x2, x0, x2
        csel    x2, x2, xzr, hi
        stp     x29, x30, [sp, #-16]!
        bl      xt_slots
        ldp     x29, x30, [sp], #16
        b       xs_room

// void xt_parked(uint64 k x0): --talks: the talk in place has left it (talks.s:
// tk_park), and the next one may begin with a copy of the rows of k tokens: memory
// for that beside what all of them hold
xt_parked:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MAX]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, x0
        bl      talk_others
        ADR_L   x9, xt_st
        str     x0, [x9, #XT_OTH]
        mov     x0, x19
        mov     x1, #0
        mov     x2, #0
        bl      xt_slots
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        b       xs_room

// void xt_end(uint64 p x0, uint64 kept x1): a request is over, the talk has p
// positions, and its rows but for those of kept tokens are back: the experts have
// the rest
xt_end:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MAX]
        cbnz    x10, 1f
        ret
1:      str     x0, [x9, #XT_N]
        stp     x29, x30, [sp, #-16]!
        bl      xt_rest
        ldp     x29, x30, [sp], #16
        b       xs_room

// void xt_report(void): after xt_end: the experts' slots, the talk's positions, the
// experts that lost their slots since the last report, what the other talks hold
xt_report:
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_MAX]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-16]!
        mov     x0, #2
        ADR_L   x1, xt_m_r1
        bl      write_cstr
        mov     x0, #2
        ADR_L   x9, xs_st
        ldr     x1, [x9, #XS_SLOTS]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xt_m_r2
        bl      write_cstr
        mov     x0, #2
        ADR_L   x9, xt_st
        ldr     x1, [x9, #XT_N]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xt_m_r3
        bl      write_cstr
        mov     x0, #2
        ADR_L   x9, xt_st
        ldr     x1, [x9, #XT_LOST]
        str     xzr, [x9, #XT_LOST]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xt_m_r4
        bl      write_cstr
        ADR_L   x9, xt_st
        ldr     x9, [x9, #XT_OTH]
        cbz     x9, 2f
        mov     x0, #2
        ADR_L   x1, xt_m_r41
        bl      write_cstr
        mov     x0, #2
        ADR_L   x9, xt_st
        ldr     x1, [x9, #XT_OTH]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xt_m_r5
        bl      write_cstr
2:      mov     x0, #2
        ADR_L   x1, xt_m_nl
        bl      write_cstr
        ldp     x29, x30, [sp], #16
        ret

// void xs_room(uint64 n x0): the experts have the arena's first n slots from now
// on. When more are in use the experts used the longest ago lose theirs, those in
// the slots past n move into the ones that are free then, and the pages of these
// go back to the system.
xs_room:
        ADR_L   x9, xs_st
        ldr     x10, [x9, #XS_SLOTS]
        cmp     x0, x10
        b.eq    1f
        str     x0, [x9, #XS_SLOTS]
        ldr     x10, [x9, #XS_USED]
        cmp     x0, x10
        b.lo    2f
1:      ret
2:      stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x9
        mov     x20, x0
        mov     x21, x10                        // those in use
        str     xzr, [x19, #XS_LIM]             // (no prompt: any slot)
        bl      xs_drain                        // no read may be on its way into one
        bl      xs_unpin
        sub     x22, x21, x20                   // so many experts have to go
        ADR_L   x9, xt_st
        ldr     x10, [x9, #XT_LOST]
        add     x10, x10, x22
        str     x10, [x9, #XT_LOST]
3:      bl      xs_victim
        tbnz    x0, #63, 9f
        ldr     x9, [x19, #XS_WHERE]
        ldr     w10, [x9, x0, lsl #2]
        str     wzr, [x9, x0, lsl #2]
        sub     w10, w10, #1                    // its slot: nobody's
        ldr     x9, [x19, #XS_KEYOF]
        mov     w11, #-1
        str     w11, [x9, x10, lsl #2]
        ldr     x9, [x19, #XS_RM]
        movz    w11, #0x7f80, lsl #16
        str     w11, [x9, x0, lsl #2]
        subs    x22, x22, #1
        b.ne    3b
        ldr     x23, [x19, #XS_KEYOF]
        ldr     x24, [x19, #XS_EB]
        mov     x22, x20                        // s: the slots past n
        mov     x9, #0                          // t: the free ones before
4:      ldr     w10, [x23, x22, lsl #2]
        tbnz    w10, #31, 7f
5:      ldr     w11, [x23, x9, lsl #2]
        tbnz    w11, #31, 6f
        add     x9, x9, #1
        b       5b
6:      str     w10, [x23, x9, lsl #2]          // s's expert into t
        ldr     x11, [x19, #XS_WHERE]
        add     w12, w9, #1
        str     w12, [x11, x10, lsl #2]
        ldr     x11, [x19, #XS_FLAGS]
        add     x12, x11, x22, lsl #4
        ldp     x12, x13, [x12]
        add     x11, x11, x9, lsl #4
        stp     x12, x13, [x11]
        ldr     x12, [x19, #XS_ARENA]
        madd    x10, x22, x24, x12
        madd    x11, x9, x24, x12
        mov     x12, x24
61:     ldp     q0, q1, [x10], #32
        ldp     q2, q3, [x10], #32
        stp     q0, q1, [x11], #32
        stp     q2, q3, [x11], #32
        subs    x12, x12, #64
        b.hi    61b
7:      add     x22, x22, #1
        cmp     x22, x21
        b.lo    4b
        str     x20, [x19, #XS_USED]
        ldr     x0, [x19, #XS_ARENA]
        mov     x1, x24
        mov     x2, x20
        mov     x3, x21
        bl      rows_free_ab
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret
9:      mov     x0, #2                          // (never: XT_MIN)
        ADR_L   x1, xt_m_pins
        bl      write_cstr
        mov     x0, #1
        b       sys_exit_group

        .section .rodata
xt_m_small: .asciz "[asm-llm] --xs-share: --xs-mem is too small for a talk of --ctx tokens beside the experts that have to stay\n"
xt_m_pins: .asciz "[asm-llm] --xs-share: no expert can lose its slot\n"
xt_m_r1: .asciz "[asm-llm] share  : room for "
xt_m_r2: .asciz " experts beside a talk of "
xt_m_r3: .asciz " tokens, "
xt_m_r4: .asciz " gave way during it"
xt_m_r41: .asciz ", "
xt_m_r5: .asciz " tokens' memory held by other talks"
xt_m_nl: .asciz "\n"

        .data
        .balign 8
xs_talk_to: .quad -1                            // a pass from a later position calls xt_more

        .bss
        .balign 8
xt_st:  .skip XT_SZ
xs_opt_share: .skip 8                           // --xs-share
