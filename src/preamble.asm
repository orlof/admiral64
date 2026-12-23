// -----------------------------------------------------------------------------
// preamble / postamble — per-routine save/restore of the ZP register file AND
// both stacks' "target" pointers.
//
// Every user-facing routine:
//     my_routine:
//         preamble_args(H, N)     ; H = handle args on RS, N = non-handle args on FS
//         ... body — freely uses W/B regs, rs_push/fs_push, calls sub-routines ...
//         ; write result to RV (word) and/or A (byte) before exit
//         jmp postamble
//
// The callee-pops contract (symmetric for RS and FS):
//   - Caller pushes H handle args onto RS and N non-handle args onto FS before
//     the `jsr`. Pushes need not be balanced — postamble handles cleanup.
//   - Callee's postamble restores RSP, FSP, and FP to the values they held
//     immediately BEFORE the caller pushed any args. So:
//       * Caller-pushed args are consumed.
//       * Any `rs_push` / `fs_push` the callee did in its body is also swept.
//       * RV / A survive (they're not on any stack).
//
// Frame layout on FS (22 bytes, grows down, FP = base):
//   (FP, 0..15)  = saved W0..W3, B0..B7
//   (FP, 16..17) = target_RSP = RSP_at_entry + 2·H   (pre-arg-push RSP)
//   (FP, 18..19) = saved caller's FP
//   (FP, 20..21) = target_FSP = FSP_at_entry + 2·N   (pre-arg-push FSP)
//   (FP, 22..)   = caller-pushed non-handle args (accessed via fs_peek_arg)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// Convenience macro for call sites. Sets X = handle_count, Y = nonhandle_count,
// then jumps into `preamble`. The three most common signatures — (0,0),
// (1,0), (2,0) — collapse to a 3-byte `jsr preamble_N_0` against shared
// entry stubs (defined below); other shapes still expand inline.
.macro preamble_args(h, n) {
    .if (n == 0 && h == 0) { jsr preamble_0_0 }
    else .if (n == 0 && h == 1) { jsr preamble_1_0 }
    else .if (n == 0 && h == 2) { jsr preamble_2_0 }
    else {
        ldx #h
        ldy #n
        jsr preamble
    }
}

// -----------------------------------------------------------------------------
// Calling convention v3 — a builtin's arguments on RS
//
// `_call_dispatch` (parser.asm) leaves a builtin's arguments on RS, the first
// one deepest — a method's receiver is argument 0 — and their count in ARGC.
// There is no args tuple. `preamble_call(MIN, MAX)` frames them as ARGC RS
// args (so postamble drops them) and arity-checks against [MIN, MAX],
// ERR_ARITY on a mismatch.
//
// After preamble_call:
//   W3  = RSP + 2*argc - $100: argument i is the word at (W3), ARGV_Y0 - 2*i
//   B7  = the argument count, for arg_get_or's fallback checks
//
// Helpers:
//   arg_get(i, dest)              dest = argument i                  (no bounds check)
//   arg_get_or(i, fallback, dest) dest = argument i if i < count, else fallback
//
// W3 points into RS, which never moves: it stays valid across allocations and
// collections (and every argument is rooted there until postamble). A body
// that reuses W3 or B7 reads what it needs first. A kernel routine that calls
// an impl directly pushes the arguments and sets ARGC itself (`_str_w0`).
// -----------------------------------------------------------------------------

.macro preamble_call(min, max) {
    ldx #min
    ldy #max
    jsr _preamble_call
}

// (Where the arguments are: see ARGV_Y0 in defs.asm.)

// Read argument i (a 2-byte handle) into `dest`. No bounds check — caller
// must have arity-checked at preamble_call. `i` is a literal index 0..N-1.
//
// Compiles to a 5-byte sequence (LDY #imm + JSR helper) for the common ZP
// destinations, falling back to inline for unusual targets. The shared
// helpers live in stacks.asm so they're available wherever arg_get is used.
.macro arg_get(i, dest) {
    ldy #(ARGV_Y0 - i*2)
    .if (dest == W0)      { jsr arg_get_w0 }
    else .if (dest == W1) { jsr arg_get_w1 }
    else .if (dest == W2) { jsr arg_get_w2 }
    else .if (dest == RV) { jsr arg_get_rv }
    else {
        lda (W3),y
        sta dest
        iny
        lda (W3),y
        sta dest+1
    }
}

