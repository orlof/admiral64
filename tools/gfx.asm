// -----------------------------------------------------------------------------
// gfx.asm — position-independent 6510 graphics routines for the Admiral
// graphics memory config (BITMAP(TRUE)). Assembled offline by KickAssembler;
// tools/gfx_pack.py slices each routine by its label and emits the bytes as
// \xNN code strings into examples/{text,hires,mc}.admiral.
//
// CALL convention (the TYPE_CODE ABI, parser.asm _llp_code_call): CODE()
// prepends `jsr SYS_LENTER`, which leaves W0 = this routine's own entry
// address. Args (up to 5) arrive as handle addresses in W1, W2, W3, B0:B1,
// B2:B3 ($12..$1B). An inline int's value bytes live AT the handle, so (W1),0
// is the first arg's low byte; a 16-bit x is (W1),0/1. Return: C clear ->
// W0 is a 16-bit int result; C set -> W0 is a handle. These routines all
// end `clc / rts` (result ignored by the wrappers). Routines may clobber
// W0..W3 / B0..B7 / A / X / Y. They write plain RAM ($01=$34); only the SHOW
// routines bank I/O ($01=$35) to touch VIC registers.
//
// Position-independence: only relative branches internally (no JMP / no
// self-reference); all absolute addresses are FIXED targets (VIC regs, bitmap
// $E000, matrix $DC00, row table $FF40) — safe to relocate. gfx_pack.py
// VERIFIES this the same way build_plugin.py does: it assembles at three
// bases (`:base=`) and refuses any byte that depends on the load address.
//
// Memory: bitmap $E000-$FF3F, color matrix $DC00-$DFE7, row table $FF40
// (25 words: bitmap address of each char row, $E000 + r*320).
// -----------------------------------------------------------------------------

.const W0 = $10
.const W1 = $12
.const W2 = $14
.const W3 = $16
.const B0 = $18
.const B1 = $19
.const B2 = $1A
.const B3 = $1B
.const B4 = $1C
.const B5 = $1D
.const B6 = $1E
.const B7 = $1F

.const BITMAP = $E000
.const MATRIX = $DC00
.const YTBL   = $FF40

// HIRES_DRAW scratch in the free $FF72+ gap (above the 50-byte row table).
// We only need 8 bytes total: 6 for the args (read once at entry, then dead)
// and 2 for the Bresenham error term (live across the loop).
.const ARG_X0   = $FF72       // word
.const ARG_Y0   = $FF74       // byte
.const ARG_X1   = $FF75       // word
.const ARG_Y1   = $FF77       // byte
.const DERR     = $FF78       // word, signed
.const DLOOP    = $FF7A       // word — HIRES_DRAW x-loop indirect-JMP target

.var gbase = $1000
.if (cmdLineVars.containsKey("base")) .eval gbase = cmdLineVars.get("base").asNumber()
* = gbase   // arbitrary; routines are position-independent (verified by gfx_pack.py)

// ===== TEXT_SHOW: VIC -> 40x25 text, bank 0, screen $0400, charset ROM =======
TEXT_SHOW:
        inc $01                 // $34 -> $35 (I/O in)
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        ora #$03                // CIA2 bank bits = %11 -> bank 0
        sta $DD00
        lda #$15
        sta $D018               // screen $0400, charset ROM
        lda #$1B
        sta $D011               // DEN+RSEL, BMM=0 (text)
        lda #$C8
        sta $D016               // 40-col, MCM=0
        dec $01                 // $35 -> $34
        clc                     // unified ABI: C clear = int return (value unused)
        rts
TEXT_SHOW_END:

// ===== HIRES_SHOW: VIC -> mono hi-res (row table built by BITMAP(TRUE)) ====
HIRES_SHOW:
        inc $01                 // I/O in
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        and #$FC                // CIA2 bank bits = %00 -> bank 3
        sta $DD00
        lda #$78
        sta $D018               // matrix $DC00, bitmap $E000
        lda #$3B
        sta $D011               // BMM+DEN+RSEL
        lda #$C8
        sta $D016               // 40-col, MCM=0 (mono)
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
HIRES_SHOW_END:

// ===== HIRES_CLS / MC_CLS: zero the bitmap $E000-$FF3F (8000 bytes) ==========
GFX_CLS:
        lda #0
        sta W0
        lda #>BITMAP
        sta W0+1
        ldx #31                 // 31 full pages: $E000-$FEFF
        ldy #0
        lda #0
gc_pg:
        sta (W0),y
        iny
        bne gc_pg
        inc W0+1
        dex
        bne gc_pg
        ldy #0                  // tail: $FF00-$FF3F (64 bytes)
gc_tail:
        sta $FF00,y
        iny
        cpy #$40
        bne gc_tail
        clc                     // unified ABI: C clear = int return (value unused)
        rts
GFX_CLS_END:

// ===== HIRES_COLOR(fg=W1, bg=W2): fill matrix with (fg<<4)|bg ================
HIRES_COLOR:
        ldy #0
        lda (W1),y              // fg
        asl
        asl
        asl
        asl
        sta B4                  // B4 = fg<<4 (avoid clobbering W2 = bg arg)
        lda (W2),y              // bg
        and #$0F
        ora B4
        sta B4                  // B4 = color byte
        lda #0
        sta W0                  // W0 (base) is no longer needed → reuse as ptr
        lda #>MATRIX
        sta W0+1
        ldx #3                  // 3 pages: $DC00-$DEFF
        ldy #0
        lda B4
