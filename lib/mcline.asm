; Point, line and box of the multicolor bitmap (lib/draw.asm, MC = 1). Coordinates are 0-255, and everything outside the bitmap is
; clipped.
; A line is always drawn from bottom to top. Error f: f -= d on every step, and if the result is below zero, f += n and a step on
; the shorter axis too. Initial value (n - 1) / 2, or n / 2 when drawing from the other end, so the direction does not change the
; pixels: they are the same as in a line of hires.
; The same loop goes right and left: to the left the masks of the pixels in a byte are in reverse order, and only the byte change
; differs (ydir, xdir: branch length 0 or LEFT).
; The masks of a y-major line stay in the instructions and change only when the ink or the direction changes (.key).
; In the loops C = 1 always before sbc and before moving p.
f       = g1
d       = g1+1                  ; shorter axis
n       = idx                   ; longer axis
x1      = g2
y1      = g2+1
x0      = g3
y0      = g3+1
rows    = b1                    ; character row or byte changes left
e7      = b2
m       = n2                    ; mask
xmaj    = n2+1                  ; x is the longer axis: length of the line, otherwise 0
p2      = a1                    ; every other byte of a horizontal line
start   = n1                    ; position of the first pixel in the table
po      = ls                    ; ink: byte = (byte or po) eor pc, when all four pixels are drawn
pc      = vs
am      = a1                    ; and for pixel k (4 + 4 bytes): (byte or am+k) eor bm+k
bm      = t0
aq      = g2                    ; likewise for pixel pairs 0-1 and 2-3, when x is the longer axis (in place of the ends)
bq      = g3
at      = m                     ; and for pixels 0-2
bt      = xmaj
LEFT    = 10
masks   !byte $c0, $30, $0c, $03        ; to the right
rmask   !byte $c0, $f0, $fc             ; overlapping: rmask, lmask and, LEFT bytes away, the masks to the left
lmask   !byte $ff, $3f, $0f, $03, $0c, $30, $c0

type    lda #E_TYPE
        jmp SYS_ERR
badarg  ldy #0                  ; one of them is not 0-255: SYS_ARG raises the error for it and does not return
.bad    jsr SYS_ARG
        inx
        bne .bad

; arguments X -> x0, y0, x1, y1, ink
!zone args
args    jsr SYS_GFX
        lda typ,x
        ora typ+1,x
        ora typ+2,x
        ora typ+3,x
        ora hi,x
        ora hi+1,x
        ora hi+2,x
        ora hi+3,x
        bne badarg
        lda lo,x
        sta x0
        lda lo+1,x
        sta y0
        lda lo+2,x
        sta x1
        lda lo+3,x
        sta y1
        inx
        inx
; ink from argument X+2 -> po, pc
setpen  inx
        inx
        lda typ,x
        ora hi,x
        bne .gen
        lda lo,x
        cmp #NINK
        bcs .gen
        tax
        lda pats,x
.set    ldy #$ff
.st     sty po
        eor #$ff
        sta pc
        rts
.gen    lda #INK
        jsr ink
        bcc .set
        ldy #0                  ; -1 inverts
        tya
        beq .st

!zone plot
l_plot  jsr SYS_GFX
        lda typ,x
        ora typ+1,x
        ora hi,x
        ora hi+1,x
        bne badarg
        lda lo,x
        sta x0
        lda lo+1,x
        sta y0
        jsr setpen
        lda x0
        cmp #WIDTH
        bcs none
        lda y0
        cmp #200
        bcs none
        jsr adr
        lda masks,x
; pixels of the byte by mask A or m
partm   sta m
part    lda (p),y
        ora po
        eor pc
        eor (p),y
        and m
        eor (p),y
        sta (p),y
none    clc
        rts

; box: horizontal and vertical lines for the edges that are in the bitmap. The corners are drawn twice as in hires
!zone box
l_box   jsr args
        lda x0
        cmp x1
        bcc .x
        ldx x1
        stx x0
        sta x1
.x      lda y0                  ; y0 = bottom edge
        cmp y1
        bcs .y
        ldx y1
        stx y0
        sta y1
