; Point, line and box of the high resolution bitmap (lib/draw.asm, MC = 0). x is 0-511 and y 0-255, and everything outside the
; bitmap is clipped.
; A gentle line is always drawn from left to right, a steep one from bottom to top. Error f: f -= d on every step, and if the
; result is below zero, f += n and a step on the shorter axis too. Initial value (n - 1) / 2, or n / 2 when drawing from the other
; end, so the direction does not change the pixels. n of an x-major line can be over 255: then fh is the high byte of f.
; When the slope is over 0.6 and the ends are in the bitmap, an x-major line is drawn with the steep line loop too: d is then
; n - d, and when the error goes below zero, the step is in the x direction only.
; The instruction of the ink is in the code: ora (1), and (0) or eor (-1), and it stays there until the next call. Pointer sc moves
; along with p, and the color is written to every cell that gets pixels. Ink 0 does not write the color: then sta is lda.
f       = g1
fh      = g1+1
x0      = g2                    ; x0, y0 and x1, y1 consecutive (swap)
y0      = g3
dir     = g3+1                  ; $ff: gentle downwards or steep to the left
x1      = a1
y1      = a2
xmaj    = a2+1                  ; <>0: x is the longer axis, $80: with the steep line loop
acc     = t0                    ; pixels of the byte not drawn yet
d       = t1                    ; shorter axis
n       = n1                    ; longer axis
lastm   = ls                    ; pixels of the last byte
rows    = vs                    ; character row changes left
sc      = n2                    ; color
cols    = b1                    ; byte changes left
e7      = b2
tx      = idx
STAY    = $91                   ; sta (zp),y and sta (zp,x); + $20 = lda
STAX    = $81
DOWN    = $78
; pixels k (0-7) from the table, X = 8 - k: left = 0...k, rest = k+1...7
rest    = tab-1
left    = tab+7
tab     !byte $00, $01, $03, $07, $0f, $1f, $3f, $7f, $ff, $fe, $fc, $f8, $f0, $e0, $c0, $80
bits    !byte $01, $02, $04, $08, $10, $20, $40, $80

!zone plot
l_plot  jsr SYS_GFX
        lda hi,x
        and #$fe
        ora typ,x
        ora typ+1,x
        ora hi+1,x
        bne badarg
        lda lo,x
        sta x0
        lda hi,x
        sta x0+1
        lda lo+1,x
        sta y0
        inx
        inx
        jsr setpen
        lda y0
        cmp #200
        bcs .no
        lda x0+1
        beq .in
        lda x0
        cmp #<320
        bcs .no
.in     jsr adr
        lda bits,x
; pixels A to the byte and color to the cell; C is preserved
wr      eor #0
wop     ora (p),y
        sta (p),y
; color to the cell
col     stx tx
colx    ldx #0                  ; X is restored from tx
        lda gcol
cop     sta (sc,x)
        ldx tx
        rts
.no     clc
        rts
; C=0: x0 (in0) or x1 (in1) is in the bitmap
in1     ldy #x1-x0
        !byte $2c
in0     ldy #0
        lda x0,y
        cmp #<320
        lda x0+1,y
        sbc #>320
        rts

type    lda #E_TYPE
        jmp SYS_ERR
; some coordinate is not valid: SYS_ARG raises the error for it and does not return
badarg  lsr hi,x                ; x may be 256-511
        lsr hi+2,x
        ldy #0
.bad    jsr SYS_ARG
        inx
        bne .bad

; arguments X -> x0, y0, x1, y1, and continues to setpen
!zone args
args    jsr SYS_GFX
        lda hi,x
        ora hi+2,x
        and #$fe
        ora hi+1,x
        ora hi+3,x
        ora typ,x
        ora typ+1,x
        ora typ+2,x
        ora typ+3,x
        bne badarg
        lda lo,x
        sta x0
        lda hi,x
        sta x0+1
        lda lo+1,x
        sta y0
        lda lo+2,x
        sta x1
        lda hi+2,x
        sta x1+1
        lda lo+3,x
        sta y1
        inx
        inx
        inx
        inx

; ink from argument X. The ink instructions are changed only when the ink differs from the previous time
!zone pen
setpen  lda typ,x
        ora hi,x
        bne .gen
        lda lo,x
        beq .clr
        cmp #1
        beq .set
.gen    lda #INK
        jsr ink
        ldy #$49
        bcs pen
        tax
        beq .clr
.set    ldy #$09                ; ink 1
pen     cpy #$09                ; current: ora, and or eor (#)
        bne .new
        rts
.clr    ldy #$29
        bne pen