// Read argument i if i < arg_count, else load constant `fallback` (a static
// handle label). Used for optional positional args (e.g., `dict.get(key,
// default=NONE)`).
.macro arg_get_or(i, fallback, dest) {
    lda B7
    cmp #(i + 1)
    bcc !default+
    ldy #(ARGV_Y0 - i*2)
    lda (W3),y
    sta dest
    iny
    lda (W3),y
    sta dest+1
    jmp !done+
!default:
    lda #<fallback
    sta dest
    lda #>fallback
    sta dest+1
!done:
}

// -----------------------------------------------------------------------------
// preamble_{0,1,2}_0 — shared entry stubs for the three most common
// preamble_args signatures. Each loads X=H, Y=0, then falls through to
// preamble. The chain uses the classic `.byte $2C` (BIT abs) trick so each
// upper entry skips the LDX of the entries below it without taking a real
// branch — three entry points in 13 bytes total. The BIT operands resolve
// to ZP+stack-page reads ($00A2/$01A2/$02A2), which are always safe RAM.
// -----------------------------------------------------------------------------
preamble_2_0:
    ldx #2
    .byte $2C            // BIT abs — eats `ldx #1` of preamble_1_0
preamble_1_0:
    ldx #1
    .byte $2C            // BIT abs — eats `ldx #0` of preamble_0_0
preamble_0_0:
    ldx #0
    ldy #0
    // falls through into preamble

// -----------------------------------------------------------------------------
// preamble — carve a new frame on FS and save caller state.
//   in:  X = handle arg count (caller pushed H handles on RS)
//        Y = non-handle arg count (caller pushed N words on FS)
//   out: FP -> new frame base; FSP advanced; target pointers and saved FP
//        populated.
//   clobbers: A, X, Y. RV preserved (not touched).
// -----------------------------------------------------------------------------
preamble:
    pha                       // save A (may be byte arg)

    // Push caller's FP high+low to HW stack for later retrieval.
    lda FP+1
    pha
    lda FP
    pha

    // Compute target_FSP = FSP + 2·Y; push hi/lo to HW stack.
    tya
    asl
    clc
    adc FSP
    tay                       // Y = target_FSP_lo (temp)
    lda FSP+1
    adc #0
    pha                       // HW: target_FSP_hi
    tya
    pha                       // HW:   target_FSP_lo (on top of _hi)

    // Carve 22-byte frame: FSP -= 22.
    sec
    lda FSP
    sbc #22
    sta FSP
    bcs !+
    dec FSP+1
!:
    // FP = FSP — new frame base.
    lda FSP
    sta FP
    lda FSP+1
    sta FP+1

    // FS overflow guard: the frame must not run below this task's FS floor
    // (fs_floor, task.asm — the switch images and the handle table sit
    // under it). error_handler resets the HW stack, so the five bytes
    // pushed above need no cleanup.
    cmp fs_floor+1
    bcc _pre_overflow
    bne !+
    lda FP
    cmp fs_floor
    bcc _pre_overflow
!:

    // Save W0..W3, B0..B7 (16 bytes at $0010..$001F) into (FP, 0..15).
    ldy #15
!loop:
    lda $0010,y
    sta (FP),y
    dey
    bpl !loop-

    // target_RSP = RSP + 2·X (X = handle arg count).
    txa
    asl
    clc
    adc RSP
    ldy #16
    sta (FP),y
    lda RSP+1
    adc #0
    iny
    sta (FP),y

    // Pull target_FSP lo/hi from HW stack, store at (FP, 20..21).
    ldy #20
    pla                       // target_FSP_lo
    sta (FP),y
    iny
    pla                       // target_FSP_hi
    sta (FP),y

    // Pull caller's FP lo/hi from HW stack, store at (FP, 18..19).
    ldy #18
    pla                       // caller_FP_lo
    sta (FP),y
    iny
    pla                       // caller_FP_hi
    sta (FP),y

    pla                       // restore A
    rts
_pre_overflow:
    jmp panic_stack

// fs_check — ERR_STACK if FSP has gone below fs_floor. For the few places
// that take more than a frame's worth of FS without a preamble (the HW-stack
// spill of a function call). Clobbers A.
fs_check:
    lda FSP+1
    cmp fs_floor+1
    bcc _pre_overflow
    bne !+
    lda FSP
    cmp fs_floor
    bcc _pre_overflow
!:
    rts

// -----------------------------------------------------------------------------
// _preamble_call — back end for the `preamble_call(MIN, MAX)` macro.
//
//   in:  X = MIN, Y = MAX. ARGC = the argument count, the arguments on RS
//        (the first one deepest; a method's receiver is argument 0).
//   out: standard V4' frame established (the arguments are its RS args:
//        consumed at postamble); W3 = the argument base (arg_get / ARGV_Y0),
//        B7 = the count.
//        Panics ERR_ARITY if count not in [MIN, MAX].
//   clobbers: A, X, Y, W0..W3, B7. (Only the body's view of registers matters
//             — preamble.s frame already saved the caller's W/B.)
// -----------------------------------------------------------------------------
preamble_call_0_0:               // a builtin that takes no arguments
    ldx #0
    ldy #0
