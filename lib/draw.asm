; Common source of the libraries hires and mc. Lines: lib/hiline.asm and lib/mcline.asm
; plot(x, y, ink), line(x0, y0, x1, y1, ink), text(column, row, text, ink, background)
; hires: ink 0 erases, 1 draws, -1 inverts. mc: ink 0-3, -1 inverts. In text -1 = transparent.
!source "lib/sys.inc"
!if MC {
WIDTH   = 160
NINK    = 4
INK     = $55                   ; default ink 1
} else {
NINK    = 2
INK     = $ff
}
!zone draw
!if MC {
pats    !byte $00, $55, $aa, $ff
!source "lib/mcline.asm"
} else {
pats    !byte $00, $ff
!source "lib/hiline.asm"
}

; ink from argument X, default A. C=1: -1, C=0: A = pattern
!zone ink
ink     ldy typ,x
        beq .num
        cpy #TY_NONE
        beq .def
        lda lo,x
        and hi,x
        cmp #$ff
        beq .neg                ; C=1
.num    ldy #NINK
        jsr SYS_ARG
        tay
        lda pats,y
.def    clc
.neg    rts

; ---- text from the character generator (lower and upper case) ----
!zone text
.hi     !byte $dc, $d9, $d8, $da, $de, $db, $da, $db     ; top 3 bits of the PETSCII code -> page of the pattern
l_text  jsr SYS_GFX
        ldy #40
        jsr SYS_ARG
        sta b2                  ; column
        asl
        asl
!if MC {
        sta x0
} else {
        asl
        sta x0
        lda #0
        rol
        sta x0+1
}
        inx
        ldy #25
        jsr SYS_ARG
        asl
        asl
        asl
        sta y0
        inx
        lda typ,x
        cmp #TY_STR
        beq .str
        jmp type
.str    jsr SYS_SEQ
        inx
        lda #INK
        jsr ink
        sta t1
        ror t2                  ; bit 7: the ink is transparent
        inx
        lda #0
        jsr ink
        sta .b+1
        ldy #$50                ; bvc: transparent
        bcs .bg
        eor t1
        bit t2
        bmi .fg
        ldy #$29                ; and #(ink eor background)
        bne .set
.bg     lda #.d-.b              ; both transparent: color only
        bit t2
        bmi .set
        lda #$ff
        bne .inv
.fg     lda .b+1
        sta t1
        lda #0
.inv    sta .i+1
        lda #.t-.b
.set    sty .x
        sta .x+1
        lda #40                 ; characters at most to the end of the row
        sec
        sbc b2
        ldx n2+1
        bne .n
        cmp n2
        bcc .n
        lda n2
        beq .end
.n      sta b1                  ; adr uses b2 and n2
        jsr adr
        lda #$31                ; character generator visible. The interrupt preserves $01
        sta $01
        ldy #0
.l      sty idx                 ; character and its color
        lda (a1),y
        tax
        asl
        asl
        asl
        sta .r+1
        txa
        lsr
        lsr
        lsr
        lsr
        lsr
        tax
        lda .hi,x
        sta .r+2
        clv
        ldy #7
.r      lda $d800,y
!if MC {                        ; bit pairs 6-5, 4-3 and 2-1 -> three wide pixels
        sta t0
        lsr
        ora t0
        and #$2a
        sta t0
        lsr
        ora t0
}
.x      and #0                  ; or bvc .t
.b      eor #0
        sta (p),y
.d      dey
        bpl .r
.e      lda p
        clc
        adc #8
        sta p
        bcc .p1
        inc p+1
.p1     ldy idx
!if MC = 0 {
        lda gcol
        sta (sc),y
}
        iny
        cpy b1
        bne .l
        lda #RAMIO
        sta $01
.end    clc
        rts
.t                              ; transparent: t0 = pixels that are kept, t1 = pattern of the others
.i      eor #0
        sta t0
        lda (p),y
        eor t1
        and t0
        eor t1
        sta (p),y
        dey
        bpl .r
        bmi .e

!if MC {
; color(c0, c1, c2, c3): colors of the inks for the whole bitmap; 0 is the background
!zone color
l_color jsr SYS_GFX
        ldy #16
        jsr SYS_ARG
        pha
        inx
        jsr SYS_ARG
        asl
        asl
        asl
        asl
        sta t1
        inx
        jsr SYS_ARG
        ora t1
        sta t1
        inx
        jsr SYS_ARG
        tax
        pla
        sta $d021
        ldy vscr
        sty .s0+2
        iny
        sty .s1+2
        iny
        sty .s2+2
        sty .s3+2
        ldy #0
.l      lda t1
.s0     sta $ff00,y
.s1     sta $ff00,y
.s2     sta $ff00,y
.s3     sta $ffe8,y             ; the sprite pointers are kept
        txa
        sta $d800,y
        sta $d900,y
        sta $da00,y
        sta $dae8,y
        iny
        bne .l
        clc
        rts
}
libtab
