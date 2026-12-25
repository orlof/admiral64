// -----------------------------------------------------------------------------
// plugins/gfx/hires_draw.asm — HIRES_DRAW: a TYPE_CODE primitive of the HIRES
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("HIRES_DRAW")` it into its dict.
// Call convention and memory map: plugins/gfx/gfx.inc.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"
#import "gfx.inc"

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()
* = pbase "Plugin"

lib_base:
        jsr SYS_LENTER          // +0 signature (W0 := entry = HIRES_DRAW)

// ===== HIRES_DRAW(x0=W1, y0=W2, x1=W3, y1=B0:B1, mode=B2:B3): Bresenham line ==
// mode (gfx.inc, "Draw mode"): 0 clears the line's pixels, 1 sets them, -1
// flips them. Every pixel of the line is written exactly once, so the same
// call again in flip mode puts back what was there (the same end points in
// the same order: the line from the other end may take other pixels).
//
// Port of xcb3 lib_gfx's `Draw` (single-buffer). Its three pixel writes are
// patched per mode there; a payload is read-only here, so each write tests
// the mode (B4) instead: +7 / +8 cycles a pixel in set mode. Count-driven,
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
//   B4  = mode: 0 clear, 1..$7F set, $80..$FF flip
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
        ldx #W1
        jsr SYS_ARG_INT             // W1 = x0
        jsr SYS_ARG_INT             // W2 = y0
        jsr SYS_ARG_INT             // W3 = x1
        jsr SYS_ARG_INT             // B0:B1 = y1
        jsr SYS_ARG_INT             // B2:B3 = mode; A = its low byte
        sta B4
        lda W1                      // x0 lo
        sta ARG_X0
        lda W1+1                    // x0 hi
        sta ARG_X0+1
        lda W2                      // y0
        sta ARG_Y0
        lda W3                      // x1 lo
        sta ARG_X1
        lda W3+1                    // x1 hi
        sta ARG_X1+1
        lda B0                      // y1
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

        // --- write the first point (A still = mask) ---
        ldx B4
        bmi hd_p_flip
        bne hd_p_set
        eor #$FF                     // clear: old AND NOT mask
        and (W0),y
        .byte $2C                    // (bit abs: skip the eor)
hd_p_flip:
        eor (W0),y
        .byte $2C                    // (bit abs: skip the ora)
hd_p_set:
        ora (W0),y
        sta (W0),y

        // Local relay: hd_x_major is past the relative-branch reach, so the
        // dispatch branches BACKWARD to this short JMP indirect (DLOOP holds
        // hd_x_major's address at this point — set at entry).
        bra(_past_relay)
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
        ldx B4
        bmi hd_y_flip
        beq hd_y_clr
        ora (W0),y
hd_y_put:
        sta (W0),y

        dec W2
        bne hd_y_loop
        clc                     // unified ABI: C clear = int return (value unused)
        rts
        // The other two modes, out of the loop: inline (as at the other two
        // writes) they would take the last 8 bytes of its closing branch's
        // reach.
hd_y_clr:
        eor #$FF                     // clear: old AND NOT mask
        and (W0),y
        .byte $2C                    // (bit abs: skip the eor)
hd_y_flip:
        eor (W0),y
        bra(hd_y_put)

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
        ldx B4
        bmi hd_x_flip
        bne hd_x_set
        eor #$FF                     // clear: old AND NOT mask
        and (W0),y
        .byte $2C                    // (bit abs: skip the eor)
hd_x_flip:
        eor (W0),y
        .byte $2C                    // (bit abs: skip the ora)
hd_x_set:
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