hc_pg:
        sta (W0),y
        iny
        bne hc_pg
        inc W0+1
        dex
        bne hc_pg
        ldy #0                  // tail: $DF00-$DFE7 (232 bytes)
hc_tail:
        sta $DF00,y
        iny
        cpy #$E8
        bne hc_tail
        clc                     // unified ABI: C clear = int return (value unused)
        rts
HIRES_COLOR_END:

// ===== HIRES_PLOT(x=W1 16-bit, y=W2): set the pixel bit ======================
HIRES_PLOT:
        ldy #0
        lda (W1),y              // x lo
        sta B6
        iny
        lda (W1),y              // x hi
        sta B7
        ldy #0
        lda (W2),y              // y
        sta B4
        and #$07
        sta B5                  // y & 7
        lda B4
        lsr
        lsr
        lsr                     // charrow
        asl                     // *2 (word index)
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        clc
        adc B7                  // + x_hi
        sta W0+1
        lda B6
        and #$F8
        ora B5
        tay                     // Y = (x_lo & $F8) | (y&7)
        lda B6
        and #$07
        tax                     // shift count
        lda #$80
hp_msk:
        dex
        bmi hp_set
        lsr
        bpl hp_msk              // N=0 after LSR -> always taken
hp_set:
        ora (W0),y
        sta (W0),y
        clc                     // unified ABI: C clear = int return (value unused)
        rts
HIRES_PLOT_END:

// ===== HIRES_DRAW(x0=W1, y0=W2, x1=W3, y1=B0:B1): Bresenham line =============
// Port of xcb3 lib_gfx's `Draw` (single-buffer, set-mode-only). Count-driven,
// x-major / y-major split, incremental pointer — the body fits in backward-
// branch range so no JMP-indirect / DLOOP cell is needed (and W0 — the code
// base in the new ABI — is therefore free to repurpose as the bitmap ptr).
//
// State (after args are read into scratch):
//   W0 (16-bit) = current bitmap pointer (cell-base; pixel byte = W0 + Y)
//   W1 (16-bit) = dx = |x1-x0|
//   W2 (16-bit) = loop count
//   B0  = dy = |y1-y0|   (0..199 fits in a byte unsigned)
//   B1  = Xi: $00 = right, $FF = left
//   B2  = Yi: $00 = down,  $FF = up
//   B3  = current bit mask within the cell byte
//   DERR (16-bit) = Bresenham error term
//   Y reg = current within-cell row (0..7)
HIRES_DRAW:
        // W0 = our load address. The x-major loop body AND the dispatcher-to-
        // hd_x_major distance both sit just past 127 bytes, so we use one
        // DLOOP cell + JMP-indirect for both. Save the base in B5:B6 for the
        // mid-routine recompute, and set DLOOP = hd_x_major up front.
        lda W0
        sta B5
        lda W0+1
        sta B6
        clc
        lda B5
        adc #<(hd_x_major - HIRES_DRAW)
        sta DLOOP
        lda B6
        adc #>(hd_x_major - HIRES_DRAW)
        sta DLOOP+1

        // --- read args into ARG_* scratch (then ZP regs are free to reuse) ---
        ldy #0
        lda (W1),y                  // x0 lo
        sta ARG_X0
        iny
        lda (W1),y                  // x0 hi
        sta ARG_X0+1
        ldy #0
        lda (W2),y                  // y0
        sta ARG_Y0
        lda (W3),y                  // x1 lo
        sta ARG_X1
        iny
        lda (W3),y                  // x1 hi
        sta ARG_X1+1
        ldy #0
        lda (B0),y                  // y1   (arg 4 → B0:B1 indirect)
        sta ARG_Y1

        // --- dx = |x1-x0|, Xi in {0,$FF}; dy = |y1-y0|, Yi in {0,$FF} ---
        ldx #0                       // Xi default = right
        ldy #0                       // Yi default = down

        lda ARG_X1                   // dx = x1 - x0 (16-bit)
        sec
        sbc ARG_X0
        sta W1
        lda ARG_X1+1
        sbc ARG_X0+1
        sta W1+1
        bcs hd_dx_pos                // C=1 -> x1 >= x0 (unsigned) -> dx >= 0
        dex                          // Xi = $FF (left)
        lda #1                       // dx = abs(dx)  (carry-aware 2's-comp)
        sbc W1
        sta W1
        lda #0
        sbc W1+1
        sta W1+1
hd_dx_pos:

        lda ARG_Y1                   // dy = y1 - y0 (byte unsigned via BCS)
        sec
        sbc ARG_Y0
        bcs hd_dy_pos
        dey                          // Yi = $FF (up)
        eor #$FF                     // dy = abs(dy)
        adc #1
