// ============================================================================
// xspack.s — writes the files of a model that lives on disk, on the board
// (AArch64, zero libc): the dense file and the expert stores xs0 and xs1 of
// docs/DESIGN.ru.md, from the pieces of the .asmbin that scripts/xs_send.py
// sends and by the recipe of scripts/xs_plan.py. Build: build_xspack.sh.
//
//   xspack --recipe FILE [--dense FILE] [--xs0 FILE] [--xs1 FILE]
//          [--io KIB] [--leave BYTES]   < stream
//       writes the files that are named (one, two or all three) from a stream
//       that has at least their pieces. Every piece is checked by the
//       recipe's CRC-32 as it comes; the experts' rows are repacked by the
//       engine's own repack_* functions, and the result must have the CRC-32
//       that NumPy computed for it. A file's header goes in last, after all of
//       its other bytes are on the disk: a file that was not finished has no
//       magic number and no reader takes it for whole. Every file system must
//       have room for its files, and for --leave bytes more, in what it leaves
//       to ordinary users, whoever runs this: else no file is made or emptied.
//   xspack --verify [--recipe FILE] [--dense FILE] [--xs0 FILE] [--xs1 FILE]
//          [--io KIB] [--rate MB/S]
//       reads the files back from the disk, past the page cache (O_DIRECT), one
//       after the other; a damaged one does not keep it from the next. A store
//       has the CRC-32 of its experts in its own table and needs no recipe;
//       with one its header and table are compared too. The dense file has
//       none and needs the recipe, which has one for each of its bytes.
//
// For a disk that does not bear much at once:
//   --io    no request to the disk is larger (a multiple of 4 up to 4096), and
//           the next one is made when the last one is done: also what goes
//           through the page cache is then waited for. A request ends at a
//           multiple of KIB in the file at the latest. The kernel cuts one that
//           is above /sys/block/DISK/queue/max_sectors_kb and gives the disk
//           all of its parts at once: for a single command at a time KIB must
//           not be above that. Without --io a request is a whole piece or part
//           of an expert, up to 4 MiB with the recipes of xs_plan.py.
//   --rate  no more than this many MB (10^6 bytes) a second are read, evenly:
//           after a delay the pace is made up for 0.25 s at most, as in
//           scripts/xs_send.py. 0, the default: no limit.
//
// Exit status: 0 all is right; 1 a damaged or short stream, bytes with another
// CRC-32, a disk that is full or fails; 2 usage. One thread; under 20 MB of
// memory for the recipes of xs_plan.py.
// ============================================================================
        .include "constants.s"

        .equ SYS_fcntl,         25
        .equ SYS_statfs,        43
        .equ SYS_ftruncate,     46
        .equ SYS_fallocate,     47
        .equ SYS_pwrite64,      68
        .equ SYS_readlinkat,    78
        .equ SYS_newfstatat,    79
        .equ SYS_fsync,         82
        .equ SYS_sync_file_range, 84
        .equ SYS_nanosleep,     101
        .equ SYS_fadvise64,     223
        .equ F_SETPIPE_SZ,      1031
        .equ FADV_RANDOM,       1
        .equ FADV_DONTNEED,     4
        .equ SYNC_RANGE_WRITE,  2
        .equ SYNC_RANGE_DONE,   7               // write it, and wait until it is there
        .equ O_DIRECT,          0x10000
        .equ O_RDWR_CREAT_TR,   0x242
        .equ ENOENT,            2
        .equ EINTR,             4
        .equ EINVAL,            22
        .equ ENOSYS,            38
        .equ EOPNOTSUPP,        95

// struct stat and struct statfs of the kernel
        .equ ST_DEV,            0
        .equ ST_MODE,           16              // u32
        .equ ST_BLOCKS,         64              // of 512 bytes
        .equ SF_BLOCKS,         16              // of SF_FRSIZE bytes, as the next two
        .equ SF_BFREE,          24
        .equ SF_BAVAIL,         32              // without root's reserve
        .equ SF_FRSIZE,         72

// the recipe (scripts/xs_plan.py describes it): header,
        .equ XR_CRC,            12
        .equ XR_SIZE,           16
        .equ XR_NPIECES,        64
        .equ XR_PMAX,           68              // bytes of the largest piece
        .equ XR_NBLOBS,         72
        .equ XR_BMAX,           76
        .equ XR_PIECES,         80
        .equ XR_BLOBS,          88
        .equ XR_SIZES,          96              // u64 [3] of the files
        .equ XR_HDR,            256
// a piece of the model,
        .equ XP_SRC,            0
        .equ XP_BYTES,          16
        .equ XP_KIND,           20
        .equ XP_TO,             22
        .equ XP_PART,           23
        .equ XP_ROWS,           24
        .equ XP_K,              26
        .equ XP_LAYER,          28
        .equ XP_EXPERT,         30
        .equ XP_CRC_IN,         32
        .equ XP_CRC_OUT,        36
        .equ XP_DST,            40
        .equ XP_SZ,             64
// ready-made bytes of a file
        .equ XB_FILE,           0
        .equ XB_CRC,            4
        .equ XB_OFF,            8
        .equ XB_BYTES,          16
        .equ XB_AT,             24
        .equ XB_SZ,             32

// the head of the stream (scripts/xs_send.py)
        .equ XH_CRC,            8
        .equ XH_FILES,          12
        .equ XH_BYTES,          16
        .equ XH_SZ,             32

// an expert store (docs/DESIGN.ru.md): header, table entry
        .equ STORE_VERSION,     2
        .equ XS_VERSION,        8
        .equ XS_FILE,           12
        .equ XS_LAYERS,         16
        .equ XS_EXPERTS,        20
        .equ XS_EBYTES,         24
        .equ XS_GU,             28
        .equ XS_TABLE,          32
        .equ XS_FIRST,          40
        .equ XS_COUNT,          48              // parts: an expert's gate/up or down rows
        .equ XS_SIZE,           56
        .equ XS_NUMBER,         64
        .equ XS_HDR,            72
        .equ XE_GU,             0               // u32 where they are in pages, 0: not here
        .equ XE_DN,             4
        .equ XE_CRC_GU,         8
        .equ XE_CRC_DN,         12
        .equ XE_RANK,           16              // u32 by popularity; 12 bytes of zeros
        .equ XE_SHIFT,          5

        .equ PAGE,              4096
        .equ BIG,               (64 << 20)      // a recipe, a piece, an expert: at most
        .equ SAID_MAX,          20              // damaged parts listed by --verify
        .equ IO_MAX,            (4096 << 10)    // --io
        .equ SLACK,             250000000       // ns that --rate makes up for

        // what an option takes: nothing, a string, or a number of units
        .equ FLAG,              -1
        .equ STRING,            0

        .text
        .global _start

_start:
        ldr     x19, [sp]                       // argc
        add     x20, sp, #16                    // argv + 1
        sub     x19, x19, #1
1:      cmp     x19, #0
        b.le    5f
        ldr     x21, [x20], #8
        sub     x19, x19, #1
        ADR_L   x22, options                    // [name, where its value goes, what]
2:      ldr     x1, [x22]
        cbz     x1, usage
        mov     x0, x21
        bl      str_eq
        cbnz    x0, 3f
        add     x22, x22, #24
        b       2b