_preamble_call:
    // SMC the immediate operands of the two cmp instructions below with MIN/MAX.
    stx _pcs_min_imm + 1
    sty _pcs_max_imm + 1

    // The V4' frame: the ARGC arguments on RS are its RS args, so postamble
    // takes them off.
_pcs_argc:
    ldx #$00                  // SMC: ARGC ← the caller (_call_dispatch)
    ldy #0
    jsr preamble

    // W3 = RSP + 2*count - 2 - ARGV_Y0: argument i at (W3), ARGV_Y0 - 2*i.
    // (ARGV_Y0 = $FE: + 2*count, then one page down.)
    .errorif ARGV_Y0 != $FE, "_preamble_call: W3 = RSP + 2*argc - $100"
    lda ARGC
    asl
    clc
    adc RSP
    sta W3
    lda RSP+1
    adc #$FF                  // + carry - 1
    sta W3+1

    // Cache count in B7.
    lda ARGC
    sta B7

_pcs_min_imm:
    cmp #$00                  // SMC: cmp #min  ← X at entry
    bcc _pcs_panic            // count < min → panic
_pcs_max_imm:
    cmp #$00                  // SMC: cmp #max  ← Y at entry
    beq _pcs_done             // count == max → ok
    bcs _pcs_panic            // count > max → panic
_pcs_done:
    rts

// ARGC — the argument count of the builtin call under way: written by the
// caller just before it jumps to the implementation, read once by
// _preamble_call. (No yield point lies between, so one cell serves all tasks;
// a builtin entry may clobber any register before its preamble_call.)
.label ARGC = _pcs_argc + 1

_pcs_panic:
    jmp panic_arity

// -----------------------------------------------------------------------------
// preamble_call_1_1_w0 — common opener for 1-arg builtins:
//     preamble_call(1, 1); arg_get(0, W0)
// Tail-jumps into arg_get_w0 so its rts returns to the builtin's body.
//
// preamble_call_1_1_w0 also returns A = the argument's type tag (Y = H_TYPE).
//
// preamble_call_2_2_w0_w1 — common opener for 2-arg builtins:
//     preamble_call(2, 2); arg_get(0, W0); arg_get(1, W1)
// -----------------------------------------------------------------------------
preamble_call_1_1_w0:
    ldx #1
    ldy #1
    jsr _preamble_call
    ldy #ARGV_Y0
    jsr arg_get_w0
    ldy #H_TYPE                  // most callers dispatch on the type next
    lda (W0),y
    rts

preamble_call_2_2_w0_w1:
    ldx #2
    ldy #2
    jsr _preamble_call
    ldy #ARGV_Y0
    jsr arg_get_w0
    ldy #ARGV_Y0 - 2
    jmp arg_get_w1

// -----------------------------------------------------------------------------
// postamble_return_{true,false,none} — labeled tail entries that load the
// matching static handle into A/X and fall through to postamble_set_rv_ax.
// The first two entries use `bne postamble_set_rv_ax` to skip the trailing
// entries; the BNE is always taken because `ldx #>HANDLE` clears Z whenever
// the handle's hi byte is non-zero (statics live well above page $00, so
// this holds for every reachable build layout).
//
// A call site that returns one of these handles becomes a 3-byte
//     jmp postamble_return_<x>
// instead of the 7-byte
//     lda #<H ; ldx #>H ; jmp postamble_set_rv_ax.
//
// postamble_set_rv_ax — generic tail helper for any non-handle-specific
// return. Caller passes A = lo, X = hi. Falls through into postamble.
// -----------------------------------------------------------------------------
postamble_return_true:
    lda #<TRUE
    ldx #>TRUE
    bne postamble_set_rv_ax  // always taken (hi != 0)
postamble_return_missing:
    lda #<MISSING
    ldx #>MISSING
    bne postamble_set_rv_ax  // always taken (hi != 0)
postamble_return_false:
    lda #<FALSE
    ldx #>FALSE
    bne postamble_set_rv_ax  // always taken (hi != 0)
postamble_return_none:
    lda #<NONE
    ldx #>NONE
postamble_set_rv_ax:
    sta RV
    stx RV+1
    jmp postamble

// postamble_peek_rv — read top of RS into RV (without popping), then fall
// through. Saves 3 bytes per use vs `rs_peek(RV) ; jmp postamble`.
postamble_peek_rv:
    jsr rs_peek_rv
    jmp postamble

// postamble_pop_rv — pop top of RS into RV, then fall through to postamble.
// Saves 3 bytes per use vs `rs_pop(RV) ; jmp postamble`.
postamble_pop_rv:
    jsr rs_pop_rv
    jmp postamble

// postamble_arg0_rv — write the call's first arg into RV, then fall through.
// Saves 5 bytes per use vs `arg_get(0, RV) ; jmp postamble`.
postamble_arg0_rv:
    ldy #ARGV_Y0
    jsr arg_get_rv          // A is left in arg-deref's terminal state, but
                            // arg0_rv callers consume RV — the byte return
                            // bag below pha's whatever lands here.

// postamble_a_ff / _one / _zero — load a byte constant into A and fall through
// to postamble. Used by val_eq / val_cmp / val_truthy to return $FF / $01 / $00
// as a byte. The .byte $2C is `BIT abs` — it consumes the next 2 bytes (the
// following `lda #N` opcode + operand) as a harmless absolute-address read,
// leaving A untouched, so each upstream entry skips the lower entries.
postamble_a_ff:
    lda #$FF
    .byte $2C
postamble_a_one:
    lda #1
    .byte $2C
postamble_a_zero:
    lda #0

// -----------------------------------------------------------------------------
// postamble — restore caller state and return.
//   in:  FP -> current frame (as set by preamble); RV / A hold return values.
//   out: W0..W3, B0..B7 restored; RSP, FSP, FP restored to pre-args-push
//        values; rts to the routine's caller.
//   clobbers: Y. (A preserved so byte returns survive.)
// -----------------------------------------------------------------------------
postamble:
    pha                       // save A (may be byte return)

    // Restore W0..W3, B0..B7 from (FP, 0..15).
    ldy #15
!loop:
    lda (FP),y
    sta $0010,y
    dey
    bpl !loop-

    // Restore RSP from (FP, 16..17).
    ldy #16
    lda (FP),y
    sta RSP
    iny
    lda (FP),y
    sta RSP+1

    // Read target_FSP (FP, 20..21) and caller's FP (FP, 18..19) onto HW
    // stack; FP itself will be clobbered by the restore, so we stage first.
    ldy #20
    lda (FP),y
    pha                       // HW: target_FSP_lo
    iny
    lda (FP),y
    pha                       // HW: target_FSP_hi

    ldy #18
    lda (FP),y
    pha                       // HW: caller_FP_lo
    iny
    lda (FP),y
    pha                       // HW: caller_FP_hi

    // Restore FP = caller's FP.
    pla                       // caller_FP_hi
    sta FP+1
    pla                       // caller_FP_lo
    sta FP

    // Restore FSP = target_FSP.
    pla                       // target_FSP_hi
    sta FSP+1
    pla                       // target_FSP_lo
    sta FSP

    pla                       // restore A
    rts

// -----------------------------------------------------------------------------
// postamble_set_rv_int_b0 — tail helper that allocates a 1-byte TYPE_INT
// holding the value in B0, points RV at it, and runs postamble. Used by every
// builtin whose return shape is "wrap a single byte as an INT" (builtin_len,
// builtin_type, builtin_ord positive case, builtin_int from BOOL, etc.).
//
// Caller: stash the byte in B0, then `jmp postamble_set_rv_int_b0`.
//
// postamble_set_rv_uint8_b0 — same idea but B0 is unsigned 0..255: bytes
// 128..255 land in a 2-byte INT with high byte 0 so the result stays
// non-negative. Used by builtin_ord and builtin_peek.
// -----------------------------------------------------------------------------
// Unsigned 0..255 → inline int (high 24 bits zero, always non-negative).
postamble_set_rv_uint8_b0:
    lda B0
    sta W2
    lda #0
    sta W2+1
    sta W3
    sta W3+1
    jsr alloc_inline_int
    jmp postamble
// Signed -128..127 → inline int (sign-extend B0 to 32 bits).
postamble_set_rv_int_b0:
    lda B0
    sta W2
    lda #0
    sta W2+1
    sta W3
    sta W3+1
    lda B0
    bpl _psib_alloc
    lda #$FF
    sta W2+1
    sta W3
    sta W3+1
_psib_alloc:
    jsr alloc_inline_int
    jmp postamble
// W2:W3 (lo16:hi16) already holds the 32-bit value → inline int.
postamble_set_rv_int32:
    jsr alloc_inline_int
    jmp postamble
