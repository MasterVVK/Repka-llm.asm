// The engine's repack of experts' rows as a small shared library, for programs
// that are not written in assembler (board/netdisk.py, by Python's ctypes):
// build_xsrepack.sh links this file with the kernels into librepack.so. It
// exports one function and needs no libc.
//
// void xs_repack(const void *src x0, void *dst x1, uint64 rows x2, uint64 K x3,
// uint32 kind w4): rows rows (a multiple of 4) of K values (of 256), kind = the
// type of the expert table: 2 Q4_K, 3 IQ4_XS, 4 Q5_K. The kernels use all
// vector registers, the caller's C code wants d8 - d15 back.
        .text
        .global xs_repack
        .type   xs_repack, %function
xs_repack:
        stp     x29, x30, [sp, #-80]!
        mov     x29, sp
        stp     d8, d9, [sp, #16]
        stp     d10, d11, [sp, #32]
        stp     d12, d13, [sp, #48]
        stp     d14, d15, [sp, #64]
        cmp     w4, #3
        b.eq    1f
        b.hi    2f
        bl      repack_q4k_4x4
        b       3f
1:      bl      repack_iq4xs_4x4
        b       3f
2:      bl      repack_q5k_4x4
3:      ldp     d14, d15, [sp, #64]
        ldp     d12, d13, [sp, #48]
        ldp     d10, d11, [sp, #32]
        ldp     d8, d9, [sp, #16]
        ldp     x29, x30, [sp], #80
        ret
        .size   xs_repack, . - xs_repack
