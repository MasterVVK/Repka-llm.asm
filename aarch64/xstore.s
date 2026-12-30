// ============================================================================
// xstore.s — experts that live on disk (docs/DESIGN.ru.md)
//
// A model file with HDR_FLAG_XSTORE has no expert rows. They are in one or two
// store files, repacked as the kernels read them: an expert has two parts, its
// gate/up and its down rows, and each part is in one of the files or in both.
// With one part of every expert on each disk the two are read side by side.
// This module keeps as many experts in memory as it is given (--xs-mem), in
// slots of one size which any expert of any layer can take, and reads the
// others when a layer needs them.
//
// - The main thread alone decides. Between two jobs of the pool it names the
//   experts of the next ones (xs_need for the tokens of a decode pass, xs_pass_*
//   for a prompt). An expert without a slot gets one, that of the expert with
//   the lowest score, and two read requests, gate/up first.
// - A prompt runs a layer in passes, then the layer's experts for all of its
//   tokens. After each pass xs_early makes the choices of its tokens and reads
//   the experts that are missing while the passes behind it run.
// - The I/O threads, on the CPUs the pool leaves (the A55), take the requests
//   of their disk in turn, each a half of a part, read past the page cache
//   straight into the slot, and the one that completes a part sets its flag. So
//   two threads give a disk its full speed and still bring gate/up first.
// - A job runs the experts that are there first; an item whose rows are still
//   on their way waits for the flag. The order changes no result: every output
//   has a place of its own, and they are summed in the order of choice as
//   without a store.
// - A slot that a job uses or a read fills is pinned: its expert's xs_rm is
//   +inf, which no search for the lowest score returns. The pins of a layer go
//   when the next one names its experts, with no job running.
// - The --xs-keep most popular experts keep their slots for good. With just
//   these on a slow second disk it is read at the start only.
// - What the engine reads from the model's file where it is (norms, routers, all
//   that has no copy of its own) becomes the process's own memory at the start:
//   xs_small.
// - --load-rate: a disk that fails when it is read fast is read one request at
//   a time and at that pace: the mapped files, into the page cache before they
//   are used (xs_warm), and the second disk's experts of the start.
// ============================================================================
        .include "constants.s"

        // the store file's header, little-endian
        .equ XH_VER,    8                       // u32 2 (the magic at 0)
        .equ XH_LAYERS, 16                      // u32
        .equ XH_NEXP,   20                      // u32 experts a layer
        .equ XH_EB,     24                      // u32 bytes of an expert
        .equ XH_GUB,    28                      // u32 of its gate/up rows
        .equ XH_TAB,    32                      // u64 offset of the table
        .equ XH_FIRST,  40                      // u64 of the first part
        .equ XH_COUNT,  48                      // u64 parts in this file
        .equ XH_SIZE,   56                      // u64 bytes of the file
        .equ XH_ID,     64                      // u64 the model's HDR_XS_ID
        // its table: [layers][experts] of
        .equ XE_AT,     0                       // u32 [2]: where the gate/up, the down
                                                // rows are, in 4096 bytes; 0: not here
        .equ XE_CRC,    8                       // u32 [2]: their CRC-32
        .equ XE_RANK,   16                      // u32 place by popularity
        .equ XE_SHIFT,  5

        .equ XS_DEVS,   2
        .ifndef XS_RING
        .equ XS_RING,   4096                    // requests of a disk's ring (a power of 2)
        .endif
        .equ XS_MEM_DEF, 8192                   // --xs-mem's default, MiB
        .equ XS_THR_DEF, 2                      // --xs-threads' default, a disk
        .equ XS_THR_MAX, 8
        .equ XS_SPIN_MS, 20                     // an idle I/O thread sleeps after this
        .equ XS_STACK,  65536
        .equ XS_NMAX,   512                     // experts named at once, at most
        .equ XS_WIN,    32                      // a prompt's experts read ahead, at most
        .equ XS_PMIN,   16                      // tokens of a pass that is a prompt's (XS_LIM)
        .if     XS_PMIN <= MOE_SMALL
        .error  "xs_early: moe_layer_batch resets mr_npu only for more than MOE_SMALL tokens"
        .endif
        .equ XS_HUGE,   (2 << 20)
        .equ MAP_HUGETLB, 0x40000
        .equ O_DIRECT,  0x10000
        .equ SYS_nanosleep, 101
        .equ SYS_fadvise64, 223
        .equ SYS_mprotect, 226
        .equ SYS_preadv2, 286
        .equ RWF_NOWAIT, 8
        .equ POSIX_FADV_RANDOM, 1
        .equ XS_WARM,   (1 << 20)               // xs_warm's request
        .equ XS_SLACK,  50000000                // ns of delay that xs_pace makes up for
        .equ XS_PAGES,  (1 << 21)               // of the model's file, 8 GiB: xs_small

        // a request, a cache line
        .equ XR_DST,    0
        .equ XR_OFF,    8
        .equ XR_FLAG,   16
        .equ XR_LEN,    24                      // u32
        .equ XR_BUSY,   28                      // u32 1: made and not finished yet
        .equ XR_PART,   32                      // the part's rows, its bytes (u32), and
        .equ XR_PLEN,   40                      // its CRC-32 (u32)
        .equ XR_PCRC,   44
        .equ XR_CHK,    48                      // u32 1: compare the CRC-32
        .equ XR_SHIFT,  6
        .equ XS_HALVES, 2                       // the requests of a part

        // a slot's state (XS_FLAGS)
        .equ XF_GU,     0                       // u32 1: the gate/up rows are there
        .equ XF_DN,     4                       // u32 the down rows
        .equ XF_GOT,    8                       // u32 [2]: the finished requests of each
        .equ XF_SHIFT,  4

        // a disk; the words the threads write apart from each other
        .equ XD_HEAD,   0                       // u64 requests made (the main thread)
        .equ XD_FD,     8
        .equ XD_TAB,    16                      // the file's table in memory, 0: no such disk
        .equ XD_FIRST,  24
        .equ XD_RINGP,  32
        .equ XD_TAIL,   64                      // u64 requests taken (its I/O threads)
        .equ XD_DONE,   128                     // u64 requests finished
        .equ XD_BYTES,  136                     // u64 bytes read
        .equ XD_KICK,   192                     // u32 changes with every request
        .equ XD_SLEEP,  196                     // u32 threads that may sleep on it
        .equ XD_SZ,     256

        .macro  XSERR msg                       // the message, the end
        ADR_L   x1, \msg
        b       xs_fail
        .endm
        .macro  WAIT_EV
        .ifdef NOWFE
        yield
        .else
        wfe
        .endif
        .endm

        .text
        .global xs_open, xs_need, xs_gu, xs_dn, xs_gu_at, xs_dn_at, xs_st, xs_report
        .global xs_pass_open, xs_pass_ahead, xs_pass_expert, xs_pass_done, xs_run, xs_early
        .global xs_path, xs_opt_mem, xs_opt_cpus, xs_opt_thr, xs_opt_check, xs_opt_keep, xs_opt_rate
        .global xs_opt_awake, xs_awake, xs_fail, xs_load, xs_opt_idle, xs_idle
        .global xs_opt_npu, xs_opt_nmin, xs_npu
        .global xs_parse_cpus, xs_warm, xs_gone, xs_victim, xs_unpin, xs_drain

