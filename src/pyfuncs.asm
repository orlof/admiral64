; ================= ready-made bytecode functions =================
; nparams, other locals, code
!macro a16 .a { !word .a - * }
py_min  !byte 1, 2
        !byte OP_ldl, 0, OP_iter, OP_forr
        +a16 .minerr
        !byte OP_stl, 1, OP_pop3, OP_ldl, 0, OP_iter
.min1   !byte OP_forr
        +a16 .minx
        !byte OP_stl, 2, OP_ldl, 2, OP_ldl, 1, OP_cjss, 1
        +a16 .min1
        !byte OP_ldl, 2, OP_stl, 1, OP_jmp
        +a16 .min1
.minx   !byte OP_ldl, 1, OP_ret
.minerr !byte OP_pnone, OP_raise, E_VALUE
py_max  !byte 1, 2
        !byte OP_ldl, 0, OP_iter, OP_forr
        +a16 .minerr
        !byte OP_stl, 1, OP_pop3, OP_ldl, 0, OP_iter
.max1   !byte OP_forr
        +a16 .minx
        !byte OP_stl, 2, OP_ldl, 2, OP_ldl, 1, OP_cjss, 2
        +a16 .max1
        !byte OP_ldl, 2, OP_stl, 1, OP_jmp
        +a16 .max1
py_sum  !byte 1, 1
        !byte OP_pushi8, 0, OP_stl, 1, OP_ldl, 0, OP_iter
.sum1   !byte OP_forr
        +a16 .minx
        !byte OP_ldl, 1, OP_add, OP_stl, 1, OP_jmp
        +a16 .sum1
py_sorted
        !byte 1, 0
        !byte OP_ldl, 0, OP_list, 1, OP_dup, OP_meth, T_SORT-T_METH0, 0, OP_pop, OP_ret
py_enum !byte 1, 3
        !byte OP_mk, TY_LIST, 0, OP_stl, 1, OP_pushi8, 0, OP_stl, 2, OP_ldl, 0, OP_iter
.enum1  !byte OP_forr
        +a16 .minx
        !byte OP_stl, 3, OP_ldl, 1, OP_ldl, 2, OP_ldl, 3, OP_mk, TY_TUPLE, 2, OP_lapp0, OP_pop
        !byte OP_ldl, 2, OP_addk, 1, OP_stl, 2, OP_jmp
        +a16 .enum1

