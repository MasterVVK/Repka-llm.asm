// ============================================================================
// xsbench.s — reads experts from a disk as the engine will (AArch64, zero
// libc, static ELF; not part of the engine). Reader threads pinned to given
// CPUs take requests from one queue and read them by pread64 from a file or a
// block device opened with O_DIRECT.
//
//   xsbench FILE [KEY=VALUE | RUN]...
//   xsbench gen FILE MIB     makes a file of known content (O_DIRECT writes,
//                            fsync); a FILE that exists is refused (exit 4)
//
// An expert is 1,900,544 bytes: gate/up (1,179,648), then down (720,896). A
// miss is two requests, one for each part. The experts of FILE come in a
// random order (seed=), and every run goes on in it where the last stopped.
//
//   RUN  MODE[@CPUS]: a reader thread on each CPU (CPUS as 0-3, 0,1 or 0-1,3)
//        t    throughput: the queue is never empty
//        l    latency of single misses: one thread, on the first CPU of mcpus=
//             that has no reader, posts the two requests of a miss, waits for
//             both parts, pauses (gap=) and posts the next. The time runs from
//             before the post to the end of the later part's read, as its
//             reader saw it
//        m    memory load: a thread on each CPU of mcpus= reads a buffer
//             (mem=) all the time as decode reads the weights: 32 KiB chunks
//             claimed from a shared counter, LDR Q, PLDL1STRM 1 KiB ahead
//        tm, lm   both at once; in lm the first memory thread posts the misses
//             between its chunks, as a thread of the engine would
//        a v after them (tv, lv, tmv, lmv): every byte read is compared with
//             what FILE has there, for a file made by gen; the speeds of such
//             a run mean nothing
//   KEY  holds for the runs after it
//        ms=     milliseconds a run is measured (4000)
//        warm=   milliseconds it runs before that (200)
//        n=      the run ends after n experts, or after ms= (0: by time only);
//                no warm-up then
//        seed=   of the order (1)
//        slots=  places for experts in memory, used in turn (128)
//        pages=  4k, or 2m / 64k: MAP_HUGETLB pages of that size; when the
//                kernel has none, the runs that need them are skipped (exit 0)
//        mem=    MiB of the memory load's buffer (1024)
//        mcpus=  CPUs of the memory load (4-7)
//        gap=    microseconds from the end of a miss to the next, +-50% (1000)
//        spin=   microseconds a reader polls the empty queue (WFE) before it
//                sleeps on the futex (0)
//        dump=1  prints the times of all misses too
// All the arguments are parsed before the first run. The buffers take at most
// 1.5 GB. Exit: 0 done, 1 a read failed or wrong data, 2 usage, 3 the file or
// memory, 4 (gen) the file exists.
//
// A file made by gen: each u64 is its own offset in the file, with 0x5853 in
// the top 16 bits, so a wrong read shows where its data came from.
// ============================================================================
        .include "constants.s"

        .equ SYS_unlinkat,      35
        .equ SYS_lseek,         62
        .equ SYS_fsync,         82
        .equ FUTEX_WAIT,        0
        .equ SEEK_END,          2
        .equ SEEK_HOLE,         4
        .equ O_DIRECT,          0x10000         // arm64's value
        .equ O_GEN,             0x100C1         // O_DIRECT|O_EXCL|O_CREAT|O_WRONLY
        .equ EEXIST,            17
        .equ MADV_NOHUGEPAGE,   15
        .equ MAP_HUGETLB,       0x40000
        .equ CLONE_CHILD_CLEARTID, 0x00200000
        .equ CPUCLOCK_THREAD,   6               // per thread, scheduler's time

        .equ EXP_B,     1900544         // an expert: gate/up, then down
        .equ GU_B,      1179648
        .equ DN_B,      720896
        .equ MEM_CAP,   1500000000      // bytes of all the buffers, at most
        .equ MAXR,      8               // reader threads
        .equ MAXM,      8               // memory threads
        .equ MAXTH,     (MAXR + MAXM)
        .equ STK,       16384
        .equ MAXS,      65536           // misses of a run
        .equ MAXSLOT,   1024
        .equ MAXE,      (1 << 20)
        .equ CHUNK,     32768
        .equ PFDIST,    1024
        .equ OBUF,      8192
        .equ GENBUF,    (4 << 20)

        .equ R_T,       1               // g_flags
        .equ R_L,       2
        .equ R_M,       4
        .equ R_V,       8

        // the settings, in the order of k_defs
        .equ K_MS,      0
        .equ K_WARM,    8
        .equ K_NEXP,    16
        .equ K_SEED,    24
        .equ K_SLOTS,   32
        .equ K_PAGES,   40              // 0: 4k, else log2 of the huge page
        .equ K_MEM,     48
        .equ K_GAP,     56
        .equ K_SPIN,    64
        .equ K_DUMP,    72
        .equ K_CNT,     10

        // a slot's line
        .equ SL_DONE,   0               // u32 parts read into it in this run
        .equ SL_TS,     8               // u64 [2] when each part was there
        .equ SL_EXP,    24              // u32 the expert's place in the file
        // the thread that posts misses
        .equ P_BUSY,    0
        .equ P_LINE,    8               // the slot of the miss in flight
        .equ P_NEED,    16              // its SL_DONE when both parts are there
        .equ P_T0,      24
        .equ P_NEXT,    32              // when to post the next
        .equ P_R,       40              // misses posted
        .equ P_COUNT,   48              // misses complete
        .equ P_RNG,     56
        // a snapshot of the counters
        .equ SN_T,      0
        .equ SN_COUNT,  8
        .equ SN_BYTES,  16              // u64 [MAXTH]
        .equ SN_CPU,    (16 + 8 * MAXTH) // u64 [MAXTH] ns
        .equ SN_SZ,     (16 + 16 * MAXTH)

        .macro  LDG n, sym              // x\n = a 64-bit global
        adrp    x\n, \sym
        ldr     x\n, [x\n, :lo12:\sym]
        .endm
        .macro  LDW n, sym              // w\n = a 32-bit one
        adrp    x\n, \sym
        ldr     w\n, [x\n, :lo12:\sym]
        .endm
        .macro  STG n, sym, t           // a 64-bit global = x\n (x\t: scratch)
        adrp    x\t, \sym
        str     x\n, [x\t, :lo12:\sym]
        .endm
        .macro  KEY n, off              // x\n = a setting
        adrp    x\n, k_vals
        add     x\n, x\n, :lo12:k_vals
        ldr     x\n, [x\n, #\off]
        .endm
        .macro  NOW rd
        isb
        mrs     \rd, cntvct_el0
        .endm
        .macro  OS sym                  // a string to the output line
        ADR_L   x0, \sym
        bl      o_s
        .endm

        .text
        .global _start

_start: ldr     x19, [sp]               // argc
        add     x20, sp, #8             // argv
        STG     19, g_argc, 0
        STG     20, g_argv, 0
        mrs     x0, cntfrq_el0
        STG     0, g_hz, 1
        mov     x0, #0                  // the CPUs the process may use
        mov     x1, #8
        ADR_L   x2, g_mask0
        SYSCALL SYS_sched_getaffinity
        cmp     x19, #3
        b.lo    usage
        ldr     x0, [x20, #8]
        ADR_L   x1, s_gen
        bl      str_eq
        cbnz    x0, gen
        ldr     x0, [x20, #8]
        bl      open_file
        // all the arguments are parsed once before the first run
        bl      set_defaults
        mov     x0, #1
        STG     0, g_dry, 1
        bl      all_args
        mov     x0, #0
        STG     0, g_dry, 1
        bl      set_defaults
        bl      all_args
        OS      s_done
        bl      o_flush
        mov     x0, #0
        b       sys_exit_group

usage:  mov     x0, #2
        ADR_L   x1, s_usage
        bl      write_cstr
        mov     x0, #2
        b       sys_exit_group
// err_arg: the argument being parsed is wrong
err_arg:
        ADR_L   x0, s_earg
        mov     x1, #0
        mov     x2, #2
// noreturn fail(const char *what x0, errno or 0 x1, exit code x2): also names
// the argument at work
fail:   mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        bl      o_flush
        OS      s_name
        mov     x0, x19
        bl      o_s
        LDG     0, g_arg
        cbz     x0, 1f
        OS      s_at
        LDG     0, g_arg
        bl      o_s
1:      cbz     x20, 2f
        OS      s_errno
        mov     x0, x20
        bl      o_u
2:      OS      s_nl
        mov     x0, #2
        bl      o_flushfd
        mov     x0, x21
        b       sys_exit_group

// the settings and the CPUs of the memory load as they are at the start
set_defaults:
        ADR_L   x0, k_defs
        ADR_L   x1, k_vals
        mov     x2, #K_CNT
1:      ldr     x3, [x0], #8
        str     x3, [x1], #8
        subs    x2, x2, #1
        b.ne    1b
        mov     x0, #4
        STG     0, g_nm, 1
        ldr     w0, =0x07060504
        ADR_L   x1, g_mcpu
        str     w0, [x1]
        mov     x0, #0                  // (the first pass allocates nothing)
        STG     0, g_slots_len, 1
        STG     0, g_mem_len, 1
        ret

all_args:
        stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     x19, #2
1:      LDG     0, g_argc
        cmp     x19, x0
        b.hs    2f
        LDG     1, g_argv
        ldr     x0, [x1, x19, lsl #3]
        bl      do_arg
        add     x19, x19, #1
        b       1b
2:      mov     x0, #0
        STG     0, g_arg, 1
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// do_arg(const char *arg x0): KEY=VALUE sets a value, anything else is a RUN
do_arg:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x0
        STG     0, g_arg, 1
        mov     x20, x0
1:      ldrb    w1, [x20], #1           // x20: after the '='
        cbz     w1, 7f
        cmp     w1, #'='
        b.ne    1b
        mov     x0, x19
        ADR_L   x1, s_kpages
        bl      prefix
        cbnz    x0, 5f
        mov     x0, x19
        ADR_L   x1, s_kmcpus
        bl      prefix
        cbnz    x0, 6f
        ADR_L   x21, keytab             // name with its '=', offset, least, most
2:      ldr     x1, [x21]
        cbz     x1, err_arg
        mov     x0, x19
        bl      prefix
        cbnz    x0, 3f
        add     x21, x21, #32
        b       2b
3:      mov     x0, x20
        bl      pnum
        cbz     x2, err_arg
        ldrb    w3, [x1]
        cbnz    w3, err_arg
        ldp     x1, x2, [x21, #8]
        ldr     x3, [x21, #24]
        cmp     x0, x2
        b.lo    err_arg
        cmp     x0, x3
        b.hi    err_arg
        ADR_L   x2, k_vals
        str     x0, [x2, x1]
        b       9f
5:      // pages=
        mov     x0, x20
        ADR_L   x1, s_p4k
        bl      str_eq
        mov     x21, #0
        cbnz    x0, 51f
        mov     x0, x20
        ADR_L   x1, s_p2m
        bl      str_eq
        mov     x21, #21
        cbnz    x0, 51f
        mov     x0, x20
        ADR_L   x1, s_p64k
        bl      str_eq
        mov     x21, #16
        cbz     x0, err_arg
51:     ADR_L   x0, k_vals
        str     x21, [x0, #K_PAGES]
        b       9f
6:      // mcpus=
        mov     x0, x20
        ADR_L   x1, g_mcpu
        mov     x2, #MAXM
        bl      parse_cpus
        ldrb    w3, [x1]
        cbnz    w3, err_arg
        STG     0, g_nm, 1
        b       9f
7:      mov     x0, x19
        bl      run_one
9:      ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// prefix(const char *s x0, const char *p x1) -> x0 = 1 if s starts with p (leaf)
prefix: ldrb    w2, [x1], #1
        cbz     w2, 1f
        ldrb    w3, [x0], #1
        cmp     w2, w3
        b.eq    prefix
        mov     x0, #0
        ret
1:      mov     x0, #1
        ret

// pnum(const char *s x0) -> x0 value, x1 the first byte after the digits,
// x2 digits read (leaf; clobbers x3, x4)
pnum:   mov     x1, x0
        mov     x0, #0
        mov     x2, #0
        mov     x4, #10
1:      ldrb    w3, [x1]
        sub     w3, w3, #'0'
        cmp     w3, #9
        b.hi    2f
        madd    x0, x0, x4, x3
        add     x1, x1, #1
        add     x2, x2, #1
        b       1b
2:      ret

// parse_cpus(const char *s x0, uint8 *out x1, most x2) -> x0 their number,
// x1 the end, x2 their mask: N or N-M, separated by ','
parse_cpus:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        mov     x22, #0                 // number
        mov     x23, #0                 // mask
1:      mov     x0, x19
        bl      pnum
        cbz     x2, err_arg
        mov     x19, x1
        mov     x24, x0                 // from
        ldrb    w5, [x19]
        cmp     w5, #'-'
        b.ne    2f
        add     x0, x19, #1
        bl      pnum
        cbz     x2, err_arg
        mov     x19, x1
2:      cmp     x0, #63                 // to
        b.hi    err_arg
        cmp     x24, x0
        b.hi    err_arg
3:      cmp     x22, x21
        b.hs    err_arg
        strb    w24, [x20, x22]
        add     x22, x22, #1
        mov     x5, #1
        lsl     x5, x5, x24
        orr     x23, x23, x5
        add     x24, x24, #1
        cmp     x24, x0
        b.ls    3b
        ldrb    w5, [x19]
        cmp     w5, #','
        b.ne    4f
        add     x19, x19, #1
        b       1b
4:      mov     x0, x22
        mov     x1, x19
        mov     x2, x23
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// parse_run(const char *run x0): g_flags; the readers' CPUs in g_tcpu, their
// number g_nr and mask g_rmask
parse_run:
        stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        mov     w19, #0
        mov     x2, x0
1:      ldrb    w1, [x2], #1
        mov     w3, #R_T
        cmp     w1, #'t'
        b.eq    2f
        mov     w3, #R_L
        cmp     w1, #'l'
        b.eq    2f
        mov     w3, #R_M
        cmp     w1, #'m'
        b.eq    2f
        mov     w3, #R_V
        cmp     w1, #'v'
        b.ne    3f
2:      tst     w19, w3                 // a letter twice
        b.ne    err_arg
        orr     w19, w19, w3
        b       1b
3:      STG     19, g_flags, 0
        mov     x0, #0
        STG     0, g_nr, 3
        STG     0, g_rmask, 3
        tst     w19, #(R_T | R_L)
        b.ne    4f
        cmp     w19, #R_M               // no readers: m alone, without CPUs
        b.ne    err_arg
        cbnz    w1, err_arg
        b       9f
4:      and     w3, w19, #(R_T | R_L)
        cmp     w3, #(R_T | R_L)
        b.eq    err_arg
        cmp     w1, #'@'
        b.ne    err_arg
        mov     x0, x2
        ADR_L   x1, g_tcpu
        mov     x2, #MAXR
        bl      parse_cpus
        ldrb    w3, [x1]
        cbnz    w3, err_arg
        STG     0, g_nr, 3
        STG     2, g_rmask, 3
        tbz     w19, #3, 9f
        LDG     0, g_known              // v: only what gen made
        cbnz    x0, 9f
        ADR_L   x0, s_eknown
        mov     x1, #0
        mov     x2, #2
        b       fail
9:      ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
        .ltorg

// open_file(const char *path x0): g_fd, g_size, g_nexp experts, g_known (made
// by gen); a hole in it ends the program: the disk is not read for a hole
open_file:
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x0
        STG     0, g_arg, 1
        mov     x1, x0
        mov     x0, #AT_FDCWD
        mov     x2, #O_DIRECT
        mov     x3, #0
        SYSCALL SYS_openat
        tbz     x0, #63, 1f
        neg     x1, x0
        ADR_L   x0, s_eopen
        mov     x2, #3
        b       fail
1:      STG     0, g_fd, 1
        mov     x1, #0
        mov     x2, #SEEK_END
        SYSCALL SYS_lseek
        tbnz    x0, #63, 8f
        STG     0, g_size, 1
        ldr     x1, =EXP_B
        udiv    x20, x0, x1
        cbz     x20, 8f
        mov     x1, #MAXE
        cmp     x20, x1
        csel    x20, x20, x1, lo
        STG     20, g_nexp, 1
        LDG     0, g_fd                 // the first block
        ADR_L   x1, g_head
        mov     x2, #4096
        mov     x3, #0
        SYSCALL SYS_pread64
        cmp     x0, #4096
        b.ne    8f
        ADR_L   x1, g_head
        ldp     x0, x1, [x1]
        mov     x2, #(0x5853 << 48)
        cmp     x0, x2
        b.ne    2f
        add     x2, x2, #8
        cmp     x1, x2
        b.ne    2f
        mov     x0, #1
        STG     0, g_known, 1
2:      LDG     0, g_fd                 // the first hole
        mov     x1, #0
        mov     x2, #SEEK_HOLE
        SYSCALL SYS_lseek
        tbnz    x0, #63, 3f             // (a file system without them)
        ldr     x1, =EXP_B
        mul     x1, x1, x20
        cmp     x0, x1
        b.hs    3f
        ADR_L   x0, s_ehole
        mov     x1, #0
        mov     x2, #3
        b       fail
3:      // the order: a place for every expert, and the parts checked
        lsl     x0, x20, #2
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    err_mem
        STG     0, g_perm, 1
        mov     x0, x20
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    err_mem
        STG     0, g_seen, 1
        OS      s_name
        mov     x0, x19
        bl      o_s
        OS      s_colon
        LDG     0, g_size
        bl      o_u
        OS      s_bytes
        mov     x0, x20
        bl      o_u
        OS      s_experts
        LDG     0, g_known
        cbz     x0, 4f
        OS      s_known
4:      OS      s_hz
        LDG     0, g_hz
        bl      o_u
        OS      s_nl
        bl      o_flush
        mov     x0, #0
        STG     0, g_arg, 1
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
8:      ADR_L   x0, s_esize
        mov     x1, #0
        mov     x2, #3
        b       fail
err_mem:
        neg     x1, x0
        ADR_L   x0, s_emem
        mov     x2, #3
        b       fail

// need_order: g_perm = the experts in the order of seed= (Fisher-Yates over
// splitmix64), from its start if it is a new one
need_order:
        LDG     0, g_dry
        cbnz    x0, 9f
        KEY     5, K_SEED
        LDG     0, g_ordered
        LDG     1, g_order_seed
        cmp     x1, x5
        ccmp    x0, #1, #0, eq
        b.eq    9f
        STG     5, g_order_seed, 0
        mov     x0, #1
        STG     0, g_ordered, 1
        mov     x0, #0
        STG     0, g_cursor, 1
        LDG     6, g_perm
        LDG     7, g_nexp
        mov     x0, #0
1:      str     w0, [x6, x0, lsl #2]
        add     x0, x0, #1
        cmp     x0, x7
        b.lo    1b
        mov     x9, x30
        ADR_L   x8, g_order_rng
        str     x5, [x8]
2:      subs    x7, x7, #1              // x7: the last place not chosen yet
        b.ls    3f
        mov     x0, x8
        bl      splitmix
        add     x1, x7, #1
        umulh   x0, x0, x1              // 0 .. x7
        ldr     w1, [x6, x0, lsl #2]
        ldr     w2, [x6, x7, lsl #2]
        str     w2, [x6, x0, lsl #2]
        str     w1, [x6, x7, lsl #2]
        b       2b
3:      mov     x30, x9
9:      ret

// splitmix(uint64 *state x0) -> x0 (leaf; clobbers x1-x3)
splitmix:
        ldr     x1, [x0]
        ldr     x2, =0x9E3779B97F4A7C15
        add     x1, x1, x2
        str     x1, [x0]
        eor     x1, x1, x1, lsr #30
        ldr     x2, =0xBF58476D1CE4E5B9
        mul     x1, x1, x2
        eor     x1, x1, x1, lsr #27
        ldr     x2, =0x94D049BB133111EB
        mul     x1, x1, x2
        eor     x0, x1, x1, lsr #31
        ret
        .ltorg

// need_slots -> x0 = 1: slots= places on pages of pages=; 0: the kernel has no
// such pages (said)
need_slots:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        KEY     0, K_SLOTS
        ldr     x1, =EXP_B
        mul     x19, x0, x1
        KEY     20, K_PAGES
        mov     x1, #12
        cmp     x20, #0
        csel    x1, x20, x1, ne
        mov     x2, #1
        lsl     x2, x2, x1
        sub     x2, x2, #1
        add     x19, x19, x2
        bic     x19, x19, x2            // whole pages
        LDG     0, g_slots_len
        LDG     1, g_slots_kind
        cmp     x0, x19
        ccmp    x1, x20, #0, eq
        b.eq    8f                      // there already
        LDG     1, g_mem_len
        add     x1, x1, x19
        ldr     x2, =MEM_CAP
        cmp     x1, x2
        b.hi    err_cap
        LDG     2, g_dry
        cbnz    x2, 7f
        cbz     x0, 1f
        mov     x1, x0
        LDG     0, g_slots
        bl      sys_munmap
        mov     x0, #0
        STG     0, g_slots_len, 1
1:      mov     x0, #0
        mov     x1, x19
        mov     x2, #PROT_RW
        mov     x3, #MAP_PRIV_ANON
        cbz     x20, 2f
        mov     x4, #MAP_HUGETLB
        orr     x3, x3, x4
        orr     x3, x3, x20, lsl #26
        .ifdef TEST_FAKE_HUGE           // tests: as if the kernel had them
        mov     x3, #MAP_PRIV_ANON
        .endif
2:      mov     x4, #-1
        mov     x5, #0
        SYSCALL SYS_mmap
        cmn     x0, #4096
        b.ls    4f
        cbz     x20, err_mem
        mov     x21, x0
        OS      s_run
        LDG     0, g_arg
        bl      o_s
        OS      s_nohuge
        cmp     x20, #21
        ADR_L   x0, s_p2m
        ADR_L   x1, s_p64k
        csel    x0, x0, x1, eq
        bl      o_s
        OS      s_errno
        neg     x0, x21
        bl      o_u
        OS      s_nohuge2
        bl      o_flush
        mov     x0, #0
        b       9f
4:      STG     0, g_slots, 1
        mov     x21, x0
        cbnz    x20, 5f
        mov     x1, x19
        mov     x2, #MADV_NOHUGEPAGE
        bl      sys_madvise
5:      mov     x0, x21                 // every page there before the reads
        mov     x1, x19
        bl      touch
7:      STG     19, g_slots_len, 0
        STG     20, g_slots_kind, 0
8:      mov     x0, #1
9:      ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
err_cap:
        ADR_L   x0, s_ecap
        mov     x1, #0
        mov     x2, #2
        b       fail

// touch(p x0, bytes x1): a store to every 4 KiB (leaf)
touch:  add     x1, x0, x1
        ldr     x2, =0x5555555555555555
1:      str     x2, [x0]
        add     x0, x0, #4096
        cmp     x0, x1
        b.lo    1b
        ret

// need_mem: mem= MiB for the memory load, on 4 KiB pages
need_mem:
        stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        KEY     19, K_MEM
        lsl     x19, x19, #20
        LDG     0, g_mem_len
        cmp     x0, x19
        b.eq    9f
        LDG     1, g_slots_len
        add     x1, x1, x19
        ldr     x2, =MEM_CAP
        cmp     x1, x2
        b.hi    err_cap
        LDG     2, g_dry
        cbnz    x2, 7f
        cbz     x0, 1f
        mov     x1, x0
        LDG     0, g_mem
        bl      sys_munmap
        mov     x0, #0
        STG     0, g_mem_len, 1
1:      mov     x0, x19
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    err_mem
        STG     0, g_mem, 1
        mov     x1, x19
        mov     x2, #MADV_NOHUGEPAGE
        bl      sys_madvise
        LDG     0, g_mem
        mov     x1, x19
        bl      touch
7:      STG     19, g_mem_len, 0
9:      ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
        .ltorg

// run_one(const char *run x0)
run_one:
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        bl      parse_run
        LDG     19, g_flags             // x19: the flags
        tst     w19, #(R_T | R_L)
        b.eq    1f
        bl      need_slots
        cbz     x0, 99f                 // skipped
        bl      need_order
1:      tbz     w19, #2, 2f
        bl      need_mem
2:      LDG     0, g_dry
        cbnz    x0, 99f
        // the threads: the readers, then those of the memory load, or for l
        // alone one that posts the misses
        LDG     20, g_nr                // x20: readers
        mov     x21, #0                 // x21: the others
        ADR_L   x22, g_tcpu
        add     x23, x22, x20
        tbz     w19, #2, 4f
        LDG     21, g_nm
        ADR_L   x1, g_mcpu
        mov     x0, #0
3:      ldrb    w2, [x1, x0]
        strb    w2, [x23, x0]
        add     x0, x0, #1
        cmp     x0, x21
        b.lo    3b
        b       5f
4:      tbz     w19, #1, 5f
        bl      post_cpu
        strb    w0, [x23]
        mov     x21, #1
5:      add     x21, x21, x20           // x21: all of them
        STG     21, g_nt, 0
        // this thread: on the lowest allowed CPU that none of them has, else
        // wherever the process may run
        mov     x0, #0
        mov     x1, #0
6:      ldrb    w2, [x22, x0]
        mov     x3, #1
        lsl     x3, x3, x2
        orr     x1, x1, x3
        add     x0, x0, #1
        cmp     x0, x21
        b.lo    6b
        LDG     0, g_mask0
        bics    x1, x0, x1
        b.eq    7f
        neg     x2, x1
        and     x0, x1, x2
7:      str     x0, [sp, #-16]!
        mov     x0, #0
        mov     x1, #8
        mov     x2, sp
        SYSCALL SYS_sched_setaffinity
        add     sp, sp, #16
        // the state of the run
        ADR_L   x0, run_zero
        ADR_L   x1, run_zero_end
8:      stp     xzr, xzr, [x0], #16
        cmp     x0, x1
        b.lo    8b
        KEY     0, K_SEED
        ADR_L   x1, p_state
        mvn     x0, x0
        str     x0, [x1, #P_RNG]
        KEY     1, K_NEXP
        tbz     w19, #0, 10f
        lsl     x0, x1, #1              // t: all the requests are there
        mov     x2, #(1 << 62)
        cmp     x1, #0
        csel    x0, x0, x2, ne
        STG     0, q_tail, 2
10:     LDG     2, g_hz                 // pauses in ticks
        ldr     x3, =1000000
        KEY     0, K_GAP
        mul     x0, x0, x2
        udiv    x0, x0, x3
        STG     0, g_gap_t, 1
        KEY     0, K_SPIN
        mul     x0, x0, x2
        udiv    x0, x0, x3
        STG     0, g_spin_t, 1
        LDG     0, g_seen
        LDG     1, g_nexp
11:     strb    wzr, [x0], #1
        subs    x1, x1, #1
        b.ne    11b
        // start them; each pins itself
        mov     x22, #0
12:     mov     x0, x22
        ADR_L   x1, reader
        ADR_L   x2, memthr
        cmp     x22, x20
        csel    x1, x1, x2, lo
        bl      spawn
        add     x22, x22, #1
        cmp     x22, x21
        b.lo    12b
        ADR_L   x0, ctl_ready
13:     ldaxr   w1, [x0]
        cmp     w1, w21
        b.hs    14f
        wfe
        b       13b
14:     LDW     0, g_pinerr
        cbnz    w0, err_pin
        // go: warm-up, the first snapshot, ms= with the clocks looked at every
        // 100 ms, the second snapshot while all still run
        mov     x0, #0
        bl      snap
        ADR_L   x0, ctl_go
        mov     w1, #1
        stlr    w1, [x0]
        sev
        LDG     28, g_hz
        KEY     0, K_NEXP
        cmp     x20, #0
        ccmp    x0, #0, #4, ne
        b.ne    15f                     // a run of n= experts: from the start
        KEY     0, K_WARM
        mul     x0, x0, x28
        mov     x1, #1000
        udiv    x0, x0, x1
        NOW     x1
        add     x0, x0, x1
        bl      wait_until
        mov     x0, #0
        bl      snap
15:     ADR_L   x0, snaps
        ldr     x22, [x0, #SN_T]        // x22: the start
        KEY     0, K_MS
        mul     x0, x0, x28
        mov     x1, #1000
        udiv    x0, x0, x1
        add     x23, x22, x0            // x23: the end
        mov     x1, #10
        udiv    x24, x28, x1            // x24: 100 ms
        mov     x25, x22
16:     add     x25, x25, x24
        cmp     x25, x23
        csel    x0, x25, x23, lo
        bl      wait_until
        cbnz    x0, 17f                 // over before its time
        bl      sample_clocks
        cmp     x25, x23
        b.lo    16b
17:     mov     x0, #1
        bl      snap
        // stop: the reads in flight end first
        ADR_L   x0, ctl_stop
        mov     w1, #1
        stlr    w1, [x0]
        dmb     ish
        sev
        ADR_L   x0, q_post
        ldaddal w1, w2, [x0]
        mov     x1, #FUTEX_WAKE_PRIVATE
        mov     w2, #0x7FFFFFFF
        SYSCALL SYS_futex
        mov     x22, #0
18:     ADR_L   x23, th_alive           // the kernel clears it as a thread ends
        add     x23, x23, x22, lsl #2
19:     ldar    w2, [x23]
        cbz     w2, 20f
        mov     x0, x23
        mov     x1, #FUTEX_WAIT
        mov     x3, #0
        SYSCALL SYS_futex
        b       19b
20:     add     x22, x22, #1
        cmp     x22, x21
        b.lo    18b
        // the next run goes on after the misses of this one
        LDG     0, q_head
        add     x0, x0, #1
        lsr     x0, x0, #1
        LDG     1, g_cursor
        add     x0, x0, x1
        LDG     1, g_nexp
        udiv    x2, x0, x1
        msub    x0, x2, x1, x0
        STG     0, g_cursor, 1
        LDW     0, g_err_set
        cbnz    w0, err_read
        bl      report
99:     ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret
err_pin:
        ADR_L   x0, s_epin
        mov     x1, #0
        mov     x2, #3
        b       fail
err_read:
        bl      o_flush
        OS      s_eread
        LDG     0, g_err_off
        bl      o_u
        LDG     1, g_err_no
        ADR_L   x0, s_eread2
        mov     x2, #1
        b       fail
        .ltorg

// post_cpu -> x0: where the misses of l are posted: the first CPU of mcpus=
// that has no reader, else the lowest such CPU, else the first of mcpus= (leaf)
post_cpu:
        LDG     1, g_rmask
        LDG     2, g_nm
        ADR_L   x3, g_mcpu
        mov     x4, #0
1:      ldrb    w0, [x3, x4]
        lsr     x5, x1, x0
        tbz     x5, #0, 9f
        add     x4, x4, #1
        cmp     x4, x2
        b.lo    1b
        LDG     5, g_mask0
        bics    x5, x5, x1
        ldrb    w0, [x3]
        b.eq    9f
        rbit    x5, x5
        clz     x0, x5
9:      ret

// spawn(index x0, entry x1): a thread on its own stack
spawn:  mov     x9, x0
        mov     x10, x1
        ADR_L   x4, th_alive            // cleared, with a futex wake, at its end
        add     x4, x4, x9, lsl #2
        mov     w2, #1
        str     w2, [x4]
        ADR_L   x1, stacks
        add     x2, x9, #1
        mov     x3, #STK
        madd    x1, x2, x3, x1
        ldr     x0, =(CLONE_THREAD_FLAGS | CLONE_CHILD_CLEARTID)
        mov     x2, #0
        mov     x3, #0
        SYSCALL SYS_clone
        cbz     x0, 1f
        tbnz    x0, #63, 2f
        ADR_L   x1, th_tid
        str     w0, [x1, x9, lsl #2]
        ret
1:      mov     x19, x9                 // the thread: x19 = its index
        mov     x29, #0
        mov     x30, #0
        br      x10
2:      neg     x1, x0
        ADR_L   x0, s_eclone
        mov     x2, #3
        b       fail

// wait_until(ticks x0) -> x0 = 1 if the run ended by itself before that
wait_until:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        mov     x19, x0
        ADR_L   x20, g_fin
1:      ldar    w0, [x20]
        cbnz    w0, 8f
        NOW     x1
        subs    x1, x19, x1
        mov     x0, #0
        b.ls    9f
        LDG     2, g_hz
        udiv    x3, x1, x2              // seconds
        msub    x1, x3, x2, x1
        ldr     x4, =1000000000
        mul     x1, x1, x4
        udiv    x1, x1, x2              // ns
        stp     x3, x1, [sp, #32]
        mov     x0, x20
        mov     x1, #FUTEX_WAIT_PRIVATE
        mov     x2, #0
        add     x3, sp, #32
        SYSCALL SYS_futex
        b       1b
8:      mov     x0, #1
9:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// finish: the run is over before its time (leaf, clobbers x0-x3, x8)
finish: ADR_L   x0, g_fin
        mov     w1, #1
        stlr    w1, [x0]
        mov     x1, #FUTEX_WAKE_PRIVATE
        mov     x2, #1
        SYSCALL SYS_futex
        ret

// snap(k x0): the time, the misses complete, the bytes of all threads and the
// CPU time of the readers
snap:   stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        mov     x1, #SN_SZ
        ADR_L   x19, snaps
        madd    x19, x0, x1, x19
        NOW     x0
        str     x0, [x19, #SN_T]
        ADR_L   x1, p_state
        add     x1, x1, #P_COUNT
        ldar    x1, [x1]
        str     x1, [x19, #SN_COUNT]
        LDG     2, g_nt
        ADR_L   x3, th_ctr
        add     x4, x19, #SN_BYTES
1:      ldr     x1, [x3], #64
        str     x1, [x4], #8
        subs    x2, x2, #1
        b.ne    1b
        mov     x20, #0
2:      LDG     0, g_nr
        cmp     x20, x0
        b.hs    3f
        ADR_L   x1, th_tid
        ldrsw   x0, [x1, x20, lsl #2]
        mvn     x0, x0
        lsl     x0, x0, #3
        orr     x0, x0, #CPUCLOCK_THREAD
        add     x1, sp, #32
        stp     xzr, xzr, [x1]
        SYSCALL SYS_clock_gettime
        ldp     x1, x2, [sp, #32]
        ldr     x3, =1000000000
        madd    x1, x1, x3, x2
        add     x4, x19, #SN_CPU
        str     x1, [x4, x20, lsl #3]
        add     x20, x20, #1
        b       2b
3:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
        .ltorg

// sample_clocks: adds the clocks of the first reader's CPU and of the first
// CPU of the memory load to their sums
sample_clocks:
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        LDG     0, g_nr
        cbz     x0, 1f
        ADR_L   x0, g_tcpu
        ldrb    w0, [x0]
        bl      cpu_path
        bl      read_num
        tbnz    x0, #63, 1f
        ADR_L   x1, f_sum
        ldp     x2, x3, [x1]
        add     x2, x2, x0
        add     x3, x3, #1
        stp     x2, x3, [x1]
1:      LDG     0, g_flags
        tbz     w0, #2, 2f
        ADR_L   x0, g_mcpu
        ldrb    w0, [x0]
        bl      cpu_path
        bl      read_num
        tbnz    x0, #63, 2f
        ADR_L   x1, f_sum
        ldp     x2, x3, [x1, #16]
        add     x2, x2, x0
        add     x3, x3, #1
        stp     x2, x3, [x1, #16]
2:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// cpu_path(cpu x0) -> x0 = "/sys/devices/system/cpu/cpuN/cpufreq/scaling_cur_freq"
cpu_path:
        ADR_L   x1, p_cpu
        ADR_L   x2, p_cpubuf
        mov     x3, x2
1:      ldrb    w4, [x1], #1            // up to the '@' that stands for N
        strb    w4, [x3], #1
        cmp     w4, #'@'
        b.ne    1b
        sub     x3, x3, #1
        cmp     x0, #10
        b.lo    2f
        mov     x5, #10
        udiv    x6, x0, x5
        msub    x0, x6, x5, x0
        add     w6, w6, #'0'
        strb    w6, [x3], #1
2:      add     w0, w0, #'0'
        strb    w0, [x3], #1
3:      ldrb    w4, [x1], #1
        strb    w4, [x3], #1
        cbnz    w4, 3b
        mov     x0, x2
        ret

// int64 read_num(const char *path x0) -> the number at its start, or -1
read_num:
        stp     x29, x30, [sp, #-64]!
        str     x19, [sp, #16]
        bl      sys_open_ro
        tbnz    x0, #63, 8f
        mov     x19, x0
        add     x1, sp, #24
        mov     x2, #39
        bl      sys_read_all
        mov     x2, x0
        mov     x0, x19
        mov     x19, x2
        bl      sys_close
        cmp     x19, #0
        b.le    8f
        add     x1, sp, #24
        strb    wzr, [x1, x19]
        add     x0, sp, #24
        bl      pnum
        cbnz    x2, 9f
8:      mov     x0, #-1
9:      ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// ----------------------------------------------------------------------------
// The threads. thr_start: pinned to g_tcpu[x19], ready, then the start signal
thr_start:
        ADR_L   x0, g_tcpu
        ldrb    w1, [x0, x19]
        mov     x2, #1
        lsl     x2, x2, x1
        str     x2, [sp, #-16]!
        mov     x0, #0
        mov     x1, #8
        mov     x2, sp
        SYSCALL SYS_sched_setaffinity
        add     sp, sp, #16
        tbz     x0, #63, 1f
        mov     w0, #1
        ADR_L   x1, g_pinerr
        str     w0, [x1]
1:      ADR_L   x1, ctl_ready
        mov     w2, #1
        ldaddal w2, w3, [x1]
        sev
        ADR_L   x1, ctl_go
2:      ldaxr   w0, [x1]
        cbnz    w0, 3f
        wfe
        b       2b
3:      clrex
        ret
thr_exit:
        mov     x0, #0
        SYSCALL SYS_exit

// A reader: x19 = its index
reader: bl      thr_start
        LDG     20, g_flags
        ADR_L   x21, th_ctr
        add     x21, x21, x19, lsl #6   // x21: its bytes and the last time
        mov     x22, #0                 // x22: bytes
rd_next:
        ADR_L   x0, ctl_stop
        ldar    w0, [x0]
        cbnz    w0, thr_exit
        ADR_L   x1, q_head
        ADR_L   x2, q_tail
1:      ldar    x3, [x2]
        ldr     x23, [x1]
        cmp     x23, x3
        b.hs    rd_wait
        add     x4, x23, #1
        mov     x5, x23
        casal   x5, x4, [x1]
        cmp     x5, x23
        b.ne    1b
        // request x23 is part x23 & 1 of the miss x23 >> 1 of this run; the
        // miss's place is free when both parts of the one before it are read
        lsr     x24, x23, #1            // x24: the miss
        and     x25, x23, #1            // x25: the part
        KEY     0, K_SLOTS
        udiv    x1, x24, x0
        msub    x26, x1, x0, x24        // x26: its slot
        lsl     w1, w1, #1
        ADR_L   x27, slot_line
        add     x27, x27, x26, lsl #6   // x27: the slot's line
2:      ldar    w2, [x27]
        cmp     w2, w1
        b.hs    3f
        LDW     0, ctl_stop
        cbnz    w0, thr_exit
        yield
        b       2b
3:      LDG     0, g_cursor             // the expert
        add     x0, x0, x24
        LDG     1, g_nexp
        udiv    x2, x0, x1
        msub    x0, x2, x1, x0
        LDG     1, g_perm
        ldr     w28, [x1, x0, lsl #2]   // x28: its place in the file
        str     w28, [x27, #SL_EXP]
        ldr     x0, =EXP_B
        ldr     x1, =GU_B
        mul     x1, x1, x25
        madd    x11, x28, x0, x1        // x11: offset in the file
        madd    x10, x26, x0, x1
        LDG     1, g_slots
        add     x10, x10, x1            // x10: address
        ldr     x12, =GU_B
        ldr     x0, =DN_B
        cmp     x25, #0
        csel    x12, x12, x0, eq        // x12: bytes
        mov     x14, x12
        tbz     w20, #3, 4f
        mov     x0, x10                 // v: nothing of an older read stays
        mov     x1, x12
        bl      poison
4:      LDG     0, g_fd
        mov     x1, x10
        mov     x2, x12
        mov     x3, x11
        SYSCALL SYS_pread64
        cmp     x0, #0
        b.le    rd_err
        add     x10, x10, x0
        add     x11, x11, x0
        subs    x12, x12, x0
        b.ne    4b
        NOW     x13                     // the part is there
        add     x22, x22, x14
        tbz     w20, #0, 5f
        tbz     w20, #3, 5f
        str     x13, [sp, #-16]!        // tv: its reader checks it
        sub     x0, x10, x14
        mov     x1, x14
        mov     x2, x28
        mov     x3, x25
        bl      check_part
        ldr     x13, [sp], #16
5:      add     x0, x27, #SL_TS
        str     x13, [x0, x25, lsl #3]
        stp     x22, x13, [x21]
        mov     w0, #1
        ldaddal w0, w1, [x27]
        sev
        tbz     w20, #0, rd_next        // (l: the one that posts ends the run)
        KEY     1, K_NEXP
        cbz     x1, rd_next
        ADR_L   x2, g_served
        mov     x0, #1
        ldaddal x0, x3, [x2]
        add     x3, x3, #1
        cmp     x3, x1, lsl #1
        b.ne    rd_next
        bl      finish
        b       rd_next
rd_err: cmn     x0, #4                  // -EINTR
        b.eq    4b
        ADR_L   x1, g_err_set
        mov     w2, #0
        mov     w3, #1
        casal   w2, w3, [x1]
        cbnz    w2, 6f
        neg     x0, x0                  // errno, 0 at the end of the file
        STG     0, g_err_no, 1
        STG     11, g_err_off, 1
6:      bl      finish
        b       thr_exit

rd_wait:                                // nothing in the queue
        ADR_L   x9, q_post
        ldar    w10, [x9]
        ldar    x3, [x2]                // again, after the count of the posts
        ldr     x4, [x1]
        cmp     x4, x3
        b.lo    rd_next
        LDW     0, ctl_stop
        cbnz    w0, thr_exit
        LDG     11, g_spin_t
        cbz     x11, 3f
        mrs     x12, cntvct_el0
        add     x12, x12, x11
1:      ldaxr   w0, [x9]
        cmp     w0, w10
        b.ne    4f
        mrs     x13, cntvct_el0
        cmp     x13, x12
        b.hs    2f
        wfe
        b       1b
2:      clrex
3:      ADR_L   x14, q_sleep            // (as in threads.s: a write, a barrier,
        mov     w0, #1                  // then the other side's word)
        ldaddal w0, w15, [x14]
        dmb     ish
        mov     x0, x9
        mov     x1, #FUTEX_WAIT_PRIVATE
        mov     w2, w10
        mov     x3, #0
        SYSCALL SYS_futex
        mov     w0, #-1
        ldaddal w0, w15, [x14]
        b       rd_next
4:      clrex
        b       rd_next
        .ltorg

// A thread of the memory load, or the one that posts the misses of l: x19 =
// its index among all the threads
memthr: bl      thr_start
        LDG     20, g_flags
        ADR_L   x21, th_ctr
        add     x21, x21, x19, lsl #6
        mov     x22, #0                 // x22: bytes
        LDG     0, g_nr
        sub     x23, x19, x0            // x23: 0 for the first of them
        LDG     24, g_mem
        LDG     25, g_mem_len
        ADR_L   x26, m_claim
        ADR_L   x27, ctl_stop
        movi    v16.16b, #0
        movi    v17.16b, #0
        movi    v18.16b, #0
        movi    v19.16b, #0
1:      ldr     w0, [x27]
        cbnz    w0, 8f
        tbz     w20, #2, 3f
        mov     x0, #CHUNK
        ldadd   x0, x1, [x26]
        udiv    x2, x1, x25
        msub    x1, x2, x25, x1
        add     x0, x24, x1
        mov     x1, #CHUNK
        mov     x2, #PFDIST
        bl      rd_chunk
        add     x22, x22, #CHUNK
        str     x22, [x21]
        b       4f
3:      wfe                             // back at a part's end or the event
4:      cbnz    x23, 1b                 // stream's tick, every 100 us
        tbz     w20, #1, 1b
        bl      poster_step
        b       1b
8:      eor     v16.16b, v16.16b, v17.16b       // the loads' results are live
        eor     v18.16b, v18.16b, v19.16b
        eor     v16.16b, v16.16b, v18.16b
        ADR_L   x0, g_vsink
        str     q16, [x0, x19, lsl #4]
        b       thr_exit

// poster_step: if the miss in flight is complete, its times; if it is time for
// the next, its two requests into the queue
poster_step:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        ADR_L   x19, p_state
        ldr     x0, [x19, #P_BUSY]
        cbz     x0, 5f
        ldr     x20, [x19, #P_LINE]
        ldr     x1, [x19, #P_NEED]
        ldar    w0, [x20]
        cmp     w0, w1
        b.lo    9f
        ldr     x2, [x19, #P_T0]
        ldp     x3, x4, [x20, #SL_TS]
        cmp     x3, x4
        csel    x5, x3, x4, hi
        sub     x5, x5, x2              // both parts
        sub     x3, x3, x2              // gate/up
        ldr     x21, [x19, #P_COUNT]
        ADR_L   x6, lat_both
        str     w5, [x6, x21, lsl #2]
        ADR_L   x6, lat_gu
        str     w3, [x6, x21, lsl #2]
        LDG     0, g_flags
        tbz     w0, #3, 2f
        ldr     w22, [x20, #SL_EXP]     // lv: checked here, after both marks
        ADR_L   x0, slot_line
        sub     x0, x20, x0
        lsr     x0, x0, #6
        ldr     x1, =EXP_B
        LDG     2, g_slots
        madd    x20, x0, x1, x2
        mov     x0, x20
        ldr     x1, =GU_B
        mov     x2, x22
        mov     x3, #0
        bl      check_part
        ldr     x1, =GU_B
        add     x0, x20, x1
        ldr     x1, =DN_B
        mov     x2, x22
        mov     x3, #1
        bl      check_part
2:      add     x21, x21, #1
        add     x0, x19, #P_COUNT
        stlr    x21, [x0]
        str     xzr, [x19, #P_BUSY]
        add     x0, x19, #P_RNG         // the pause: half of gap= to one and a half
        bl      splitmix
        LDG     1, g_gap_t
        umulh   x0, x0, x1
        add     x0, x0, x1, lsr #1
        NOW     x1
        add     x0, x0, x1
        str     x0, [x19, #P_NEXT]
        KEY     1, K_NEXP
        cbz     x1, 9f
        cmp     x21, x1
        b.lo    9f
        mov     x0, #-1                 // no more
        str     x0, [x19, #P_NEXT]
        bl      finish
        b       9f
5:      ldr     x1, [x19, #P_NEXT]
        mrs     x0, cntvct_el0
        cmp     x0, x1
        b.lo    9f
        ldr     x21, [x19, #P_COUNT]
        mov     x0, #MAXS
        cmp     x21, x0
        b.hs    9f
        ldr     x20, [x19, #P_R]
        KEY     0, K_SLOTS
        udiv    x1, x20, x0
        msub    x2, x1, x0, x20         // the slot
        add     x1, x1, #1
        lsl     x1, x1, #1
        str     x1, [x19, #P_NEED]
        ADR_L   x3, slot_line
        add     x3, x3, x2, lsl #6
        str     x3, [x19, #P_LINE]
        add     x20, x20, #1
        str     x20, [x19, #P_R]
        mov     x0, #1
        str     x0, [x19, #P_BUSY]
        lsl     x20, x20, #1
        ADR_L   x3, q_tail
        ADR_L   x4, q_post
        mov     w5, #1
        NOW     x0                      // from here on
        str     x0, [x19, #P_T0]
        stlr    x20, [x3]
        ldaddal w5, w6, [x4]
        dmb     ish
        LDW     0, q_sleep
        cbz     w0, 9f
        mov     x0, x4
        mov     x1, #FUTEX_WAKE_PRIVATE
        mov     x2, #2
        SYSCALL SYS_futex
9:      ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
        .ltorg

// rd_chunk: x0 = address, x1 = bytes (a multiple of 256), x2 = the prefetch
// distance: LDR Q, one PLDL1STRM per 64 bytes, each register XORed into one of
// v16-v19 (bwprobe's q.1sD). Leaf, clobbers x0-x3, v0-v15
        .balign 64
rd_chunk:
        add     x3, x0, x2
1:      prfm    pldl1strm, [x3]
        prfm    pldl1strm, [x3, #64]
        prfm    pldl1strm, [x3, #128]
        prfm    pldl1strm, [x3, #192]
        ldr     q0, [x0]
        ldr     q1, [x0, #16]
        ldr     q2, [x0, #32]
        ldr     q3, [x0, #48]
        ldr     q4, [x0, #64]
        ldr     q5, [x0, #80]
        ldr     q6, [x0, #96]
        ldr     q7, [x0, #112]
        ldr     q8, [x0, #128]
        ldr     q9, [x0, #144]
        ldr     q10, [x0, #160]
        ldr     q11, [x0, #176]
        ldr     q12, [x0, #192]
        ldr     q13, [x0, #208]
        ldr     q14, [x0, #224]
        ldr     q15, [x0, #240]
        eor     v16.16b, v16.16b, v0.16b
        eor     v17.16b, v17.16b, v1.16b
        eor     v18.16b, v18.16b, v2.16b
        eor     v19.16b, v19.16b, v3.16b
        eor     v16.16b, v16.16b, v4.16b
        eor     v17.16b, v17.16b, v5.16b
        eor     v18.16b, v18.16b, v6.16b
        eor     v19.16b, v19.16b, v7.16b
        eor     v16.16b, v16.16b, v8.16b
        eor     v17.16b, v17.16b, v9.16b
        eor     v18.16b, v18.16b, v10.16b
        eor     v19.16b, v19.16b, v11.16b
        eor     v16.16b, v16.16b, v12.16b
        eor     v17.16b, v17.16b, v13.16b
        eor     v18.16b, v18.16b, v14.16b
        eor     v19.16b, v19.16b, v15.16b
        add     x0, x0, #256
        add     x3, x3, #256
        subs    x1, x1, #256
        b.ne    1b
        ret

// ----------------------------------------------------------------------------
// Known content: each u64 is 0x5853 << 48 | its offset in the file

// fill_pat(p x0, bytes x1 (a multiple of 64), offset of the first x2) (leaf)
fill_pat:
        mov     x3, #(0x5853 << 48)
        orr     x2, x2, x3
        add     x1, x0, x1
1:      add     x3, x2, #8
        add     x4, x2, #16
        add     x5, x2, #24
        stp     x2, x3, [x0]
        stp     x4, x5, [x0, #16]
        add     x2, x2, #32
        add     x0, x0, #32
        cmp     x0, x1
        b.lo    1b
        ret

// poison(p x0, bytes x1): what no file of gen has (leaf, clobbers x0-x3)
poison: ldr     x2, =0xA5A5A5A5A5A5A5A5
        add     x3, x0, x1
1:      stp     x2, x2, [x0], #16
        cmp     x0, x3
        b.lo    1b
        ret

// check_part(p x0, bytes x1, place x2, part x3): counts the part, marks it in
// g_seen; the first u64 that is not the file's there goes to g_bad_*. Leaf,
// clobbers x0-x9
check_part:
        LDG     5, g_seen
        add     x5, x5, x2
        mov     w6, #1
        lsl     w6, w6, w3
        ldsetb  w6, w7, [x5]
        ADR_L   x5, g_vparts
        mov     x6, #1
        ldadd   x6, x7, [x5]
        ldr     x4, =EXP_B
        mul     x4, x2, x4
        ldr     x5, =GU_B
        madd    x4, x3, x5, x4          // offset of the part in the file
        mov     x5, #(0x5853 << 48)
        orr     x4, x4, x5              // x4: the u64 that must be there
        add     x1, x0, x1
        mov     x9, #0                  // u64 that are not
1:      ldp     x5, x6, [x0], #16
        cmp     x5, x4
        b.ne    3f
2:      add     x4, x4, #8
        cmp     x6, x4
        b.ne    4f
21:     add     x4, x4, #8
        cmp     x0, x1
        b.lo    1b
        cbz     x9, 22f
        ADR_L   x5, g_vbad
        mov     x6, #1
        ldadd   x6, x7, [x5]
        ADR_L   x5, g_vbadw
        ldadd   x9, x7, [x5]
22:     ret
3:      mov     x7, x5                  // the first of the pair is wrong
        ADR_L   x8, 2b
        b       5f
4:      mov     x7, x6
        ADR_L   x8, 21b
5:      add     x9, x9, #1
        ADR_L   x2, g_bad_set           // only the first of the run is kept
        mov     w3, #1
        swpal   w3, w3, [x2]
        cbnz    w3, 6f
        STG     4, g_bad_want, 2
        STG     7, g_bad_got, 2
6:      br      x8
        .ltorg

// ----------------------------------------------------------------------------
// report: the line of a run
report: stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     d8, d9, [sp, #64]
        stp     d10, d11, [sp, #80]
        LDG     19, g_flags
        ADR_L   x20, snaps              // x20, x21: the two snapshots
        add     x21, x20, #SN_SZ
        ldr     x0, [x20, #SN_T]
        ldr     x1, [x21, #SN_T]
        sub     x0, x1, x0
        ucvtf   d8, x0
        LDG     1, g_hz
        ucvtf   d1, x1
        ldr     x2, =1000000000
        ucvtf   d2, x2
        fdiv    d1, d2, d1
        fmul    d8, d8, d1              // d8: ns
        tbz     w19, #1, 10f            // dump=1: the misses one by one first
        KEY     0, K_DUMP
        cbz     x0, 10f
        ldr     x0, [x20, #SN_COUNT]
        ldr     x1, [x21, #SN_COUNT]
        subs    x1, x1, x0
        b.eq    10f
        bl      dump
10:     OS      s_run
        LDG     0, g_arg
        bl      o_s
        tst     w19, #(R_T | R_L)
        b.eq    1f
        KEY     0, K_PAGES
        cmp     x0, #0
        ADR_L   x0, s_on4k
        ADR_L   x1, s_on2m
        ADR_L   x2, s_on64k
        b.eq    11f
        KEY     3, K_PAGES
        cmp     x3, #21
        csel    x0, x1, x2, eq
11:     bl      o_s
        KEY     0, K_SPIN
        cbz     x0, 1f
        OS      s_spin
        KEY     0, K_SPIN
        bl      o_u
        OS      s_us
1:      OS      s_colon
        tbz     w19, #0, 3f
        // t: the disk
        mov     x0, #0
        LDG     1, g_nr
        bl      bytes_of
        fdiv    d9, d0, d8              // GB/s
        ldr     x1, =EXP_B
        ucvtf   d1, x1
        fdiv    d10, d0, d1             // experts
        ldr     x1, =1000
        ucvtf   d1, x1
        fmul    d0, d9, d1
        bl      o_f2
        OS      s_mbs
        fmov    d0, d10
        bl      o_f2
        OS      s_expin
        bl      o_ms
        OS      s_byread
        mov     x22, #0
2:      mov     x0, x22
        mov     x1, #1
        bl      bytes_of
        fdiv    d0, d0, d8
        ldr     x1, =1000
        ucvtf   d1, x1
        fmul    d0, d0, d1
        fcvtns  x0, d0
        bl      o_u
        OS      s_sp
        add     x22, x22, #1
        LDG     0, g_nr
        cmp     x22, x0
        b.lo    2b
        OS      s_mbs1
        bl      o_cpu
3:      tbz     w19, #1, 5f
        // l: the misses between the snapshots
        ldr     x22, [x20, #SN_COUNT]
        ldr     x23, [x21, #SN_COUNT]
        sub     x23, x23, x22           // x23: their number
        mov     x0, x23
        bl      o_u
        OS      s_misses
        bl      o_ms
        cbz     x23, 5f
        OS      s_both
        ADR_L   x0, lat_both
        add     x0, x0, x22, lsl #2
        mov     x1, x23
        bl      o_lat
        OS      s_gu
        ADR_L   x0, lat_gu
        add     x0, x0, x22, lsl #2
        mov     x1, x23
        bl      o_lat
        bl      o_cpu
5:      tbz     w19, #2, 7f
        // m: the memory
        tst     w19, #(R_T | R_L)
        b.eq    51f
        OS      s_semi
51:     LDG     0, g_nr
        LDG     1, g_nm
        bl      bytes_of
        fdiv    d9, d0, d8
        OS      s_memory
        fmov    d0, d9
        bl      o_f2
        OS      s_gbs1
        tst     w19, #(R_T | R_L)
        b.ne    52f
        ADR_L   x0, g_mbase             // m alone: what the others compare with
        str     d9, [x0]
        b       53f
52:     ADR_L   x0, g_mbase
        ldr     d0, [x0]
        fcmp    d0, #0.0
        b.eq    53f
        OS      s_lpar
        ADR_L   x0, g_mbase
        ldr     d0, [x0]
        fdiv    d0, d9, d0
        ldr     x1, =100
        ucvtf   d1, x1
        fmul    d0, d0, d1
        bl      o_f2
        OS      s_ofm
53:     OS      s_bythr
        mov     x22, #0
6:      LDG     0, g_nr
        add     x0, x0, x22
        mov     x1, #1
        bl      bytes_of
        fdiv    d0, d0, d8
        bl      o_f2
        OS      s_sp
        add     x22, x22, #1
        LDG     0, g_nm
        cmp     x22, x0
        b.lo    6b
        OS      s_gbs
7:      // the clocks and the temperature
        LDG     0, g_nr
        cbz     x0, 71f
        ADR_L   x0, g_tcpu
        ldrb    w0, [x0]
        ADR_L   x1, f_sum
        bl      o_clock
71:     tbz     w19, #2, 72f
        ADR_L   x0, g_mcpu
        ldrb    w0, [x0]
        ADR_L   x1, f_sum
        add     x1, x1, #16
        bl      o_clock
72:     ADR_L   x0, p_temp
        bl      read_num
        tbnz    x0, #63, 73f
        ucvtf   d9, x0
        OS      s_zone
        ldr     x1, =1000
        ucvtf   d1, x1
        fdiv    d0, d9, d1
        bl      o_f2
        OS      s_c
73:     OS      s_nl
        bl      o_flush
        tbz     w19, #3, 9f
        // v: what was compared
        OS      s_run
        LDG     0, g_arg
        bl      o_s
        OS      s_vparts
        LDG     0, g_vparts
        bl      o_u
        OS      s_vof
        LDG     2, g_seen               // the experts with both parts checked
        LDG     1, g_nexp
        mov     x0, #0
8:      ldrb    w3, [x2], #1
        cmp     w3, #3
        cinc    x0, x0, eq
        subs    x1, x1, #1
        b.ne    8b
        bl      o_u
        OS      s_vof2
        LDG     0, g_nexp
        bl      o_u
        LDG     0, g_vbad
        cbnz    x0, 81f
        OS      s_vok
        bl      o_flush
        b       9f
81:     OS      s_vbad
        LDG     0, g_vbad
        bl      o_u
        OS      s_vbad2
        LDG     0, g_vbadw
        bl      o_u
        OS      s_vbad3
        LDG     0, g_bad_want
        and     x0, x0, #0xFFFFFFFFFFFF
        bl      o_u
        OS      s_vbad4
        LDG     0, g_bad_got
        bl      o_x
        OS      s_nl
        bl      o_flush
        mov     x0, #1
        b       sys_exit_group
9:      ldp     d10, d11, [sp, #80]
        ldp     d8, d9, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret
        .ltorg

// bytes_of(first thread x0, threads x1) -> d0: their bytes between the
// snapshots (leaf)
bytes_of:
        ADR_L   x2, snaps
        add     x2, x2, #SN_BYTES
        add     x2, x2, x0, lsl #3
        add     x3, x2, #SN_SZ
        mov     x0, #0
1:      ldr     x4, [x2], #8
        ldr     x5, [x3], #8
        sub     x5, x5, x4
        add     x0, x0, x5
        subs    x1, x1, #1
        b.ne    1b
        ucvtf   d0, x0
        ret

// o_ms: the time between the snapshots (d8 ns) in ms
o_ms:   ldr     x1, =1000000
        ucvtf   d1, x1
        fdiv    d0, d8, d1
        mov     x9, x30
        fcvtns  x0, d0
        bl      o_u
        ADR_L   x0, s_ms
        bl      o_s
        mov     x30, x9
        ret

// o_cpu: the readers' CPU time in % of the time between the snapshots (d8)
o_cpu:  stp     x29, x30, [sp, #-32]!
        str     x19, [sp, #16]
        OS      s_cpu
        mov     x19, #0
1:      ADR_L   x2, snaps
        add     x2, x2, #SN_CPU
        add     x2, x2, x19, lsl #3
        ldr     x0, [x2]
        ldr     x1, [x2, #SN_SZ]
        sub     x0, x1, x0
        scvtf   d0, x0
        fdiv    d0, d0, d8
        ldr     x1, =1000
        ucvtf   d1, x1
        fmul    d0, d0, d1
        fcvtns  x0, d0                  // tenths of a percent
        mov     x1, #10
        udiv    x2, x0, x1
        msub    x1, x2, x1, x0
        str     x1, [sp, #24]
        mov     x0, x2
        bl      o_u
        OS      s_dot
        ldr     x0, [sp, #24]
        bl      o_u
        OS      s_sp
        add     x19, x19, #1
        LDG     0, g_nr
        cmp     x19, x0
        b.lo    1b
        OS      s_pct
        ldr     x19, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// o_clock(cpu x0, sums x1): the CPU's mean clock over the run
o_clock:
        stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x0
        ldp     x20, x1, [x1]
        cbz     x1, 1f
        udiv    x20, x20, x1
        OS      s_clock
        mov     x0, x19
        bl      o_u
        OS      s_sp
        mov     x1, #1000
        udiv    x0, x20, x1
        bl      o_u
        OS      s_mhz
1:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret

// o_lat(ticks x0, number x1): sorts them; median, p90, max and min in us
o_lat:  stp     x29, x30, [sp, #-32]!
        stp     x19, x20, [sp, #16]
        mov     x19, x0
        mov     x20, x1
        bl      sort_u32
        OS      s_med
        mov     x0, #50
        bl      pct
        OS      s_p90
        mov     x0, #90
        bl      pct
        OS      s_max
        mov     x0, #100
        bl      pct
        OS      s_min
        mov     x0, #0
        bl      pct
        OS      s_us
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #32
        ret
// pct(p x0): the nearest rank's value of the x20 sorted ones at x19
pct:    mul     x0, x0, x20
        add     x0, x0, #99
        mov     x1, #100
        udiv    x0, x0, x1
        subs    x0, x0, #1
        csel    x0, xzr, x0, lo
        ldr     w0, [x19, x0, lsl #2]
// o_ticks(x0): ticks in us
o_ticks:
        LDG     1, g_hz
        ldr     x2, =1000000
        mul     x0, x0, x2
        add     x0, x0, x1, lsr #1
        udiv    x0, x0, x1
        b       o_u

// dump(first x0, number x1): both parts / gate/up of every miss, in us
dump:   stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x0
        add     x20, x0, x1
        mov     x21, #0
1:      tst     x21, #15
        b.ne    2f
        cbz     x21, 11f
        OS      s_nl
11:     OS      s_dump
2:      ADR_L   x1, lat_both
        ldr     w0, [x1, x19, lsl #2]
        bl      o_ticks
        OS      s_slash
        ADR_L   x1, lat_gu
        ldr     w0, [x1, x19, lsl #2]
        bl      o_ticks
        OS      s_sp
        LDG     0, g_olen
        cmp     x0, #(OBUF / 2)
        b.lo    3f
        bl      o_flush
3:      add     x21, x21, #1
        add     x19, x19, #1
        cmp     x19, x20
        b.lo    1b
        OS      s_nl
        ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// sort_u32(p x0, n x1): Shell sort (leaf, clobbers x2-x7)
sort_u32:
        mov     x2, #1
        mov     x4, #3
1:      udiv    x3, x1, x4
        cmp     x2, x3
        b.hs    2f
        madd    x2, x2, x4, xzr
        add     x2, x2, #1
        b       1b
2:      mov     x3, x2
3:      cmp     x3, x1
        b.hs    6f
        ldr     w4, [x0, x3, lsl #2]
        mov     x5, x3
4:      cmp     x5, x2
        b.lo    5f
        sub     x6, x5, x2
        ldr     w7, [x0, x6, lsl #2]
        cmp     w7, w4
        b.ls    5f
        str     w7, [x0, x5, lsl #2]
        mov     x5, x6
        b       4b
5:      str     w4, [x0, x5, lsl #2]
        add     x3, x3, #1
        b       3b
6:      mov     x4, #3
        udiv    x2, x2, x4
        cbnz    x2, 2b
        ret

// ----------------------------------------------------------------------------
// The output line: o_s a string, o_u a number, o_f2 a double with two decimals,
// o_x hex; o_flush writes it. They clobber x0-x8, d0, d1
o_s:    ADR_L   x1, g_olen
        ldr     x2, [x1]
        ADR_L   x3, g_obuf
        mov     x5, #(OBUF - 1)
1:      ldrb    w4, [x0], #1
        cbz     w4, 2f
        cmp     x2, x5
        b.hs    2f
        strb    w4, [x3, x2]
        add     x2, x2, #1
        b       1b
2:      str     x2, [x1]
        ret
o_u:    sub     sp, sp, #32
        add     x5, sp, #31
        strb    wzr, [x5]
        mov     x6, #10
1:      udiv    x7, x0, x6
        msub    x8, x7, x6, x0
        add     w8, w8, #'0'
        strb    w8, [x5, #-1]!
        mov     x0, x7
        cbnz    x0, 1b
        mov     x0, x5
        mov     x8, x30
        bl      o_s
        mov     x30, x8
        add     sp, sp, #32
        ret
o_f2:   stp     x29, x30, [sp, #-32]!
        mov     x0, #100
        ucvtf   d1, x0
        fmul    d0, d0, d1
        fcvtns  x0, d0
        mov     x1, #100
        udiv    x2, x0, x1
        msub    x1, x2, x1, x0
        mov     x3, #10
        udiv    x4, x1, x3
        msub    x3, x4, x3, x1
        add     w4, w4, #'0'
        add     w3, w3, #'0'
        mov     w5, #'.'
        strb    w5, [sp, #16]
        strb    w4, [sp, #17]
        strb    w3, [sp, #18]
        strb    wzr, [sp, #19]
        mov     x0, x2
        bl      o_u
        add     x0, sp, #16
        bl      o_s
        ldp     x29, x30, [sp], #32
        ret
o_x:    stp     x29, x30, [sp, #-48]!
        add     x5, sp, #40
        strb    wzr, [x5]
        mov     x6, #16
1:      and     w7, w0, #15
        add     w8, w7, #'0'
        cmp     w7, #10
        b.lo    2f
        add     w8, w7, #('a' - 10)
2:      strb    w8, [x5, #-1]!
        lsr     x0, x0, #4
        subs    x6, x6, #1
        b.ne    1b
        mov     x0, x5
        bl      o_s
        ldp     x29, x30, [sp], #48
        ret
o_flush:
        mov     x0, #1
o_flushfd:
        stp     x29, x30, [sp, #-16]!
        ADR_L   x1, g_obuf
        LDG     2, g_olen
        bl      sys_write_all
        mov     x0, #0
        STG     0, g_olen, 1
        ldp     x29, x30, [sp], #16
        ret
        .ltorg

// ----------------------------------------------------------------------------
// gen FILE MIB
gen:    LDG     1, g_argv
        ldr     x19, [x1, #16]          // x19: the path
        STG     19, g_arg, 1
        LDG     0, g_argc
        cmp     x0, #4
        b.ne    usage
        LDG     1, g_argv
        ldr     x0, [x1, #24]
        bl      pnum
        cbz     x2, usage
        ldrb    w1, [x1]
        cbnz    w1, usage
        cbz     x0, usage
        lsl     x20, x0, #20            // x20: bytes
        mov     x0, #GENBUF
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    err_mem
        mov     x21, x0                 // x21: the buffer
        mov     x0, #AT_FDCWD
        mov     x1, x19
        ldr     x2, =O_GEN
        mov     x3, #420                // 0644
        SYSCALL SYS_openat
        tbz     x0, #63, 1f
        neg     x1, x0
        cmp     x1, #EEXIST
        mov     x2, #3
        cinc    x2, x2, eq              // 4: it exists, not touched
        ADR_L   x0, s_ecreate
        b       fail
1:      mov     x22, x0                 // x22: fd
        mov     x23, #0                 // x23: offset
        NOW     x24
2:      mov     x0, x21
        mov     x1, #GENBUF
        mov     x2, x23
        bl      fill_pat
        sub     x25, x20, x23
        mov     x0, #GENBUF
        cmp     x25, x0
        csel    x25, x25, x0, lo
        mov     x26, x21
3:      mov     x0, x22
        mov     x1, x26
        mov     x2, x25
        SYSCALL SYS_write
        cmp     x0, #0
        b.le    5f
        add     x26, x26, x0
        add     x23, x23, x0
        subs    x25, x25, x0
        b.ne    3b
        cmp     x23, x20
        b.lo    2b
        NOW     x26
        .ifndef TEST_NOSYNC             // tests on a host whose disk is busy
        mov     x0, x22
        SYSCALL SYS_fsync
        cbnz    x0, 5f
        .endif
        NOW     x27
        mov     x0, x22
        bl      sys_close
        OS      s_gen1
        mov     x0, x19
        bl      o_s
        OS      s_colon
        mov     x0, x20
        bl      o_u
        OS      s_gen2
        LDG     1, g_hz
        ucvtf   d8, x1
        ucvtf   d9, x20
        sub     x0, x26, x24
        bl      gen_rate
        OS      s_gen3
        sub     x0, x27, x24
        bl      gen_rate
        OS      s_gen4
        bl      o_flush
        mov     x0, #0
        b       sys_exit_group
5:      cmn     x0, #4                  // -EINTR
        b.eq    3b
        neg     x20, x0                 // a file cut short is of no use
        mov     x0, #AT_FDCWD
        mov     x1, x19
        mov     x2, #0
        SYSCALL SYS_unlinkat
        ADR_L   x0, s_ewrite
        mov     x1, x20
        mov     x2, #3
        b       fail
// gen_rate(ticks x0): "S.SS s, M.MM MB/s" for d9 bytes, d8 ticks a second
gen_rate:
        stp     x29, x30, [sp, #-16]!
        ucvtf   d0, x0
        fdiv    d10, d0, d8             // seconds
        fmov    d0, d10
        bl      o_f2
        OS      s_gsec
        ldr     x1, =1000000
        ucvtf   d1, x1
        fdiv    d0, d9, d1
        fdiv    d0, d0, d10
        bl      o_f2
        OS      s_mbs2
        ldp     x29, x30, [sp], #16
        ret
        .ltorg

        .section .rodata
        .balign 8
k_defs: .quad   4000, 200, 0, 1, 128, 0, 1024, 1000, 0, 0
keytab: .quad   s_kms, K_MS, 1, 600000
        .quad   s_kwarm, K_WARM, 0, 60000
        .quad   s_kn, K_NEXP, 0, (1 << 40)
        .quad   s_kseed, K_SEED, 0, -1
        .quad   s_kslots, K_SLOTS, 1, 780
        .quad   s_kmem, K_MEM, 1, 1430
        .quad   s_kgap, K_GAP, 0, 1000000
        .quad   s_kspin, K_SPIN, 0, 1000000
        .quad   s_kdump, K_DUMP, 0, 1
        .quad   0
s_kms:  .asciz  "ms="
s_kwarm: .asciz "warm="
s_kn:   .asciz  "n="
s_kseed: .asciz "seed="
s_kslots: .asciz "slots="
s_kmem: .asciz  "mem="
s_kgap: .asciz  "gap="
s_kspin: .asciz "spin="
s_kdump: .asciz "dump="
s_kpages: .asciz "pages="
s_kmcpus: .asciz "mcpus="
s_p4k:  .asciz  "4k"
s_p2m:  .asciz  "2m"
s_p64k: .asciz  "64k"
s_gen:  .asciz  "gen"
s_name: .asciz  "xsbench: "
s_run:  .asciz  "run "
s_done: .asciz  "xsbench: done\n"
s_nl:   .asciz  "\n"
s_sp:   .asciz  " "
s_dot:  .asciz  "."
s_slash: .asciz "/"
s_colon: .asciz ": "
s_semi: .asciz  "; "
s_lpar: .asciz  " ("
s_at:   .asciz  ": "
s_errno: .asciz ", errno "
s_bytes: .asciz " bytes, "
s_experts: .asciz " experts of 1900544"
s_known: .asciz ", made by gen (its data can be checked)"
s_hz:   .asciz  "; counter Hz "
s_on4k: .asciz  " on 4k pages"
s_on2m: .asciz  " on 2m pages"
s_on64k: .asciz " on 64k pages"
s_spin: .asciz  ", readers spin "
s_us:   .asciz  " us"
s_ms:   .asciz  " ms"
s_mbs:  .asciz  " MB/s, "
s_mbs1: .asciz  "MB/s"
s_expin: .asciz " experts in "
s_byread: .asciz ", by reader "
s_cpu:  .asciz  ", their CPU time "
s_pct:  .asciz  "%"
s_misses: .asciz " misses in "
s_both: .asciz  "; both parts:"
s_gu:   .asciz  "; gate/up:"
s_med:  .asciz  " median "
s_p90:  .asciz  ", p90 "
s_max:  .asciz  ", max "
s_min:  .asciz  ", min "
s_dump: .asciz  "  us both/gate-up: "
s_memory: .asciz "memory "
s_gbs:  .asciz  "GB/s"
s_gbs1: .asciz  " GB/s"
s_ofm:  .asciz  "% of m alone)"
s_bythr: .asciz ", by thread "
s_clock: .asciz " | cpu"
s_mhz:  .asciz  " MHz"
s_zone: .asciz  " | zone0 "
s_c:    .asciz  " C"
s_vparts: .asciz ": checked "
s_vof:  .asciz  " parts, both parts of "
s_vof2: .asciz  " experts of "
s_vok:  .asciz  ": all right\n"
s_vbad: .asciz  ": WRONG DATA: "
s_vbad2: .asciz " parts, "
s_vbad3: .asciz " words; the first at the file's offset "
s_vbad4: .asciz ": read 0x"
s_nohuge: .asciz ": skipped, no MAP_HUGETLB pages of "
s_nohuge2: .asciz " (12: none free, 22: not in this kernel)\n"
s_gen1: .asciz  "gen "
s_gen2: .asciz  " bytes written with O_DIRECT in "
s_gen3: .asciz  "; with fsync "
s_mbs2: .asciz  " MB/s"
s_gen4: .asciz  "\n"
s_gsec: .asciz  " s, "
s_usage: .ascii "usage: xsbench FILE [KEY=VALUE | RUN]...\n"
        .ascii  "       xsbench gen FILE MIB\n"
        .ascii  "  RUN = t@CPUS | l@CPUS | m | tm@CPUS | lm@CPUS, +v checks the data\n"
        .asciz  "  KEY = ms warm n seed slots pages mem mcpus gap spin dump (see xsbench.s)\n"
s_earg: .asciz  "bad argument"
s_eknown: .asciz "v needs a file made by gen"
s_eopen: .asciz "cannot open the file with O_DIRECT"
s_esize: .asciz "the file is shorter than an expert, or its first block cannot be read"
s_ehole: .asciz "the file has a hole or an unwritten part: the disk is not read there"
s_emem: .asciz  "cannot get memory"
s_ecap: .asciz  "the buffers would take more than 1.5 GB"
s_epin: .asciz  "cannot run on one of the CPUs of the run"
s_eclone: .asciz "cannot start a thread"
s_eread: .asciz "xsbench: READ ERROR at the file's offset "
s_eread2: .asciz "\nxsbench: read failed (no errno: the file ended)"
s_ecreate: .asciz "cannot create the file (errno 17: it exists and stays as it is)"
s_ewrite: .asciz "cannot write the file, removed"
p_cpu:  .asciz  "/sys/devices/system/cpu/cpu@/cpufreq/scaling_cur_freq"
p_temp: .asciz  "/sys/class/thermal/thermal_zone0/temp"

        .bss
        .balign 4096
g_head: .skip   4096
        .balign 8
g_argc: .skip   8
g_argv: .skip   8
g_arg:  .skip   8                       // the argument at work, for messages
g_hz:   .skip   8
g_mask0: .skip  8
g_dry:  .skip   8                       // 1: only parse the arguments
k_vals: .skip   8 * K_CNT
g_nm:   .skip   8
g_mcpu: .skip   MAXM
g_flags: .skip  8
g_nr:   .skip   8
g_nt:   .skip   8
g_rmask: .skip  8
g_tcpu: .skip   MAXTH
g_fd:   .skip   8
g_size: .skip   8
g_nexp: .skip   8
g_known: .skip  8
g_perm: .skip   8
g_seen: .skip   8
g_cursor: .skip 8                       // where in the order a run starts
g_ordered: .skip 8
g_order_seed: .skip 8
g_order_rng: .skip 8
g_slots: .skip  8
g_slots_len: .skip 8
g_slots_kind: .skip 8
g_mem:  .skip   8
g_mem_len: .skip 8
g_mbase: .skip  8                       // GB/s of the last m alone
g_olen: .skip   8
g_gap_t: .skip  8
g_spin_t: .skip 8
p_cpubuf: .skip 64
        .balign 64
run_zero:                               // zeroed before each run
ctl_go: .skip   64
ctl_ready: .skip 64
ctl_stop: .skip 64
g_fin:  .skip   64
q_head: .skip   64                      // the next request to take
q_tail: .skip   64                      // the end of the queue
q_post: .skip   64                      // u32 changes with every post (futex)
q_sleep: .skip  64                      // readers asleep on q_post
m_claim: .skip  64
g_served: .skip 64
g_vparts: .skip 8
g_vbad: .skip   8
g_vbadw: .skip  8
g_bad_want: .skip 8
g_bad_got: .skip 8
g_bad_set: .skip 8
g_err_set: .skip 8
g_err_no: .skip 8
g_err_off: .skip 8
g_pinerr: .skip 8
f_sum:  .skip   32                      // clock sum and samples: reader, memory
        .balign 64
p_state: .skip  64
th_ctr: .skip   64 * MAXTH              // u64 bytes, u64 the last part's time
slot_line: .skip 64 * MAXSLOT
run_zero_end:
snaps:  .skip   2 * SN_SZ
th_alive: .skip 4 * MAXTH
th_tid: .skip   4 * MAXTH
        .balign 16
g_vsink: .skip  16 * MAXTH
lat_both: .skip 4 * MAXS
lat_gu: .skip   4 * MAXS
g_obuf: .skip   OBUF
        .balign 16
stacks: .skip   STK * MAXTH