hd_dy_pos:
        sta B0                       // B0 = dy

        stx B1                       // B1 = Xi
        sty B2                       // B2 = Yi

        // --- initial bitmap pointer in W0, Y = y0 & 7, mask in B3 ---
        lda ARG_Y0
        and #$07
        tay                          // Y = within-cell row
        eor ARG_Y0                   // A = y0 & ~7 = charrow * 8
        lsr
        lsr                          // A = charrow * 2 (byte offset into YTBL)
        tax

        clc                          // (LSR cleared C; explicit clc for clarity)
        lda ARG_X0
        and #$F8                     // x0_lo & ~7 (byte offset within row)
        adc YTBL,x
        sta W0
        lda YTBL+1,x
        adc ARG_X0+1                 // + x0_hi (carry from low add)
        sta W0+1

        lda ARG_X0
        and #$07
        tax                          // X = x0 & 7 (mask shift count)
        lda #$80
hd_mk_loop:
        dex
        bmi hd_mk_done
        lsr
        bpl hd_mk_loop               // LSR clears N -> always taken
hd_mk_done:
        sta B3                       // B3 = mask

        // --- plot the first point ---
        ora (W0),y                   // A still = mask
        sta (W0),y

        // Local relay: hd_x_major is past the relative-branch reach, so the
        // dispatch branches BACKWARD to this short JMP indirect (DLOOP holds
        // hd_x_major's address at this point — set at entry).
        clv
        bvc _past_relay
hd_x_relay:
        jmp (DLOOP)
_past_relay:

        // --- choose major axis: x-major if dx >= dy (16-bit dx vs 8-bit dy) ---
        lda W1+1
        bne hd_x_relay
        lda W1
        cmp B0
        bcs hd_x_relay

        // ===== y-major: count = dy, each step moves y; sometimes also x =====
        // (dy == 0 can't reach here — that case took the bcs hd_x_major path.)
        lda B0
        sta W2                       // W2 = count = dy (byte; W2+1 ignored)
        lsr
        sta DERR                     // err = dy/2

hd_y_loop:
        lda B2                       // Yi
        bmi hd_y_up
hd_y_down:
        iny
        cpy #8
        bcc hd_y_err                 // Y still 0..7, no cell crossing
        ldy #0
        lda W0
        adc #$3F                     // C still 1 from cpy #8 -> +$40
        sta W0
        lda W0+1
        adc #1                       // overall W0 += $0140 = +320 (next row)
        bcc hd_y_base_hi             // (won't underflow within the bitmap)
hd_y_up:
        dey
        bpl hd_y_err                 // Y still in 0..6, no cell crossing
        ldy #7
        sec
        lda W0
        sbc #$40
        sta W0
        lda W0+1
        sbc #1                       // overall W0 -= $0140
hd_y_base_hi:
        sta W0+1

hd_y_err:
        // err += dx; if err >= dy, err -= dy and step x.
        // X holds a "phantom high bit of err": 1 if the low add didn't carry
        // (err_hi stays 0), 0 if it did (err_hi went to 1). After SBC dy of
        // the low byte, DEX gives 0 in the no-carry-and-also-lo<dy case (skip
        // step-x); $FF when lo carried but lo<dy after sbc (still step-x).
        ldx #0
        lda DERR
        clc
        adc W1                       // err_lo += dx_lo
        sta DERR
        bcs hd_y_sub
        inx                          // no low-carry -> phantom hi = 1
        sec                          // restore C for the next SBC
hd_y_sub:
        sbc B0                       // tentative err_lo - dy
        bcs hd_y_step_x
        dex
        beq hd_y_plot                // no low-carry AND lo<dy -> skip step-x
hd_y_step_x:
        sta DERR                     // commit subtracted err_lo
        lda B1                       // Xi
        bmi hd_y_left
hd_y_right:
        lsr B3                       // mask >>= 1
        bcc hd_y_plot
        ror B3                       // mask wrapped -> $80 again
        lda W0
        adc #8                       // (C=0 after ROR with C=0)
        sta W0
        bcc hd_y_plot
        inc W0+1
        bne hd_y_plot                // BNE always (inc rarely lands on 0)
hd_y_left:
        asl B3                       // mask <<= 1
        bcc hd_y_plot
        rol B3                       // mask wrapped -> $01 again
        lda W0
        sbc #7                       // C=0 after ROL -> effective -8
        sta W0
        bcs hd_y_plot
        dec W0+1

hd_y_plot:
        lda B3
        ora (W0),y
        sta (W0),y

        dec W2
        bne hd_y_loop
        clc                     // unified ABI: C clear = int return (value unused)
        rts

        // ===== x-major: count = dx (16-bit), each step moves x; sometimes y =====
hd_x_major:
        // DLOOP = base + (hd_x_loop - HIRES_DRAW). The base was saved into
        // B5:B6 at entry; W0 itself has been overwritten by the bitmap ptr.
        clc
        lda B5
        adc #<(hd_x_loop - HIRES_DRAW)
        sta DLOOP
        lda B6
        adc #>(hd_x_loop - HIRES_DRAW)
        sta DLOOP+1

        lda W1                       // count = dx
        sta W2
        lda W1+1
        sta W2+1
        ora W2
        bne _xm_have_count           // dx > 0 — proceed
        clc                     // unified ABI: C clear = int return (value unused)
        rts                           // dx == 0 — single point (already plotted)