// void xs_open(void): for a model whose experts are in store files: the files
// of --xs and --xs2 checked against it, memory for --xs-mem MiB of experts, the
// I/O threads, the most popular experts read. Called once the pool runs, as the
// I/O threads take the CPUs it leaves. Whatever does not fit ends the process
// with a message. Does nothing for a model that holds its experts.
xs_open:
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        ADR_L   x19, xs_st
        ADR_L   x20, g_ctx
        mov     w9, #0
        ldr     x10, [x20, #CTX_IS_MOE]
        cbz     x10, 1f
        ldr     x10, [x20, #CTX_MMAP_BASE]
        ldr     w9, [x10, #HDR_FLAGS]
1:      ADR_L   x10, xs_path
        ldp     x10, x11, [x10]
        orr     x10, x10, x11
        tst     w9, #HDR_FLAG_XSTORE
        b.ne    2f
        cbz     x10, .Lxo_ret                   // an ordinary model
        XSERR   xs_m_nouse
2:      cbnz    x10, 3f
        XSERR   xs_m_none
3:      ADR_L   x9, g_mm_delta                  // (--norepack has no kernels for them)
        ldr     x9, [x9]
        cbnz    x9, 4f
        XSERR   xs_m_types
4:      ldr     x21, [x20, #CTX_N_LAYERS]
        ldr     x22, [x20, #CTX_N_EXP]
        ldr     x9, [x20, #CTX_MOE_TAB]         // the kernels of every layer: Q4_K or
        mov     x10, x21                        // IQ4_XS gate/up, Q5_K down, one size
5:      ldp     w11, w12, [x9, #MOE_TAB_TGU]
        cmp     w11, #2
        ccmp    w11, #3, #4, ne
        ccmp    w12, #4, #0, eq
        b.eq    6f
        XSERR   xs_m_types
6:      add     x9, x9, #MOE_TAB_SZ
        subs    x10, x10, #1
        b.ne    5b
        ldr     x0, [x20, #CTX_DIM]
        mov     w1, #2
        bl      moe_rowbytes
        ldr     x9, [x20, #CTX_EXP_DIM]
        mul     x23, x0, x9
        lsl     x23, x23, #1                    // bytes of gate/up
        ldr     x0, [x20, #CTX_EXP_DIM]
        mov     w1, #4
        bl      moe_rowbytes
        ldr     x9, [x20, #CTX_DIM]
        madd    x24, x0, x9, x23                // of an expert
        mov     x9, #XS_NMAX
        tst     x23, #(XS_HALVES * 4096 - 1)    // reads past the page cache
        ccmp    x22, x9, #2, eq
        b.ls    7f
        XSERR   xs_m_types
7:      tst     x24, #(XS_HALVES * 4096 - 1)
        b.eq    8f
        XSERR   xs_m_types
8:      stp     x24, x23, [x19, #XS_EB]
        str     x22, [x19, #XS_NEXP]
        mul     x25, x21, x22                   // keys: layer x experts + expert
        str     x25, [x19, #XS_KEYS]
        mov     x26, #0                         // the files
9:      ADR_L   x9, xs_path
        ldr     x0, [x9, x26, lsl #3]
        cbz     x0, 10f
        mov     x1, x26
        bl      xs_file
10:     add     x26, x26, #1
        cmp     x26, #XS_DEVS
        b.lo    9b
        ADR_L   x9, xs_dev                      // every part in one of them
        ldr     x10, [x9, #XD_TAB]
        ldr     x11, [x9, #(XD_SZ + XD_TAB)]
        mov     x12, #0
11:     movi    v0.2s, #0
        movi    v1.2s, #0
        cbz     x10, 12f
        ldr     d0, [x10], #(1 << XE_SHIFT)     // XE_AT
12:     cbz     x11, 13f
        ldr     d1, [x11], #(1 << XE_SHIFT)
13:     orr     v0.8b, v0.8b, v1.8b
        cmeq    v0.2s, v0.2s, #0
        fmov    x13, d0
        cbz     x13, 14f
        XSERR   xs_m_missing
14:     add     x12, x12, #1
        cmp     x12, x25
        b.lo    11b
        ADR_L   x9, xs_opt_mem                      // the slots
        ldr     x9, [x9]
        mov     x10, #XS_MEM_DEF
        cmp     x9, #0
        csel    x9, x10, x9, eq
        lsl     x9, x9, #20
        ADR_L   x10, xt_st                      // (XT_MEM: xshare.s)
        str     x9, [x10]
        udiv    x26, x9, x24
        cmp     x26, x25
        csel    x26, x26, x25, lo
        ldr     x9, [x20, #CTX_N_USED]          // at least what a decode pass names
        mov     x10, #MOE_SMALL
        mul     x9, x9, x10
        add     x9, x9, #8
        cmp     x9, x25
        csel    x9, x9, x25, lo
        cmp     x26, x9
        b.hs    15f
        XSERR   xs_m_small
15:     str     x26, [x19, #XS_SLOTS]
        ADR_L   x10, xs_opt_keep                // besides those that stay, unless all
        ldr     x10, [x10]                      // experts have a slot
        cmp     x10, x25
        csel    x10, x10, x25, lo
        str     x10, [x19, #XS_KEEP]
        add     x9, x9, x10
        cmp     x9, x26
        ccmp    x26, x25, #2, hi                // (#2: as if all had one)
        b.hs    151f
        XSERR   xs_m_keep
151:    mov     x0, x26                         // (--xs-share: fewer while a talk
        mov     x1, x9                          // needs the memory, xshare.s)
        bl      xt_open
        str     x0, [x19, #XS_SLOTS]
        lsr     x9, x1, #2                      // read ahead: a quarter of them
        mov     x10, #XS_WIN
        cmp     x9, x10
        csel    x9, x9, x10, lo
        str     x9, [x19, #XS_AHEAD]
        mul     x27, x26, x24                   // their memory, on huge pages if the
        mov     x9, #(XS_HUGE - 1)              // system has them set aside
        add     x27, x27, x9
        bic     x27, x27, x9
        ADR_L   x9, xs_opt_share                // (these cannot go back in part)
        ldr     x9, [x9]
        cbnz    x9, 152f
        mov     x0, #0
        mov     x1, x27
        mov     x2, #PROT_RW
        mov     x3, #MAP_PRIV_ANON
        orr     x3, x3, #MAP_HUGETLB
        mov     x4, #-1
        mov     x5, #0
        SYSCALL SYS_mmap
        cmn     x0, #4096
        b.ls    16f
152:    add     x0, x27, #XS_HUGE
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.ls    17f
        XSERR   xs_m_nomem
17:     mov     x9, #(XS_HUGE - 1)
        add     x0, x0, x9
        bic     x28, x0, x9
        mov     x0, x28
        mov     x1, x27
        mov     x2, #MADV_HUGEPAGE
        bl      sys_madvise
        mov     x0, x28
16:     str     x0, [x19, #XS_ARENA]
        // the tables: where, scores, rm, pins, order [keys] of 4 bytes, seen
        // [keys], state [slots] of 16, key of [slots]
        add     x27, x25, #63
        and     x27, x27, #~63                  // keys in whole lines
        mov     x9, #21
        mul     x0, x27, x9
        mov     x9, #20
        madd    x0, x26, x9, x0
        add     x0, x0, #128
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.ls    18f
        XSERR   xs_m_nomem
18:     lsl     x9, x27, #2
        str     x0, [x19, #XS_WHERE]
        add     x0, x0, x9
        str     x0, [x19, #XS_SC]
        add     x0, x0, x9
        str     x0, [x19, #XS_RM]
        mov     x11, x0
        add     x0, x0, x9
        str     x0, [x19, #XS_PINS]
        add     x0, x0, x9
        str     x0, [x19, #XS_ORDER]
        add     x0, x0, x9
        str     x0, [x19, #XS_SEEN]
        add     x0, x0, x27
        str     x0, [x19, #XS_FLAGS]
        add     x0, x0, x26, lsl #XF_SHIFT
        str     x0, [x19, #XS_KEYOF]
        movz    w10, #0x7f80, lsl #16           // nobody has a slot: +inf
        mov     x9, x27
19:     str     w10, [x11], #4
        subs    x9, x9, #1
        b.ne    19b
        // the I/O threads' CPUs: --xs-cpus, else all but the pool's
        ADR_L   x9, xs_opt_cpus
        ldr     x28, [x9]
        cbnz    x28, 21f
        ADR_L   x9, tp_n_threads
        ldr     x9, [x9]
        ADR_L   x10, tp_cpu_count
        ldr     x10, [x10]
        cmp     x9, x10
        csel    x9, x9, x10, lo
        ADR_L   x10, tp_cpu_list
        cbz     x9, 22f
20:     ldrb    w11, [x10], #1
        mov     x12, #1
        lsl     x12, x12, x11
        orr     x28, x28, x12
        subs    x9, x9, #1
        b.ne    20b
22:     mvn     x28, x28
21:     mrs     x9, cntfrq_el0                  // how long an idle one spins
        mov     x10, #1000
        udiv    x9, x9, x10
        mov     x10, #XS_SPIN_MS
        mul     x9, x9, x10
        str     x9, [x19, #XS_SPIN]
        ADR_L   x9, xs_opt_thr
        ldr     x9, [x9]
        cmp     x9, #0
        mov     x10, #XS_THR_DEF
        csel    x9, x10, x9, eq
        mov     x10, #XS_THR_MAX
        cmp     x9, x10
        csel    x27, x9, x10, lo
        ADR_L   x9, xs_opt_check
        ldr     x9, [x9]
        str     x9, [x19, #XS_CHECK]
        ADR_L   x20, xs_dev                     // x20 = the disk, x28 = the mask as
23:     ldr     x9, [x20, #XD_TAB]              // the threads find them
        cbz     x9, 25f
        mov     x23, x27
        ADR_L   x9, (xs_dev + XD_SZ)            // (--load-rate: one request at a time
        ADR_L   x10, xs_opt_rate                // to the second)
        ldr     x10, [x10]
        cmp     x20, x9
        ccmp    x10, #0, #4, eq
        csinc   x23, x23, xzr, eq
24:     mov     x0, #XS_STACK
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    27f
        add     x1, x0, #XS_STACK
        ldr     x0, =CLONE_THREAD_FLAGS
        mov     x2, #0
        mov     x3, #0
        mov     x4, #0
        SYSCALL SYS_clone
        cbz     x0, xs_io_main
        cmp     x0, #0
        b.lt    27f
        subs    x23, x23, #1
        b.ne    24b
25:     add     x20, x20, #XD_SZ
        ADR_L   x9, (xs_dev + XS_DEVS * XD_SZ)
        cmp     x20, x9
        b.lo    23b
        str     x21, [x19, #XS_NL]              // open
        bl      xs_fill
        bl      xs_small
.Lxo_ret:
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret
27:     XSERR   xs_m_thread

// uint64 xs_parse_cpus(const char *s x0) -> x0 = the mask of a list as 0-3 or
// 0,2, or 0 when it is none. Leaf, x1-x7.
xs_parse_cpus:
        mov     x7, #0                          // the mask
1:      mov     x3, #0                          // a number
        mov     x4, #0                          // its digits
        mov     x5, #-1                         // the range's first
2:      ldrb    w1, [x0], #1
        sub     w2, w1, #'0'
        cmp     w2, #9
        b.hi    3f
        mov     x6, #10
        madd    x3, x3, x6, x2
        cmp     x3, #63
        b.hi    9f
        add     x4, x4, #1
        b       2b
3:      cbz     x4, 9f
        cmp     w1, #'-'
        b.ne    4f
        tbz     x5, #63, 9f                     // (a second one)
        mov     x5, x3
        mov     x3, #0
        mov     x4, #0
        b       2b
4:      cmp     x5, #-1
        csel    x5, x3, x5, eq
        cmp     x5, x3
        b.hi    9f
5:      mov     x6, #1
        lsl     x6, x6, x5
        orr     x7, x7, x6
        add     x5, x5, #1
        cmp     x5, x3
        b.ls    5b
        cmp     w1, #','
        b.eq    1b
        cbnz    w1, 9f
        mov     x0, x7
        ret
9:      mov     x0, #0
        ret

// noreturn xs_fail(const char *msg x1): the end of the engine, but not in the
// middle of a job of the NPU
xs_fail:
        mov     x0, #2
        bl      write_cstr
        bl      npu_quiet
        .ifdef  XS_TEST_FAIL                    // tests: exit code 77: the job still runs
        ADR_L   x9, npu_hgen
        ADR_L   x10, npu_hdone
        ldr     w9, [x9]
        ldr     w10, [x10]
        mov     x0, #77
        cmp     w9, w10
        b.ne    sys_exit_group
        .endif
        mov     x0, #1
        b       sys_exit_group

// void xs_file(const char *path x0, uint64 disk x1): opens a store file for
// xs_dev[disk], checks its header against the model and reads its table
xs_file:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x0
        mov     x9, #XD_SZ
        ADR_L   x20, xs_dev
        madd    x20, x1, x9, x20
        ADR_L   x21, xs_st
        mov     x9, #(XS_RING << XR_SHIFT)      // the disk's ring
        ADR_L   x10, xs_rings
        madd    x9, x1, x9, x10
        str     x9, [x20, #XD_RINGP]
        mov     x2, #O_DIRECT                   // past the page cache; a file system
1:      mov     x0, #AT_FDCWD                   // without it (tmpfs) as it can
        mov     x1, x19
        mov     x3, #0
        mov     x22, x2
        SYSCALL SYS_openat
        cmp     x0, #0
        b.ge    2f
        mov     x2, #0
        cbnz    x22, 1b
        XSERR   xs_m_open
2:      mov     x22, x0                         // fd
        str     w22, [x20, #XD_FD]
        bl      sys_fstat_size
        mov     x23, x0
        mov     x0, #4096
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    8f
        mov     x24, x0                         // the header
        mov     w0, w22
        mov     x1, x24
        mov     x2, #4096
        mov     x3, #0
        bl      xs_pread
        cbnz    x0, 9f
        ldr     x9, [x24]
        ADR_L   x10, xs_magic
        ldr     x10, [x10]
        cmp     x9, x10
        b.ne    9f
        ldr     w9, [x24, #XH_VER]
        cmp     w9, #2
        b.ne    9f
        ADR_L   x11, g_ctx                      // the model's shape and number
        ldr     x9, [x11, #CTX_N_LAYERS]
        ldr     w10, [x24, #XH_LAYERS]
        cmp     x9, x10
        b.ne    9f
        ldr     x9, [x21, #XS_NEXP]
        ldr     w10, [x24, #XH_NEXP]
        cmp     x9, x10
        b.ne    9f
        ldp     x9, x10, [x21, #XS_EB]
        ldp     w12, w13, [x24, #XH_EB]
        cmp     x9, x12
        ccmp    x10, x13, #0, eq
        b.ne    9f
        ldr     x9, [x11, #CTX_MMAP_BASE]
        ldr     x9, [x9, #HDR_XS_ID]
        ldr     x10, [x24, #XH_ID]
        cmp     x9, x10
        b.ne    9f
        ldr     x9, [x24, #XH_SIZE]             // whole
        cmp     x9, x23
        b.ne    9f
        tst     x23, #4095
        b.ne    9f
        ldr     x9, [x21, #XS_KEYS]             // the table
        lsl     x9, x9, #XE_SHIFT
        add     x9, x9, #4095
        and     x19, x9, #~4095
        ldr     x9, [x24, #XH_TAB]
        tst     x9, #4095
        b.ne    9f
        add     x10, x9, x19
        ldr     x11, [x24, #XH_FIRST]
        cmp     x10, x11
        b.hi    9f
        mov     x0, x19
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    8f
        str     x0, [x20, #XD_TAB]
        mov     x1, x0
        mov     w0, w22
        mov     x2, x19
        ldr     x3, [x24, #XH_TAB]
        bl      xs_pread
        cbnz    x0, 9f
        ldr     x9, [x20, #XD_TAB]              // every part inside the file, after
        ldr     x10, [x21, #XS_KEYS]            // its table
        ldr     x11, [x24, #XH_FIRST]
        ldp     x14, x15, [x21, #XS_EB]
        sub     x14, x14, x15                   // bytes of a down, x15 of a gate/up
3:      ldp     w12, w13, [x9], #(1 << XE_SHIFT)
        cbz     x12, 4f
        lsl     x12, x12, #12
        cmp     x12, x11
        b.lo    9f
        add     x12, x12, x15
        cmp     x12, x23
        b.hi    9f
4:      cbz     x13, 5f
        lsl     x13, x13, #12
        cmp     x13, x11
        b.lo    9f
        add     x13, x13, x14
        cmp     x13, x23
        b.hi    9f
5:      subs    x10, x10, #1
        b.ne    3b
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret
8:      XSERR   xs_m_nomem
9:      XSERR   xs_m_file

// int xs_pread(int fd w0, void *buf x1, uint64 len x2, uint64 off x3) -> x0 =
// 0, or -1: all len bytes, in as many calls as it takes. Leaf, x9-x12.
xs_pread:
        mov     w9, w0
        mov     x10, x1
        mov     x11, x2
        mov     x12, x3
1:      cbz     x11, 2f
        mov     w0, w9
        mov     x1, x10
        mov     x2, x11
        mov     x3, x12
        SYSCALL SYS_pread64
        cmn     x0, #4                          // EINTR
        b.eq    1b
        cmp     x0, #0
        b.le    3f
        add     x10, x10, x0
        sub     x11, x11, x0
        add     x12, x12, x0
        b       1b
2:      mov     x0, #0
        ret
3:      mov     x0, #-1
        ret

// void xs_idle(void): --serve with --xs-idle n, while no request waits: the
// next question may be about anything, and an answer has left its own experts in
// memory. Those that none of the last n passes used get the scores that they had
// at the start, by popularity, and the most popular ones that are missing take
// the slots of the least popular ones, until all are right or a request comes
// (srv_waits). Only from the first disk; no report counts these reads.
xs_idle:
        ADR_L   x9, xs_opt_idle
        ldr     x10, [x9]
        ADR_L   x9, xs_st
        ldr     x11, [x9, #XS_NL]
        cmp     x10, #0
        ccmp    x11, #0, #4, ne
        b.ne    1f
        ret
1:      stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x9
        ldr     x20, [x19, #XS_KEYS]
        ldr     x21, [x19, #XS_ORDER]
        mov     x24, #0                         // how many were read
        str     xzr, [x19, #XS_LIM]             // (no prompt: any slot)
        ucvtf   s3, x10
        ldr     s0, [x19, #XS_NOW]
        fsub    s3, s0, s3                      // a use after this one counts
        ucvtf   s0, x20                         // the others: xs_fill's scores
        fmov    s1, #1.0
        fadd    s0, s0, s1
        ldr     x9, [x19, #XS_SC]
        mov     x22, #0
2:      ldr     w10, [x21, x22, lsl #2]
        sub     w10, w10, #1
        add     x22, x22, #1
        ldr     s4, [x9, x10, lsl #2]
        fcmp    s4, s3
        b.gt    3f
        ucvtf   s2, x22
        fdiv    s2, s2, s0
        fsub    s2, s1, s2
        str     s2, [x9, x10, lsl #2]
3:      cmp     x22, x20
        b.lo    2b
        mov     x22, #0                         // rank
4:      bl      xs_unpin
5:      cmp     x22, x20
        b.hs    8f
        ldr     w23, [x21, x22, lsl #2]
        sub     w23, w23, #1
        add     x22, x22, #1
        ldr     x9, [x19, #XS_WHERE]
        ldr     w9, [x9, x23, lsl #2]
        cbnz    w9, 5b                          // in memory
        ADR_L   x9, xs_dev
        ldr     x9, [x9, #XD_TAB]
        cbz     x9, 8f
        add     x9, x9, x23, lsl #XE_SHIFT
        ldp     w9, w10, [x9]                   // XE_AT of both parts
        cmp     w9, #0
        ccmp    w10, #0, #4, ne
        b.eq    5b                              // on the second disk alone
        ldp     x9, x10, [x19, #XS_USED]
        cmp     x9, x10
        b.lo    6f                              // (a slot that was never used)
        bl      xs_victim
        tbnz    x0, #63, 8f
        ldr     x9, [x19, #XS_SC]
        ldr     s0, [x9, x0, lsl #2]
        ldr     s1, [x9, x23, lsl #2]
        fcmp    s0, s1
        b.ge    8f                              // all in memory are as good
6:      bl      srv_waits
        cbnz    x0, 8f
        ADR_L   x9, xs_dev                      // one expert under way at most when
        ldr     x10, [x9, #XD_HEAD]             // the next is asked for
        subs    x10, x10, #(2 * XS_HALVES)
        csel    x10, x10, xzr, hs
        add     x9, x9, #XD_DONE
7:      ldaxr   x11, [x9]
        cmp     x11, x10
        b.hs    71f
        WAIT_EV
        b       7b
71:     mov     w0, w23
        bl      xs_load                         // (the same victim)
        cbnz    x0, 8f
        add     x24, x24, #1
        b       4b
8:      cbz     x24, 9f
        bl      xs_drain
        bl      xs_unpin
        ADR_L   x9, xs_dev
        ldr     x10, [x9, #XD_BYTES]
        ldr     x11, [x9, #(XD_SZ + XD_BYTES)]
        add     x10, x10, x11
        str     x10, [x19, #XS_TOLD]
        mov     x0, #2
        ADR_L   x1, xs_m_i1
        bl      write_cstr
        mov     x0, #2
        mov     x1, x24
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_i2
        bl      write_cstr
9:      ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void xs_awake(void): 4096 bytes of the second disk's file, past the page
// cache (--xs-awake; the asker's call, q4.s: q4_asker)
xs_awake:
        ADR_L   x9, (xs_dev + XD_SZ)
        ldr     x10, [x9, #XD_TAB]
        cbz     x10, 1f
        ldr     w0, [x9, #XD_FD]
        ADR_L   x1, xs_page
        mov     x2, #4096
        mov     x3, #0
        b       xs_pread
1:      ret

// void xs_warm(const char *path x0): with --load-rate the whole file into the
// page cache, front to back, XS_WARM bytes at a time and without reads ahead.
// What is there already takes no time of the pace (RWF_NOWAIT gives only that).
// Nothing for path 0; a file that cannot be read is left to the one who maps it.
xs_warm:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        ADR_L   x9, xs_opt_rate
        ldr     x9, [x9]
        cbz     x9, 9f
        cbz     x0, 9f
        bl      sys_open_ro
        tbnz    x0, #63, 9f
        mov     x19, x0                         // fd
        mov     x1, #0
        mov     x2, #0
        mov     x3, #POSIX_FADV_RANDOM
        SYSCALL SYS_fadvise64
        mov     x0, #XS_WARM
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    8f
        mov     x20, x0
        mov     x21, #0                         // the offset
1:      mov     x9, #XS_WARM
        stp     x20, x9, [sp, #40]              // iovec
        mov     x0, x19
        add     x1, sp, #40
        mov     x2, #1
        mov     x3, x21
        mov     x4, #0
        mov     x5, #RWF_NOWAIT
        SYSCALL SYS_preadv2
        cmp     x0, #0
        b.le    3f                              // not there (or no such call)
        add     x21, x21, x0
        b       1b
3:      mov     x0, x19
        mov     x1, x20
        mov     x2, #XS_WARM
        mov     x3, x21
        SYSCALL SYS_pread64
        cmp     x0, #0
        b.le    2f
        add     x21, x21, x0
        bl      xs_pace
        b       1b
2:      mov     x0, x20
        mov     x1, #XS_WARM
        bl      sys_munmap
8:      mov     x0, x19
        bl      sys_close
9:      ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void xs_pace(uint64 bytes x0): waits until so many bytes, just read, have
// taken the time that --load-rate gives them. A delay is made up for by
// XS_SLACK at most, so there are no bursts after one.
xs_pace:
        stp     x29, x30, [sp, #-48]!
        str     x19, [sp, #16]
        ADR_L   x9, xs_opt_rate
        ldr     x9, [x9]
        cbz     x9, 9f
        mov     x10, #1000                      // MB/s: ns = bytes x 1000 / rate
        mul     x10, x0, x10
        udiv    x19, x10, x9
        bl      sys_clock_ns
        ADR_L   x9, xs_due                      // when the bytes before were due
        ldr     x10, [x9]
        cmp     x10, #0                         // (the first ones: now)
        csel    x10, x0, x10, eq
        ldr     x11, =XS_SLACK
        sub     x11, x0, x11
        cmp     x10, x11
        csel    x10, x10, x11, hi
        add     x10, x10, x19
        str     x10, [x9]
        subs    x10, x10, x0
        b.le    9f
        ldr     x11, =1000000000
        udiv    x12, x10, x11
        msub    x13, x12, x11, x10
        stp     x12, x13, [sp, #32]             // timespec
        add     x0, sp, #32
        mov     x1, #0
        SYSCALL SYS_nanosleep
9:      ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// uint32 xs_crc32(const void *p x0, uint64 len x1) -> w0 = the CRC-32 (zlib's)
// of len bytes, a multiple of 32. Leaf, x0-x6.
xs_crc32:
        mov     w2, #-1
1:      ldp     x3, x4, [x0], #16
        ldp     x5, x6, [x0], #16
        crc32x  w2, w2, x3
        crc32x  w2, w2, x4
        crc32x  w2, w2, x5
        crc32x  w2, w2, x6
        subs    x1, x1, #32
        b.ne    1b
        mvn     w0, w2
        ret

// An I/O thread, from clone() in xs_open: x20 = its disk, x28 = its CPUs.
// Takes the disk's requests in turn; without one it waits for XD_KICK in WFE,
// then sleeps on it.
xs_io_main:
        sub     sp, sp, #16
        str     x28, [sp]
        ADR_L   x19, xs_st
1:      mov     x0, #0
        mov     x1, #8
        mov     x2, sp
        SYSCALL SYS_sched_setaffinity
        cmp     x0, #0
        b.ge    2f
        ldr     x9, [sp]                        // none of them allowed: any CPU, not
        mov     x10, #-1                        // the main thread's, whose mask this
        str     x10, [sp]                       // thread has
        cmp     x9, x10
        b.ne    1b
2:      add     x21, x20, #XD_KICK
        add     x22, x20, #XD_TAIL
        add     x23, x20, #XD_DONE
3:      ldar    w24, [x21]                      // before the look at the ring
4:      ldar    x9, [x20]                       // XD_HEAD
        ldr     x10, [x22]
5:      cmp     x10, x9
        b.hs    8f
        add     x11, x10, #1
        mov     x12, x10
        casal   x12, x11, [x22]
        cmp     x12, x10
        mov     x10, x12
        b.ne    5b                              // another thread took it
        ldr     x9, [x20, #XD_RINGP]
        and     x10, x10, #(XS_RING - 1)
        add     x25, x9, x10, lsl #XR_SHIFT
        ldp     x26, x3, [x25, #XR_DST]         // where to, the offset
        ldr     w27, [x25, #XR_LEN]             // bytes
        .ifdef  XS_TEST_DELAY                   // tests: a disk so many ms slower,
        str     x3, [sp, #8]                    // or only one request of XS_TEST_ONE
        .ifdef  XS_TEST_ONE
        and     x10, x12, #(XS_TEST_ONE - 1)
        cbnz    x10, 55f
        .endif
        ldr     x9, =(XS_TEST_DELAY * 1000)
        mov     x10, #1000
        mul     x10, x9, x10
        stp     xzr, x10, [sp, #-16]!           // timespec
        mov     x0, sp
        mov     x1, #0
        SYSCALL SYS_nanosleep
        add     sp, sp, #16
55:     ldr     x3, [sp, #8]
        .endif
        .ifdef  XS_TEST_FAIL
        str     x12, [sp, #8]
        .endif
        ldr     w0, [x20, #XD_FD]
        mov     x1, x26
        mov     x2, x27
        bl      xs_pread
        cbz     x0, 6f
        XSERR   xs_m_read
6:      ldr     x26, [x25, #XR_FLAG]
        add     x9, x26, #XF_GOT
        mov     w10, #1
        ldaddal w10, w11, [x9]
        cmp     w11, #(XS_HALVES - 1)
        b.lo    71f                             // the other half is still on its way
        ldr     w9, [x25, #XR_CHK]
        cbz     w9, 7f
        ldr     x0, [x25, #XR_PART]
        ldp     w1, w28, [x25, #XR_PLEN]
        bl      xs_crc32
        cmp     w0, w28
        b.eq    7f
        XSERR   xs_m_crc
7:      mov     w10, #1
        stlr    w10, [x26]                      // after the rows; wakes a WFE on it
71:     add     x9, x25, #XR_BUSY               // the entry may be written again
        stlr    wzr, [x9]
        add     x9, x20, #XD_BYTES
        ldadd   x27, x10, [x9]
        mov     x10, #1
        ldaddl  x10, x11, [x23]
        .ifdef  XS_TEST_FAIL                    // tests: after this request the disk fails,
        ldr     x9, [sp, #8]                    // found out while the NPU is at a job
        ldr     x10, =XS_TEST_FAIL
        cmp     x9, x10
        b.ne    4b
        ADR_L   x9, npu_hgen
        ADR_L   x10, npu_hdone
56:     ldar    w11, [x9]
        ldar    w12, [x10]
        cmp     w11, w12
        b.eq    56b
        XSERR   xs_m_read
        .endif
        b       4b
8:      mrs     x25, cntvct_el0
9:      ldaxr   w9, [x21]
        cmp     w9, w24
        b.ne    3b
        WAIT_EV
        mrs     x10, cntvct_el0
        sub     x10, x10, x25
        ldr     x11, [x19, #XS_SPIN]
        cmp     x10, x11
        b.lo    9b
        add     x26, x20, #XD_SLEEP
        mov     w10, #1
        ldaddal w10, w11, [x26]
        dmb     ish                             // before the kernel's look at XD_KICK
        mov     x0, x21
        mov     x1, #FUTEX_WAIT_PRIVATE
        mov     w2, w24
        mov     x3, #0
        SYSCALL SYS_futex
        mov     w10, #-1
        ldaddal w10, w11, [x26]
        b       3b

// void xs_gone(void *p x0, uint64 bytes x1): rows of the model's file that have
// a copy elsewhere, or are not to be kept: the whole pages of them are none of
// xs_small's. Other addresses: nothing. Leaf, x9-x15.
xs_gone:
        ADR_L   x9, g_ctx
        ldr     x10, [x9, #CTX_MMAP_BASE]
        ldr     x11, [x9, #CTX_MMAP_SIZE]
        subs    x0, x0, x10
        b.lo    9f
        cmp     x0, x11
        b.hs    9f
        add     x1, x0, x1
        cmp     x1, x11
        csel    x1, x1, x11, lo
        add     x0, x0, #4095
        lsr     x0, x0, #12
        lsr     x1, x1, #12
        mov     x12, #XS_PAGES
        cmp     x1, x12
        csel    x1, x1, x12, lo
        ADR_L   x12, xs_gones
        mov     x15, #1
1:      cmp     x0, x1
        b.hs    9f
        lsr     x13, x0, #6
        ldr     x14, [x12, x13, lsl #3]
        lsl     x9, x15, x0
        orr     x14, x14, x9
        str     x14, [x12, x13, lsl #3]
        add     x0, x0, #1
        b       1b
9:      ret

// xs_head: xs_gone for the LM head, the file's last part (scripts/xs_plan.py).
// x20 = g_ctx
xs_head:
        ADR_L   x9, g_lmh_ptr
        ldr     x0, [x9]
        ldp     x9, x10, [x20, #CTX_MMAP_BASE]
        add     x9, x9, x10
        sub     x1, x9, x0
        b       xs_gone

// xs_next: from page x0 on, x0 = the first page of the file that is not one of
// xs_gone's and x1 = the end of its run, below x21 (x0 >= x21: none). Leaf, x9, x10.
xs_next:
        ADR_L   x9, xs_gones
1:      cmp     x0, x21
        b.hs    9f
        lsr     x10, x0, #6
        ldr     x10, [x9, x10, lsl #3]
        lsr     x10, x10, x0
        tbz     x10, #0, 2f
        add     x0, x0, #1
        b       1b
2:      mov     x1, x0
3:      add     x1, x1, #1
        cmp     x1, x21
        b.hs    9f
        lsr     x10, x1, #6
        ldr     x10, [x9, x10, lsl #3]
        lsr     x10, x10, x1
        tbz     x10, #0, 3b
9:      ret

// void xs_small(void): the parts of the model's file that are read where they are
// become this process's own pages, written over with what they hold. In the page
// cache they are the first to go while the experts fill the memory, and then the
// first prompt waits for them one by one: 20 s with the file on a slow disk. Not
// the rows that have a copy, not the LM head, not the embedding, of which a row
// here and there is read.
xs_small:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        ADR_L   x20, g_ctx
        ldr     x9, [x20, #CTX_MMAP_SIZE]
        add     x21, x9, #4095
        lsr     x21, x21, #12                   // pages of the file
        cmp     x21, #(XS_PAGES >> 12), lsl #12
        b.hi    9f
        .ifdef  XS_TEST_GONE                    // tests: whoever reads a row that has a
        ADR_L   x9, g_lmh_late                  // copy in the file is ended
        ldr     x9, [x9]
        cbnz    x9, 19f
        bl      xs_head
19:     mov     x22, #0
20:     lsr     x9, x22, #6
        ADR_L   x10, xs_gones
        ldr     x9, [x10, x9, lsl #3]
        lsr     x9, x9, x22
        tbz     x9, #0, 21f
        ldr     x0, [x20, #CTX_MMAP_BASE]
        add     x0, x0, x22, lsl #12
        mov     x1, #4096
        mov     x2, #0
        SYSCALL SYS_mprotect
21:     add     x22, x22, #1
        cmp     x22, x21
        b.lo    20b
        .endif
        bl      xs_head
        ldr     x0, [x20, #CTX_EMB_PTR]
        ldr     x1, [x20, #CTX_VOCAB_SIZE]
        ADR_L   x9, g_emb_rs
        ldr     x9, [x9]
        mul     x1, x1, x9
        bl      xs_gone
        mov     x22, #0                         // all of them asked for, so that they
1:      mov     x0, x22                         // come together
        bl      xs_next
        cmp     x0, x21
        b.hs    2f
        mov     x22, x1
        sub     x1, x1, x0
        lsl     x1, x1, #12
        ldr     x9, [x20, #CTX_MMAP_BASE]
        add     x0, x9, x0, lsl #12
        mov     x2, #MADV_WILLNEED
        bl      sys_madvise
        b       1b
2:      mov     x22, #0
        mov     x19, #0                         // pages
3:      mov     x0, x22
        bl      xs_next
        cmp     x0, x21
        b.hs    5f
        mov     x22, x1
        sub     x24, x1, x0
        add     x19, x19, x24
        lsl     x24, x24, #12
        ldr     x9, [x20, #CTX_MMAP_BASE]
        add     x23, x9, x0, lsl #12
        mov     x0, x23
        mov     x1, x24
        mov     x2, #PROT_RW
        SYSCALL SYS_mprotect
        cbnz    x0, 3b                          // (they stay as they are)
        mov     x9, x23
        add     x10, x23, x24
4:      ldrb    w11, [x9]
        strb    w11, [x9]
        add     x9, x9, #4096
        cmp     x9, x10
        b.lo    4b
        mov     x0, x23
        mov     x1, x24
        mov     x2, #PROT_READ
        SYSCALL SYS_mprotect
        b       3b
5:      mov     x0, #2
        ADR_L   x1, xs_m_s1
        bl      write_cstr
        lsr     x1, x19, #8
        mov     x0, #2
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_s2
        bl      write_cstr
9:      ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// uint64 xs_victim(void) -> x0 = the expert (key) with the lowest score of
// those that may lose their slot, the first of equal ones, or -1. A prompt has
// all of its tokens in one pass over the layers: it takes the slots of the ones
// behind it first, as those ahead will want theirs (with bit 63 of XS_LIM only
// those). Leaf, x9-x15, v0-v7, v16-v20.
xs_victim:
        ADR_L   x9, xs_st
        ldr     x15, [x9, #XS_LIM]
        ands    x12, x15, #~(1 << 63)
        b.ne    3f
0:      ldr     x12, [x9, #XS_KEYS]
        mov     x15, #0
3:      ldp     x10, x11, [x9, #XS_SC]          // scores, rm
        movz    w13, #0x7f80, lsl #16
        dup     v16.4s, w13
        mov     v17.16b, v16.16b
        mov     v18.16b, v16.16b
        mov     v19.16b, v16.16b
        mov     x14, x10
1:      ldp     q0, q1, [x10], #32
        ldp     q2, q3, [x10], #32
        ldp     q4, q5, [x11], #32
        ldp     q6, q7, [x11], #32
        fmax    v0.4s, v0.4s, v4.4s             // (rm: 0, or +inf; scores are not
        fmax    v1.4s, v1.4s, v5.4s             // below 0)
        fmax    v2.4s, v2.4s, v6.4s
        fmax    v3.4s, v3.4s, v7.4s
        fmin    v16.4s, v16.4s, v0.4s
        fmin    v17.4s, v17.4s, v1.4s
        fmin    v18.4s, v18.4s, v2.4s
        fmin    v19.4s, v19.4s, v3.4s
        subs    x12, x12, #16
        b.hi    1b
        fmin    v16.4s, v16.4s, v17.4s
        fmin    v18.4s, v18.4s, v19.4s
        fmin    v16.4s, v16.4s, v18.4s
        fminv   s20, v16.4s
        fmov    w12, s20
        cmp     w12, w13
        b.eq    9f                              // all pinned
        ldr     x11, [x9, #XS_RM]
        mov     x0, #0
2:      ldr     w10, [x14, x0, lsl #2]          // the first with it
        ldr     w13, [x11, x0, lsl #2]
        cmp     w10, w12
        ccmp    w13, #0, #0, eq
        b.eq    8f
        add     x0, x0, #1
        b       2b
8:      ret
9:      cmp     x15, #0                         // none there: among all
        b.gt    0b
        mov     x0, #-1
        ret

// void xs_pin(uint32 key w0): the expert keeps its slot until xs_unpin. Leaf,
// x9-x11.
xs_pin:
        ADR_L   x9, xs_st
        ldr     x10, [x9, #XS_RM]
        movz    w11, #0x7f80, lsl #16
        str     w11, [x10, w0, uxtw #2]
        ldp     x10, x11, [x9, #XS_PINS]        // the list, its length
        str     w0, [x10, x11, lsl #2]
        add     x11, x11, #1
        str     x11, [x9, #XS_NPIN]
        ret

// void xs_unpin(void): the pinned experts may lose their slots, unless they
// have already (a prompt's) or stay (--xs-keep). Those whose rows are still on
// their way stay pinned: guesses that no job has waited for (xguess.s). Leaf,
// x9-x18.
xs_unpin:
        ADR_L   x9, xs_st
        ldp     x10, x11, [x9, #XS_PINS]
        mov     x18, #0
        cbz     x11, 5f
        ldr     x12, [x9, #XS_WHERE]
        ldr     x13, [x9, #XS_RM]
        ldr     x16, [x9, #XS_FLAGS]
        ldr     x17, [x9, #XS_SEEN]
        mov     x18, x10                        // those that stay pinned
1:      ldr     w14, [x10], #4
        ldr     w15, [x12, x14, lsl #2]
        cbz     w15, 3f
        sub     w15, w15, #1
        add     x15, x16, x15, lsl #XF_SHIFT
        ldar    x15, [x15]
        and     x15, x15, x15, lsr #32          // both parts' flags
        tbz     x15, #0, 2f
        ldrb    w15, [x17, x14]
        tbnz    w15, #1, 3f                     // (it stays)
        str     wzr, [x13, x14, lsl #2]
        b       3f
2:      str     w14, [x18], #4
3:      subs    x11, x11, #1
        b.ne    1b
        ldr     x10, [x9, #XS_PINS]
        sub     x18, x18, x10
        lsr     x18, x18, #2
        str     x18, [x9, #XS_NPIN]
5:      str     x18, [x9, #XS_NFLY]
        ret

// int xs_load(uint32 key w0) -> x0 = 0, or -1 when no slot can be had: the
// expert gets one, pinned, and its reads go to its disk's threads
xs_load:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        ADR_L   x19, xs_st
        mov     w20, w0
        ldp     x21, x9, [x19, #XS_USED]        // slots ever used, all
        cmp     x21, x9
        b.hs    1f
        add     x9, x21, #1
        str     x9, [x19, #XS_USED]
        b       2f
1:      bl      xs_victim
        tbnz    x0, #63, 9f
        ldr     x9, [x19, #XS_WHERE]
        ldr     w21, [x9, x0, lsl #2]
        sub     w21, w21, #1                    // its slot
        str     wzr, [x9, x0, lsl #2]
        ldr     x9, [x19, #XS_RM]
        movz    w10, #0x7f80, lsl #16
        str     w10, [x9, x0, lsl #2]
2:      ldr     x9, [x19, #XS_WHERE]
        add     w10, w21, #1
        str     w10, [x9, x20, lsl #2]
        ldr     x9, [x19, #XS_KEYOF]
        str     w20, [x9, x21, lsl #2]
        mov     w0, w20
        bl      xs_pin
        ldr     x9, [x19, #XS_FLAGS]
        add     x22, x9, x21, lsl #XF_SHIFT
        stp     xzr, xzr, [x22]                 // (before the request is seen)
        ldp     x12, x17, [x19, #XS_EB]         // bytes of an expert, of its gate/up
        ldr     x10, [x19, #XS_ARENA]
        madd    x23, x21, x12, x10              // the slot's rows
        ldr     x13, [x19, #XS_CHECK]           // 0: the sums compared at an expert's
        cbnz    x13, 3f                         // first read, 1: never, 2: always
        ldr     x14, [x19, #XS_SEEN]
        ldrb    w13, [x14, x20]
        orr     w15, w13, #1
        strb    w15, [x14, x20]
        bic     w13, w15, w13                   // (bit 0 alone can be new)
        b       4f
3:      lsr     x13, x13, #1
4:      mov     x10, #0                         // gate/up, then down: x17 bytes to x23
5:      ADR_L   x24, xs_dev                     // from the fast disk, else the second
        ldr     x9, [x24, #XD_TAB]
        cbz     x9, 6f
        add     x9, x9, x20, lsl #XE_SHIFT
        ldr     w11, [x9, x10, lsl #2]          // XE_AT
        cbnz    w11, 61f
6:      add     x24, x24, #XD_SZ
        ldr     x9, [x24, #XD_TAB]
        add     x9, x9, x20, lsl #XE_SHIFT
        ldr     w11, [x9, x10, lsl #2]
61:     lsl     x11, x11, #12                   // where it is there
        add     x9, x9, #XE_CRC
        ldr     w18, [x9, x10, lsl #2]
        ldr     x14, [x24, #XD_HEAD]
        mov     x16, x23
        lsr     x0, x17, #1                     // a half
        mov     w3, #XS_HALVES
7:      ldr     x15, [x24, #XD_RINGP]
        and     x1, x14, #(XS_RING - 1)
        add     x15, x15, x1, lsl #XR_SHIFT
        add     x1, x15, #XR_BUSY
71:     ldar    w2, [x1]                        // the ring is full: until this one's
        cbz     w2, 8f                          // request of a round ago is finished
        yield
        b       71b
8:      stp     x23, x11, [x15, #XR_DST]
        str     x22, [x15, #XR_FLAG]
        mov     w1, #1
        stp     w0, w1, [x15, #XR_LEN]
        str     x16, [x15, #XR_PART]
        stp     w17, w18, [x15, #XR_PLEN]
        str     w13, [x15, #XR_CHK]
        add     x14, x14, #1
        stlr    x14, [x24]                      // XD_HEAD: after the request
        add     x23, x23, x0
        add     x11, x11, x0
        subs    w3, w3, #1
        b.ne    7b
        add     x9, x24, #XD_KICK
        mov     w1, #1
        ldaddal w1, w2, [x9]
        dmb     ish                             // before the look at XD_SLEEP
        ldr     w1, [x24, #XD_SLEEP]
        cbz     w1, 81f
        mov     x0, x9
        mov     x1, #FUTEX_WAKE_PRIVATE
        mov     x2, #0x7fffffff
        SYSCALL SYS_futex
81:     add     x22, x22, #4
        sub     x17, x12, x17
        add     x10, x10, #1
        cmp     x10, #2
        b.lo    5b
        mov     x0, #0
        b       91f
9:      mov     x0, #-1
91:     ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void xs_drain(void): waits until all requests are finished; xs_drain2: those
// of the second disk. Leaf, x9-x13.
xs_drain2:
        ADR_L   x9, (xs_dev + XD_SZ)
        mov     x10, #1
        b       1f
xs_drain:
        ADR_L   x9, xs_dev
        mov     x10, #XS_DEVS
1:      ldr     x11, [x9, #XD_HEAD]
        add     x12, x9, #XD_DONE
2:      ldaxr   x13, [x12]
        cmp     x13, x11
        b.hs    3f
        WAIT_EV
        b       2b
3:      add     x9, x9, #XD_SZ
        subs    x10, x10, #1
        b.ne    1b
        ret

// void xs_fill(void): the most popular experts into the slots, and a line about
// it. Their scores, below any use's, fall with their rank.
xs_fill:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        ADR_L   x19, xs_st
        bl      sys_clock_ns
        mov     x24, x0
        ldr     x20, [x19, #XS_KEYS]
        ldr     x21, [x19, #XS_ORDER]
        mov     x9, #0                          // order[rank] = key + 1; ranks that
1:      str     wzr, [x21, x9, lsl #2]          // are no order: as the keys come
        add     x9, x9, #1
        cmp     x9, x20
        b.lo    1b
        ADR_L   x9, xs_dev
        ldr     x10, [x9, #XD_TAB]
        ldr     x11, [x9, #(XD_SZ + XD_TAB)]
        cmp     x10, #0
        csel    x10, x11, x10, eq
        mov     x9, #0
2:      add     x11, x10, x9, lsl #XE_SHIFT
        ldr     w11, [x11, #XE_RANK]
        cmp     x11, x20
        b.hs    3f
        ldr     w12, [x21, x11, lsl #2]
        cbnz    w12, 3f
        add     w12, w9, #1
        str     w12, [x21, x11, lsl #2]
        add     x9, x9, #1
        cmp     x9, x20
        b.lo    2b
        b       5f
3:      mov     x9, #0
4:      add     w12, w9, #1
        str     w12, [x21, x9, lsl #2]
        add     x9, x9, #1
        cmp     x9, x20
        b.lo    4b
5:      ucvtf   s0, x20                         // score 1 - (rank + 1) / (keys + 1), in
        fmov    s1, #1.0                        // (0, 1); a use's is 1 or more
        fadd    s0, s0, s1
        mov     x22, #0
        ldr     x9, [x19, #XS_SC]
6:      ldr     w10, [x21, x22, lsl #2]
        sub     w10, w10, #1
        add     x22, x22, #1
        ucvtf   s2, x22
        fdiv    s2, s2, s0
        fsub    s2, s1, s2
        str     s2, [x9, x10, lsl #2]
        cmp     x22, x20
        b.lo    6b
        ldr     x23, [x19, #XS_SLOTS]
        mov     x22, #0
7:      ldr     w0, [x21, x22, lsl #2]
        sub     w0, w0, #1
        ldr     x9, [x19, #XS_KEEP]
        cmp     x22, x9
        b.hs    71f
        ldr     x9, [x19, #XS_SEEN]             // it stays
        mov     w10, #2
        strb    w10, [x9, x0]
71:     bl      xs_load
        ADR_L   x9, xs_opt_rate                 // --load-rate: the second disk's
        ldr     x9, [x9]                        // reads one by one, at its pace
        cbz     x9, 72f
        bl      xs_drain2
        ADR_L   x9, (xs_dev + XD_SZ)
        ldr     x10, [x9, #XD_BYTES]
        ldr     x11, [x19, #XS_TOLD]            // (0 before the slots are full)
        str     x10, [x19, #XS_TOLD]
        sub     x0, x10, x11
        bl      xs_pace
72:     add     x22, x22, #1
        cmp     x22, x23
        b.lo    7b
        bl      xs_drain
        bl      xs_unpin
        ADR_L   x9, xs_dev                      // (xs_report: from here on)
        ldr     x10, [x9, #XD_BYTES]
        ldr     x11, [x9, #(XD_SZ + XD_BYTES)]
        add     x10, x10, x11
        str     x10, [x19, #XS_TOLD]
        fmov    s0, #1.0
        .ifdef  XS_TEST_NOW                     // tests: so many tokens later
        ldr     w9, =XS_TEST_NOW
        ucvtf   s0, w9
        .endif
        str     s0, [x19, #XS_NOW]
        bl      sys_clock_ns
        sub     x24, x0, x24
        mov     x0, #2
        ADR_L   x1, xs_m_f1
        bl      write_cstr
        mov     x0, #2
        mov     x1, x23
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_f2
        bl      write_cstr
        mov     x0, #2
        mov     x1, x20
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_f3
        bl      write_cstr
        mov     x0, #2
        ldr     x9, [x19, #XS_EB]
        mul     x1, x23, x9
        lsr     x1, x1, #20
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_f4
        bl      write_cstr
        ucvtf   d0, x24
        ADR_L   x9, xs_1e6
        ldr     d1, [x9]
        fdiv    d0, d0, d1
        mov     x0, #2
        bl      write_f64_2dp
        ldr     x20, [x19, #XS_KEEP]
        cbz     x20, 8f
        mov     x0, #2
        ADR_L   x1, xs_m_f6
        bl      write_cstr
        mov     x0, #2
        mov     x1, x20
        bl      write_u64
        ADR_L   x1, xs_m_f7
        b       81f
8:      ADR_L   x1, xs_m_f5
81:     mov     x0, #2
        bl      write_cstr
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void xs_need(uint64 l x0, const uint32 *ids x1, uint64 n x2): the n experts
// (all different, at most XS_NMAX) that the next jobs of layer l run. XS_ACT = 1
// and xs_ord, xs_oe say in which order (xs_gu_at, xs_dn_at): the ones in memory,
// then the others, whose reads are on their way. XS_ACT = 0 when the layer's
// experts are not in a store.
xs_need:
        ADR_L   x9, xs_st
        str     xzr, [x9, #XS_ACT]
        ldr     x10, [x9, #XS_NL]
        cmp     x0, x10
        b.lo    1f
        ret
1:      stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x9
        mov     x21, x1
        mov     x22, x2
        cbnz    x0, 2f                          // a new pass
        bl      xs_rebase
        ldr     s0, [x19, #XS_NOW]
        fmov    s1, #1.0
        fadd    s0, s0, s1
        str     s0, [x19, #XS_NOW]
2:      str     xzr, [x19, #XS_LIM]
        bl      xs_layer
        bl      xs_unpin
        mov     x23, #0                         // the ones with a slot keep it
3:      ldr     w9, [x21, x23, lsl #2]
        ldr     x10, [x19, #XS_ROW]
        ldr     w10, [x10, x9, lsl #2]
        cbz     w10, 4f
        add     w0, w20, w9
        bl      xs_pin
4:      add     x23, x23, #1
        cmp     x23, x22
        b.lo    3b
        mov     x23, #0                         // the others get one
        mov     x24, #0
5:      ldr     w9, [x21, x23, lsl #2]
        ldr     x10, [x19, #XS_ROW]
        ldr     w10, [x10, x9, lsl #2]
        cbnz    w10, 6f
        add     w0, w20, w9
        bl      xs_load
        cbz     x0, 51f
        XSERR   xs_m_small                      // (xs_open left enough slots)
51:     add     x24, x24, #1
6:      ldr     w9, [x21, x23, lsl #2]          // and all the score of this use
        add     w9, w9, w20
        ldr     x10, [x19, #XS_SC]
        ldr     s0, [x19, #XS_NOW]
        str     s0, [x10, x9, lsl #2]
        add     x23, x23, #1
        cmp     x23, x22
        b.lo    5b
        ldp     x9, x10, [x19, #XS_CNT]         // experts named, read
        add     x9, x9, x22
        add     x10, x10, x24
        stp     x9, x10, [x19, #XS_CNT]
        ADR_L   x11, xs_ord                     // the order: first those whose rows
        ADR_L   x12, xs_oe                      // are there
        ldr     x13, [x19, #XS_ROW]
        ldr     x14, [x19, #XS_FLAGS]
        mov     x15, #1                         // both flags set
        movk    x15, #1, lsl #32
        mov     x16, #0                         // position
        mov     x10, #0                         // k
        ADR_L   x17, xs_late
        mov     x18, #0                         // the late ones
7:      ldr     w9, [x21, x10, lsl #2]
        ldr     w23, [x13, x9, lsl #2]
        sub     w23, w23, #1
        add     x23, x14, x23, lsl #XF_SHIFT
        ldar    x23, [x23]
        cmp     x23, x15
        b.ne    8f
        str     w10, [x11, x16, lsl #2]
        str     w9, [x12, x16, lsl #2]
        add     x16, x16, #1
        b       9f
8:      str     w10, [x17, x18, lsl #2]
        add     x18, x18, #1
9:      add     x10, x10, #1
        cmp     x10, x22
        b.lo    7b
        cbz     x18, 11f
10:     ldr     w10, [x17], #4
        ldr     w9, [x21, x10, lsl #2]
        str     w10, [x11, x16, lsl #2]
        str     w9, [x12, x16, lsl #2]
        add     x16, x16, #1
        subs    x18, x18, #1
        b.ne    10b
11:     ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// xs_rebase(x19 = xs_st): the clock, a f32 that counts tokens, set back from
// XS_CLOCK_MAX to XS_CLOCK_LOW with all scores, so that it stays exact. The
// order of the scores stays but for uses XS_CLOCK_LOW tokens ago or more. Keeps
// x0-x3; x9-x11, v0-v2.
        .ifndef XS_CLOCK_MAX
        .equ XS_CLOCK_MAX, (1 << 22)
        .endif
        .equ XS_CLOCK_LOW, 65536
xs_rebase:
        ldr     s0, [x19, #XS_NOW]
        ldr     w9, =XS_CLOCK_MAX
        ucvtf   s1, w9
        fcmp    s0, s1
        b.lt    2f
        mov     w9, #XS_CLOCK_LOW
        ucvtf   s1, w9
        fsub    s2, s0, s1                      // back by this
        str     s1, [x19, #XS_NOW]
        dup     v2.4s, v2.s[0]
        movi    v1.4s, #0
        ldr     x10, [x19, #XS_SC]
        ldr     x11, [x19, #XS_KEYS]
1:      ldr     q0, [x10]
        fsub    v0.4s, v0.4s, v2.4s
        fmax    v0.4s, v0.4s, v1.4s
        str     q0, [x10], #16
        subs    x11, x11, #4
        b.hi    1b
2:      ret

// xs_layer(l x0): XS_ACT, XS_ROW of layer l; x20 = its first key, x19 = xs_st.
// Leaf, x9, x10.
xs_layer:
        ldr     x9, [x19, #XS_NEXP]
        mul     x20, x0, x9
        ldr     x10, [x19, #XS_WHERE]
        add     x10, x10, x20, lsl #2
        str     x10, [x19, #XS_ROW]
        mov     x9, #1
        str     x9, [x19, #XS_ACT]
        ret

// xs_gu(expert x9) -> x9 = the gate/up rows of the current layer's expert,
// once they are read; xs_dn: its down rows. xs_gu_at, xs_dn_at(position x9) ->
// x9 = the rows of the expert at a position of xs_need's order, x10 = its index
// among the named. Called from items: x11 and x18 clobbered, all others kept.
xs_gu_at:
        ADR_L   x11, xs_ord
        ldr     w10, [x11, x9, lsl #2]
        ADR_L   x11, xs_oe
        ldr     w9, [x11, x9, lsl #2]
xs_gu:
        stp     x12, x13, [sp, #-16]!
        mov     x12, #0                         // the part's flag, its offset
        mov     x13, #0
        b       1f
xs_dn_at:
        ADR_L   x11, xs_ord
        ldr     w10, [x11, x9, lsl #2]
        ADR_L   x11, xs_oe
        ldr     w9, [x11, x9, lsl #2]
xs_dn:
        stp     x12, x13, [sp, #-16]!
        mov     x12, #4
        ADR_L   x11, xs_st
        ldr     x13, [x11, #XS_GUB]
1:      ADR_L   x11, xs_st
        ldr     x18, [x11, #XS_ROW]
        ldr     w9, [x18, x9, lsl #2]
        sub     w9, w9, #1                      // its slot
        ldr     x18, [x11, #XS_FLAGS]
        add     x18, x18, x9, lsl #XF_SHIFT
        add     x18, x18, x12
        ldr     x12, [x11, #XS_EB]
        madd    x13, x9, x12, x13
        ldr     x11, [x11, #XS_ARENA]
        add     x9, x11, x13
        ldar    w11, [x18]
        cbz     w11, 2f
        ldp     x12, x13, [sp], #16
        ret
2:      mrs     x12, cntvct_el0                 // on its way
3:      ldaxr   w11, [x18]
        cbnz    w11, 4f
        WAIT_EV
        b       3b
4:      mrs     x13, cntvct_el0
        sub     x13, x13, x12
        ADR_L   x11, (xs_st + XS_WAITED)
        ldadd   x13, x12, [x11]
        ldp     x12, x13, [sp], #16
        ret

// A prompt's pass over a layer names more experts than there may be slots:
//
// uint64 xs_pass_open(uint64 l x0, uint64 n x1, const uint32 *start x2,
//                     const uint32 *list x3)
// layer l runs its experts for n tokens; the pairs (token << 4 | choice) of
// expert e are list[start[e]] .. list[start[e + 1] - 1]. -> x0 = 0 when the
// layer's experts are not in a store; else those with pairs, which now have
// their positions, the ones in memory first, then those that xs_early has on
// their way, and the first reads of the others are on their way too. Then the
// caller runs them all with xs_run, or one by one: before position p
// xs_pass_expert(p), after it xs_pass_done(p, p + 1).
xs_pass_open:
        ADR_L   x9, xs_st
        str     xzr, [x9, #XS_ACT]
        ldr     x10, [x9, #XS_NL]
        cmp     x0, x10
        b.lo    1f
        mov     x0, #0
        ret
1:      stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x9
        stp     x2, x3, [x19, #XS_PSTART]
        str     x1, [x19, #XS_PN]
        ADR_L   x21, xs_pord                    // the experts with pairs
        str     x21, [x19, #XS_PORD]
        mov     x22, #0                         // how many
        ldr     x10, [x19, #XS_NEXP]
        mov     x9, #0
        ldr     w11, [x2]
11:     add     x12, x9, #1
        ldr     w13, [x2, x12, lsl #2]
        cmp     w13, w11
        b.eq    12f
        str     w9, [x21, x22, lsl #2]
        add     x22, x22, #1
12:     mov     w11, w13
        mov     x9, x12
        cmp     x9, x10
        b.lo    11b
        str     x22, [x19, #XS_PM]
        mov     x3, x1
        cbnz    x0, 2f                          // the prompt's tokens as passes of
        bl      xs_rebase                       // their own: XS_PNOW + 1 ..
        ldr     s0, [x19, #XS_NOW]
        str     s0, [x19, #XS_PNOW]
        ucvtf   s1, x3
        fadd    s0, s0, s1
        str     s0, [x19, #XS_NOW]
2:      cmp     x3, #XS_PMIN
        cset    x23, hs
        bl      xs_layer
        str     x20, [x19, #XS_PKEY]
        ldr     x9, [x19, #XS_NEXP]
        add     x9, x20, x9
        cmp     x23, #0
        csel    x9, x9, xzr, ne
        str     x9, [x19, #XS_LIM]
        bl      xs_unpin
        ADR_L   x13, xs_psel                    // xs_early's experts of this layer
        mov     x17, #0                         // whose rows are still on their way:
        ldr     x9, [x19, #XS_EL]               // to the front of xs_eord, and marked
        str     xzr, [x19, #XS_EL]
        cbz     x9, 3f
        cmp     x9, x0
        b.ne    3f
        ldr     x9, [x19, #XS_EN]
        ADR_L   x10, xs_eord
        mov     x11, #1                         // both flags set
        movk    x11, #1, lsl #32
        ldr     x14, [x19, #XS_FLAGS]
        ldr     x15, [x19, #XS_ROW]
        mov     x16, #0
21:     cmp     x16, x9
        b.hs    3f
        ldr     w12, [x10, x16, lsl #2]
        add     x16, x16, #1
        ldr     w0, [x15, x12, lsl #2]
        sub     w0, w0, #1
        add     x0, x14, x0, lsl #XF_SHIFT
        ldar    x0, [x0]
        cmp     x0, x11
        b.eq    21b
        str     w12, [x10, x17, lsl #2]
        add     x17, x17, #1
        mov     w0, #1
        strb    w0, [x13, x12]
        b       21b
3:      ADR_L   x24, xs_late
        mov     x23, #0                         // position
        mov     x15, #0                         // in memory
        mov     x16, #0                         // without a slot
        str     xzr, [x19, #XS_PR]
        cbz     x22, 5f
31:     ldr     w12, [x21, x23, lsl #2]
        ldr     x10, [x19, #XS_ROW]
        ldr     w10, [x10, x12, lsl #2]
        cbz     w10, 4f
        add     w0, w20, w12
        ldr     x10, [x19, #XS_RM]              // pinned
        movz    w11, #0x7f80, lsl #16
        str     w11, [x10, x0, lsl #2]
        ldrb    w10, [x13, x12]
        strb    wzr, [x13, x12]
        cbnz    w10, 41f                        // (marked: behind them)
        str     w12, [x21, x15, lsl #2]         // (never past the one just read)
        add     x15, x15, #1
        b       41f
4:      str     w12, [x24, x16, lsl #2]
        add     x16, x16, #1
41:     add     x23, x23, #1
        cmp     x23, x22
        b.lo    31b
        str     x15, [x19, #XS_PR]
        ldp     x9, x10, [x19, #XS_CNTP]        // experts named, read
        add     x9, x9, x22
        add     x10, x10, x16
        stp     x9, x10, [x19, #XS_CNTP]
        add     x11, x21, x15, lsl #2
        ADR_L   x10, xs_eord
        mov     x9, x17
        cbz     x9, 43f
42:     ldr     w12, [x10], #4
        str     w12, [x11], #4
        subs    x9, x9, #1
        b.ne    42b
43:     cbz     x16, 5f
44:     ldr     w12, [x24], #4
        str     w12, [x11], #4
        subs    x16, x16, #1
        b.ne    44b
5:      ldr     x0, [x19, #XS_PR]
        add     x9, x0, x17
        str     x9, [x19, #XS_PQ]
        ldr     x9, [x19, #XS_AHEAD]
        add     x0, x0, x9
        bl      xs_pass_ahead
        mov     x0, x22
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void xs_pass_ahead(uint64 end x0): slots and reads for the pass's experts
// before position end, as far as slots can be had
xs_pass_ahead:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        ADR_L   x19, xs_st
        ldr     x9, [x19, #XS_PM]
        cmp     x0, x9
        csel    x20, x0, x9, lo
        ldr     x21, [x19, #XS_PQ]
1:      cmp     x21, x20
        b.hs    2f
        ldr     x9, [x19, #XS_PORD]
        ldr     w0, [x9, x21, lsl #2]
        ldr     x9, [x19, #XS_PKEY]
        add     w0, w0, w9
        bl      xs_load
        cbnz    x0, 2f
        add     x21, x21, #1
        b       1b
2:      str     x21, [x19, #XS_PQ]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// void xs_pass_done(uint64 a x0, uint64 b x1): the pass's experts at positions
// a .. b - 1 have run: they may lose their slots, but for those that stay; the
// score of each is its last token's. Leaf, x0-x17.
xs_pass_done:
        ADR_L   x9, xs_st
        ldr     x10, [x9, #XS_PORD]
        ldr     x11, [x9, #XS_PKEY]
        ldp     x12, x13, [x9, #XS_PSTART]
        ldp     x14, x15, [x9, #XS_SC]          // scores, rm
        ldr     x16, [x9, #XS_SEEN]
        ldr     s1, [x9, #XS_PNOW]
1:      cmp     x0, x1
        b.hs    2f
        ldr     w2, [x10, x0, lsl #2]           // e
        add     x3, x12, x2, lsl #2
        ldr     w3, [x3, #4]                    // the end of its pairs
        sub     w3, w3, #1
        ldr     w3, [x13, x3, lsl #2]
        lsr     w3, w3, #4                      // its last token
        add     w3, w3, #1
        ucvtf   s0, w3
        fadd    s0, s0, s1
        add     w2, w2, w11
        str     s0, [x14, x2, lsl #2]
        ldrb    w3, [x16, x2]
        tbnz    w3, #1, 3f                      // (it stays)
        str     wzr, [x15, x2, lsl #2]
3:      add     x0, x0, #1
        b       1b
2:      ret

// uint64 xs_pass_expert(uint64 p x0) -> x0 = the expert at position p of the
// pass, its rows read
xs_pass_expert:
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        ADR_L   x19, xs_st
        mov     x20, x0
        ldr     x9, [x19, #XS_PR]               // the reads go on ahead of it
        cmp     x0, x9
        csel    x0, x0, x9, hi
        ldr     x9, [x19, #XS_AHEAD]
        add     x0, x0, x9
        bl      xs_pass_ahead
        ldr     x9, [x19, #XS_PQ]
        cmp     x20, x9
        b.lo    1f
        XSERR   xs_m_small                      // (a slot is free after each expert)
1:      ldr     x9, [x19, #XS_PORD]
        ldr     w20, [x9, x20, lsl #2]
        mov     x9, x20
        bl      xs_gu
        mov     x9, x20
        bl      xs_dn
        mov     x0, x20
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// void xs_run(void (*fn)(const uint8 *sel x0) x0): all of the pass's experts by
// fn, which runs those whose byte of sel is 1: first the ones that had a slot,
// then the others, XS_AHEAD at a time with the reads of the next on their way
xs_run:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        ADR_L   x19, xs_st
        mov     x20, x0
        ldr     x21, [x19, #XS_PM]
        mov     x22, #0                         // a
        ldr     x23, [x19, #XS_PR]              // b
        cbz     x23, 2f
1:      mov     w4, #1
        bl      .Lxs_sel
        blr     x20
        mov     w4, #0
        bl      .Lxs_sel
        mov     x0, x22
        mov     x1, x23
        bl      xs_pass_done
        mov     x22, x23
2:      cmp     x22, x21
        b.hs    3f
        ldr     x24, [x19, #XS_AHEAD]
        add     x0, x22, x24, lsl #1
        bl      xs_pass_ahead
        ldr     x9, [x19, #XS_PQ]
        add     x23, x22, x24
        cmp     x23, x9
        csel    x23, x23, x9, lo
        cmp     x23, x22
        b.hi    1b
        XSERR   xs_m_small                      // (nothing is pinned here)
3:      ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret
.Lxs_sel:                                       // sel[e] = w4 at positions a .. b - 1
        ADR_L   x0, xs_psel
        ldr     x1, [x19, #XS_PORD]
        mov     x2, x22
1:      ldr     w3, [x1, x2, lsl #2]
        strb    w4, [x0, x3]
        add     x2, x2, #1
        cmp     x2, x23
        b.lo    1b
        ret

// uint64 xs_npu(const uint32 *start x0, uint32 *list x1, uint64 l x2, uint64 n x3)
// -> x0 = 1: the experts of xs_pass_open's pass have run, those with the most
// tokens on the NPU (--xs-npu), or 0: none go there, the caller has xs_run.
// nx_select (npux.s) chooses them by their tokens alone, so the outputs are the
// same whatever was in memory. Every expert has its slot and its reads at once;
// then two rounds of nx_run, each with units of the NPU and groups of the
// threads side by side: first those whose rows are there, then the others, in the
// turn of their reads: an item waits for its rows (xs_gu, xs_dn). When not every
// expert can have a slot the layer stays on the threads (xs_run). A job that
// fails ends the NPU's part (nx_run): its experts, then all, on the threads.
        .equ XN_START,  80
        .equ XN_SZ,     96
xs_npu:
        ADR_L   x9, xs_opt_npu
        ldr     x9, [x9]
        ADR_L   x10, xs_opt_nmin                // (a short pass waits for the
        ldr     x10, [x10]                      // disk, not for the threads)
        cmp     x3, x10
        ccmp    x9, #0, #4, hs
        b.ne    1f
        mov     x0, #0
        ret
1:      stp     x29, x30, [sp, #-XN_SZ]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x0, x1, [sp, #XN_START]
        ADR_L   x19, xs_st
        mov     x20, x2
        mov     x21, x3
        ldr     x22, [x19, #XS_PM]
        mov     x0, x22
        bl      xs_pass_ahead
        ldr     x9, [x19, #XS_PQ]
        cmp     x9, x22
        b.lo    8f
        ldp     x0, x1, [sp, #XN_START]
        mov     x2, x20
        bl      nx_select
        cbz     x0, 9f
        ADR_L   x0, xs_there                    // whose rows are there now? how
        ldp     x10, x11, [x19, #XS_ROW]        // many are the NPU's?
        ldr     x12, [x19, #XS_PORD]
        ADR_L   x16, nx_sel
        ldr     x9, [x19, #XS_NPUN]
        mov     x13, x22
2:      ldr     w14, [x12], #4
        ldrb    w15, [x16, x14]
        add     x9, x9, x15
        ldr     w15, [x10, x14, lsl #2]
        sub     w15, w15, #1
        add     x15, x11, x15, lsl #XF_SHIFT
        ldar    x15, [x15]
        and     x15, x15, x15, lsr #32          // both parts' flags
        strb    w15, [x0, x14]
        subs    x13, x13, #1
        b.ne    2b
        str     x9, [x19, #XS_NPUN]
        .if     XS_FLAGS != XS_ROW + 8
        .error  "xs_npu: the row, the flags"
        .endif
        bl      nx_first
        mov     x23, x0                         // units of the round
        mov     x24, #1                         // 1: those there, 0: the others
        mov     x25, #0                         // 1: the NPU failed
3:      mov     x0, x25                         // the threads' part: its groups
        bl      .Lxs_nsel
        ldp     x0, x1, [sp, #XN_START]
        ADR_L   x2, xs_psel
        mov     x3, #1
        bl      mo_order
        mov     x26, x0
        cbnz    x24, 4f
        mov     x2, x0
        ldr     x0, [x19, #XS_PORD]
        mov     x1, x22
        bl      mo_turn
4:      mov     x0, x26
        cbz     x23, 5f
        mov     x1, x21
        bl      nx_run
        cbz     x0, 6f
        mov     x25, #1                         // it failed: its units' experts
        mov     x0, #2
        bl      .Lxs_nsel
        ADR_L   x0, xs_psel
        bl      moe_own_sel
        b       6f
5:      cbz     x0, 6f
        bl      moe_own_go
6:      cbz     x24, 7f
        mov     x24, #0
        ldr     x0, [x19, #XS_PORD]
        mov     x1, x22
        bl      nx_rest
        cmp     x25, #0
        csel    x23, x0, xzr, eq
        b       3b
7:      ADR_L   x0, xs_psel                     // (xs_pass_open wants zeros)
        ldr     x12, [x19, #XS_PORD]
        mov     x13, x22
71:     ldr     w14, [x12], #4
        strb    wzr, [x0, x14]
        subs    x13, x13, #1
        b.ne    71b
        mov     x0, #0
        mov     x1, x22
        bl      xs_pass_done
        mov     x0, #1
        b       9f
8:      mov     x0, #0
9:      ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #XN_SZ
        ret
// xs_psel: 1 for the experts of the round (x24) that are not the NPU's (x0 = 0),
// for all of them (1), for the NPU's (2)
.Lxs_nsel:
        ADR_L   x9, xs_psel
        ADR_L   x10, xs_there
        ADR_L   x11, nx_sel
        ldr     x12, [x19, #XS_PORD]
        mov     x13, x22
        cmp     x0, #1
        cset    w16, hi                         // nx_sel of those wanted
1:      ldr     w14, [x12], #4
        ldrb    w15, [x11, x14]
        cmp     w15, w16
        cset    w15, eq
        cmp     x0, #1
        csinc   w15, w15, wzr, ne
        ldrb    w17, [x10, x14]
        cmp     w17, w24
        csel    w15, w15, wzr, eq
        strb    w15, [x9, x14]
        subs    x13, x13, #1
        b.ne    1b
        ret

// void xs_early(uint64 start x0): q35_prefill, when a pass of a prompt has its
// rows of buf_mbxb, the experts' input (x19 = g_ctx, x20 the prompt's end, x22
// the model's file, x24 the layer, x25, x26 the pass's first token and how
// many, x27 the layer's descriptor; start: the prompt's first position): the
// experts that these tokens choose and that are not in memory are read from now
// on, while the pass's other steps and the passes behind it run. The choices
// are made for good, in whole groups of four tokens: mr_npu tells
// moe_layer_batch how many tokens have them, as after a pass on the NPU. The
// slots are taken from the layers behind this one, which the prompt needs no
// more; when these have none left, xs_pass_open reads the others as if there
// were no xs_early. Nothing to do on the first layer and for a few tokens. (The
// GPU's router jobs do not come here: --gpu is refused with a store.)
// Keeps x19-x29; without a store all but x9, x10.
xs_early:
        ADR_L   x9, xs_st
        ldr     x10, [x9, #XS_NL]
        cmp     x24, x10
        b.hs    1f
        sub     x10, x20, x0                    // the tokens of all passes: an
        cmp     x10, #MOE_SMALL                 // answer's, in this one
        ccmp    x10, x26, #0, ls
        b.eq    10f
        cmp     x10, #XS_PMIN                   // or a prompt's
        ccmp    x24, #0, #4, hs
        b.ne    2f
1:      ret
10:     stp     x29, x30, [sp, #-32]!           // moe_few's choices and reads
        str     x0, [sp, #16]                   // now, the rest of it later
        bl      q35_shift
        mov     x0, x24
        ldr     x1, [x27, #D_ROUTER]
        add     x1, x1, x22
        mov     x2, x26
        bl      moe_few_ask
        ldr     x0, [sp, #16]
        neg     x0, x0
        bl      q35_shift
        ldp     x29, x30, [sp], #32
        ret
2:      stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        mov     x19, x9
        mov     x28, x0
        ldr     x9, [x19, #XS_EL]
        cmp     x9, x24
        b.eq    3f                              // the layer's first pass
        str     x24, [x19, #XS_EL]
        stp     xzr, xzr, [x19, #XS_ET]
3:      add     x21, x25, x26
        cmp     x21, x20
        sub     x21, x21, x28                   // the tokens that have their rows
        and     x9, x21, #~3
        csel    x21, x21, x9, hs                // (the prompt's last group may be
        ADR_L   x23, mr_npu                     // a short one)
        ldr     x9, [x23]
        cmp     x9, x21
        b.hs    4f
        lsr     x9, x9, #2                      // the groups that are new
        str     x9, [x23, #8]
        ldr     x9, [x27, #D_ROUTER]
        add     x9, x9, x22
        ADR_L   x11, mr_router
        stp     x9, x10, [x11]
        R16     x9, x24, R16_ROUTER, x12
        str     x9, [x11, #16]
        mov     x0, x28                         // (buf_mbxb, buf_msel from start's
        bl      q35_shift                       // rows on)
        ldr     x9, [x23, #8]
        add     x1, x21, #3
        lsr     x1, x1, #2
        sub     x1, x1, x9
        ADR_L   x0, moe_rrest_item
        bl      tp_for
        neg     x0, x28
        bl      q35_shift
        str     x21, [x23]
4:      ldr     x21, [x23]
        ldr     x9, [x19, #XS_NEXP]
        mul     x20, x24, x9                    // the layer's first key
        orr     x9, x20, #(1 << 63)
        str     x9, [x19, #XS_LIM]
        ADR_L   x9, g_ctx
        ldr     x22, [x9, #CTX_BUF_MSEL]        // the choices from start's on
        add     x22, x22, x28, lsl #6
        ldr     x27, [x9, #CTX_N_USED]
        ldr     x25, [x19, #XS_ET]              // t
5:      cmp     x25, x21
        b.hs    9f
        mov     x26, #0                         // j
6:      add     x9, x22, x25, lsl #6
        ldr     w23, [x9, x26, lsl #2]
        add     w0, w20, w23
        ldr     x9, [x19, #XS_WHERE]
        ldr     w9, [x9, x0, lsl #2]
        cbnz    w9, 7f
        bl      xs_load
        cbnz    x0, 8f
        ldr     x9, [x19, #XS_EN]
        ADR_L   x10, xs_eord
        str     w23, [x10, x9, lsl #2]
        add     x9, x9, #1
        str     x9, [x19, #XS_EN]
        ldr     x9, [x19, #(XS_CNTP + 8)]
        add     x9, x9, #1
        str     x9, [x19, #(XS_CNTP + 8)]
7:      add     x26, x26, #1
        cmp     x26, x27
        b.lo    6b
        add     x25, x25, #1
        b       5b
8:      mov     x25, #-1                        // no slot: no more of this layer
9:      str     x25, [x19, #XS_ET]
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

// void xs_report(void): a line of statistics about the prompt and its answer
// (with --serve: of each request), whose counts then start anew
xs_report:
        ADR_L   x9, xs_st
        ldr     x10, [x9, #XS_NL]
        cbnz    x10, 1f
        ret
1:      stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x9
        .irp    f, 1, 2, 3, 4
        mov     x0, #2
        ADR_L   x1, xs_m_r\f
        bl      write_cstr
        mov     x0, #2
        .if     \f == 1
        ldr     x1, [x19, #(XS_CNTP + 8)]
        .elseif \f == 2
        ldr     x1, [x19, #XS_CNTP]
        .elseif \f == 3
        ldr     x1, [x19, #(XS_CNT + 8)]
        .else
        ldr     x1, [x19, #XS_CNT]
        .endif
        bl      write_u64
        .endr
        mov     x0, #2
        ADR_L   x1, xs_m_r5
        bl      write_cstr
        ADR_L   x9, xs_dev
        ldr     x1, [x9, #XD_BYTES]
        ldr     x10, [x9, #(XD_SZ + XD_BYTES)]
        add     x10, x1, x10
        ldr     x1, [x19, #XS_TOLD]             // but for those told of before
        str     x10, [x19, #XS_TOLD]
        sub     x1, x10, x1
        lsr     x1, x1, #20
        mov     x0, #2
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_r6
        bl      write_cstr
        ldr     x9, [x19, #XS_WAITED]
        ucvtf   d0, x9
        mrs     x9, cntfrq_el0
        ucvtf   d1, x9
        fdiv    d0, d0, d1
        mov     x9, #1000
        ucvtf   d1, x9
        fmul    d0, d0, d1
        mov     x0, #2
        bl      write_f64_2dp
        mov     x0, #2
        ADR_L   x1, xs_m_r7
        bl      write_cstr
        ldr     x1, [x19, #XS_NPUN]
        cbz     x1, 2f
        str     xzr, [x19, #XS_NPUN]
        str     x1, [sp, #-16]!
        mov     x0, #2
        ADR_L   x1, xs_m_n1
        bl      write_cstr
        mov     x0, #2
        ldr     x1, [sp], #16
        bl      write_u64
        mov     x0, #2
        ADR_L   x1, xs_m_n2
        bl      write_cstr
2:      stp     xzr, xzr, [x19, #XS_CNT]
        stp     xzr, xzr, [x19, #XS_CNTP]
        str     xzr, [x19, #XS_WAITED]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

        .section .rodata
        .balign 8
xs_magic: .ascii "ASMXST1\0"
xs_m_n1: .asciz "[asm-llm] npu    : "
xs_m_n2: .asciz " of the prompt's experts there, those with the most tokens of their layers\n"
xs_1e6: .double 1000000.0
xs_m_nouse: .asciz "[asm-llm] --xs: this model file has its experts itself\n"
xs_m_none: .asciz "[asm-llm] this model's experts are in store files: give them with --xs (and --xs2)\n"
xs_m_types: .asciz "[asm-llm] --xs: experts of these types or sizes cannot be read from a store\n"
xs_m_missing: .asciz "[asm-llm] --xs: some experts are in none of the store files given\n"
xs_m_small: .asciz "[asm-llm] --xs-mem is too small for the experts of one pass\n"
xs_m_i1: .asciz "[asm-llm] experts: "
xs_m_i2: .asciz " popular ones read again while no request waited\n"
xs_m_keep: .asciz "[asm-llm] --xs-keep: --xs-mem leaves too few slots for the other experts\n"
xs_m_nomem: .asciz "[asm-llm] --xs-mem: no memory for the experts\n"
xs_m_thread: .asciz "[asm-llm] --xs: cannot start the I/O threads\n"
xs_m_open: .asciz "[asm-llm] --xs: cannot open a store file\n"
xs_m_file: .asciz "[asm-llm] --xs: not a whole store file of this model\n"
xs_m_read: .asciz "[asm-llm] --xs: reading an expert failed\n"
xs_m_crc: .asciz "[asm-llm] --xs: an expert's rows differ from their sum in the store (a bad disk or file)\n"
xs_m_f1: .asciz "[asm-llm] experts: "
xs_m_f2: .asciz " of "
xs_m_f3: .asciz " in memory, "
xs_m_f4: .asciz " MiB, read in "
xs_m_f5: .asciz " ms\n"
xs_m_f6: .asciz " ms, "
xs_m_f7: .asciz " of them stay\n"
xs_m_s1: .asciz "[asm-llm] the model's small parts: "
xs_m_s2: .asciz " MiB that stay in memory\n"
xs_m_r1: .asciz "[asm-llm] experts: read "
xs_m_r2: .asciz " of "
xs_m_r3: .asciz " for the prompt, "
xs_m_r4: .asciz " of "
xs_m_r5: .asciz " for the answer; "
xs_m_r6: .asciz " MiB from disk, the threads waited "
xs_m_r7: .asciz " ms for it\n"

        .bss
        .balign 64
xs_st:  .skip XS_STSZ
        .balign 256
xs_dev: .skip XS_DEVS * XD_SZ
xs_path: .skip XS_DEVS * 8                      // --xs, --xs2
xs_opt_mem: .skip 8                                 // --xs-mem, MiB (0: XS_MEM_DEF)
xs_opt_cpus: .skip 8                                // --xs-cpus, a mask (0: those the pool leaves)
xs_opt_thr: .skip 8                             // --xs-threads, a disk (0: XS_THR_DEF)
xs_opt_check: .skip 8                               // --xs-check: 0 first read, 1 never, 2 always
xs_opt_keep: .skip 8                            // --xs-keep: the experts that stay in memory
xs_opt_rate: .skip 8                            // --load-rate, MB/s (0: no limit)
xs_opt_awake: .skip 8                               // --xs-awake, ms (0: never)
xs_opt_idle: .skip 8                             // --xs-idle
xs_opt_npu: .skip 8                             // --xs-npu
        .data
        .balign 8
xs_opt_nmin: .quad 1536                        // --xs-npu-min: tokens of a pass
        .bss
xs_due: .skip 8                                 // xs_pace: ns, when the bytes read were due
xs_ord: .skip XS_NMAX * 4                       // xs_need: by position the index among the
xs_oe:  .skip XS_NMAX * 4                       // named, the expert
xs_late: .skip XS_NMAX * 4
xs_pord: .skip XS_NMAX * 4                       // a prompt's pass: its experts, in turn
xs_eord: .skip XS_NMAX * 4                       // xs_early: the layer's experts read, in turn
xs_psel: .skip XS_NMAX                           // xs_run: 1: those that fn runs now
xs_there: .skip XS_NMAX                         // xs_npu: 1: the expert's rows are there
        .balign 64
xs_gones: .skip XS_PAGES / 8                    // xs_gone: a bit for each page of the file
        .balign 4096
xs_page: .skip 4096                             // xs_awake's
xs_rings: .skip XS_DEVS * (XS_RING << XR_SHIFT)