.new    sty pen+1
        sty hop
        sty yop
        sty vop
        tya
        clc
        adc #8                  ; (p),y
        sta wop
        sta xop1
        sta xop2
        ldx #0
        cpy #$29
        bne .i
        dex                     ; ink 0: pixels inverted
.i      stx wr+1
        stx xi1+1
        stx xi2+1
        stx yi+1
        txa
        eor #$ff
        sta hop+1
        txa
        and #$20
        tax                     ; $20 if the ink is 0
        ora #STAY
        sta hc
        sta yc1
        sta yc2
        eor #STAY-STAX
        sta cop
        sta xc
        txa
        eor #$b0
        sta ybr                 ; bcs, with ink 0 bcc
        txa
        eor ysh
        and #$20
        eor ysh
        sta ysh                 ; lsr or asl, with ink 0 ror or rol
        rts

; x0, y0 -> p = character cell, sc = its color, Y = row in the cell, X = 7 - pixel in the byte, C = 0
!zone adr
adr     lda #0
        sta p
        lda y0
        lsr
        lsr
        lsr
        sta p+1
        lsr
        ror p
        lsr
        ror p                   ; C=0
        adc p+1                 ; 320 * character row
        sta p+1
        lda x0
        and #$f8
        adc p
        sta p
        sta sc
        lda x0+1
        adc p+1
        sta p+1
        lsr                     ; color: same / 8
        ror sc
        lsr
        ror sc
        lsr
        ror sc                  ; C=0
        adc vscr
        sta sc+1
        lda p+1
        adc vmap
        sta p+1
        lda x0
        eor #7
        and #7
        tax
        lda y0
        and #7
        tay
        rts

; box: four lines. The corners are drawn twice. seg changes only the coordinates along the line, and swapping or
; clipping does not disturb the other parallel line
!zone box
l_box   jsr args
        lda x1+1
        pha
        lda x1
        pha
        lda y1
        pha
        lda y0
        pha
        lda x0+1
        pha
        lda x0
        pha
        lda y1
        pha
        lda y0
        sta y1
        jsr seg
        pla
        sta y0
        sta y1
        jsr seg
        pla
        sta x0
        sta x1
        pla
        sta x0+1
        sta x1+1
        pla
        sta y0
        pla
        sta y1
        jsr seg
        pla
        sta x0
        sta x1
        pla
        sta x0+1
        sta x1+1
        jmp seg

; along the line until A steps have been taken on the shorter axis. X, rows = steps on the longer one
!zone walk
walk    tay
        ldx #0
        stx rows
        stx fh
        lda f
        sec
.w      inx
        bne .i1
        inc rows
.i1     sbc d
        bcs .w
        lsr fh
        bcs .w
        adc n
        sta f
        lda #0
        rol
        and n+1
        sta fh
        lda f
        sec
        dey
        bne .w
        rts

!zone line
l_line  jsr args
seg     ldy #0                  ; Y = $ff: to the left
        sec
        lda x1
        sbc x0
        sta n
        lda x1+1
        sbc x0+1
        bcs .r
        dey
        sec
        lda x0
        sbc x1
        sta n
        lda x0+1
        sbc x1+1
.r      sta n+1
        sty dir
        ldx #0                  ; X = $ff: downwards
        lda y0                  ; C=1
        sbc y1
        bcs .u
        eor #$ff
        adc #1
        dex
.u      ldy n+1
        bne .x
        cmp n
        bcc .x
        ldy n                   ; steep: swap the ends if downwards
        sty d
        sta n
        ldy #0
        txa
        bcs .c
.x      sta d
        lda n                   ; d > 1.5 * (n - d): the row changes so often that the steep line loop is faster
        sec
        sbc d
        sta acc
        lda n+1
        sbc #0
        bne .fl
        lda acc
        lsr
        adc acc
        bcs .fl
        cmp d
        bcs .fl
        lda y0
        cmp #200
        bcs .fl
        lda y1
        cmp #200
        bcs .fl
        lda x0+1
        ora x1+1
        beq .sl
        jsr in0
        bcs .fl
        jsr in1
        bcs .fl
.sl     lda acc                 ; when the error goes below zero, the step is in the x direction only
        sta d
        ldy #$80
        txa
        bcc .c
.fl     ldy #1                  ; gentle: swap the ends if to the left
        lda dir
.c      sty xmaj
        cmp #1                  ; C=1: swap
        txa
        eor dir
        sta dir
        bcc .f
        ldx x0
        lda x1
        sta x0
        stx x1
        ldx x0+1
        lda x1+1
        sta x0+1
        stx x1+1
        ldx y0
        lda y1
        sta y0
        stx y1
.f      ldy xmaj
        beq .st
        bpl .f1
        rol                     ; the other error is n - 1 - f
        eor #1
        ror