_xm_have_count:

        lda W1+1                     // err = dx / 2
        lsr
        sta DERR+1
        lda W1
        ror
        sta DERR

hd_x_loop:
        lda B1                       // Xi
        bmi hd_x_left
hd_x_right:
        lsr B3
        bcc hd_x_err
        ror B3
        lda W0
        adc #8
        sta W0
        bcc hd_x_err
        inc W0+1
        bne hd_x_err
hd_x_left:
        asl B3
        bcc hd_x_err
        rol B3
        lda W0
        sbc #7
        sta W0
        bcs hd_x_err
        dec W0+1

hd_x_err:
        // err += dy (8-bit into 16-bit DERR)
        lda DERR
        clc
        adc B0
        sta DERR
        bcc hd_x_test_dx
        inc DERR+1
hd_x_test_dx:
        // if err >= dx, err -= dx and step y
        sec
        sbc W1                       // A still = DERR (sta doesn't change A)
        tax
        lda DERR+1
        sbc W1+1
        bcc hd_x_plot                // err < dx -> no y step
        stx DERR
        sta DERR+1
        lda B2                       // Yi
        bmi hd_x_up
hd_x_down:
        iny
        cpy #8
        bcc hd_x_plot
        ldy #0
        lda W0
        adc #$3F
        sta W0
        lda W0+1
        adc #1
        bcc hd_x_base_hi
hd_x_up:
        dey
        bpl hd_x_plot
        ldy #7
        lda W0
        sbc #$40
        sta W0
        lda W0+1
        sbc #1
hd_x_base_hi:
        sta W0+1

hd_x_plot:
        lda B3
        ora (W0),y
        sta (W0),y

        // 16-bit dec count, exit when both bytes zero. (Works for count up to
        // $01FF — our dx range tops at 319 = $013F, well within this.)
        ldx W2
        bne hd_x_dec_lo
        dec W2+1
        bne hd_done                  // hi went from 1 to 0 means lo wraps next iter
hd_x_dec_lo:
        dex
        stx W2
        txa
        ora W2+1
        beq hd_done
        jmp (DLOOP)                  // body is past branch range; indirect JMP
hd_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts
HIRES_DRAW_END:

// ===== MC_SHOW: VIC -> multicolor bitmap mode (row table from BITMAP) ======
// Also sets $D021 (ink-0 / bg) to blue as a sensible default. Color RAM at
// $D800 (ink-3) is left to MC.COLOR — filling it from here would write under
// VIC bank 3's bitmap RAM where the heap also lives (RAM and color RAM share
// $D800 addresses but live on different planes selected by $01; the tests run
// without banking so the auto-fill would clobber heap handles).
MC_SHOW:
        inc $01
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        and #$FC
        sta $DD00               // bank 3
        lda #$78
        sta $D018
        lda #$3B
        sta $D011               // BMM+DEN+RSEL
        lda #$D8
        sta $D016               // 40-col, MCM=1
        lda #$06
        sta $D021               // ink-0 bg = blue
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
MC_SHOW_END:

// ===== MC_COLOR(c01=W1, c10=W2, c11=W3): matrix nibbles + color RAM ==========
MC_COLOR:
        ldy #0
        lda (W1),y              // c01
        asl
        asl
        asl
        asl
        sta B4
        lda (W2),y              // c10
        and #$0F
        ora B4
        sta B4                  // matrix byte = (c01<<4)|c10
        lda (W3),y              // c11
        and #$0F
        sta B5                  // color-RAM byte
        // fill matrix $DC00-$DFE7 (1000) with B4
        lda #0
        sta W0
        lda #>MATRIX
        sta W0+1
        ldx #3
        ldy #0
        lda B4
mcc_pg:
        sta (W0),y
        iny
        bne mcc_pg
        inc W0+1
        dex
        bne mcc_pg
        ldy #0
        lda B4
mcc_tail:
        sta $DF00,y
        iny
        cpy #$E8
        bne mcc_tail
        // fill color RAM $D800-$DBE7 (1000) with B5 (needs I/O)
        inc $01
        lda #0
        sta W0
        lda #$D8
        sta W0+1
        ldx #3
        ldy #0
        lda B5
mcc_cpg:
        sta (W0),y
        iny
        bne mcc_cpg
        inc W0+1
        dex
        bne mcc_cpg
        ldy #0
        lda B5
mcc_ctail:
        sta $DB00,y             // $DB00-$DBE7 (232 bytes)
        iny
        cpy #$E8
        bne mcc_ctail
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
MC_COLOR_END:

// ===== MC_PLOT(x=W1 0..159, y=W2, ink=W3 0..3): set the 2-bit pixel ==========
// Port of xcb3 lib_gfx's PlotMC. Byte addressing uses the same `asl; rol W0+1`
// carry trick as the hi-res routines so x_mc >= 128 doesn't lose the high
// byte. Mask + pattern are computed inline (no fixed tables in RAM).
//
//   byte_addr  = YTBL[charrow] + (x & $FC) * 2
//   Y register = y & 7                       (within-cell row)
//   pixel bit-field = bits at position (3 - (x & 3)) * 2 within the byte
MC_PLOT:
        // Read args.
        ldy #0
        lda (W1),y              // x_mc (0..159)
        sta B6
        lda (W2),y              // y    (0..199)
        sta B4
        lda (W3),y              // ink  (0..3)
        sta B7

        // Y = y & 7 (within-cell row).
        lda B4
        and #$07
        tay
        sta B5                  // save for the charrow calc

        // X = charrow * 2 (word offset into YTBL).
        lda B4
        eor B5                  // y & ~7 = charrow * 8
        lsr                     // charrow * 4
        lsr                     // charrow * 2
        tax

        // W0 = YTBL[charrow] + (x & $FC) * 2 — the column byte offset within
        // the row is up to 320, so we asl into a fresh W0+1 to capture the
        // carry, then chain the row-base add.
        lda #0
        sta W0+1
        lda B6
        and #$FC
        asl                     // (x & $FC) * 2, low byte; C = carry
        rol W0+1                // shift carry into W0+1 bit 0
        adc YTBL,x              // + row base low
        sta W0
        lda YTBL+1,x
        adc W0+1                // + row base high + previous carry
        sta W0+1

        // Shift count = (3 - (x & 3)) * 2 in {0, 2, 4, 6}.
        lda B6
        and #$03
        eor #$03
        asl
        tax

        // B6 = field mask (3 << shift), B7 = ink << shift. Both start at the
        // low end and shift left together.
        lda #$03
        sta B6
mc_sh:
        cpx #0
        beq mc_set
        asl B7
        asl B6
        dex
        bne mc_sh
mc_set:
        lda B6
        eor #$FF
        and (W0),y              // clear the 2-bit field
        ora B7                  // set ink<<shift
        sta (W0),y
        clc                     // unified ABI: C clear = int return (value unused)
        rts
MC_PLOT_END:

// ===== MC_DRAW(x0=W1, y0=W2, x1=W3, y1=B0:B1, ink=B2:B3): MC Bresenham line =
// Port of xcb3 lib_gfx's DrawMC. Same dispatcher/relay structure as
// HIRES_DRAW: the dispatcher picks x-major if dx >= dy, jumping to
// mc_x_major via a backward indirect-JMP through DLOOP (the forward distance
// is past relative-branch reach). The x-loop tail uses the same `jmp (DLOOP)`
// trick for its backward loop since the body is also too large.
//
// Pixels are 2 bits wide; the mask walks $C0 -> $30 -> $0C -> $03 -> wrap as
// x increases (right), or the reverse as x decreases (left). The lib_gfx
// trick (`lsr B4; ror B4` / `asl B4; rol B4`) reduces to lsr/asl for the
// three non-wrap cases and naturally detects the wrap via the carry chain.
//
// Scratch:
//   W0 = current pixel-byte pointer
//   W1 = dx (byte; MC x range 0..159 -> dx <= 159)
//   W2 = count (byte)
//   B0 = dy
//   B1 = Xi ($00 right, $FF left)
//   B2 = Yi ($00 down,  $FF up)
//   B3 = pattern = ink * $55  (ink replicated across all 4 fields)
//   B4 = current mask in {$C0, $30, $0C, $03}
//   B5:B6 = saved load address (for the DLOOP rebinds in each axis)
//   B7    = mask-and-pattern plot scratch
//   DERR = 16-bit Bresenham error
//   Y    = within-cell row (0..7)
MC_DRAW:
        // Save load address into B5:B6 for the in-routine recompute, set
        // DLOOP = mc_x_major up front for the dispatcher relay.
        lda W0
        sta B5
        lda W0+1
        sta B6
        clc
        lda B5
        adc #<(mc_x_major - MC_DRAW)
        sta DLOOP
        lda B6
        adc #>(mc_x_major - MC_DRAW)
        sta DLOOP+1

        // Read args into ARG_* (reuses HIRES_DRAW's scratch cells).
        ldy #0
        lda (W1),y
        sta ARG_X0
        lda (W2),y
        sta ARG_Y0
        lda (W3),y
        sta ARG_X1
        lda (B0),y
        sta ARG_Y1
        lda (B2),y                   // ink
        and #$03

        // pattern = ink replicated 4 times = ink | ink<<2 | ink<<4 | ink<<6.
        sta B3
        asl
        asl
        ora B3
        sta B3                       // bits 3-0 = ink:ink
        asl
        asl
        asl
        asl
        ora B3
        sta B3                       // bits 7-0 = ink:ink:ink:ink

        // dx = |x1-x0|, Xi in {0, $FF}.
        ldx #0
        ldy #0
        lda ARG_X1
        sec
        sbc ARG_X0
        bcs mc_dx_pos
        dex
        eor #$FF
        adc #1                       // C=0 here -> +1
mc_dx_pos:
        sta W1

        lda ARG_Y1
        sec
        sbc ARG_Y0
        bcs mc_dy_pos
        dey
        eor #$FF
        adc #1
