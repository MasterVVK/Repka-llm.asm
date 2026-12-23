// ============================================================================
// xguess.s — --xs-guess: an expert that a layer of an answer will choose, read
// before the layer is computed (docs/DESIGN.ru.md)
//
// A layer names its experts only after its attention, and what is missing is
// then waited for. The streams that the layer begins with tell most of the
// choice already: here they are mixed as the MLP's mixer will do it, but with
// the gates that this layer had for the last token of the pass before (they
// change little from a token to the next), and the router's rows give the
// logits. The missing expert that they name for the most tokens of the pass,
// by the greatest margin, is read from now on, while the attention runs.
//
// A guess changes no result, only which experts are in memory when they are
// asked for. A wrong one costs a read and a slot; the slot goes back first of
// all, as the expert's last use was long ago.
// ============================================================================
        .include "constants.s"

        .equ XG_MOST,   0                       // xg_st: the most reads a layer, 0: no guess
        .equ XG_GATES,  8                       //   f32 [layers][HC][dim] the norm's weights times the gates / HC
        .equ XG_HROW,   16                      //   the job: the streams of the pass's first token
        .equ XG_C,      24                      //   the layer's row of XG_GATES
        .equ XG_W,      32                      //   its router's rows (BF16)
        .equ XG_B,      40                      //   tokens
        .equ XG_NLAST,  48                      //   the reads of the last guess (xg_last)
        .equ XG_N,      56                      //   u64 [2]: reads made, those that were right
        .equ XG_NOW,    72                      //   f32 XS_NOW at the last guess
        .equ XG_SZ,     80
        .equ XG_KMAX,   4096                    // dim at most
        .equ XG_EXP,    512                     // experts at most
        .equ XG_READS,  8                       // reads a layer at most

        .text
        .global xg_open, xg_ahead, xg_gates, xg_report, xg_opt_n

