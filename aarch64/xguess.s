// ============================================================================
// xguess.s — --xs-guess: the experts that a layer of an answer will choose,
// guessed before the layer is computed (docs/DESIGN.ru.md)
//
// A layer names its experts only after its attention, and what is missing is
// then waited for. The streams that the layer begins with tell most of the
// choice already: here they are mixed as the MLP's mixer does it, but with the
// gates' means over many texts (or with weights learned for this place), and
// the router's rows, or learned ones, give the logits. The missing expert that
// they name for the most tokens of the pass, by the greatest margin, is read
// from now on (XG_MOST of them at most), while the attention runs.
//
// A guess changes no result, only which experts are in memory when they are
// asked for. A wrong one costs a read and a slot; the slot goes back first of
// all, as the expert's last use was long ago.
//
// The file, little-endian: "ASMXGU1\0", then u32 version (1), flags, layers,
// experts, dim, streams; u64 the model's number (HDR_XS_ID), the file's size,
// the offset of layer 0 (4096), bytes a layer; f32 the least margin, u32 the
// most reads a layer. A layer: f32 [streams][dim] the weights of the streams
// (each divided by its root mean square before); with XGF_ROWS also f32
// [experts] what is added to the logits, zeros up to 4096 bytes, BF16
// [experts][dim] the rows. XGF_BEFORE: made for the streams before the experts
// of the layer before (layer 0: before its attention).
// ============================================================================
        .include "constants.s"

        .equ XGH_VER,   8
        .equ XGH_FLAGS, 12
        .equ XGH_NL,    16
        .equ XGH_NEXP,  20
        .equ XGH_DIM,   24
        .equ XGH_HC,    28
        .equ XGH_ID,    32
        .equ XGH_SIZE,  40
        .equ XGH_FIRST, 48
        .equ XGH_LAYER, 56
        .equ XGH_MIN,   64
        .equ XGH_MOST,  68

        .equ XG_BASE,   0                       // xg_st: layer 0 of the file in memory, 0: no guess
        .equ XG_STEP,   8                       //   bytes a layer
        .equ XG_FLAGS,  16
        .equ XG_MIN,    24                      //   f32 the least margin
        .equ XG_MOST,   28                      //   u32 the most reads a layer
        .equ XG_HROW,   32                      //   the job: the streams of the pass's first token
        .equ XG_C,      40                      //   the layer's weights of the streams
        .equ XG_W,      48                      //   its rows
        .equ XG_ADD,    56                      //   what is added to the logits, or 0
        .equ XG_B,      64                      //   tokens
        .equ XG_NLAST,  72                      //   the reads of the last guess (xg_last)
        .equ XG_N,      80                      //   u64 [2]: reads made, those that were right
        .equ XG_SZ,     96
        .equ XG_KMAX,   4096                    // dim at most
        .equ XG_EXP,    512                     // experts at most
        .equ XG_READS,  8                       // reads a layer at most

        .text
        .global xg_open, xg_ahead, xg_after, xg_report, xg_path, xg_opt_n, xg_opt_min

// void xg_open(void): after xs_open, the file of --xs-guess into memory and
// checked against the model. Without the option nothing.
xg_open:
        ADR_L   x0, xg_path
        ldr     x0, [x0]
        cbnz    x0, 1f
        ret