mc_dy_pos:
        sta B0

        stx B1
        sty B2

        // Initial bitmap pointer W0, Y = y0 & 7, initial mask B4.
        lda ARG_Y0
        and #$07
        tay
        eor ARG_Y0                   // y0 & ~7 = charrow * 8
        lsr
        lsr                          // charrow * 2
        tax

        lda #0
        sta W0+1                     // for the asl/rol carry chain
        lda ARG_X0
        and #$FC
        asl                          // (x & ~3) * 2; C = old bit 7
        rol W0+1                     // carry into W0+1
        adc YTBL,x
        sta W0
        lda YTBL+1,x
        adc W0+1
        sta W0+1

        // Initial mask = $C0 >> (2 * (x0 & 3)).
        lda ARG_X0
        and #$03
        tax
        lda #$C0
mc_mk_loop:
        cpx #0
        beq mc_mk_done
        lsr
        lsr
        dex
        bne mc_mk_loop
mc_mk_done:
        sta B4

        // Plot the first point.
        and B3
        sta B7
        lda B4
        eor #$FF
        and (W0),y
        ora B7
        sta (W0),y

        // Local relay (mc_x_major is past forward branch reach).
        clv
        bvc _mc_past_relay
mc_x_relay:
        jmp (DLOOP)
_mc_past_relay:

        // Pick major axis: x-major if dx >= dy.
        lda W1
        cmp B0
        bcs mc_x_relay

        // ===== y-major: count = dy, each step moves y; sometimes also x =====
        // Body sits past relative-branch reach (~130 bytes); rebind DLOOP to
        // mc_y_loop and JMP-indirect at the tail (same trick as mc_x_loop).
        clc
        lda B5
        adc #<(mc_y_loop - MC_DRAW)
        sta DLOOP
        lda B6
        adc #>(mc_y_loop - MC_DRAW)
        sta DLOOP+1

        lda B0
        sta W2
        lsr
        sta DERR
        lda #0
        sta DERR+1

mc_y_loop:
        lda B2
        bmi mc_y_up
mc_y_down:
        iny
        cpy #8
        bcc mc_y_err
        ldy #0
        lda W0
        adc #$3F                     // C=1 from cpy #8 -> +$40
        sta W0
        lda W0+1
        adc #1
        bcc mc_y_base_hi
mc_y_up:
        dey
        bpl mc_y_err
        ldy #7
        sec
        lda W0
        sbc #$40
        sta W0
        lda W0+1
        sbc #1
mc_y_base_hi:
        sta W0+1

mc_y_err:
        // Same phantom-hi trick as HIRES_DRAW: err = byte; the test "err >= dy"
        // is done as a byte add+sub keeping a 1-bit overflow flag in X.
        ldx #0
        lda DERR
        clc
        adc W1                       // err += dx
        sta DERR
        bcs mc_y_sub
        inx
        sec
mc_y_sub:
        sbc B0                       // tentative err - dy
        bcs mc_y_step_x
        dex
        beq mc_y_plot
mc_y_step_x:
        sta DERR
        lda B1
        bmi mc_y_left
mc_y_right:
        lsr B4
        ror B4
        bcc mc_y_plot
        ror B4
        clc
        lda W0
        adc #8
        sta W0
        bcc mc_y_plot
        inc W0+1
        bne mc_y_plot
mc_y_left:
        asl B4
        rol B4
        bcc mc_y_plot
        rol B4
        sec
        lda W0
        sbc #8
        sta W0
        bcs mc_y_plot
        dec W0+1

mc_y_plot:
        lda B4
        and B3
        sta B7
        lda B4
        eor #$FF
        and (W0),y
        ora B7
        sta (W0),y

        dec W2
        beq mc_y_done
        jmp (DLOOP)
mc_y_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts

        // ===== x-major: count = dx, each step moves x; sometimes also y =====
mc_x_major:
        // DLOOP = base + (mc_x_loop - MC_DRAW). Base is in B5:B6.
        clc
        lda B5
        adc #<(mc_x_loop - MC_DRAW)
        sta DLOOP
        lda B6
        adc #>(mc_x_loop - MC_DRAW)
        sta DLOOP+1

        lda W1
        sta W2
        bne mc_x_have_count          // dx > 0 — proceed
        clc                     // unified ABI: C clear = int return (value unused)
        rts                          // dx == 0 — first point already plotted
mc_x_have_count:

        lsr                          // err = dx / 2
        sta DERR
        lda #0
        sta DERR+1

mc_x_loop:
        lda B1
        bmi mc_x_left
mc_x_right:
        lsr B4
        ror B4
        bcc mc_x_err
        ror B4
        clc
        lda W0
        adc #8
        sta W0
        bcc mc_x_err
        inc W0+1
        bne mc_x_err
mc_x_left:
        asl B4
        rol B4
        bcc mc_x_err
        rol B4
        sec
        lda W0
        sbc #8
        sta W0
        bcs mc_x_err
        dec W0+1

mc_x_err:
        // err += dy; if err >= dx, err -= dx and step y.  dx is byte (hi=0).
        lda DERR
        clc
        adc B0
        sta DERR
        bcc mc_x_test
        inc DERR+1
mc_x_test:
        sec
        sbc W1                       // A still = DERR low
        tax
        lda DERR+1
        sbc #0
        bcc mc_x_plot
        stx DERR
        sta DERR+1
        lda B2
        bmi mc_x_up