.y      lda x0
        cmp #WIDTH
        bcs none
        lda y1
        cmp #200
        bcs none
        lda x1
        pha
        cmp #WIDTH
        bcc .r
        lda #WIDTH-1
        sta x1
.r      lda y0
        cmp #200
        bcs .cut
        jsr hor
        lda y0
        bcc .top                ; C=0
.cut    lda #199
.top    pha
        lda y1
        sta y0
        jsr hor
        pla
        sta y0
        lda x0
        jsr .v
        pla
        cmp #WIDTH
        bcs none
        sta x0
.v      sta x1
        lda #0
        sta xmaj
        jmp draw

; Y below zero: previous character row. On the last row p and Y are moved so that the line ends in the same test
!zone up
up      dec rows
        bmi upend
upc     lda p
        sbc #$40
        sta p
        lda p+1
        sbc #1
        sta p+1
        ldy #7
        rts
upend   lda rows                ; $ff: the last character row begins, $fe: it has been drawn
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

!zone adr
; p = character cell, e7 = its character row, Y = row in the cell, X = pixel in the byte
adr     lda y0
        lsr
        lsr
        lsr
        sta e7
        lsr
        lsr
        clc
        adc e7
        sta p+1                 ; pages: row * 5 / 4, C=0
        lda y0
        and #$18
        asl
        asl
        sta p
        lda x0
        and #$fc
        adc p                   ; at most 252
        asl
        sta p
        lda p+1
        adc vmap
        sta p+1
        lda x0
        and #3
        tax
        lda y0
        and #7
        tay
        rts

; horizontal line x0 -> x1, x0 <= x1: edge bytes with a mask, the others whole
!zone hor
hor     jsr adr
        lda lmask,x
        sta m
        lda x0
        lsr
        lsr
        sta e7
        lda x1
        and #3
        tax
        lda x1
        lsr
        lsr
        sec
        sbc e7
        beq .one
        stx e7
        tax                     ; bytes after the first one
        jsr part                ; C=0
        lda po
        beq .n
        eor pc
        sta m                   ; normal ink: same value to every byte, two bytes at a time
        lda p
        adc #8
        sta p2
        lda p+1
        adc #0
        sta p2+1
        txa
        lsr
        tax
        lda m
        bcc .m
        inx
        tya
        adc #7                  ; C=1
        bne .t
.s      lda m
        sta (p),y
.m      sta (p2),y
        tya
        adc #16
.t      tay
        bcc .s1
        inc p+1
        inc p2+1
        clc
.s1     dex
        bne .s
        beq .last
.d      lda (p),y
        eor pc
        sta (p),y
.n      tya
        adc #8
        tay
        bcc .n1
        inc p+1
        clc
.n1     dex
        bne .d
.last   ldx e7
        lda #$ff
        sta m
.one    lda rmask,x
        and m
        jmp partm

!zone line
l_line  jsr args
        ldy #0
        lda x1
        sec
        sbc x0
        bcs .dx
        eor #$ff
        adc #1
.dx     sta d
        lda y0
        sec
        sbc y1
        bcs .dy
        eor #$ff
        adc #1
.dy     cmp d
        bcs .ymaj
        ldx d
        sta d
        txa
        tay
.ymaj   sta n
        sty xmaj
        tay
        lda y0
        cmp y1
        bcs .up
        ldx y1                  ; swap the ends; C is preserved
        stx y0
        sta y1
        lda x0
        ldx x1
        stx x0
        sta x1
.up     tya
        bcc .rev
        sbc #1
.rev    lsr
        sta f
        lda x0
        cmp #WIDTH
        bcs .clip
        lda x1
        cmp #WIDTH
        bcs .clip
        lda y0
        cmp #200
        bcc draw
.clip   jmp clip
.hor    lda x0
        cmp x1
        bcc .h
        ldx x1
        stx x0
        sta x1
.h      jmp hor

; vertical line
ver     lda masks,x
        and pc
        sta .e+1
        lda masks,x
        and po
        sta .o+1
        ldx rows
        sec
.v      lda (p),y
.o      ora #0
.e      eor #0
        sta (p),y
        dey
        bpl .v
        dex                     ; like up, rows is in X
        bmi .vend
        lda p
        sbc #$40
        sta p
        lda p+1
        sbc #1
        sta p+1
        ldy #7
        bcs .v