.f1     lda n                   ; f = (n - 1 + C) / 2
        adc #$ff
        ldx n+1
        bne .f2
        clc
.f2     ror
        sta f
        lda #0
        sta fh
        tya
        bpl .xm
.yin    jmp ygo

; steep, y0 >= y1. The start is moved along the line into the bitmap, the end is met on the way (cols)
.st     lda n
        adc #$ff
        lsr
        sta f
        lda y0
        cmp #200
        bcc .y1
        lda y1
        cmp #200
        bcs .out
        lda y0
        sbc #198                ; C=0
        tax                     ; X steps up
        ldy #0
        lda f
.k      sbc d
        bcs .k1
        adc n
        iny
.k1     dex
        bne .k
        sta f
        lda #199
        sta y0
        tya                     ; x0 +- Y
        eor dir
        ldy dir
        cpy #1
        adc x0
        sta x0
        lda x0+1
        adc dir
        sta x0+1
.y1     lda x0+1
        beq .yin
        jsr in0
        bcc .yin
        lda dir
        beq .out
        jsr in1
        bcs .out
        lda x0
        sbc #<318               ; C=0: x0 - 319
        jsr walk
        stx tx
        lda y0
        sec
        sbc tx
        sta y0
        lda #<319
        sta x0
        lda #>319
        sta x0+1
        bne .yin
.out    clc
        rts

; gentle, x0 <= x1. The end is cut at the edge, and the bottom edge is met on the way (rows)
.xm     lda y0
        cmp #200
        bcc .x1
        lda y1
        cmp #200
        bcs .out
        lda y0
        sbc #198                ; C=0
        jsr walk
        txa
        clc
        adc x0
        sta x0
        lda rows
        adc x0+1
        sta x0+1
        lda #199
        sta y0
.x1     lda x1+1
        beq xgo
        jsr in1
        bcc xgo
        jsr in0
        bcs .out
        lda #<319
        sta x1
        lda #>319
        sta x1+1
; x longer axis: X = 8 - pixel in the byte, A = f. The pixels of the byte are written when the row or the byte changes
!zone xmajor
xgo     lda x1
        eor #7
        and #7
        tax
        lda left+1,x
        sta lastm
        lda x0
        and #$f8
        sta cols
        lda x1
        sec
        sbc cols
        tay
        lda x1+1
        sbc x0+1
        lsr
        tya
        ror
        lsr
        lsr
        sta cols
        jsr adr                 ; C=0
        lda cols
        bne .a1
        lda rest+2,x
        and lastm
        bcc .a2
.a1     lda rest+2,x
.a2     sta acc
        lda d
        beq .hor
        sta .l+1
        inx
        stx tx
        ldx #$69                ; adc #n
        lda n+1
        beq .n8
        ldx #$90                ; bcc .s16
        lda #.s16-.s-2
        bne .n9
.n8     lda n
.n9     stx .s
        sta .s+1
        ldx #$88                ; dey
        lda #$7f                ; upwards the edge is not met
        bit dir
        bpl .up
        tya                     ; Y is in DOWN...$7f: the same bmi works in both directions
        ora #DOWN
        tay
        lda p
        sec
        sbc #DOWN
        sta p
        bcs .dp
        dec p+1
.dp     ldx #$c8                ; iny
        lda y0
        lsr
        lsr
        lsr
        eor #$ff
        clc
        adc #25                 ; 24 - character row
.up     sta rows
        stx .dy
        jsr colx                ; X = tx
        lda f
        sec
        bcs .l

; horizontal line: edge bytes with a mask, the others whole
.hor    sty e7
        ldy cols
        beq .h1
        lda gcol
hc      sta (sc),y
        dey
        bne hc
.h1     ldy e7
        lda acc
        jsr wr                  ; C=0
        ldx cols
        bne .h3
        rts
.h2     lda (p),y
hop     ora #$ff
        sta (p),y
.h3     tya
        adc #8
        tay
        bcc .h4
        inc p+1
        clc
.h4     dex
        bne .h2
        lda lastm
        jmp wr

.s16    lsr fh                  ; n > 255
        bcs .n
        adc n
        rol fh
        sec
        bcs .s2
; step in the y direction too: pixels so far to the row
.s      adc #0
.s2     sta f
        lda acc
        and left,x
xi1     eor #0
xop1    ora (p),y
        sta (p),y
        lda acc
        and rest,x
        sta acc
.dy     dey
        bmi .row
.r      lda f                   ; C=1
        dex
        beq .e
.l      sbc #0
        bcc .s
.n      dex
        bne .l
.e      sta f                   ; the byte changes
        lda acc
xi2     eor #0
xop2    ora (p),y
        sta (p),y
        dec cols
        bmi .end
        bne .f
        lda lastm
        bcs .g                  ; C=1
.f      lda #$ff
.g      sta acc
        lda p
        adc #7
        sta p
        bcc .p1
        inc p+1
.p1     inc sc
        bne .p2
        inc sc+1
.p2     lda gcol
xc      sta (sc,x)              ; X=0
        lda f
        ldx #8
        sec
        bcs .l
; the character row changes, C=1
.row    dec rows
        bmi .end
        bit dir
        bmi .dn
        jsr upc
        bcs .rc
.dn     lda p
        adc #<319
        sta p
        lda p+1
        adc #>319
        sta p+1
        lda sc
        adc #40                 ; C=0
        sta sc
        bcc .d1
        inc sc+1
.d1     ldy #DOWN
        sec
.rc     lda acc
        beq .r                  ; no pixels left in the byte
        jsr col
        bcs .r
.end    clc
        rts

; ---- y longer axis: X = f ----
!zone ymajor
; vertical line
ver     lda yop+1
        sta vop+1
        sec
.v      lda (p),y
vop     ora #0
        sta (p),y
        dey
        bpl .v
        jsr .upcol
        bcs .v

ygo     ldx #.x-.b-2
        bit xmaj
        bpl .p
        dex                     ; .x2
        lda n+1
        beq .p
        ldx #.x3-.b-2
.p      cpx .b+1                ; the branches of the previous line are often right
        beq .pok
        stx .b+1
        lda #$88                ; dey, bpl
        ldy #$10
        cpx #.x-.b-2
        beq .q
        lda #$b0                ; bcs ysh
        ldy #ysh-.t-2
.q      sta .t
        sty .t+1
.pok    jsr adr
        lda bits,x
yi      eor #0
        sta yop+1
        lda y1
        and #7
        sta e7
        lda y1
        lsr
        lsr
        lsr
        sta rows
        lda y0
        lsr
        lsr
        lsr
        clc
        sbc rows
        sta rows
        bpl .d1
        jsr ylast
.d1     lda d
        beq ver
        sta .d+1
        lda dir
.dir    cmp #0                  ; direction of the previous line
        beq .d2
        sta .dir+1
        lda ysh                 ; lsr/asl, ror/rol
        eor #$40
        sta ysh
        lda ywr
        eor #$40
        sta ywr
.d2     bit dir
        bmi .go                 ; to the left the edge is not met
        ldx #$7f
        lda x1+1
        beq .d3
        lda x0+1
        lsr
        lda x0
        ror
        lsr
        lsr
        eor #$ff
        clc
        adc #40                 ; 39 - column
        tax
.d3     stx cols
.go     ldx f
        sec
.a      lda (p),y
yop     ora #0
        sta (p),y
        txa
.d      sbc #0
.b      bcc .x
        tax
.t      dey
        bpl .a
.u      jsr .upcol
        bcs .a
.x2     iny                     ; step in the x direction only
.x      adc n                   ; step in the x direction too
        tax
ysh     lsr yop+1
ybr     bcs .w
        sec
        dey
        bpl .a
        bmi .u
.w
ywr     ror yop+1               ; the byte changes
        sty tx
        ldy #0
        lda gcol
yc2     sta (sc),y
        ldy tx
        sec
        lda p
        bit dir
        bmi .l
        adc #7
        sta p
        bcc .r1
        inc p+1
.r1     inc sc
        bne .r2
        inc sc+1
.r2     dec cols
        bmi .end
.r3     sec
        dey
        bpl .a
        jsr up
        bcs .a
.l      sbc #8
        sta p
        bcs .l1
        dec p+1
.l1     lda sc
        bne .l2
        dec sc+1
.l2     dec sc
        jmp .r3
.end    clc
        rts

.x3     lsr fh                  ; like .x2, when n > 255
        bcs .x4
        iny
        adc n
        rol fh
        sec
.x4     tax
        bcs ysh

; Y below zero: color and previous character row. On the last row p and Y are moved so that the line ends in the same test
.upcol  iny
        lda gcol
yc1     sta (sc),y
up      dec rows
        bmi .last
upc     lda p
        sbc #<320
        sta p
        lda p+1
        sbc #>320
        sta p+1
        lda sc
        sbc #40
        sta sc
        bcs .i1
        dec sc+1
        sec
.i1     ldy #7
        rts
.last   lda rows                ; $ff: the last character row begins, $fe: it has been drawn
        lsr
        bcc .done
        jsr upc
ylast   tya
        sec
        sbc e7
        tay
        lda p
        ora e7
        sta p
        rts
.done   pla
        pla
        rts                     ; C=0