mc_x_down:
        iny
        cpy #8
        bcc mc_x_plot
        ldy #0
        lda W0
        adc #$3F
        sta W0
        lda W0+1
        adc #1
        bcc mc_x_base_hi
mc_x_up:
        dey
        bpl mc_x_plot
        ldy #7
        lda W0
        sbc #$40
        sta W0
        lda W0+1
        sbc #1
mc_x_base_hi:
        sta W0+1

mc_x_plot:
        lda B4
        and B3
        sta B7
        lda B4
        eor #$FF
        and (W0),y
        ora B7
        sta (W0),y

        dec W2
        beq mc_x_done
        jmp (DLOOP)
mc_x_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts
MC_DRAW_END:

// ===== HIRES_TEXT(col=W1, row=W2, str=W3): paint a string into the bitmap ===
// Opaque overlay using char ROM at $D000 (charset 0 — uppercase + graphics,
// matches our REPL). Each glyph byte is written verbatim into the bitmap, so
// the user's matrix-set foreground colour shows through. No double-size.
//
// Bracketed by sei/$01-flip/cli so char ROM is readable. While flipped, I/O
// is gone — the timer IRQ would mis-ack CIA1 if it fired, hence the sei.
//
// Scratch:
//   W0       = current bitmap byte (cell base, row 0). Advances by 8 per char.
//   W1       = current font byte address ($D000 + screen_code * 8).
//   W2       = STR payload pointer (advances past O_HEADER once).
//   B0       = char index (0..len-1).
//   B1       = remaining length (decremented per char so loop exit is bne).
//   B2       = scratch (saved low byte across petscii_to_screen_code split).
//   B6:B7    = PETSCII->screen offset table pointer (set once at entry).
HIRES_TEXT:
        // 1) Compute the PETSCII table address inside this blob (PI: blob can
        // live anywhere on the heap, so build the pointer from W0 = base).
        clc
        lda W0
        adc #<(_ht_petscii - HIRES_TEXT)
        sta B6
        lda W0+1
        adc #>(_ht_petscii - HIRES_TEXT)
        sta B7

        // 2) Read COL, ROW. Compute W0 = bitmap base for (col, row).
        ldy #0
        lda (W1),y                   // col (0..39)
        sta B0                       // stash col
        lda (W2),y                   // row (0..24)
        asl                           // *2 = word index into YTBL
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        sta W0+1
        // Add col * 8 to W0 (col<=39 so col*8 <=312 — must carry into hi).
        lda B0
        asl
        asl
        asl                           // A = col_lo<<3; C may be set
        bcc !+
        inc W0+1
        clc
!:
        adc W0
        sta W0
        bcc !+
        inc W0+1
!:

        // 3) Deref STR. (W3),0..1 = H_PTR; (H_PTR),0..1 = O_LEN; bytes at +2.
        ldy #0
        lda (W3),y
        sta W2
        iny
        lda (W3),y
        sta W2+1
        // Read length low byte. Long strings are truncated at 255 chars —
        // safe since a screen row is only 40 cols anyway.
        ldy #0
        lda (W2),y
        sta B1                       // remaining = O_LEN low
        // Advance W2 past O_LEN to point at first payload byte.
        lda W2
        clc
        adc #2
        sta W2
        bcc !+
        inc W2+1
!:

        // 4) Bank flip: sei; push $01; set $01=$31 (char ROM at $D000).
        sei
        lda $01
        pha
        lda #$31
        sta $01

        // 5) Bail immediately if string is empty (len=0).
        lda B1
        beq ht_done

        lda #0
        sta B0                       // char index

ht_char_loop:
        // Read PETSCII at W2[B0].
        ldy B0
        lda (W2),y
        // PETSCII -> screen code: special-case $FF (pi -> $5E), else add
        // table[top3].
        cmp #$FF
        bne ht_convert
        lda #$5E
        clv
        bvc ht_have_code                // unconditional short branch (PIC: no jmp to own label)
ht_convert:
        sta B2                       // save original PETSCII
        lsr
        lsr
        lsr
        lsr
        lsr
        tay                           // Y = top3 (0..7)
        lda (B6),y                   // table[top3] = offset
        clc
        adc B2                       // screen code = (table[top3] + petscii) mod 256
ht_have_code:

        // W1 = $D000 + screen_code * 8.
        // (A = screen_code, max $FF -> *8 = $7F8 which fits 11 bits; high byte
        // of the *8 result is in 0..7, added to $D0.)
        sta W1                        // W1 lo = screen_code (for the asl chain)
        lda #0
        sta W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        // Add $D000 to W1.
        clc
        lda W1+1
        adc #$D0
        sta W1+1

        // Render 8 byte-rows opaque: bitmap[Y] = font[Y] for Y=7..0.
        ldy #7
ht_row_loop:
        lda (W1),y
        sta (W0),y
        dey
        bpl ht_row_loop

        // Advance bitmap pointer by 8 (next cell column).
        clc
        lda W0
        adc #8
        sta W0
        bcc !+
        inc W0+1
!:

        // char index++; loop while < len.
        inc B0
        lda B0
        cmp B1
        bcc ht_char_loop