3:      ldp     x23, x1, [x22, #8]
        mov     x0, #1
        tbnz    x1, #63, 4f                     // FLAG
        cbz     x19, usage
        ldr     x0, [x20], #8
        sub     x19, x19, #1
        cbz     x1, 4f                          // STRING
        bl      number
        ADR_L   x9, g_io
        cmp     x23, x9
        b.ne    4f
        tst     x0, #(PAGE - 1)
        b.ne    usage
        sub     x9, x0, #1                      // (0 is too large then)
        cmp     x9, #IO_MAX
        b.hs    usage
4:      str     x0, [x23]
        b       1b
5:      ADR_L   x9, g_path
        ldp     x10, x11, [x9]
        ldr     x12, [x9, #16]
        orr     x11, x11, x12
        orr     x11, x11, x10
        cbz     x11, usage                      // no file named
        ADR_L   x9, g_verify
        ldr     x19, [x9]
        ADR_L   x9, g_rate                      // --rate is for --verify alone,
        ADR_L   x11, g_leave                    // --leave for writing
        cmp     x19, #0
        csel    x9, x9, x11, eq
        ldr     x9, [x9]
        cbnz    x9, usage
        ADR_L   x9, g_recipe
        ldr     x0, [x9]
        cbz     x0, 6f
        bl      load_recipe
        b       7f
6:      cbz     x19, usage                      // writing needs a recipe,
        cbnz    x10, usage                      // and so does the dense file
7:      cbnz    x19, 8f
        bl      pack
        b       9f
8:      bl      verify
9:      bl      sys_exit_group

usage:
        ADR_L   x0, m_usage
        bl      say
        mov     x0, #2
        b       sys_exit_group

// uint64 number(const char *s x0, uint64 unit x1) -> s * unit: digits alone, and
// no more than 64 bits, or usage. Leaf.
number:
        mov     x9, #0
        mov     x10, #10
        ldrb    w11, [x0], #1
        cbz     w11, usage
1:      sub     w11, w11, #'0'
        cmp     w11, #9
        b.hi    usage
        umulh   x12, x9, x10
        cbnz    x12, usage
        mul     x9, x9, x10
        adds    x9, x9, x11
        b.cs    usage
        ldrb    w11, [x0], #1
        cbnz    w11, 1b
        umulh   x12, x9, x1
        cbnz    x12, usage
        mul     x0, x9, x1
        ret

// ----------------------------------------------------------------------------
// messages
// ----------------------------------------------------------------------------

// void say(const char *fmt x0, x1 .. x7): fmt to the standard error in one
// write, the next argument for each %s (a string), %u (decimal), %x (8 hex
// digits) and %X (16); cut at SAY_MAX bytes
        .equ SAY_MAX,   1024
        .equ SAY_SZ,    (80 + SAY_MAX)
        .macro  PUTC c
        strb    \c, [x10]
        cmp     x10, x15                        // (full: the last byte again)
        cinc    x10, x10, lo
        .endm
say:
        sub     sp, sp, #SAY_SZ
        stp     x29, x30, [sp]
        stp     x1, x2, [sp, #16]
        stp     x3, x4, [sp, #32]
        stp     x5, x6, [sp, #48]
        str     x7, [sp, #64]
        add     x9, sp, #16                     // the next argument
        add     x10, sp, #80                    // the end of the text
        add     x15, x10, #(SAY_MAX - 1)
1:      ldrb    w12, [x0], #1
        cbz     w12, 9f
        cmp     w12, #'%'
        b.eq    2f
        PUTC    w12
        b       1b
2:      ldrb    w12, [x0], #1
        ldr     x13, [x9], #8
        cmp     w12, #'s'
        b.eq    4f
        cmp     w12, #'u'
        b.eq    5f
        cmp     w12, #'X'
        mov     x14, #60                        // the shift of the first digit
        mov     x11, #28
        csel    x14, x14, x11, eq
3:      lsr     x12, x13, x14
        and     w12, w12, #15
        cmp     w12, #10
        add     w11, w12, #'0'
        add     w12, w12, #('a' - 10)
        csel    w12, w11, w12, lo
        PUTC    w12
        subs    x14, x14, #4
        b.pl    3b
        b       1b
4:      ldrb    w12, [x13], #1
        cbz     w12, 1b
        PUTC    w12
        b       4b
5:      mov     x14, #1                         // the power of 10 of the first digit
        mov     x11, #10
6:      udiv    x12, x13, x14
        cmp     x12, #10
        b.lo    7f
        mul     x14, x14, x11
        b       6b
7:      udiv    x12, x13, x14
        msub    x13, x12, x14, x13
        add     w12, w12, #'0'
        PUTC    w12
        udiv    x14, x14, x11
        cbnz    x14, 7b
        b       1b
9:      mov     x0, #2
        add     x1, sp, #80
        sub     x2, x10, x1
        bl      sys_write_all
        ldp     x29, x30, [sp]
        add     sp, sp, #SAY_SZ
        ret

// noreturn die(const char *fmt x0, x1 .. x7): say it, exit status 1
die:
        bl      say
        mov     x0, #1
        b       sys_exit_group

// void say_piece(const void *piece x0): which bytes of the model a message is
// about
say_piece:
        ldrb    w9, [x0, #XP_PART]
        cbz     w9, 1f
        ldrh    w1, [x0, #XP_LAYER]
        ldrh    w2, [x0, #XP_EXPERT]
        cmp     w9, #1
        ADR_L   x3, m_gu
        ADR_L   x4, m_down
        csel    x3, x3, x4, eq
        ADR_L   x0, m_expert
        b       say
1:      ldr     x1, [x0, #XP_SRC]
        ldr     w2, [x0, #XP_BYTES]
        ADR_L   x0, m_dense_at
        b       say

// ----------------------------------------------------------------------------
// small things
// ----------------------------------------------------------------------------

// uint32 crc32(const void *p x0, uint64 n x1, uint32 crc w2) -> w0: the CRC-32
// of zlib (crc 0 for the first bytes, then that of the bytes before). Leaf.
crc32:
        mvn     w2, w2
1:      subs    x1, x1, #64
        b.lo    2f
        ldp     x3, x4, [x0]
        ldp     x5, x6, [x0, #16]
        ldp     x7, x9, [x0, #32]
        ldp     x10, x11, [x0, #48]
        add     x0, x0, #64
        crc32x  w2, w2, x3
        crc32x  w2, w2, x4
        crc32x  w2, w2, x5
        crc32x  w2, w2, x6
        crc32x  w2, w2, x7
        crc32x  w2, w2, x9
        crc32x  w2, w2, x10
        crc32x  w2, w2, x11
        b       1b
2:      add     x1, x1, #64
3:      subs    x1, x1, #8
        b.lo    4f
        ldr     x3, [x0], #8
        crc32x  w2, w2, x3
        b       3b
4:      adds    x1, x1, #8
        b.eq    6f
5:      ldrb    w3, [x0], #1
        crc32b  w2, w2, w3
        subs    x1, x1, #1
        b.ne    5b
6:      mvn     w0, w2
        ret

// int64 io_full(int fd x0, void *buf x1, uint64 n x2, uint64 off x3, int nr x4)
// -> bytes done, or -errno: read, pread64 or pwrite64 until all n bytes are
// done or the file ends. Leaf.
io_full:
        mov     x9, x0
        mov     x10, x1
        mov     x11, x2
        mov     x12, x3
        mov     x13, x1
        mov     x8, x4
1:      cbz     x11, 3f
        mov     x0, x9
        mov     x1, x10
        mov     x2, x11
        mov     x3, x12
        svc     #0
        cmn     x0, #EINTR
        b.eq    1b
        cmp     x0, #0
        b.lt    4f
        b.eq    3f
        add     x10, x10, x0
        add     x12, x12, x0
        sub     x11, x11, x0
        cmp     x8, #SYS_pread64                // O_DIRECT gives a part of a
        b.ne    1b                              // sector only at the file's end
        tst     x0, #511                        // and refuses to go on there
        b.eq    1b
3:      sub     x0, x10, x13
4:      ret

// uint64 request(uint64 off x0, uint64 n x1): how many of n bytes at off in a
// file the next request to the disk takes: all, or with --io up to its next
// multiple in the file, so that the pages they lie in are no more than --io
// either. Leaf.
request:
        ADR_L   x9, g_io
        ldr     x9, [x9]
        cbz     x9, 1f
        udiv    x10, x0, x9
        msub    x10, x10, x9, x0
        sub     x9, x9, x10
        cmp     x1, x9
        csel    x1, x1, x9, lo
1:      mov     x0, x1
        ret

// void pace(uint64 n x0): waits until --rate lets n more bytes be read. g_due,
// when it lets the next ones, falls behind the clock by SLACK at most: a delay
// is not followed by a longer burst.
pace:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        ADR_L   x9, g_rate
        ldr     x19, [x9]
        cbz     x19, 4f
        ldr     x9, =1000000000
        mul     x20, x0, x9
        add     x20, x20, x19
        sub     x20, x20, #1
        udiv    x20, x20, x19                   // ns that they take
1:      bl      sys_clock_ns
        ADR_L   x9, g_due
        ldr     x10, [x9]
        cmp     x10, #0
        csel    x10, x0, x10, eq                // (the first ones: now)
        subs    x11, x10, x0
        b.ls    3f
        ldr     x9, =1000000000
        udiv    x12, x11, x9
        msub    x13, x12, x9, x11
        stp     x12, x13, [sp, #32]             // s, ns
        add     x0, sp, #32
        mov     x1, #0
        SYSCALL SYS_nanosleep
        b       1b                              // (a signal may end it early)
3:      ldr     x11, =SLACK
        sub     x11, x0, x11
        cmp     x10, x11
        csel    x10, x10, x11, hi
        add     x10, x10, x20
        str     x10, [x9]
4:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// int64 read_disk(int fd x0, void *buf x1, uint64 n x2, uint64 off x3) -> bytes
// read, fewer where the file ends, or -errno: by --io and --rate
read_disk:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2                         // left
        mov     x22, x3
        mov     x23, x1
1:      mov     x0, x22
        mov     x1, x21
        bl      request
        mov     x24, x0
        bl      pace
        mov     x0, x19
        mov     x1, x20
        mov     x2, x24
        mov     x3, x22
        mov     x4, #SYS_pread64
        bl      io_full
        tbnz    x0, #63, 3f
        add     x20, x20, x0
        add     x22, x22, x0
        sub     x21, x21, x0
        cmp     x0, x24
        b.ne    2f
        cbnz    x21, 1b
2:      sub     x0, x20, x23
3:      ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void no_ahead(int fd x0): with --io the kernel reads what is asked for and
// nothing ahead of it, where a file is read through the page cache. Leaf.
no_ahead:
        ADR_L   x9, g_io
        ldr     x9, [x9]
        cbz     x9, 1f
        mov     x1, #0
        mov     x2, #0
        mov     x3, #FADV_RANDOM
        SYSCALL SYS_fadvise64
1:      ret

// void *map_anon(uint64 n x0): zeroed pages, or the end
map_anon:
        stp     x29, x30, [sp, #-16]!
        bl      sys_mmap_anon
        cmn     x0, #4096
        b.hi    1f
        ldp     x29, x30, [sp], #16
        ret
1:      ADR_L   x0, m_mem
        b       die

// uint64 row_bytes(uint32 kind w0, uint64 K x1): of an asm row of the experts
// (the types of MOE_TAB_TGU: 2 Q4_K, 3 IQ4_XS, 4 Q5_K). Leaf.
row_bytes:
        lsr     x2, x1, #1
        add     x2, x2, x1, lsr #4
        cmp     w0, #4
        add     x3, x2, x1, lsr #3
        csel    x0, x3, x2, eq
        ret

// void every10(const char *what x0, uint64 done x1, uint64 all x2): a line on
// the progress every 10 seconds (g_t0, g_next: set by clock_start)
every10:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        bl      sys_clock_ns
        ADR_L   x9, g_next
        ldr     x10, [x9]
        cmp     x0, x10
        b.lo    1f
        ldr     x11, =10000000000
        add     x10, x0, x11
        str     x10, [x9]
        mov     x0, x20
        bl      mb_per_s
        mov     x4, x0
        ldr     x9, =1000000
        udiv    x2, x20, x9
        udiv    x3, x21, x9
        mov     x1, x19
        ADR_L   x0, m_progress
        bl      say
1:      ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

clock_start:
        stp     x29, x30, [sp, #-16]!
        bl      sys_clock_ns
        ADR_L   x9, g_t0
        str     x0, [x9]
        ldr     x10, =10000000000
        add     x0, x0, x10
        ADR_L   x9, g_next
        str     x0, [x9]
        ldp     x29, x30, [sp], #16
        ret

// uint64 mb_per_s(uint64 bytes x0): since clock_start
mb_per_s:
        stp     x29, x30, [sp, #-32]!
        str     x0, [sp, #16]
        bl      sys_clock_ns
        ADR_L   x9, g_t0
        ldr     x9, [x9]
        sub     x0, x0, x9
        mov     x10, #1000
        udiv    x0, x0, x10                     // microseconds
        add     x0, x0, #1
        ldr     x1, [sp, #16]
        udiv    x0, x1, x0
        ldp     x29, x30, [sp], #32
        ret

// ----------------------------------------------------------------------------
// the recipe
// ----------------------------------------------------------------------------

// void load_recipe(const char *path x0): read and checked into g_rec
load_recipe:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        mov     x19, x0
        bl      sys_open_ro
        tbz     x0, #63, 1f
        neg     x2, x0
        mov     x1, x19
        ADR_L   x0, m_open
        b       die
1:      mov     x20, x0
        bl      sys_fstat_size
        mov     x21, x0
        cmp     x21, #XR_HDR
        b.lt    8f
        mov     x9, #BIG
        cmp     x21, x9
        b.hi    8f
        bl      map_anon                        // (whole pages: O_DIRECT writes
        mov     x22, x0                         // the blobs from here)
        ADR_L   x9, g_rec
        str     x22, [x9]
        mov     x0, x20
        bl      no_ahead
        mov     x0, x20
        mov     x1, x22
        mov     x2, x21
        mov     x3, #0
        bl      read_disk
        cmp     x0, x21
        b.ne    8f
        mov     x0, x20
        bl      sys_close
        ldr     x9, [x22]
        ldr     x10, =0x00315253584d5341        // "ASMXSR1\0"
        cmp     x9, x10
        b.ne    8f
        ldr     w9, [x22, #8]
        cmp     w9, #1
        b.ne    8f
        ldr     x9, [x22, #XR_SIZE]
        cmp     x9, x21
        b.ne    8f
        add     x0, x22, #16
        sub     x1, x21, #16
        mov     w2, #0
        bl      crc32
        ldr     w9, [x22, #XR_CRC]
        cmp     w0, w9
        b.ne    8f
        mov     x0, x22
        bl      check_recipe
        cmp     x0, #1
        b.eq    8f
        b.hi    7f
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
7:      mov     x1, x19
        ADR_L   x0, m_old
        b       die
8:      mov     x1, x19
        ADR_L   x0, m_recipe
        b       die

// int check_recipe(const void *rec x0) -> 0, or 1: the tables inside the
// recipe, every piece within the largest and within its files, and of the
// bytes that its rows take; 2: it makes stores of another version. Leaf but
// for row_bytes.
check_recipe:
        stp     x29, x30, [sp, #-16]!
        mov     x15, x0
        ldr     x9, [x15, #XR_SIZE]
        ldr     w10, [x15, #XR_PMAX]
        ldr     w11, [x15, #XR_BMAX]
        mov     w12, #BIG
        cmp     w10, w12
        ccmp    w11, w12, #2, ls
        b.hi    9f
        ldr     w5, [x15, #XR_NPIECES]
        ldr     x6, [x15, #XR_PIECES]
        cmp     x6, x9
        b.hi    9f
        add     x7, x6, x5, lsl #6
        cmp     x7, x9
        b.hi    9f
        add     x6, x6, x15                     // the pieces
1:      cbz     x5, 4f
        ldr     w7, [x6, #XP_BYTES]
        cbz     w7, 9f
        cmp     w7, w10
        b.hi    9f
        ldrb    w0, [x6, #XP_KIND]
        cbz     w0, 2f
        sub     w8, w0, #2
        cmp     w8, #2
        b.hi    9f
        ldrh    w1, [x6, #XP_K]
        tst     w1, #255
        b.ne    9f
        bl      row_bytes
        ldrh    w1, [x6, #XP_ROWS]
        tst     w1, #3
        b.ne    9f
        mul     x0, x0, x1
        cmp     x0, x7
        b.ne    9f
2:      mov     x8, #0                          // the files
        ldrb    w0, [x6, #XP_TO]
3:      tbz     w0, #0, 31f
        add     x1, x15, x8
        ldr     x1, [x1, #XR_SIZES]
        add     x2, x6, x8
        ldr     x2, [x2, #XP_DST]
        cmp     x2, x1
        b.hi    9f
        sub     x1, x1, x2
        cmp     x7, x1
        b.hi    9f
31:     lsr     w0, w0, #1
        add     x8, x8, #8
        cmp     x8, #24
        b.lo    3b
        cbnz    w0, 9f
        add     x6, x6, #XP_SZ
        sub     x5, x5, #1
        b       1b
4:      ldr     w5, [x15, #XR_NBLOBS]
        ldr     x6, [x15, #XR_BLOBS]
        cmp     x6, x9
        b.hi    9f
        add     x7, x6, x5, lsl #5
        cmp     x7, x9
        b.hi    9f
        add     x6, x6, x15
5:      cbz     x5, 6f
        ldr     w0, [x6, #XB_FILE]
        cmp     w0, #2
        b.hi    9f
        ldp     x1, x2, [x6, #XB_OFF]           // offset, bytes
        cmp     x2, x11
        b.hi    9f
        ldr     x3, [x6, #XB_AT]
        cmp     x3, x9
        b.hi    9f
        sub     x3, x9, x3
        cmp     x2, x3
        b.hi    9f
        add     x3, x15, x0, lsl #3
        ldr     x3, [x3, #XR_SIZES]
        cmp     x1, x3
        b.hi    9f
        sub     x3, x3, x1
        cmp     x2, x3
        b.hi    9f
        cbz     w0, 51f                         // the dense file's
        cbnz    x1, 51f
        cmp     x2, #XS_HDR                     // a store's header
        b.lo    9f
        ldr     x3, [x6, #XB_AT]
        add     x3, x3, x15
        ldr     w3, [x3, #XS_VERSION]
        cmp     w3, #STORE_VERSION
        b.ne    8f
51:     add     x6, x6, #XB_SZ
        sub     x5, x5, #1
        b       5b
6:      mov     x0, #0
        b       10f
8:      mov     x0, #2
        b       10f
9:      mov     x0, #1
10:     ldp     x29, x30, [sp], #16
        ret

// uint32 asked(void) -> w0: bit f for each file f that has a path; one that the
// recipe (if there is one) does not have is an error
asked:
        stp     x29, x30, [sp, #-16]!
        ADR_L   x9, g_path
        ADR_L   x10, g_rec
        ldr     x10, [x10]
        mov     w0, #0
        mov     x11, #0
1:      ldr     x12, [x9, x11, lsl #3]
        cbz     x12, 2f
        mov     w13, #1
        lsl     w13, w13, w11
        orr     w0, w0, w13
        cbz     x10, 2f
        add     x13, x10, x11, lsl #3
        ldr     x13, [x13, #XR_SIZES]
        cbz     x13, 3f
2:      add     x11, x11, #1
        cmp     x11, #3
        b.lo    1b
        ldp     x29, x30, [sp], #16
        ret
3:      ADR_L   x9, file_names
        ldr     x1, [x9, x11, lsl #3]
        ADR_L   x0, m_nofile
        b       die

// ----------------------------------------------------------------------------
// writing
// ----------------------------------------------------------------------------

// uint64 pack(void) -> 0: the files that are asked for from the stream at the
// standard input. Any error ends the program.
//   x19 piece  x20 pieces left  w21 the stream's files  w22 those asked for
//   x23 the piece as read  x24 repacked  x25 bytes read  x26 bytes of the stream
//   x27 what to write  x28 bytes of the piece
pack:
        stp     x29, x30, [sp, #-96]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        bl      asked
        mov     w22, w0
        bl      room
        // a pipe of 1 MiB lets the sender go on while a piece is written
        mov     x0, #0
        mov     x1, #F_SETPIPE_SZ
        mov     x2, #(1 << 20)
        SYSCALL SYS_fcntl
        // the stream's head, before any file is touched
        mov     x0, #0
        ADR_L   x1, g_head
        mov     x2, #XH_SZ
        mov     x4, #SYS_read
        bl      io_full
        cmp     x0, #XH_SZ
        b.ne    .Lp_nostream
        ADR_L   x9, g_head
        ldr     x10, [x9]
        ldr     x11, =0x00315353584d5341        // "ASMXSS1\0"
        cmp     x10, x11
        b.ne    .Lp_nostream
        ADR_L   x10, g_rec
        ldr     x19, [x10]
        ldr     w10, [x9, #XH_CRC]
        ldr     w11, [x19, #XR_CRC]
        cmp     w10, w11
        b.ne    .Lp_other
        ldr     w21, [x9, #XH_FILES]
        bics    wzr, w22, w21
        b.ne    .Lp_lacks
        ldr     x26, [x9, #XH_BYTES]
        ldr     w0, [x19, #XR_PMAX]
        bl      map_anon
        mov     x23, x0
        ldr     w0, [x19, #XR_PMAX]
        bl      map_anon
        mov     x24, x0
        mov     x27, #0
1:      lsr     w9, w22, w27
        tbz     w9, #0, 2f
        mov     x0, x27
        bl      open_out
2:      add     x27, x27, #1
        cmp     x27, #3
        b.lo    1b
        bl      clock_start
        mov     x25, #0
        ldr     w20, [x19, #XR_NPIECES]
        ldr     x9, [x19, #XR_PIECES]
        add     x19, x19, x9
3:      cbz     x20, 6f
        ldrb    w9, [x19, #XP_TO]
        tst     w9, w21
        b.eq    5f                              // not in the stream
        ldr     w28, [x19, #XP_BYTES]
        mov     x0, #0
        mov     x1, x23
        mov     x2, x28
        mov     x4, #SYS_read
        bl      io_full
        cmp     x0, x28
        b.ne    .Lp_ended
        add     x25, x25, x28
        ldrb    w9, [x19, #XP_TO]
        tst     w9, w22
        b.eq    5f                              // for a file that nobody asked for
        mov     x0, x23
        mov     x1, x28
        mov     w2, #0
        bl      crc32
        ldr     w9, [x19, #XP_CRC_IN]
        cmp     w0, w9
        b.ne    .Lp_damaged
        mov     x27, x23
        ldrb    w4, [x19, #XP_KIND]
        cbz     w4, 4f
        mov     x27, x24
        mov     x0, x23
        mov     x1, x24
        ldrh    w2, [x19, #XP_ROWS]
        ldrh    w3, [x19, #XP_K]
        bl      repack_rows
        mov     x0, x24
        mov     x1, x28
        mov     w2, #0
        bl      crc32
        ldr     w9, [x19, #XP_CRC_OUT]
        cmp     w0, w9
        b.ne    .Lp_differs
4:      mov     x0, x19
        mov     x1, x27
        bl      put_piece
        ADR_L   x0, m_written
        mov     x1, x25
        mov     x2, x26
        bl      every10
5:      add     x19, x19, #XP_SZ
        sub     x20, x20, #1
        b       3b
6:      cmp     x25, x26                        // the sender counted the same,
        b.ne    .Lp_count
        mov     x0, #0                          // and nothing follows
        mov     x1, x23
        mov     x2, #1
        mov     x4, #SYS_read
        bl      io_full
        cbnz    x0, .Lp_count
        mov     x0, x25
        bl      mb_per_s
        mov     x2, x0
        mov     x1, x25
        ADR_L   x0, m_stream_ok
        bl      say
        mov     x27, #0
7:      lsr     w9, w22, w27
        tbz     w9, #0, 8f
        mov     x0, x27
        bl      finish
8:      add     x27, x27, #1
        cmp     x27, #3
        b.lo    7b
        mov     x0, #0
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #96
        ret

.Lp_nostream:
        ADR_L   x0, m_nostream
        b       die
.Lp_other:
        ADR_L   x0, m_other
        b       die
.Lp_lacks:
        bic     w9, w22, w21                    // the first file that it lacks
        rbit    w9, w9
        clz     w9, w9
        ADR_L   x10, file_names
        ldr     x1, [x10, x9, lsl #3]
        ADR_L   x0, m_lacks
        b       die
.Lp_ended:                                      // x0: bytes of the piece, or -errno
        tbz     x0, #63, 1f
        neg     x1, x0
        ADR_L   x0, m_read
        b       die
1:      add     x1, x25, x0
        mov     x2, x26
        ADR_L   x0, m_ended
        b       die
.Lp_count:
        mov     x1, x26
        ADR_L   x0, m_count
        b       die
.Lp_damaged:
        ADR_L   x27, m_damaged
        b       1f
.Lp_differs:
        ADR_L   x27, m_differs
1:      mov     w20, w0
        mov     w21, w9
        mov     x0, x19
        bl      say_piece
        mov     x0, x27
        mov     w1, w20
        mov     w2, w21
        b       die

// void repack_rows(src x0, dst x1, rows x2, K x3, kind w4): the engine's
// repack of the type, as moe_repack does it
repack_rows:
        cmp     w4, #3
        b.eq    repack_iq4xs_4x4
        b.hi    repack_q5k_4x4
        b       repack_q4k_4x4

// void room(void): every file system has room for the files that go there and
// for --leave bytes more, or the program ends, before any of them is made or
// emptied. Room is what is free for ordinary users (f_bavail) and what the files
// that are there already take: root could fill more, and leave the system none.
// (Not counted: the few blocks for each GB in which the file system notes where
// a file lies.)
//   sp + 64, [file] of 32 bytes: the device, bytes that emptying the file gives
//   back, bytes free for users, bytes to write
room:
        stp     x29, x30, [sp, #-160]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, #0                         // the file
        add     x20, sp, #64
1:      stp     xzr, xzr, [x20]
        stp     xzr, xzr, [x20, #16]
        ADR_L   x9, g_path
        ldr     x21, [x9, x19, lsl #3]
        cbz     x21, 5f                         // nobody asked for it
        mov     x0, x21
        mov     x1, x20
        bl      look
        cbz     x0, 4f
        cmn     x0, #ENOENT
        b.ne    8f
        mov     x0, #AT_FDCWD
        mov     x1, x21
        mov     x2, x20
        mov     x3, #8
        SYSCALL SYS_readlinkat
        cmn     x0, #ENOENT
        b.ne    9f                              // a link to nowhere: on which disk?
        ADR_L   x22, n_here                     // not there: its directory
        mov     x23, #0
        mov     x9, x21
2:      ldrb    w10, [x9], #1
        cmp     w10, #'/'
        csel    x23, x9, x23, eq                // behind the last /
        cbnz    w10, 2b
        cbz     x23, 3f
        mov     x22, x21
        ldrb    w24, [x23]
        strb    wzr, [x23]                      // (the path ends there meanwhile)
3:      mov     x0, x22
        mov     x1, x20
        bl      look
        cbz     x23, 31f
        strb    w24, [x23]
31:     cbnz    x0, 8f
4:      ADR_L   x9, g_rec
        ldr     x9, [x9]
        add     x9, x9, x19, lsl #3
        ldr     x9, [x9, #XR_SIZES]
        ldr     x10, [x20, #24]                 // in blocks of the file system
        add     x9, x9, x10
        sub     x9, x9, #1
        udiv    x9, x9, x10
        mul     x9, x9, x10
        str     x9, [x20, #24]
5:      add     x20, x20, #32
        add     x19, x19, #1
        cmp     x19, #3
        b.lo    1b
        ADR_L   x9, g_leave
        ldr     x5, [x9]
        mov     x19, #0
        add     x20, sp, #64
6:      ADR_L   x9, g_path
        ldr     x1, [x9, x19, lsl #3]
        cbz     x1, 7f
        ldr     x9, [x20]                       // all files of its file system
        ldr     x3, [x20, #16]
        mov     x2, #0
        mov     x4, #0
        add     x10, sp, #64
        mov     x11, #3
61:     ldp     x12, x13, [x10]
        ldr     x14, [x10, #24]
        add     x10, x10, #32
        cmp     x12, x9
        csel    x13, x13, xzr, eq
        csel    x14, x14, xzr, eq
        add     x4, x4, x13                     // given back
        add     x2, x2, x14                     // to write
        subs    x11, x11, #1
        b.ne    61b
        add     x9, x3, x4
        subs    x9, x9, x2
        ccmp    x9, x5, #0, hs                  // (hs: they fit)
        b.lo    10f
7:      add     x20, x20, #32
        add     x19, x19, #1
        cmp     x19, #3
        b.lo    6b
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #160
        ret
8:      neg     x2, x0
        mov     x1, x21
        ADR_L   x0, m_create
        b       die
9:      mov     x1, x21
        ADR_L   x0, m_link
        b       die
10:     ADR_L   x0, m_space
        b       die

// int64 look(const char *path x0, uint64 *out x1) -> 0, or -errno. out: the
// device of a file or directory, bytes that emptying it gives back (a file's),
// bytes that its file system has free for users, the size of a block. Where the
// users have none left and root still has, it gives them back less than it takes,
// by how much is not told: nothing then.
look:
        stp     x29, x30, [sp, #-(32 + STAT_SIZE)]!
        stp     x19, x20, [sp, #16]
        mov     x19, x0
        mov     x20, x1
        mov     x0, #AT_FDCWD
        mov     x1, x19
        add     x2, sp, #32
        mov     x3, #0
        SYSCALL SYS_newfstatat
        cbnz    x0, 3f
        ldr     x9, [sp, #(32 + ST_DEV)]
        ldr     w10, [sp, #(32 + ST_MODE)]
        ldr     x11, [sp, #(32 + ST_BLOCKS)]
        lsr     w10, w10, #12
        cmp     w10, #8                         // S_IFREG
        csel    x11, x11, xzr, eq
        lsl     x11, x11, #9
        stp     x9, x11, [x20]
        mov     x0, x19
        add     x1, sp, #32
        SYSCALL SYS_statfs
        cbnz    x0, 3f
        ldp     x11, x9, [sp, #(32 + SF_BFREE)] // (SF_BAVAIL)
        ldr     x10, [sp, #(32 + SF_FRSIZE)]
        cbnz    x9, 1f
        cbz     x11, 1f
        str     xzr, [x20, #8]
1:      mul     x9, x9, x10
        ldr     x11, [sp, #(32 + SF_BLOCKS)]
        cbnz    x11, 2f
        mov     x9, #(1 << 62)                  // it does not say (a tmpfs without
2:      stp     x9, x10, [x20, #16]             // a limit)
3:      ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #(32 + STAT_SIZE)
        ret

// void open_out(uint64 file x0): created (or emptied) and given all of its
// room at once: a disk that is too small says so here, and the experts lie in
// long runs of blocks although they come in another order. The stores are
// written past the page cache, all in whole pages; the dense file is not
// (its pieces begin anywhere).
open_out:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        str     x23, [sp, #48]
        mov     x19, x0
        ADR_L   x9, g_path
        ldr     x20, [x9, x19, lsl #3]
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        add     x9, x9, x19, lsl #3
        ldr     x21, [x9, #XR_SIZES]
        cmp     x19, #0
        cset    x22, ne                         // O_DIRECT?
1:      mov     x0, #AT_FDCWD
        mov     x1, x20
        mov     x2, #O_RDWR_CREAT_TR
        orr     x9, x2, #O_DIRECT
        cmp     x22, #0
        csel    x2, x9, x2, ne
        mov     x3, #420                        // 0644
        SYSCALL SYS_openat
        cmn     x0, #EINVAL
        b.ne    2f
        cbz     x22, 2f
        mov     x22, #0                         // a file system without it
        b       1b
2:      tbz     x0, #63, 3f
        neg     x2, x0
        mov     x1, x20
        ADR_L   x0, m_create
        b       die
3:      mov     x23, x0
        ADR_L   x9, g_fd
        str     x23, [x9, x19, lsl #3]
        ADR_L   x9, g_direct
        str     x22, [x9, x19, lsl #3]
        mov     x1, #0
        mov     x2, #0
        mov     x3, x21
        SYSCALL SYS_fallocate
        cbz     x0, 5f
        cmn     x0, #EOPNOTSUPP
        b.eq    31f
        cmn     x0, #ENOSYS
        b.ne    4f
31:     mov     x0, x23                         // the size alone, then
        mov     x1, x21
        SYSCALL SYS_ftruncate
        cbz     x0, 5f
4:      neg     x3, x0
        mov     x2, x21
        mov     x1, x20
        ADR_L   x0, m_room
        b       die
5:      ldr     x23, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// void put(uint64 file x0, const void *data x1, uint64 n x2, uint64 off x3): by
// --io; x23 the data, x24 bytes of the request
put:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        mov     x19, x0
        mov     x20, x2                         // left
        mov     x21, x3
        mov     x23, x1
        ADR_L   x9, g_fd
        ldr     x22, [x9, x19, lsl #3]
1:      mov     x0, x21
        mov     x1, x20
        bl      request
        mov     x24, x0
        mov     x0, x22
        mov     x1, x23
        mov     x2, x24
        mov     x3, x21
        mov     x4, #SYS_pwrite64
        bl      io_full
        cmp     x0, x24
        b.ne    4f
        ADR_L   x9, g_direct
        ldr     x9, [x9, x19, lsl #3]
        cbnz    x9, 3f
        mov     x0, x22                         // to the disk from now on, not
        mov     x1, x21                         // in one go at the end
        mov     x2, x24
        ADR_L   x9, g_io
        ldr     x9, [x9]
        cbnz    x9, 2f
        mov     x3, #SYNC_RANGE_WRITE
        SYSCALL SYS_sync_file_range
        b       3f
2:      mov     x3, #SYNC_RANGE_DONE            // (an error that it tells is not
        SYSCALL SYS_sync_file_range             // told by fsync again)
        cbnz    x0, 5f
3:      add     x21, x21, x24
        add     x23, x23, x24
        subs    x20, x20, x24
        b.ne    1b
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret
4:      cmp     x0, #0
        csel    x0, xzr, x0, ge                 // (0: only a part of it)
5:      neg     x3, x0
        mov     x2, x21
        ADR_L   x9, g_path
        ldr     x1, [x9, x19, lsl #3]
        ADR_L   x0, m_write
        b       die

// void put_piece(const void *piece x0, const void *data x1): into each of the
// files that are asked for and have it
put_piece:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        str     x21, [sp, #32]
        mov     x19, x0
        mov     x20, x1
        mov     x21, #0
1:      ldrb    w9, [x19, #XP_TO]
        lsr     w9, w9, w21
        tbz     w9, #0, 2f
        ADR_L   x9, g_path
        ldr     x9, [x9, x21, lsl #3]
        cbz     x9, 2f
        add     x9, x19, x21, lsl #3
        ldr     x3, [x9, #XP_DST]
        mov     x0, x21
        mov     x1, x20
        ldr     w2, [x19, #XP_BYTES]
        bl      put
2:      add     x21, x21, #1
        cmp     x21, #3
        b.lo    1b
        ldr     x21, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// void finish(uint64 file x0): its blobs but for the header, all of it to the
// disk, then the header
finish:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        mov     x19, x0
        mov     x22, #0                         // 1: the header's turn
1:      ADR_L   x9, g_rec
        ldr     x9, [x9]
        ldr     w20, [x9, #XR_NBLOBS]
        ldr     x21, [x9, #XR_BLOBS]
        add     x21, x21, x9
2:      cbz     x20, 4f
        ldr     w9, [x21, #XB_FILE]
        cmp     x9, x19
        b.ne    3f
        ldp     x3, x2, [x21, #XB_OFF]          // offset, bytes
        cmp     x3, #0
        cset    x9, eq
        cmp     x9, x22
        b.ne    3f
        ldr     x1, [x21, #XB_AT]
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        add     x1, x1, x9
        mov     x0, x19
        bl      put
3:      add     x21, x21, #XB_SZ
        sub     x20, x20, #1
        b       2b
4:      ADR_L   x9, g_fd
        ldr     x0, [x9, x19, lsl #3]
        SYSCALL SYS_fsync
        cbnz    x0, 6f
        add     x22, x22, #1
        cmp     x22, #2
        b.lo    1b
        ADR_L   x9, g_fd
        ldr     x20, [x9, x19, lsl #3]
        mov     x0, x20                         // (the dense file's pages)
        mov     x1, #0
        mov     x2, #0
        mov     x3, #FADV_DONTNEED
        SYSCALL SYS_fadvise64
        mov     x0, x20
        bl      sys_close
        cbnz    x0, 6f
        ADR_L   x9, g_path
        ldr     x1, [x9, x19, lsl #3]
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        add     x9, x9, x19, lsl #3
        ldr     x2, [x9, #XR_SIZES]
        ADR_L   x0, m_done
        bl      say
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret
6:      neg     x2, x0
        ADR_L   x9, g_path
        ldr     x1, [x9, x19, lsl #3]
        ADR_L   x0, m_sync
        b       die

// ----------------------------------------------------------------------------
// reading back
// ----------------------------------------------------------------------------

// uint64 verify(void) -> 0, or 1: a file is not as it should be
verify:
        stp     x29, x30, [sp, #-48]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        bl      asked
        mov     w19, w0
        mov     x20, #0                         // the file
        mov     x21, #0                         // files that are damaged
1:      lsr     w9, w19, w20
        tbz     w9, #0, 2f
        mov     x0, x20
        bl      verify_file
        cmp     x0, #0
        cinc    x21, x21, ne
2:      add     x20, x20, #1
        cmp     x20, #3
        b.lo    1b
        cmp     x21, #0
        cset    x0, ne
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #48
        ret

// uint64 verify_file(uint64 file x0) -> parts of it that are damaged
verify_file:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        str     x23, [sp, #48]
        mov     x19, x0
        ADR_L   x9, g_path
        ldr     x20, [x9, x19, lsl #3]
        mov     x0, #AT_FDCWD
        mov     x1, x20
        mov     x2, #O_DIRECT                   // | O_RDONLY
        mov     x3, #0
        SYSCALL SYS_openat
        cmn     x0, #EINVAL
        b.ne    1f
        mov     x0, x20                         // no O_DIRECT there: at least
        bl      sys_open_ro                     // without the pages it has now
        tbnz    x0, #63, 1f
        mov     x21, x0
        SYSCALL SYS_fsync
        mov     x0, x21
        mov     x1, #0
        mov     x2, #0
        mov     x3, #FADV_DONTNEED
        SYSCALL SYS_fadvise64
        mov     x0, x21
        bl      no_ahead
        mov     x1, x20
        ADR_L   x0, m_cached
        bl      say
        mov     x0, x21
1:      tbz     x0, #63, 2f
        neg     x2, x0
        mov     x1, x20
        ADR_L   x0, m_open
        b       die
2:      mov     x21, x0                         // fd
        bl      sys_fstat_size
        mov     x22, x0                         // its size
        bl      clock_start
        mov     x23, #0                         // damaged parts
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        cbz     x9, 3f
        add     x9, x9, x19, lsl #3
        ldr     x3, [x9, #XR_SIZES]
        cmp     x3, x22
        b.eq    21f
        mov     x2, x22
        mov     x1, x20
        ADR_L   x0, m_size
        bl      say
        mov     x23, #1
        b       5f
21:     mov     x0, x19
        mov     x1, x21
        bl      verify_blobs
        mov     x23, x0
        cbnz    x23, 5f                         // (a table that is not the recipe's
3:      mov     x0, x19                         // says nothing of the rows)
        mov     x1, x21
        mov     x2, x22
        cbnz    x19, 4f
        bl      verify_dense
        b       41f
4:      bl      verify_store
41:     add     x23, x23, x0
5:      mov     x0, x21
        bl      sys_close
        cbz     x23, 6f
        mov     x2, x23
        mov     x1, x20
        ADR_L   x0, m_bad
        bl      say
6:      mov     x0, x23
        ldr     x23, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// const void *window(int fd x0, uint64 off x1, uint64 n x2): n bytes of the
// file at off, read in whole pages into a buffer that the next call writes
// over; fewer bytes or an error end the program
window:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        str     x23, [sp, #48]
        mov     x19, x0
        mov     x20, x1
        mov     x21, x2
        and     x22, x20, #(PAGE - 1)           // before off in its page
        add     x23, x22, x21
        add     x23, x23, #(PAGE - 1)
        and     x23, x23, #~(PAGE - 1)          // bytes to read
        ADR_L   x9, g_win
        ldp     x0, x10, [x9]                   // the buffer, its size
        cmp     x23, x10
        b.ls    1f
        str     x23, [x9, #8]                   // (a larger one: the old one's
        mov     x0, x23                         // address space is not missed)
        bl      map_anon
        ADR_L   x9, g_win
        str     x0, [x9]
1:      mov     x1, x0
        mov     x0, x19
        mov     x2, x23
        sub     x3, x20, x22
        bl      read_disk
        tbnz    x0, #63, 2f
        add     x9, x22, x21
        cmp     x0, x9
        mov     x0, #0
        b.lo    2f
        ADR_L   x9, g_win
        ldr     x0, [x9]
        add     x0, x0, x22
        ldr     x23, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret
2:      neg     x3, x0                          // 0: the file ends
        mov     x2, x20
        mov     x1, x21
        ADR_L   x0, m_window
        b       die

// uint64 verify_blobs(uint64 file x0, int fd x1) -> how many of the recipe's
// blobs the file does not have
verify_blobs:
        stp     x29, x30, [sp, #-64]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        str     x23, [sp, #48]
        mov     x19, x0
        mov     x20, x1
        mov     x23, #0
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        ldr     w21, [x9, #XR_NBLOBS]
        ldr     x22, [x9, #XR_BLOBS]
        add     x22, x22, x9
1:      cbz     x21, 3f
        ldr     w9, [x22, #XB_FILE]
        cmp     x9, x19
        b.ne    2f
        mov     x0, x20
        ldp     x1, x2, [x22, #XB_OFF]
        bl      window
        ldr     x1, [x22, #XB_BYTES]
        mov     w2, #0
        bl      crc32
        ldr     w9, [x22, #XB_CRC]
        cmp     w0, w9
        b.eq    2f
        ADR_L   x9, g_path
        ldr     x1, [x9, x19, lsl #3]
        ldp     x2, x3, [x22, #XB_OFF]
        ADR_L   x0, m_blob
        bl      say
        add     x23, x23, #1
2:      add     x22, x22, #XB_SZ
        sub     x21, x21, #1
        b       1b
3:      mov     x0, x23
        ldr     x23, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #64
        ret

// uint64 verify_dense(uint64 file x0, int fd x1, uint64 size x2) -> pieces of
// the dense file with another CRC-32 than the recipe's
verify_dense:
        stp     x29, x30, [sp, #-80]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        str     x25, [sp, #64]
        mov     x20, x1
        mov     x25, x2
        mov     x23, #0                         // damaged
        mov     x24, #0                         // bytes read
        ADR_L   x9, g_rec
        ldr     x9, [x9]
        ldr     w21, [x9, #XR_NPIECES]
        ldr     x22, [x9, #XR_PIECES]
        add     x22, x22, x9
1:      cbz     x21, 3f
        ldrb    w9, [x22, #XP_TO]
        tbz     w9, #0, 2f
        mov     x0, x20
        ldr     x1, [x22, #XP_DST]
        ldr     w2, [x22, #XP_BYTES]
        add     x24, x24, x2
        bl      window
        ldr     w1, [x22, #XP_BYTES]
        mov     w2, #0
        bl      crc32
        ldr     w9, [x22, #XP_CRC_OUT]
        cmp     w0, w9
        b.eq    11f
        add     x23, x23, #1
        cmp     x23, #SAID_MAX
        b.hi    11f
        mov     w19, w0
        mov     x0, x22
        bl      say_piece
        mov     w1, w19
        ldr     w2, [x22, #XP_CRC_OUT]
        ADR_L   x0, m_rows
        bl      say
11:     ADR_L   x0, m_verified
        mov     x1, x24
        mov     x2, x25
        bl      every10
2:      add     x22, x22, #XP_SZ
        sub     x21, x21, #1
        b       1b
3:      cbnz    x23, 4f
        mov     x0, x24
        bl      mb_per_s
        mov     x3, x0
        mov     x2, x25
        ADR_L   x9, g_path
        ldr     x1, [x9]
        ADR_L   x0, m_dense_ok
        bl      say
4:      mov     x0, x23
        ldr     x25, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #80
        ret

// uint64 verify_store(uint64 file x0, int fd x1, uint64 size x2) -> damaged
// parts of a store: its header, its table, gate/up or down rows of an expert.
// The rows follow each other by popularity, an expert's down right after its
// gate/up, so the experts are gone through by rank: once to see that the table
// says the same, then to read the rows, front to back.
//   x19 its path  x20 fd  x21 the header (g_store)  x22 the table
//   x23 u32 [rank] entry of the table plus 1  x24 rank  x25 entries
//   x26 damaged  x27 the entry  x28 where the next rows are
verify_store:
        stp     x29, x30, [sp, #-128]!
        stp     x19, x20, [sp, #16]
        stp     x21, x22, [sp, #32]
        stp     x23, x24, [sp, #48]
        stp     x25, x26, [sp, #64]
        stp     x27, x28, [sp, #80]
        str     x2, [sp, #96]                   // (104: how many gate/up, 112: down)
        mov     x20, x1
        mov     x26, #0
        ADR_L   x9, g_path
        ldr     x19, [x9, x0, lsl #3]
        sub     w27, w0, #1                     // the number it should have
        mov     x0, x20
        mov     x1, #0
        mov     x2, #XS_HDR
        bl      window
        ADR_L   x21, g_store
        ldp     q0, q1, [x0]
        ldp     q2, q3, [x0, #32]
        ldr     x9, [x0, #64]
        stp     q0, q1, [x21]
        stp     q2, q3, [x21, #32]
        str     x9, [x21, #64]
        ldr     x9, [x21]
        ldr     x10, =0x00315453584d5341        // "ASMXST1\0"
        cmp     x9, x10
        b.ne    .Lv_header
        ldr     w9, [x21, #XS_VERSION]
        cmp     w9, #STORE_VERSION
        b.ne    .Lv_header
        ldr     w9, [x21, #XS_FILE]
        cmp     w9, w27
        b.ne    .Lv_header
        ldr     w9, [x21, #XS_LAYERS]
        sub     w10, w9, #1
        cmp     w10, #MAX_LAYERS
        b.hs    .Lv_header
        ldr     w10, [x21, #XS_EXPERTS]
        sub     w11, w10, #1
        cmp     w11, #MOE_MAX_EXP
        b.hs    .Lv_header
        mul     x25, x9, x10                    // entries of the table
        ldr     w9, [x21, #XS_EBYTES]
        ldr     w10, [x21, #XS_GU]
        cmp     w10, w9
        b.hs    .Lv_header
        orr     w11, w9, w10
        tst     w11, #(PAGE - 1)
        b.ne    .Lv_header
        cbz     w10, .Lv_header
        mov     w11, #BIG
        cmp     w9, w11
        b.hi    .Lv_header
        ldp     x10, x11, [x21, #XS_TABLE]      // the table, the first rows
        ldr     x12, [sp, #96]
        cmp     x11, x12
        b.hi    .Lv_header
        tst     x11, #0xffff
        b.ne    .Lv_header
        tst     x10, #(PAGE - 1)
        b.ne    .Lv_header
        cbz     x10, .Lv_header
        cmp     x10, x11
        b.hi    .Lv_header
        add     x13, x10, x25, lsl #XE_SHIFT
        cmp     x13, x11
        b.hi    .Lv_header
        ldr     x13, [x21, #XS_SIZE]
        cmp     x13, x12
        b.ne    .Lv_header
        // the table, and which entry has each rank
        lsl     x0, x25, #XE_SHIFT
        bl      map_anon
        mov     x22, x0
        mov     x0, x20
        ldr     x1, [x21, #XS_TABLE]
        lsl     x2, x25, #XE_SHIFT
        bl      window
        mov     x9, #0
1:      ldp     q0, q1, [x0], #(1 << XE_SHIFT)
        add     x10, x22, x9, lsl #XE_SHIFT
        stp     q0, q1, [x10]
        add     x9, x9, #1
        cmp     x9, x25
        b.lo    1b
        lsl     x0, x25, #2
        bl      map_anon
        mov     x23, x0
        mov     x9, #0
2:      add     x10, x22, x9, lsl #XE_SHIFT
        add     x9, x9, #1
        ldp     w11, w12, [x10, #XE_RANK]
        ldr     x13, [x10, #(XE_RANK + 8)]
        orr     x12, x12, x13
        cbnz    x12, .Lv_table                  // not zeros
        cmp     x11, x25
        b.hs    .Lv_table
        ldr     w12, [x23, x11, lsl #2]
        cbnz    w12, .Lv_table                  // two experts of one rank
        str     w9, [x23, x11, lsl #2]
        cmp     x9, x25
        b.lo    2b
        // where the rows are, in pages: no gap from the first to the file's end
        ldr     x28, [x21, #XS_FIRST]
        lsr     x28, x28, #12
        ldr     w13, [x21, #XS_GU]
        ldr     w14, [x21, #XS_EBYTES]
        sub     w14, w14, w13
        lsr     w13, w13, #12
        lsr     w14, w14, #12
        mov     x9, #0
        mov     x10, #0                         // gate/up here
        mov     x11, #0                         // down here
3:      ldr     w12, [x23, x9, lsl #2]
        sub     x12, x12, #1
        add     x12, x22, x12, lsl #XE_SHIFT
        ldp     w15, w12, [x12]                 // (XE_GU, XE_DN)
        cbz     w15, 31f
        cmp     x15, x28
        b.ne    .Lv_table
        add     x28, x28, x13
        add     x10, x10, #1
31:     cbz     w12, 32f
        cmp     x12, x28
        b.ne    .Lv_table
        add     x28, x28, x14
        add     x11, x11, #1
32:     add     x9, x9, #1
        cmp     x9, x25
        b.lo    3b
        ldr     x12, [sp, #96]
        cmp     x12, x28, lsl #12
        b.ne    .Lv_table
        ldr     x12, [x21, #XS_COUNT]
        add     x9, x10, x11
        cmp     x9, x12
        b.ne    .Lv_table
        stp     x10, x11, [sp, #104]
        // the rows
        ldr     x28, [x21, #XS_FIRST]
        mov     x24, #0
4:      cmp     x24, x25
        b.hs    8f
        ldr     w27, [x23, x24, lsl #2]
        add     x24, x24, #1
        sub     x27, x27, #1
        add     x27, x22, x27, lsl #XE_SHIFT
        ldr     w9, [x27, #XE_GU]
        cbz     w9, 5f
        ldr     w2, [x21, #XS_GU]
        ADR_L   x3, m_gu
        ldr     w4, [x27, #XE_CRC_GU]
        bl      .Lv_rows
5:      ldr     w9, [x27, #XE_DN]
        cbz     w9, 4b
        ldr     w2, [x21, #XS_EBYTES]
        ldr     w9, [x21, #XS_GU]
        sub     w2, w2, w9
        ADR_L   x3, m_down
        ldr     w4, [x27, #XE_CRC_DN]
        bl      .Lv_rows
        b       4b
8:      cbnz    x26, 9f
        ldr     x4, [x21, #XS_SIZE]
        ldr     x0, [x21, #XS_FIRST]
        sub     x0, x4, x0
        bl      mb_per_s
        mov     x6, x0
        ldp     x4, x5, [x21, #XS_SIZE]         // its size, the model's number
        ldp     x2, x3, [sp, #104]
        mov     x1, x19
        ADR_L   x0, m_store_ok
        bl      say
9:      mov     x0, x26
        ldp     x27, x28, [sp, #80]
        ldp     x25, x26, [sp, #64]
        ldp     x23, x24, [sp, #48]
        ldp     x21, x22, [sp, #32]
        ldp     x19, x20, [sp, #16]
        ldp     x29, x30, [sp], #128
        ret
.Lv_header:
        ADR_L   x0, m_header
        b       1f
.Lv_table:
        ADR_L   x0, m_table
1:      mov     x1, x19
        bl      say
        mov     x26, #1
        b       9b

// (of verify_store) the rows at x28: x2 bytes, x3 their name, w4 the CRC-32 that
// the table has for them; x27 the entry. x28 goes on to the next ones.
.Lv_rows:
        stp     x29, x30, [sp, #-48]!
        stp     x2, x3, [sp, #16]
        str     x4, [sp, #32]
        mov     x0, x20
        mov     x1, x28
        bl      window
        ldr     x1, [sp, #16]
        add     x28, x28, x1
        mov     w2, #0
        bl      crc32
        ldr     x5, [sp, #32]
        cmp     w0, w5
        b.eq    1f
        add     x26, x26, #1
        cmp     x26, #SAID_MAX
        b.hi    1f
        mov     w4, w0
        ldr     x3, [sp, #24]
        sub     x9, x27, x22
        lsr     x9, x9, #XE_SHIFT
        ldr     w10, [x21, #XS_EXPERTS]
        udiv    x1, x9, x10
        msub    x2, x1, x10, x9
        ADR_L   x0, m_store_rows
        bl      say
1:      ldr     x9, [x21, #XS_FIRST]
        ldr     x2, [x21, #XS_SIZE]
        sub     x1, x28, x9
        sub     x2, x2, x9
        ADR_L   x0, m_verified
        bl      every10
        ldp     x29, x30, [sp], #48
        ret

        .ltorg

        .section .rodata
m_usage:
        .ascii  "usage: xspack --recipe FILE [--dense FILE] [--xs0 FILE] [--xs1 FILE]\n"
        .ascii  "              [--io KIB] [--leave BYTES] < stream\n"
        .ascii  "         writes these files from the stream of scripts/xs_send.py\n"
        .ascii  "       xspack --verify [--recipe FILE] [--dense FILE] [--xs0 FILE] [--xs1 FILE]\n"
        .ascii  "              [--io KIB] [--rate MB/S]\n"
        .ascii  "         reads them back from the disk (--dense needs the recipe)\n"
        .ascii  "  --io     no larger request to the disk, one at a time (a multiple of 4 up to 4096)\n"
        .ascii  "  --rate   read no faster (0: no limit)\n"
        .asciz  "  --leave  this much stays free for users, or nothing is written\n"
m_gu:   .asciz  "gate/up"
m_down: .asciz  "down"
m_expert: .asciz "[xspack] layer %u, expert %u, %s: "
m_dense_at: .asciz "[xspack] the model's bytes at %u (%u): "
m_damaged: .asciz "damaged on the way: CRC-32 %x, the recipe has %x\n"
m_differs: .asciz "repacked here they have CRC-32 %x, the recipe has %x\n"
m_rows: .asciz  "CRC-32 %x, the recipe has %x\n"
m_store_rows: .asciz "[xspack] layer %u, expert %u, %s: CRC-32 %x, the table has %x\n"
m_mem:  .asciz  "[xspack] error: no memory\n"
m_open: .asciz  "[xspack] error: cannot open %s: errno %u\n"
m_create: .asciz "[xspack] error: cannot create %s: errno %u\n"
m_room: .asciz  "[xspack] error: %s: no room for %u bytes: errno %u\n"
m_space: .ascii "[xspack] error: %s: no room on its file system: %u bytes to write, "
        .asciz  "%u free for users, %u more when the old files are emptied, %u to be left (--leave)\n"
m_link: .asciz  "[xspack] error: %s: a link to a file that is not there\n"
m_write: .asciz "[xspack] error: %s: cannot write at %u: errno %u\n"
m_sync: .asciz  "[xspack] error: %s: the disk did not take it: errno %u\n"
m_recipe: .asciz "[xspack] error: %s: not a recipe of scripts/xs_plan.py, or damaged\n"
m_old:  .asciz  "[xspack] error: %s: it makes stores of another version: run scripts/xs_plan.py again\n"
m_nofile: .asciz "[xspack] error: the recipe has no %s\n"
m_nostream: .asciz "[xspack] error: the standard input is not a stream of scripts/xs_send.py\n"
m_other: .asciz "[xspack] error: the stream was made by another recipe\n"
m_lacks: .asciz "[xspack] error: the stream has nothing for %s (xs_send.py --only)\n"
m_read: .asciz  "[xspack] error: cannot read the stream: errno %u\n"
m_ended: .asciz "[xspack] error: the stream ends after %u of %u bytes\n"
m_count: .asciz "[xspack] error: the stream is not of the %u bytes that it says\n"
m_written: .asciz "written"
m_verified: .asciz "read back"
m_progress: .asciz "[xspack] %s: %u of %u MB, %u MB/s\n"
m_stream_ok: .asciz "[xspack] the stream: %u bytes, every CRC-32 right, %u MB/s\n"
m_done: .asciz  "[xspack] %s: %u bytes written\n"
m_cached: .asciz "[xspack] %s: no O_DIRECT here, read through the page cache\n"
m_size: .asciz  "[xspack] %s: %u bytes, the recipe has %u\n"
m_window: .asciz "[xspack] error: cannot read %u bytes at %u: errno %u (0: the file ends)\n"
m_blob: .asciz  "[xspack] %s: the bytes at %u (%u) are not the recipe's\n"
m_header: .asciz "[xspack] %s: not the header of this store, or not finished\n"
m_table: .asciz "[xspack] %s: its table is damaged, or not of these rows\n"
m_bad:  .asciz  "[xspack] %s: DAMAGED, %u parts\n"
m_dense_ok: .asciz "[xspack] %s: %u bytes, every CRC-32 right, %u MB/s\n"
m_store_ok: .asciz "[xspack] %s: %u gate/up, %u down, %u bytes, model %X, every CRC-32 right, %u MB/s\n"
n_dense: .asciz "dense file"
n_xs0:  .asciz  "xs0"
n_xs1:  .asciz  "xs1"
o_recipe: .asciz "--recipe"
o_dense: .asciz "--dense"
o_xs0:  .asciz  "--xs0"
o_xs1:  .asciz  "--xs1"
o_verify: .asciz "--verify"
o_io:   .asciz  "--io"
o_rate: .asciz  "--rate"
o_leave: .asciz "--leave"
n_here: .asciz  "."
        .balign 8
options:
        .quad   o_recipe, g_recipe, STRING
        .quad   o_dense, g_path, STRING
        .quad   o_xs0, g_path + 8, STRING
        .quad   o_xs1, g_path + 16, STRING
        .quad   o_verify, g_verify, FLAG
        .quad   o_io, g_io, 1024
        .quad   o_rate, g_rate, 1000000
        .quad   o_leave, g_leave, 1
        .quad   0
file_names: .quad n_dense, n_xs0, n_xs1

        .bss
        .balign 16
g_store: .skip  80                              // the header of the store that is read back
g_head: .skip   XH_SZ                           // the head of the stream
g_path: .skip   24                              // of the files asked for, or 0
g_fd:   .skip   24
g_direct: .skip 24                              // 1: written with O_DIRECT
g_win:  .skip   16                              // window's buffer and its size
g_recipe: .skip 8                               // its path
g_rec:  .skip   8                               // the recipe, or 0
g_verify: .skip 8
g_io:   .skip   8                               // bytes of a request at most, or 0
g_rate: .skip   8                               // bytes a second, or 0
g_due:  .skip   8                               // when it lets the next ones be read, or 0
g_leave: .skip  8
g_t0:   .skip   8
g_next: .skip   8