.vend   stx rows
        jsr upend
        bcs .v

!macro fill .k, .a, .b {
        lda masks+.k,x
        and po
        sta .a
        lda masks+.k,x
        and pc
        sta .b
}
!macro group .s, .q, .t {        ; pairs 0-1 and 2-3 and pixels 0-2
        lda .s
        ora .s+1
        sta .q
        ora .s+2
        sta .t
        lda .s+2
        ora .s+3
        sta .q+1
}
; line x0, y0 -> x1, y1 (y0 >= y1), when f, n, d and xmaj have been calculated
draw    lda y0
        cmp y1
        beq .hor
        jsr adr
        lda xmaj
        bne .many
        lda y1
        lsr
        lsr
        lsr
        sec
        sbc e7
        eor #$ff                ; C=1 if the character row is the same
        sta rows
        lda y1
        and #7
        sta e7
        bcc .many
        jsr ylast               ; whole line on one character row
.many   lda x0
        cmp x1
        beq ver                 ; y direction only: otherwise there would be one pixel, and the same row
        txa
        ldx #0
        bcc .right
        eor #3
        ldx #LEFT
.right  sta start
        lda xmaj
        beq .y
        jmp xgo
.y      txa                     ; X = direction, C = 1 to the left: every ink and direction has its own value
        eor po
        sbc pc
.key    cmp #1                  ; same as last time: the masks are already in the instructions
        beq .same
        sta .key+1
        stx ydir+1
        +fill 0, yp0+3, yp0+5
        +fill 1, yp1+3, yp1+5
        +fill 2, yp2+3, yp2+5
        +fill 3, yp3+3, yp3+5
.same
        lda d
        sta yp0+YD
        sta yp1+YD
        sta yp2+YD
        sta yp3+YD
        ldx start
        lda .tab,x
        sta .j+1
        ldx f
        sec
.j      bcs yp0
.tab    !byte yp0-.tab, yp1-.tab, yp2-.tab, yp3-.tab

YD      = 16
; y longer axis: X = f. One part for each pixel position in the byte; the masks and d are in the instructions
!macro yp {
.a      lda (p),y
        ora #0
        eor #0
        sta (p),y
        dey
        bpl .b
        jsr up
.b      txa
.d      sbc #0
        tax
        bcs .a
        adc n
        tax
!if .d + 1 - .a != YD { !error "YD" }
}
yp0     +yp
yp1     +yp
yp2     +yp
yp3     +yp
        lda p
ydir    bcs *+2
.r      adc #7
        sta p
        bcc .c
        inc p+1
        bcs yp0
.l      sbc #8
        sta p
        bcs yp0
        dec p+1
.c      sec
        bcs yp0
!if .l - .r != LEFT { !error "ydir" }

; x longer axis: A = f. The steps are resolved before drawing, so the pixels of a byte that are on the same row are drawn at once
!zone xmajor
; x longer axis: k = start pixel + number of pixels. There are k / 4 full bytes, and the last byte has k and 3 more pixels
xgo     stx xdir+1
        lda xmaj
        sec
        adc start
        sta rows
        and #3
        sta e7
        +fill 0, am, bm
        +fill 1, am+1, bm+1
        +fill 2, am+2, bm+2
        +fill 3, am+3, bm+3
        lsr rows
        ldx start
        lsr rows
        beq .short              ; whole line in one byte
        +group am, aq, at
        +group bm, bq, bt
        lda .tab,x
        sta .j+1
        ldx f
        txa
        sec
.j      bcs xp0
.tab    !byte xp0-.tab, xp1-.tab, xp2-.tab, xp3-.tab
.short  jmp xrest
!macro xstep .to {
        sbc d
        bcs .to
        adc n
}
!macro xor .a, .b {
        lda (p),y
        ora .a
        eor .b
}
xp0     +xstep .b0
        tax
        +xor am, bm
        sta (p),y
        dey
        bpl xp1
        jsr upc
xp1     +xor am+1, bm+1         ; X = f
        sta (p),y
        txa
        +xstep xp2
.u1     dey
        bpl xp2
        tax
        jsr upc
        txa
xp2     +xstep .b2
        tax
        +xor am+2, bm+2
        sta (p),y
.u2     dey
        bpl xp3
        jsr upc
xp3     +xor am+3, bm+3         ; X = f
.s3     sta (p),y
        txa
        +xstep .next
        dey
        bpl .next
        tax
        jsr upc
        txa
.next   tax
        lda p
xdir    bcs *+2
.r      adc #7
        sta p
        bcc .c
        inc p+1
        bcs .c
.l      sbc #8
        sta p
        bcs .c
        dec p+1
.c      dec rows
        beq .last
        txa
        sec
        bcs xp0
!if .l - .r != LEFT { !error "xdir" }
.b2     tax                     ; 2-3 on the same row
        +xor aq+1, bq+1
        bcs .s3
.b0     +xstep .b1              ; 0-1
        tax
        +xor aq, bq
        sta (p),y
        txa
        bcs .u1
.b1     +xstep .b3              ; 0-2
        tax
        +xor at, bt
        sta (p),y
        bcs .u2
.b3     tax                     ; whole byte
        +xor po, pc
        bcs .s3
.last   stx f                   ; pixels X...e7-1 of the last byte
        ldx #0
xrest   cpx e7
        bcs .end
        lda (p),y
        ora am,x
        eor bm,x
        sta (p),y
        inx
        lda f
        sec
        +xstep .w
        dey
        bpl .w
        sta f
        jsr upc
        lda f
.w      sta f
        bcs xrest
.end    clc
        rts

; ---- line that crosses the right or bottom edge ----
; The line is followed from its end to the edge of the bitmap without drawing. From the other end the initial error is n - 1 - f
!zone clip
xs      = start                 ; direction of the move: $ff = decreases
ys      = start+1
maj     = rows                  ; steps needed
mnr     = e7
k1      = m
f1      = am
k       = am+1
end     = am+2
clip    lda y1
        cmp #200
        bcs .out
        ldx #0
        ldy #$ff
        sty ys
        lda x0
        cmp x1
        bcc .right
        dex
        lda x1
.right  stx xs
        cmp #WIDTH
        bcs .out                ; even the smaller x is beyond the edge
        lda n
        clc
        sbc f
        pha
        ldx #2
        jsr .cut
        sta k1
        lda f
        sta f1
        pla
        sta f
        inc ys
        lda xs
        eor #$ff
        sta xs
        ldx #0
        jsr .cut
        clc
        adc k1
        bcs .out
        sbc n                   ; C=0
        eor #$ff                ; n - A
        bcs .out
        ldx xmaj
        beq .vis
        sta xmaj
.vis    lda f1
        sta f
        jmp draw
.out    clc
        rts

; X = end: 2 = x0, y0, 0 = x1, y1. A = steps
.cut    stx end
        lda g2+1,x
        sec
        sbc #199
        bcs .c1
        lda #0
.c1     sta mnr
        lda g2,x
        sec
        sbc #WIDTH-1
        bcs .c2
        lda #0
.c2     ldy xmaj
        bne .c3
        ldy mnr
        sta mnr
        tya
.c3     sta maj
        ldx #0
        lda f
        ldy mnr
        beq .c5
        sec
.c4     inx                     ; until the shorter axis is in the bitmap
        sbc d
        bcs .c4
        adc n
        dey
        bne .c4
.c5     stx k
        sta f
        lda maj
        sec
        sbc k
        beq .c8
        bcc .c8
        tax                     ; the longer one still needs X steps
        lda maj
        sta k
        lda f
.c6     sbc d
        bcs .c7
        adc n
        iny
.c7     dex
        bne .c6
        sta f
.c8     tya
        clc
        adc mnr
        ldy xmaj
        beq .c9
        sta mnr
        lda k
        bcc .c10
.c9     ldy k
        sty mnr
.c10    ldx end                 ; A = move of x and mnr = move of y
        eor xs
        ldy xs
        cpy #1
        adc g2,x
        sta g2,x
        lda mnr
        eor ys
        ldy ys
        cpy #1
        adc g2+1,x
        sta g2+1,x
        lda k
        rts