// void xg_open(void): after xs_open: --xs-guess, if some experts are on disk
// and the model has streams (v7)
xg_open:
        ADR_L   x9, xg_opt_n
        ldr     x9, [x9]
        cbz     x9, 1f
        ADR_L   x10, xs_st
        ldr     x10, [x10, #XS_NL]
        cbz     x10, 1f
        ADR_L   x11, g_ctx
        ldr     x12, [x11, #CTX_IS_Q4]
        cbz     x12, 1f
        ldr     x12, [x11, #CTX_DIM]
        ldr     x13, [x11, #CTX_N_EXP]
        ldr     x14, [x11, #CTX_N_LAYERS]
        mov     x15, #XG_EXP
        mov     x16, #Q4R16_MAX
        cmp     x12, #XG_KMAX
        ccmp    x13, x15, #2, ls
        ccmp    x14, x16, #2, ls
        b.ls    2f
1:      ret
2:      stp     x29, x30, [sp, #-16]!
        ADR_L   x10, xg_st
        cmp     x9, #XG_READS
        mov     x11, #XG_READS
        csel    x9, x9, x11, lo
        str     x9, [x10, #XG_MOST]
        mul     x0, x14, x12
        lsl     x0, x0, #4
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    9f
        ADR_L   x10, xg_st
        str     x0, [x10, #XG_GATES]
        ldp     x29, x30, [sp], #16
        ret
9:      ADR_L   x1, xg_m_mem
        b       xs_fail

// void xg_gates(void): q35_prefill, when the MLP's mixer of a pass has run on
// the CPU (x19 = g_ctx, x20 the end of its tokens, x24 the layer, x25, x26 the
// pass's first token and how many): the last token's gates are kept for the
// layer's next guess. Keeps x19-x29.
xg_gates:
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_MOST]
        cbz     x10, 1f
        add     x11, x25, x26
        cmp     x11, x20
        b.eq    2f
1:      ret
2:      stp     x29, x30, [sp, #-16]!
        ADR_L   x11, xg_known
        mov     w12, #1
        strb    w12, [x11, x24]
        sub     x12, x26, #1
        ADR_L   x11, xg_job
        stp     x24, x12, [x11]
        ADR_L   x0, xg_g_item
        mov     x1, #HC
        bl      tp_for
        ldp     x29, x30, [sp], #16
        ret

// void xg_g_item(uint64 s x0): stream s: XG_GATES = the norm's weights times
// sigmoid(the last token's logits) / HC. Leaf.
xg_g_item:
        ADR_L   x10, g_ctx
        ldr     x3, [x10, #CTX_DIM]
        mul     x4, x0, x3                      // s dim
        ADR_L   x11, xg_job
        ldp     x12, x13, [x11]                 // the layer, the token's row
        mul     x14, x12, x3
        add     x14, x4, x14, lsl #2            // [layer][s]
        ADR_L   x15, xg_st
        ldr     x0, [x15, #XG_GATES]
        add     x0, x0, x14, lsl #2
        mul     x14, x13, x3
        add     x14, x4, x14, lsl #2            // [token][s]
        ldr     x1, [x10, #CTX_BUF_BHG]
        add     x1, x1, x14, lsl #2
        ldr     x2, [x10, #CTX_DESC7]
        add     x2, x2, x12, lsl #7
        ldr     x2, [x2, #D7_FNORM]
        ldr     x12, [x10, #CTX_MMAP_BASE]
        add     x2, x2, x12
        add     x2, x2, x4, lsl #2
        EXP_CONSTS
        fmov    v8.4s, #0.25
1:      ldr     q16, [x1], #16
        SIGMOID v16, v7
        ldr     q17, [x2], #16
        fmul    v17.4s, v17.4s, v8.4s
        fmul    v7.4s, v7.4s, v17.4s
        str     q7, [x0], #16
        subs    x3, x3, #4
        b.ne    1b
        ret

// void xg_ahead(uint64 start x0): q35_prefill, once the attention's mixer has
// made its rows and with them the streams that the layer begins with (x19 =
// g_ctx, x20 the end of its tokens, x24 the layer, x25, x26 the pass's first
// token and how many; start: its first token): the guess for this layer.
// Nothing unless all tokens are in this pass and MOE_SMALL at most: an
// answer's. Keeps x19-x29.
xg_ahead:
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_MOST]
        cbz     x10, 2f
        sub     x11, x20, x0
        cmp     x11, #MOE_SMALL
        ccmp    x11, x26, #0, ls
        b.ne    2f
        ADR_L   x10, xg_known                   // (a pass on the CPU was before)
        ldrb    w10, [x10, x24]
        cbnz    w10, 3f
2:      ret
3:      stp     x29, x30, [sp, #-112]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x20, x9
        mov     x21, x24                        // the layer
        mov     x22, x26                        // B
        ADR_L   x23, xs_st
        ldr     x28, [x23, #XS_NEXP]
        bl      xg_score
        ldr     s0, [x23, #XS_NOW]
        str     s0, [x20, #XG_NOW]
        ldr     x9, [x19, #CTX_DIM]             // the job
        mul     x10, x25, x9
        ldr     x11, [x19, #CTX_BUF_MH]
        add     x11, x11, x10, lsl #4
        mul     x10, x21, x9
        ldr     x12, [x20, #XG_GATES]
        add     x12, x12, x10, lsl #4
        stp     x11, x12, [x20, #XG_HROW]
        R16     x14, x21, R16_ROUTER, x10
        cbz     x14, 99f                        // (no BF16 rows: no guess)
        stp     x14, x22, [x20, #XG_W]
        ADR_L   x0, xg_x_item                   // the tokens' inputs
        mov     x1, x22
        bl      tp_for
        ADR_L   x0, xg_z_item                   // their logits, 8 experts an item
        add     x1, x28, #7
        lsr     x1, x1, #3
        bl      tp_for
        // the missing experts among each token's choices: how many tokens name
        // one, by which margin over the last choice (xg_c: [n] of e, count, margin)
        mul     x26, x21, x28                   // the layer's first key
        mov     x24, #0                         // token
        mov     x27, #0                         // candidates
7:      ADR_L   x25, xg_lg
        mov     x9, #(XG_EXP * 4)
        madd    x25, x24, x9, x25
        mov     x21, #0                         // choice j
8:      mov     x0, x25
        mov     x1, x28
        bl      argmax_f32
        ldr     s1, [x25, x0, lsl #2]
        ADR_L   x9, xg_ch
        add     x9, x9, x21, lsl #3
        str     w0, [x9]
        str     s1, [x9, #4]
        movz    w10, #0xff80, lsl #16           // -inf: taken
        str     w10, [x25, x0, lsl #2]
        add     x21, x21, #1
        ldr     x9, [x19, #CTX_N_USED]
        cmp     x21, x9
        b.lo    8b
        ADR_L   x10, xg_ch
        ldr     x11, [x23, #XS_WHERE]
        add     x11, x11, x26, lsl #2
        ADR_L   x12, xg_c
        mov     x13, x21                        // (s1: the last choice's logit)
9:      ldr     w14, [x10], #4
        ldr     s3, [x10], #4
        ldr     w15, [x11, x14, lsl #2]
        cbnz    w15, 12f                        // in memory
        fsub    s3, s3, s1
        mov     x15, #0
10:     cmp     x15, x27
        b.hs    11f
        add     x16, x12, x15, lsl #4
        ldr     w17, [x16]
        add     x15, x15, #1
        cmp     w17, w14
        b.ne    10b
        ldp     w17, w18, [x16, #4]             // named by a token before
        add     w17, w17, #1
        fmov    s4, w18
        fmax    s4, s4, s3
        str     w17, [x16, #4]
        str     s4, [x16, #8]
        b       12f
11:     add     x16, x12, x27, lsl #4
        mov     w17, #1
        stp     w14, w17, [x16]
        str     s3, [x16, #8]
        add     x27, x27, #1
12:     subs    x13, x13, #1
        b.ne    9b
        add     x24, x24, #1
        cmp     x24, x22
        b.lo    7b
        str     xzr, [x23, #XS_LIM]             // (no prompt: any slot)
        ldr     x9, [x23, #XS_SLOTS]            // so many that a pass still finds
        ldr     x10, [x23, #XS_KEEP]            // its slots, however slow the disk
        sub     x9, x9, x10                     // is (xs_open: MOE_SMALL tokens')
        ldr     x10, [x19, #CTX_N_USED]
        mov     x11, #MOE_SMALL
        msub    x9, x10, x11, x9
        ldr     x10, [x23, #XS_NFLY]
        subs    x9, x9, x10
        b.le    99f
        ldr     x25, [x20, #XG_MOST]
        cmp     x25, x9
        csel    x25, x25, x9, lo
13:     cbz     x25, 99f                        // the best of them, in turn
        ADR_L   x12, xg_c
        mov     x13, #0
        mov     x14, #-1
        mov     w15, #0
        fmov    s5, wzr
14:     cmp     x13, x27
        b.hs    16f
        add     x16, x12, x13, lsl #4
        ldp     w17, w18, [x16, #4]
        fmov    s4, w18
        cmp     w17, w15                        // more tokens, or as many and a
        b.lo    15f                             // greater margin (0 tokens: done)
        b.hi    141f
        cbz     w17, 15f
        fcmp    s4, s5
        b.le    15f
141:    mov     x14, x13
        mov     w15, w17
        fmov    s5, s4
15:     add     x13, x13, #1
        b       14b
16:     tbnz    x14, #63, 99f
        add     x16, x12, x14, lsl #4
        str     wzr, [x16, #4]
        ldr     w24, [x16]
        add     w24, w24, w26                   // its key
        mov     w0, w24
        bl      xs_load                         // a slot, pinned, and the reads
        cbnz    x0, 99f
        ldr     x9, [x20, #XG_NLAST]
        ADR_L   x10, xg_last
        str     w24, [x10, x9, lsl #2]
        add     x9, x9, #1
        str     x9, [x20, #XG_NLAST]
        ldr     x9, [x20, #XG_N]
        add     x9, x9, #1
        str     x9, [x20, #XG_N]
        sub     x25, x25, #1
        b       13b
99:     ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #112
        ret

// void xg_score(void): the last guess's reads that its layer has used since
// (their score is no older than the guess: xs_need). Leaf, x9-x16.
xg_score:
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_NLAST]
        str     xzr, [x9, #XG_NLAST]
        cbz     x10, 2f
        ADR_L   x11, xg_last
        ADR_L   x12, xs_st
        ldr     x12, [x12, #XS_SC]
        ldr     s0, [x9, #XG_NOW]
        ldr     x13, [x9, #(XG_N + 8)]
1:      ldr     w14, [x11], #4
        ldr     s1, [x12, x14, lsl #2]
        fcmp    s1, s0
        cinc    x13, x13, ge
        subs    x10, x10, #1
        b.ne    1b
        str     x13, [x9, #(XG_N + 8)]
2:      ret

// void xg_x_item(uint64 t x0): the pass's token t: its streams, each divided by
// its root mean square, times the layer's weights, summed. Leaf.
xg_x_item:
        ADR_L   x9, g_ctx
        ldr     x3, [x9, #CTX_DIM]
        ADR_L   x9, xg_st
        ldp     x10, x5, [x9, #XG_HROW]         // the streams, their weights
        mul     x4, x0, x3
        add     x4, x10, x4, lsl #4
        ADR_L   x1, xg_x
        mov     x10, #(XG_KMAX * 4)
        madd    x1, x0, x10, x1
        mov     x7, #0                          // stream
1:      movi    v0.4s, #0
        movi    v1.4s, #0
        movi    v2.4s, #0
        movi    v3.4s, #0
        mov     x10, x4
        mov     x11, x3
2:      ldp     q4, q5, [x10], #32
        ldp     q6, q7, [x10], #32
        fmla    v0.4s, v4.4s, v4.4s
        fmla    v1.4s, v5.4s, v5.4s
        fmla    v2.4s, v6.4s, v6.4s
        fmla    v3.4s, v7.4s, v7.4s
        subs    x11, x11, #16
        b.ne    2b
        fadd    v0.4s, v0.4s, v1.4s
        fadd    v2.4s, v2.4s, v3.4s
        fadd    v0.4s, v0.4s, v2.4s
        faddp   v0.4s, v0.4s, v0.4s
        faddp   s0, v0.2s
        ucvtf   s1, x3
        fdiv    s0, s0, s1
        ldr     s1, =0x358637bd                 // 1e-6
        fadd    s0, s0, s1
        fsqrt   s0, s0
        fmov    s1, #1.0
        fdiv    s16, s1, s0
        mov     x10, x1
        mov     x11, x3
3:      ldp     q4, q5, [x4], #32
        ldp     q6, q7, [x4], #32
        ldp     q20, q21, [x5], #32
        ldp     q22, q23, [x5], #32
        fmul    v4.4s, v4.4s, v16.s[0]
        fmul    v5.4s, v5.4s, v16.s[0]
        fmul    v6.4s, v6.4s, v16.s[0]
        fmul    v7.4s, v7.4s, v16.s[0]
        cbz     x7, 4f                          // the first stream begins the sum
        ldp     q24, q25, [x10]
        ldp     q26, q27, [x10, #32]
        fmla    v24.4s, v4.4s, v20.4s
        fmla    v25.4s, v5.4s, v21.4s
        fmla    v26.4s, v6.4s, v22.4s
        fmla    v27.4s, v7.4s, v23.4s
        b       5f
4:      fmul    v24.4s, v4.4s, v20.4s
        fmul    v25.4s, v5.4s, v21.4s
        fmul    v26.4s, v6.4s, v22.4s
        fmul    v27.4s, v7.4s, v23.4s
5:      stp     q24, q25, [x10], #32
        stp     q26, q27, [x10], #32
        subs    x11, x11, #16
        b.ne    3b
        add     x7, x7, #1
        cmp     x7, #HC
        b.lo    1b
        ret

// void xg_z_item(uint64 i x0): the logits of experts 8 i .. 8 i + 7 for every
// token of the pass
xg_z_item:
        stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        ADR_L   x9, g_ctx
        lsl     x19, x0, #3                     // expert
        ldr     x10, [x9, #CTX_N_EXP]
        sub     x4, x10, x19
        cmp     x4, #8
        mov     x10, #8
        csel    x4, x4, x10, lo
        ldr     x3, [x9, #CTX_DIM]
        ADR_L   x9, xg_st
        ldr     x0, [x9, #XG_W]
        mul     x10, x19, x3
        add     x0, x0, x10, lsl #1
        ldr     x5, [x9, #XG_B]
        ADR_L   x1, xg_x
        ADR_L   x2, xg_lg
        add     x2, x2, x19, lsl #2
        mov     x6, #(XG_KMAX * 4)
        mov     x7, #(XG_EXP * 4)
        bl      bf16_rows
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// void xg_report(void): a line after xs_report's
xg_report:
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_MOST]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, x9
        bl      xg_score
        mov     x0, #2
        ADR_L   x1, xg_m_r1
        bl      write_cstr
        mov     x0, #2
        ldr     x1, [x19, #XG_N]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xg_m_r2
        bl      write_cstr
        mov     x0, #2
        ldr     x1, [x19, #(XG_N + 8)]
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xg_m_r3
        bl      write_cstr
        stp     xzr, xzr, [x19, #XG_N]
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

        .section .rodata
xg_m_mem: .asciz "[asm-llm] --xs-guess: no memory\n"
xg_m_r1: .asciz "[asm-llm] guess  : "
xg_m_r2: .asciz " experts read before their layer named them, "
xg_m_r3: .asciz " of them it did\n"

        .bss
        .balign 64
xg_st:  .skip XG_SZ
xg_opt_n: .skip 8                               // --xs-guess
xg_job: .skip 16                                // xg_g_item: the layer, the pass's last token
xg_known: .skip Q4R16_MAX                       // u8 a layer: 1: its row of XG_GATES is made
xg_last: .skip XG_READS * 4                     // the keys of the last guess
xg_ch:  .skip MOE_MAX_USED * 8                  // a token's choices: u32 e, f32 logit
xg_c:   .skip MOE_SMALL * MOE_MAX_USED * 16     // the missing ones: u32 e, tokens, f32 margin
        .balign 64
xg_lg:  .skip MOE_SMALL * XG_EXP * 4
xg_x:   .skip MOE_SMALL * XG_KMAX * 4