ht_done:
        pla
        sta $01
        cli
        clc                     // unified ABI: C clear = int return (value unused)
        rts

_ht_petscii:
        .byte $80, $00, $C0, $E0, $40, $C0, $80, $80
HIRES_TEXT_END:

// ===== MC_TEXT(col=W1, row=W2, str=W3, ink=B0:B1, bg=B2:B3) ================
// Same envelope as HIRES_TEXT but emits MC-shaped pixels. Each font byte is
// "shrunk" to 3 MC pixels (fields 1, 2, 3) by sampling the C64 char ROM's
// content-area bit pairs (6,5)/(4,3)/(2,1) — same algorithm as xcb3 lib_gfx.
// Field 0 is left as bg, giving each glyph a 1-MC-pixel right padding so they
// sit cleanly side-by-side. INK and BG are 2-bit values (0..3); the displayed
// colour for each comes from the standard MC palette (00=$D021, 01/10=matrix
// nibbles, 11=$D800).
//
// Scratch additions vs HIRES_TEXT:
//   B3       = ink pattern = ink * $55 (4 replicas).
//   B4       = bg pattern  = bg  * $55.
//   B5       = per-row shrunk-mask scratch.
MC_TEXT:
        // Compute PETSCII-table address.
        clc
        lda W0
        adc #<(_mt_petscii - MC_TEXT)
        sta B6
        lda W0+1
        adc #>(_mt_petscii - MC_TEXT)
        sta B7

        // BG -> pattern in B4. Do BG FIRST: it doesn't touch B3, so
        // (B2:B3) stays a valid handle pointer for the read below.
        ldy #0
        lda (B2),y
        and #$03
        sta B4
        asl
        asl
        ora B4
        sta B4
        asl
        asl
        asl
        asl
        ora B4
        sta B4

        // INK -> pattern in B3. This clobbers B3 (= high byte of the BG
        // handle pointer), which is fine — BG has already been consumed.
        lda (B0),y
        and #$03
        sta B3
        asl
        asl
        ora B3
        sta B3
        asl
        asl
        asl
        asl
        ora B3
        sta B3

        // COL, ROW into W0 = bitmap base. ROW->charrow*8 lookup; COL*8 add.
        // (MC bytes are 8 per cell same as HIRES — the doubling is only in
        // the X-pixel direction, not byte layout.)
        ldy #0
        lda (W1),y
        sta B0                       // col (we've consumed B0:B1 as INK already)
        lda (W2),y
        asl
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        sta W0+1
        lda B0
        asl
        asl
        asl
        bcc !+
        inc W0+1
        clc
!:
        adc W0
        sta W0
        bcc !+
        inc W0+1
!:

        // STR deref (same shape as HIRES_TEXT).
        ldy #0
        lda (W3),y
        sta W2
        iny
        lda (W3),y
        sta W2+1
        ldy #0
        lda (W2),y
        sta B1
        lda W2
        clc
        adc #2
        sta W2
        bcc !+
        inc W2+1
!:

        sei
        lda $01
        pha
        lda #$31
        sta $01

        lda B1
        beq mt_done

        lda #0
        sta B0                       // char index

mt_char_loop:
        ldy B0
        lda (W2),y
        cmp #$FF
        bne mt_convert
        lda #$5E
        clv
        bvc mt_have_code                // unconditional short branch (PIC: no jmp to own label)
mt_convert:
        sta B2
        lsr
        lsr
        lsr
        lsr
        lsr
        tay
        lda (B6),y
        clc
        adc B2
mt_have_code:

        sta W1
        lda #0
        sta W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        clc
        lda W1+1
        adc #$D0
        sta W1+1

        // 8 byte-rows: per-row "shrink" pairs (6,5), (4,3), (2,1) of font byte
        // into MC fields 1, 2, 3 of B5; combine with ink/bg patterns.
        ldy #7
mt_row_loop:
        lda (W1),y                   // font byte
        tax                           // save in X for re-AND
        and #$60                      // any of font bits 6,5 set?
        beq !+
        lda #$30                      // -> field 1 active
!:
        sta B5

        txa
        and #$18                      // bits 4,3?
        beq !+
        lda #$0C
!:
        ora B5
        sta B5

        txa
        and #$06                      // bits 2,1?
        beq !+
        lda #$03
!:
        ora B5
        sta B5                        // B5 = full 3-bit "ink mask" (fields 1/2/3)

        // Output byte = (mask AND ink_pattern) | (~mask AND bg_pattern).
        and B3                        // A still = mask -> ink bits at marked fields
        sta B2                        // stash combined fg portion
        lda B5
        eor #$FF
        and B4                        // bg bits at unmarked fields
        ora B2
        sta (W0),y

        dey
        bpl mt_row_loop

        clc
        lda W0
        adc #8
        sta W0
        bcc !+
        inc W0+1
!:

        inc B0
        lda B0
        cmp B1
        bcc mt_char_loop

mt_done:
        pla
        sta $01
        cli
        clc                     // unified ABI: C clear = int return (value unused)
        rts

_mt_petscii:
        .byte $80, $00, $C0, $E0, $40, $C0, $80, $80
MC_TEXT_END:
