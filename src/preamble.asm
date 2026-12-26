// -----------------------------------------------------------------------------
// preamble / postamble — the V4' frame: a routine's own W/B register file and
// its callee-pops RS arguments.
//
//     my_routine:
//         preamble_args(H)        ; H = handle args on RS
//         ... body — owns W0..W3 / B0..B7, pushes on RS / FS as it likes ...
//         ; the result in RV (word) and/or A (byte)
//         jmp postamble
//
// Most of the kernel is frameless now (the lexer, the parser, the integer and
// float operations, the small builtins): a frame is for a routine that needs
// the register file across calls that clobber it, or the sweep below.
//
// The callee-pops contract:
//   - The caller pushes H handle args on RS before the `jsr`.
//   - postamble puts RSP back to where it was before those pushes, FSP to
//     where it was at the `jsr` and FP to the caller's frame. So the args are
//     consumed, and whatever the body left on RS or FS is swept with them —
//     a body need not balance its pushes.
//   - RV / RV2 / A (and X) pass through: they are on no stack.
//
// A word that is not a handle goes in a register the preamble leaves alone:
// A, or RV (array_insert's index). There are no FS arguments.
//
// Frame layout on FS (FRAME_SIZE = 20 bytes, FP = its base):
//   (FP, 0..15)  = the caller's W0..W3, B0..B7
//   (FP, 16..17) = target RSP = RSP at entry + 2·H
//   (FP, 18..19) = the caller's FP
// FSP at entry is FP + FRAME_SIZE: it is not stored.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

.const FRAME_SIZE = 20

// preamble_args(H) — open a frame over H handle args. The common counts are a
// 3-byte `jsr preamble_N` (entry stubs below), any other loads X itself.
.macro preamble_args(h) {
    .if (h == 0)      { jsr preamble_0 }
    else .if (h == 1) { jsr preamble_1 }
    else .if (h == 2) { jsr preamble_2 }
    else {
        ldx #h
        jsr preamble
    }
}

// -----------------------------------------------------------------------------
// A builtin's arguments on RS
//
// `_call_dispatch` (parser.asm) leaves a builtin's arguments on RS, the first
// one deepest — a method's receiver is argument 0 — and their count in ARGC.
// There is no args tuple. `preamble_call(MIN, MAX)` frames them as ARGC RS
// args (so postamble drops them) and arity-checks against [MIN, MAX],
// ERR_ARITY on a mismatch.
//
// After preamble_call:
//   W3  = RSP + 2*argc - $100: argument i is the word at (W3), ARGV_Y0 - 2*i
//   B7  = the argument count, for a body with optional arguments
//
// Helper:
//   arg_get(i, dest)              dest = argument i                  (no bounds check)
//
// W3 points into RS, which never moves: it stays valid across allocations and
// collections (and every argument is rooted there until postamble). A body
// that reuses W3 or B7 reads what it needs first. A builtin too small to be
// worth a frame takes its arguments off RS itself (args1 & co, builtins.asm).
// -----------------------------------------------------------------------------

.macro preamble_call(min, max) {
    ldx #min
    ldy #max
    jsr _preamble_call
}

// (Where the arguments are: see ARGV_Y0 in defs.asm.)

// Read argument i (a 2-byte handle) into `dest`. No bounds check — the
// arity was checked at preamble_call. `i` is a literal index 0..N-1.
// 5 bytes (LDY #imm + JSR) for W0 / W1, inline for any other ZP word.
.macro arg_get(i, dest) {
    ldy #(ARGV_Y0 - i*2)
    .if (dest == W0)      { jsr arg_get_w0 }
    else .if (dest == W1) { jsr arg_get_w1 }
    else {
        lda (W3),y
        sta dest
        iny
        lda (W3),y
        sta dest+1
    }
}

// arg_get_w0 / arg_get_w1 — the word at (W3),Y (Y = ARGV_Y0 - 2*i) into W0 /
// W1. Clobber A, Y.
// arg0_w0_deref — argument 0 into W0, then deref_W0_to_W2 (W2 = the payload,
// A:X = O_LEN). arg0_w0_push — argument 0 into W0 and onto RS.
arg0_w0_deref:
    ldy #ARGV_Y0
    jsr arg_get_w0
    jmp deref_W0_to_W2

arg0_w0_push:
    ldy #ARGV_Y0
    jsr arg_get_w0
    jmp rs_push_w0

arg_get_w0:
    lda (W3),y
    sta W0
    iny
    lda (W3),y
    sta W0+1
    rts

arg_get_w1:
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1
    rts

// -----------------------------------------------------------------------------
// preamble_{2,1,0} — entry stubs for the three common counts: a `.byte $2C`
// (BIT abs) chain, each entry skipping the `ldx` of the ones below it. The
// BIT operands are $01A2 / $00A2: plain RAM.
// -----------------------------------------------------------------------------
preamble_2:
    ldx #2
    .byte $2C
preamble_1:
    ldx #1
    .byte $2C
preamble_0:
    ldx #0
    // falls through

// -----------------------------------------------------------------------------
// preamble — carve a frame on FS and save the caller's state in it.
//   in:  X = the handle arg count (the caller pushed that many on RS)
//   out: FP = FSP = the frame.
//   clobbers: X, Y. A, RV and RV2 are the caller's still (A: a byte argument;
//   RV: a word argument). Y at entry means nothing — FS arguments are gone;
//   a plugin reaches this through SYS_PREAMBLE.
//
// The frame is written through FSP while FP is still the caller's, so nothing
// waits on the HW stack but A.
// -----------------------------------------------------------------------------
preamble:
    pha
    lda #FRAME_SIZE
    jsr fs_carve                 // FSP -= 20, or ERR_STACK (keeps X)
    txa
    asl
    clc
    adc RSP
    ldy #16
    sta (FSP),y                  // target RSP = RSP + 2·H
    iny
    lda RSP+1
    adc #0
    sta (FSP),y
    iny
    lda FP
    sta (FSP),y                  // the caller's FP
    iny
    lda FP+1
    sta (FSP),y
    lda FSP
    sta FP
    lda FSP+1
    sta FP+1
    ldy #15
!:
    lda $0010,y                  // W0..W3, B0..B7
    sta (FP),y
    dey
    bpl !-
    pla
    rts

_pre_overflow:
    jmp panic_stack

// -----------------------------------------------------------------------------
// The stack guards. Every byte FS gives out in bulk comes from fs_carve:
//
// fs_carve — FSP -= A (0..255), ERR_STACK if that is below fs_floor. Nothing
//   is written: the caller fills the block. The frame (preamble), the lexer's
//   snapshot (lexer_save: one per loop and per call) and the HW-stack spill of
//   a function call take their room here.
// fs_check — ERR_STACK if FSP is below fs_floor.
// rs_check — the same for RSP and rs_floor.
//   All three clobber A, Y and keep X.
//
// Neither floor is the end of its stack: fs_floor is FS_MARGIN above the base
// of the task's block, rs_floor RS_MARGIN above the end of RS (task.asm
// _tb_set_floor). The margins are for the pushes that are not checked one by
// one — rs_push, fs_push — between two checks: RS is polled per item of a
// sequence being collected (_item_push) and per call (_llp_str_call); on FS
// such pushes are a few words per builtin call being parsed, a nesting the
// HW stack bounds. A TYPE_CODE payload's locals (pic.inc locals_alloc, up to
// 255 bytes, no check of their own) get their room from the dispatcher
// (_llp_code_call) before the call.
// One routine for both stacks: rs_floor follows fs_floor as RSP follows FSP.
// -----------------------------------------------------------------------------
rs_check:
    ldy #2
    bne _chk                     // (always)
fs_carve:
    eor #$FF
    sec
    adc FSP                      // FSP - A: carry = no borrow
    sta FSP
    bcs fs_check
    dec FSP+1
fs_check:
    ldy #0
_chk:
    lda FSP+1,y
    cmp fs_floor+1,y
    bcc _pre_overflow
    bne !+
    lda FSP,y
    cmp fs_floor,y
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
    ldy #0                    // (MIN = MAX = 0)
_preamble_call:
    // SMC the immediate operands of the two cmp instructions below with MIN/MAX.
    stx _pcs_min_imm + 1
    sty _pcs_max_imm + 1

    // The V4' frame: the ARGC arguments on RS are its RS args, so postamble
    // takes them off.
_pcs_argc:
    ldx #$00                  // SMC: ARGC ← the caller (_call_dispatch)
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
// postamble — restore the caller's state and return to the routine's caller.
//   in:  FP = the frame preamble made; RV / A hold the results.
//   out: W0..W3, B0..B7, FP as the caller had them; RSP as before its arg
//        pushes; FSP as at the `jsr` (FP + FRAME_SIZE).
//   clobbers: Y. A and X pass through (a byte result, an A:X pair).
//
// FSP is put back before the caller's FP is read from the frame — two bytes
// that are then below FSP. Nothing can push between: the interrupt handlers
// use the HW stack only, and a task switch happens at a yield point.
// -----------------------------------------------------------------------------
postamble:
    pha
    ldy #15
!:
    lda (FP),y
    sta $0010,y
    dey
    bpl !-
    ldy #16
    lda (FP),y
    sta RSP
    iny
    lda (FP),y
    sta RSP+1
    clc
    lda FP
    adc #FRAME_SIZE
    sta FSP
    lda FP+1
    adc #0
    sta FSP+1
    iny
    lda (FP),y                   // the caller's FP: lo waits while hi is read
    pha
    iny
    lda (FP),y
    sta FP+1
    pla
    sta FP
    pla
    rts

// -----------------------------------------------------------------------------
// postamble_set_rv_uint16 — tail helper: RV = a new INT from A:X (lo:hi,
// 0..65535: a length, a count, an address), then postamble.
// (A frameless builtin ends in alloc_int_a / _ax / _sa / _b0 itself.)
// -----------------------------------------------------------------------------
postamble_set_rv_uint16:
    jsr alloc_int_ax
    jmp postamble