1:      stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        ADR_L   x19, xg_st
        ADR_L   x9, xs_st
        ldr     x9, [x9, #XS_NL]
        cbz     x9, 9f                          // (its experts are all in memory)
        mov     x1, x0
        mov     x0, #AT_FDCWD
        mov     x2, #0
        mov     x3, #0
        SYSCALL SYS_openat
        cmp     x0, #0
        b.lt    9f
        mov     x20, x0
        bl      sys_fstat_size
        mov     x21, x0
        cmp     x0, #4096
        b.lo    9f
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    9f
        mov     x22, x0
        mov     w0, w20
        mov     x1, x22
        mov     x2, x21
        mov     x3, #0
        bl      xs_pread
        cbnz    x0, 9f
        ldr     x9, [x22]
        ADR_L   x10, xg_magic
        ldr     x10, [x10]
        cmp     x9, x10
        b.ne    9f
        ldp     w9, w10, [x22, #XGH_VER]
        cmp     w9, #1
        b.ne    9f
        str     x10, [x19, #XG_FLAGS]
        ADR_L   x11, g_ctx
        ldr     x12, [x11, #CTX_N_LAYERS]
        ldr     x13, [x11, #CTX_N_EXP]
        ldp     w14, w15, [x22, #XGH_NL]
        cmp     x12, x14
        ccmp    x13, x15, #0, eq
        b.ne    9f
        cmp     x13, #XG_EXP
        b.hi    9f
        ldr     x16, [x11, #CTX_DIM]
        ldp     w14, w15, [x22, #XGH_DIM]
        cmp     x16, x14
        ccmp    w15, #HC, #0, eq
        b.ne    9f
        cmp     x16, #XG_KMAX
        b.hi    9f
        ldr     x14, [x11, #CTX_IS_Q4]
        cbz     x14, 9f
        ldr     x14, [x11, #CTX_MMAP_BASE]
        ldr     x14, [x14, #HDR_XS_ID]
        ldp     x15, x17, [x22, #XGH_ID]
        cmp     x14, x15
        ccmp    x17, x21, #0, eq
        b.ne    9f
        lsl     x14, x16, #4                    // bytes of a layer: the streams' weights
        tbz     w10, #0, 2f                     // (XGF_ROWS), what is added, the rows
        add     x14, x14, #4096
        mul     x15, x13, x16
        add     x14, x14, x15, lsl #1
2:      ldp     x15, x17, [x22, #XGH_FIRST]
        cmp     x17, x14
        b.ne    9f
        cmp     x15, #4096
        b.ne    9f
        madd    x14, x12, x17, x15
        cmp     x14, x21
        b.ne    9f
        str     x17, [x19, #XG_STEP]
        ldr     w9, [x22, #XGH_MIN]             // the file's, or the options'
        ldr     w10, [x22, #XGH_MOST]
        ADR_L   x11, xg_opt_min
        ldr     x11, [x11]
        lsr     x12, x11, #32
        cmp     x12, #0
        csel    w9, w11, w9, ne
        ADR_L   x11, xg_opt_n
        ldr     x11, [x11]
        cmp     x11, #0
        csel    x10, x11, x10, ne
        cmp     x10, #XG_READS
        mov     x11, #XG_READS
        csel    x10, x10, x11, lo
        stp     w9, w10, [x19, #XG_MIN]
        add     x9, x22, #4096
        str     x9, [x19, #XG_BASE]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
9:      ADR_L   x1, xg_m_file
        b       xs_fail

// void xg_ahead(uint64 start x0), void xg_after(uint64 start x0): the guess
// for this layer, once the attention's mixer has made its rows and with them
// the streams that the layer begins with; for the next one, once this layer's
// experts are chosen and asked for (XGF_BEFORE). Both as q35_prefill has it
// (x19 = g_ctx, x20 the end of its tokens, x24 the layer, x25, x26 the pass's
// first token and how many, x27, x28), start: its first token. Nothing unless
// all tokens are in this pass and MOE_SMALL at most: an answer's. Keep x19-x29.
xg_after:
        mov     x1, #1
        b       1f
xg_ahead:
        mov     x1, #0
1:      ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_BASE]
        cbz     x10, 2f
        sub     x11, x20, x0
        cmp     x11, #MOE_SMALL
        ccmp    x11, x26, #0, ls
        b.ne    2f
        ldr     x12, [x9, #XG_FLAGS]
        ubfx    x12, x12, #1, #1                // XGF_BEFORE
        add     x0, x24, x1                     // the layer that is guessed
        cmp     x0, #0
        csel    x12, xzr, x12, eq               // (layer 0 has none before it)
        cmp     x1, x12
        b.ne    2f
        ldr     x13, [x19, #CTX_N_LAYERS]
        cmp     x0, x13
        b.lo    3f
2:      ret
3:      stp     x29, x30, [sp, #-112]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x20, x9
        mov     x21, x0                         // the layer
        mov     x22, x26                        // B
        ADR_L   x23, xs_st
        ldr     x28, [x23, #XS_NEXP]
        // the last guess's reads that its layer has used: their score is this
        // pass's (xs_need)
        ldr     x9, [x20, #XG_NLAST]
        str     xzr, [x20, #XG_NLAST]
        cbz     x9, 5f
        ADR_L   x10, xg_last
        ldr     x11, [x23, #XS_SC]
        ldr     s0, [x23, #XS_NOW]
        ldr     x14, [x20, #(XG_N + 8)]
4:      ldr     w12, [x10], #4
        ldr     s1, [x11, x12, lsl #2]
        fcmp    s0, s1
        cinc    x14, x14, eq
        subs    x9, x9, #1
        b.ne    4b
        str     x14, [x20, #(XG_N + 8)]
5:      ldr     x9, [x19, #CTX_DIM]             // the job
        mul     x10, x25, x9
        ldr     x11, [x19, #CTX_BUF_MH]
        add     x11, x11, x10, lsl #4
        ldp     x12, x13, [x20, #XG_BASE]
        madd    x12, x21, x13, x12
        stp     x11, x12, [x20, #XG_HROW]
        add     x13, x12, x9, lsl #4
        add     x14, x13, #4096
        ldr     x10, [x20, #XG_FLAGS]
        tbnz    x10, #0, 6f                     // XGF_ROWS
        mov     x13, #0                         // else the router's
        R16     x14, x21, R16_ROUTER, x10
        cbz     x14, 99f                        // (not BF16: no guess)
6:      stp     x14, x13, [x20, #XG_W]
        str     x22, [x20, #XG_B]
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
        ldr     s2, [x20, #XG_MIN]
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
        fcmp    s3, s2
        b.lt    12f                             // not sure enough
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
        ldr     w25, [x20, #XG_MOST]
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
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_ADD]
        cbz     x10, 2f
        add     x10, x10, x19, lsl #2
        ldp     q0, q1, [x10]                   // (zeros after the last expert)
        ldr     x5, [x9, #XG_B]
        ADR_L   x2, xg_lg
        add     x2, x2, x19, lsl #2
1:      ldp     q2, q3, [x2]
        fadd    v2.4s, v2.4s, v0.4s
        fadd    v3.4s, v3.4s, v1.4s
        stp     q2, q3, [x2]
        add     x2, x2, #(XG_EXP * 4)
        subs    x5, x5, #1
        b.ne    1b
2:      ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// void xg_report(void): a line after xs_report's
xg_report:
        ADR_L   x9, xg_st
        ldr     x10, [x9, #XG_BASE]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, x9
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
        .balign 8
xg_magic: .ascii "ASMXGU1\0"
xg_m_file: .asciz "[asm-llm] --xs-guess: not a whole file of guesses for this model with its experts on disk\n"
xg_m_r1: .asciz "[asm-llm] guess  : "
xg_m_r2: .asciz " experts read before their layer named them, "
xg_m_r3: .asciz " of them it did\n"

        .bss
        .balign 64
xg_st:  .skip XG_SZ
xg_path: .skip 8                                // --xs-guess
xg_opt_n: .skip 8                               // --xs-guess-n (0: the file's)
xg_opt_min: .skip 8                             // --xs-guess-min: 1 << 32 | f32
xg_last: .skip XG_READS * 4                     // the keys of the last guess
xg_ch:  .skip MOE_MAX_USED * 8                  // a token's choices: u32 e, f32 logit
xg_c:   .skip MOE_SMALL * MOE_MAX_USED * 16     // the missing ones: u32 e, tokens, f32 margin
        .balign 64
xg_lg:  .skip MOE_SMALL * XG_EXP * 4
xg_x:   .skip MOE_SMALL * XG_KMAX * 4
