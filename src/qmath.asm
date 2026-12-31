; Fast math module: fast floats, table-based multiplication and fast versions of opcodes. qmath = load("qmath")() loads it
; (lib/qmath.asm). It is a heap object, a function that returns None, and lives as long as some variable refers to it. It is always
; the topmost object of the heap, so it only moves by whole pages and the multiplication tables stay page-aligned. Without it
; everything works the same, only slower (and sqrt less accurately).
; The object has the same format as the libraries (src/mc.asm), and it is attached to the vectors of the core (modadd, src/mem.asm).
; Nothing that allocates memory may be called (jsr) from here: a collection could move the module from under the return address.
; Code that allocates memory is jumped to last (jmp).
; The calculations give bit for bit the same result as the BASIC ROM, including the rounding byte ($70), except tsqrt, which is
; more accurate: tests/qmath.py compares.
        !word M3TOP-M3BASE, 0   ; header of the heap object
m3data  !byte MCMAGIC
        !word m3data, trel-m3data
        !word mfun-m3data+$8000 ; the value is inside the object, see hdr (src/gc.asm)
mfun    !byte 0, 0, OP_pnone, OP_ret    ; value of the object: a function
        !word IDENT
        !byte <vadd             ; vectors and opcodes to be replaced
        !word tfadd
        !byte <vsub
        !word tfsub
        !byte <vmul
        !word tfmul
        !byte <vdiv
        !word tdivr
        !byte <(optab+OP_div)
        !word tfdiv
        !byte <(optab+OP_mul)
        !word timul
        !byte <(optab+OP_neg)
        !word tfneg
        !byte <(optab+OP_fn)
        !word tffn
        !byte 1
khalf   !byte $80, 0, 0, 0, 0
; lib/qmath.asm reads these from the BASIC ROM
kexp    !fill 46
ksin    !fill 46
klog    !fill 46
katn    !fill 61
facs    = facx+5                ; sign of FAC
arg     = facx+8                ; ARG: exp, 4 mantissa bytes, sign
argsg   = arg+5
arisgn  = $6f                   ; signs differ
ov      = $70                   ; 5th byte of FAC
res     = $26                   ; product (4)
tsg     = $12                   ; $ff = the cosine is negative (as in the ROM)
ov2     = $56
x1      = $57                   ; tpolyx: x (6)
hh      = $5d                   ; low bytes of the row product (4)
x2      = $4e                   ; tpoly: x (6)
ptab    = $71                   ; coefficient table (2)
depthp  = $67                   ; tpoly: terms left and
idxp    = $54                   ; position in the table. Not $68: it must be 0 for the ROM
; multiplication tables: f1(x) = x*x/4 and f2(x) = 65535 - (x-255)*(x-255)/4, x = 0-511:
; a*b = f1(a+b) + f2(a+255-b) + 1 (mod 65536)
f1lo    = TAB
f1hi    = TAB+$200
f2lo    = TAB+$400
f2hi    = TAB+$600

; ---- multiplication ----
; Row: X = multiplier byte. The carry of a product is always 1, and it is the +1 of the next product, so the high byte and the
; next low byte are computed in the same chain (Repose, github.com/TobyLobster/multiply_test, mult105).
!macro patch .z, .a, .b, .c, .d {
        lda .z
        sta .a+1
        sta .c+1
        eor #$ff
        sta .b+1
        sta .d+1
}
; slow path: high byte + low byte overflowed. The branch is always taken, because 1 + f1hi + C < 256
!macro over .h, .d, ~.e, ~.f {
        clc
.e      adc f2lo,x
        sta .h
        lda #1
.f      adc f1hi,x
        bcc .d
}
!zone tmul
tset    +patch arg+1, .a1, .b1, .c1, .d1
        sta .g1+1
        +patch arg+2, .a2, .b2, .c2, .d2
        sta .g2+1
        +patch arg+3, .a3, .b3, .c3, .d3
        sta .g3+1
        +patch arg+4, .a4, .b4, .c4, .d4
        lda arg+1
        sta .k1+1
        lda arg+2
        sta .k2+1
        lda arg+3
        sta .k3+1
        rts
; FAC = ARG * FAC. The mantissa of ARG has been set (tset), arg = its exponent, arisgn = signs differ
tmulg   jsr tset
tmul    lda facx
        beq .r
        lda arg
        beq .zero
        jsr tmexp
        lda #0
        sta res
        sta res+1
        sta res+2
        sta res+3
        ldy ov
        beq .m4
        jsr .mb
.m4     ldy facx+4
        jsr .mb
        ldy facx+3
        jsr .mb
        ldy facx+2
        jsr .mb
        ldy facx+1
        jsr .mb
        lda res+1
        sta facx+2
        lda res+2
        sta facx+3
        lda res+3
        sta facx+4
        lda res
        sta facx+1
        bmi .r
        asl ov
        rol facx+4
        rol facx+3
        rol facx+2
        rol facx+1
        dec facx
        beq .zero
.r      rts
.zero   lda #0
        sta facx
        sta facs
        rts
.z      lda res+3
        sta ov
        lda res+2
        sta res+3
        lda res+1
        sta res+2
        lda res
        sta res+1
        sty res
        txa                     ; the ROM shifts one bit too many at the second consecutive zero: same result as the ROM
        bne .z1
        lsr res+1
        ror res+2
        ror res+3
.z1     ldx #0
        rts
; res:ov = (res + Y * mantissa) / 256. X = previous Y
.mb     tya
        beq .z
        tax
        sec
.a4     lda f1lo,x
.b4     adc f2lo,x
        sta hh+3
.c4     lda f1hi,x
.d4     adc f2hi,x
.a3     adc f1lo,x
        bcs .o3
.b3     adc f2lo,x
        sta hh+2
.c3     lda f1hi,x
.d3     adc f2hi,x
.a2     adc f1lo,x
        bcs .o2
.b2     adc f2lo,x
        sta hh+1
.c2     lda f1hi,x
.d2     adc f2hi,x
.a1     adc f1lo,x
        bcs .o1
.b1     adc f2lo,x
        sta hh
.c1     lda f1hi,x
.d1     adc f2hi,x
        tay                     ; top byte of the row
        clc
        lda hh+3
        adc res+3
        sta ov
        lda hh+2
        adc res+2
        sta res+3
        lda hh+1
        adc res+1
        sta res+2
        lda hh
        adc res
        sta res+1
        tya
        adc #0
        sta res
        rts
.o3     +over hh+2, .d3, ~.g3, ~.k3
.o2     +over hh+1, .d2, ~.g2, ~.k2
.o1     +over hh, .d1, ~.g1, ~.k1
; exponent facx += A - 128, sign. Underflow: 0 and return to the caller's caller
tmexp   clc
        adc facx
        bcc .e1
        bmi tovf
        clc
        !byte $2c
.e1     bpl .e0
        adc #$80
        beq .e0
        sta facx
        lda arisgn
        sta facs
        rts
.e0     pla
        pla
        jmp .zero
tovf    lda #15                 ; OVERFLOW of the ROM
        jmp error

; ---- addition ----
!zone tadd
tsub    lda facs                ; ARG - FAC
        eor #$ff
        sta facs
        eor argsg
        sta arisgn
tadd    lda facx                ; ARG + FAC
        bne .a
        ldx #5
.mv     lda arg,x
        sta facx,x
        dex
        bpl .mv
        lda #0
        sta ov
.r0     rts
.a      ldx ov
        stx ov2
        lda arg
        beq .r0
        sec
        sbc facx
        beq .same
        bcc .argsm
        tay                     ; FAC is smaller
        lda arg
        sta facx
        lda argsg
        sta facs
        lda #0
        sta ov2
        lda ov
        ldx #facx
        bne .sh
.argsm  eor #$ff
        tay
        iny
        ldx #arg
        lda #0
.sh     cpy #8
        bcc .bits
.by     lda 4,x
        sta ov
        lda 3,x
        sta 4,x
        lda 2,x
        sta 3,x
        lda 1,x
        sta 2,x
        lda #0
        sta 1,x
        tya
        sbc #8
        tay
        cpy #8
        bcs .by
        lda ov
.bits   dey
        bmi .shd
.b      lsr 1,x
        ror 2,x
        ror 3,x
        ror 4,x
        ror
        dey
        bpl .b
.shd    clc
        bcc .go
.same   ldx #arg                ; A = 0, C = 1 as in the ROM
.go     bit arisgn
        bmi .diff
        adc ov2
        sta ov
        lda facx+4
        adc arg+4
        sta facx+4
        lda facx+3
        adc arg+3
        sta facx+3
        lda facx+2
        adc arg+2
        sta facx+2
        lda facx+1
        adc arg+1
        sta facx+1
        bcc .r
tcarry  inc facx
        beq .ovf
        ror facx+1
        ror facx+2
        ror facx+3
        ror facx+4
        ror ov
.r      rts
.ovf    jmp tovf
.diff   ldy #facx               ; Y = larger, X = shifted
        cpx #arg
        beq .d
        ldy #arg
.d      sec
        eor #$ff
        adc ov2
        sta ov
        lda+2 4,y
        sbc 4,x
        sta facx+4
        lda+2 3,y
        sbc 3,x
        sta facx+3
        lda+2 2,y
        sbc 2,x
        sta facx+2
        lda+2 1,y
        sbc 1,x
        sta facx+1
        bcs tnorm
        lda facs
        eor #$ff
        sta facs
        sec
        ldx #0
        txa
        sbc ov
        sta ov
        txa
        sbc facx+4
        sta facx+4
        txa
        sbc facx+3
        sta facx+3
        txa
        sbc facx+2
        sta facx+2
        txa
        sbc facx+1
        sta facx+1
tnorm   ldy #0
.nb     lda facx+1
        bmi .nd
        bne .n1
        lda facx+2
        sta facx+1
        lda facx+3
        sta facx+2
        lda facx+4
        sta facx+3
        lda ov
        sta facx+4
        lda #0
        sta ov
        tya
        clc
        adc #8
        tay
        cpy #32
        bne .nb
.z      lda #0
        sta facx
        sta facs
        rts
.n1     iny
        asl ov
        rol facx+4
        rol facx+3
        rol facx+2
        rol
        bpl .n1
        sta facx+1
.nd     sty ov2
        lda facx
        sec
        sbc ov2
        beq .z
        bcc .z
        sta facx
        rts

; ---- division ----
!zone tdiv
tdiv    jsr tround              ; ARG / FAC, result not rounded: 34 bits as in the ROM
        lda facx
        beq .div0
        lda arg
        beq .zero
        lda #0
        sec
        sbc facx
        clc
        adc arg
        bcc .e1
        bmi .ovf
        clc
        !byte $2c
.e1     bpl .zero
        adc #$80
        tax
        beq .e2                 ; ROM: the sign is lost if the exponent is 0 here
        ldx arisgn
.e2     stx facs
        clc
        adc #1
        beq .ovf
        sta facx
        ldx #$fc
        lda #1
        sta ov2                 ; quotient byte, a marker bit tells when it is full
        lda facx+2
        ora facx+3
        ora facx+4
        php
        lda arg+1
        plp
        beq .s                  ; short divisor: only the top byte is subtracted
.bit    cmp facx+1              ; A = top byte of the remainder
        bcc .q
        bne .sub
        ldy arg+2
        cpy facx+2
        bne .c
        ldy arg+3
        cpy facx+3
        bne .c
        ldy arg+4
        cpy facx+4
.c      bcc .q
.sub    tay
        lda arg+4
        sbc facx+4
        sta arg+4
        lda arg+3
        sbc facx+3
        sta arg+3
        lda arg+2
        sbc facx+2
        sta arg+2
        tya
        sbc facx+1
        sec
.q      rol ov2
        bcs .byte
.sh     asl arg+4
        rol arg+3
        rol arg+2
        rol
        bcc .bit
        bcs .sub                ; a 33-bit remainder is always larger
.div0   lda #20                 ; DIVISION BY ZERO of the ROM
        !byte $2c
.ovf    lda #15
        jmp error
.zero   lda #0
        sta facx
        sta facs
        rts
.byte   jsr .bt
        bne .sh
.s      cmp facx+1
        bcc .sq
.ssub   sbc facx+1
        sec
.sq     rol ov2
        bcs .sbyte
.ssh    asl arg+4
        rol arg+3
        rol arg+2
        rol
        bcc .s
        bcs .ssub
.sbyte  jsr .bt
        bne .ssh
.bt     inx
        beq .last               ; 4th byte: 2 more bits
        bpl .end
        ldy ov2
        sty res+3,x
        ldy #1
        sty ov2
        rts
.last   ldy ov2
        sty res+3
        ldy #$40
        sty ov2
        rts
.end    pla
        pla
        lda ov2                 ; the last two bits
        lsr
        ror
        ror
        and #$c0
        sta ov
        ldx #3
.mv     lda res,x
        sta facx+1,x
        dex
        bpl .mv
        jmp tnorm

; rounding
!zone tround
tround  lda facx
        beq .r
        asl ov
        bcc .r
tinc    inc facx+4
        bne .r
        inc facx+3
        bne .r
        inc facx+2
        bne .r
        inc facx+1
        bne .r
        sec
        jmp tcarry
.r      rts

; ---- helper routines for the functions ----
!zone tfunc
; constant A/Y -> ARG
tcon    sta ptab
        sty ptab+1
        ldy #0
tcony   lda (ptab),y
        sta arg
        iny
        lda (ptab),y
        sta argsg
        eor facs
        sta arisgn
        lda argsg
        ora #$80
        sta arg+1
        iny
        lda (ptab),y
        sta arg+2
        iny
        lda (ptab),y
        sta arg+3
        iny
        lda (ptab),y
        sta arg+4
        iny
        rts
; FAC -> ARG rounded
tfa     jsr tround
tfa0    ldx #5
.f      lda facx,x
        sta arg,x
        dex
        bpl .f
        lda #0
        sta ov
        rts
; -FAC
tneg    lda facx
        beq .r
        lda facs
        eor #$ff
        sta facs
.r      rts
; FAC = floor(FAC)
tint    lda #0
        sta ov
        sta t0                  ; bits of the fraction
        lda facx
        beq .r
        sec
        sbc #$81
        bcc .less               ; below 1
        cmp #31
        bcs .r
        tay                     ; bits in the integer part - 1
        ldx #0
.k      inx
        tya
        sec
        sbc #8
        bcc .m
        tay
        bcs .k
.m      lda .mask,y             ; byte X has Y+1 bits of the integer part
        sty t1
        eor #$ff
        and facx,x
        sta t0
        lda .mask,y
        and facx,x
        sta facx,x
        stx t2
        ldy #0
.c      inx
        cpx #5
        bcs .cd
        lda facx,x
        ora t0
        sta t0
        sty facx,x
        bcc .c
.cd     lda facs
        bpl .r
        lda t0
        beq .r
        ldx t2                  ; negative: absolute value up
        ldy t1
        lda .one,y
        clc
.p      adc facx,x
        sta facx,x
        bcc .r
        lda #0
        dex
        bne .p
        jmp tcarry
.less   lda facs
        bmi .m1
        lda #0
        sta facx
        sta facs
        rts
.m1     ldx #$81
        stx facx
        dex
        stx facx+1
        lda #0
        sta facx+2
        sta facx+3
        sta facx+4
        rts
.mask   !byte $80, $c0, $e0, $f0, $f8, $fc, $fe, $ff
.one    !byte $80, $40, $20, $10, $08, $04, $02, $01

; polynomial x*P(x*x), coefficients A/Y
tpolyx  pha
        tya
        pha
        jsr tround
        ldx #5
.x      lda facx,x
        sta x1,x
        sta arg,x
        dex
        bpl .x
        lda #0
        sta ov
        sta arisgn
        jsr tmulg
        pla
        tay
        pla
        jsr tpoly
        ldx #5
.y      lda x1,x
        sta arg,x
        dex
        bpl .y
        lda argsg
        eor facs
        sta arisgn
        jmp tmulg
; polynomial P(x)
tpoly   sta ptab
        sty ptab+1
        jsr tround
        ldx #5
.z      lda facx,x
        sta x2,x
        dex
        bpl .z
        ldy #0
        sty ov
        lda (ptab),y
        sta depthp
        iny
        jsr tcony
        sty idxp
        jsr tmulg
        jsr .add
        dec depthp
        beq .pr
        ldx #4
.s      lda x2,x
        sta arg,x
        dex
        bne .s
        jsr tset
.l      lda x2
        sta arg
        lda x2+5
        eor facs
        sta arisgn
        jsr tmul
        jsr .add
        dec depthp
        bne .l
.pr     rts
.add    ldy idxp
        jsr tcony
        sty idxp
        jmp tadd

; ---- functions: FAC -> FAC ----
!zone texp
texp    lda #<kexp              ; e^x = 2^(x*log2(e))
        ldy #>kexp
        jsr tcon
        jsr tmulg
        lda ov
        clc
        adc #$50
        bcc .n
        pha
        jsr tinc
        pla
.n      sta x1                  ; save the rounding byte
        jsr tfa0
        lda facx
        cmp #$88
        bcs .big
        jsr tint                ; integer part -> exponent
        jsr .low
        clc
        adc #$81
        beq .big
        sec
        sbc #1
        pha
        ldx #5                  ; swap
.s      lda arg,x
        ldy facx,x
        sta facx,x
        sty arg,x
        dex
        bpl .s
        lda x1
        sta ov
        jsr tsub
        jsr tneg
        lda #<(kexp+5)
        ldy #>(kexp+5)
        jsr tpoly
        lda #0
        sta arisgn
        pla
        jmp tmexp0
.big    lda facs
        bpl .ovf
        lda #0
        sta facx
        sta facs
        rts
.ovf    jmp tovf
; |FAC| < 256 integer -> A with sign
.low    lda facx
        beq .lz
        eor #$ff
        sec
        adc #$88
        tay                     ; to be shifted by Y bits
        lda facx+1
.sh     dey
        bmi .sd
        lsr
        bpl .sh
.sd     ldy facs
        bpl .lz
        eor #$ff
        clc
        adc #1
.lz     rts
tmexp0  beq .z0
        jsr tmexp               ; underflow returns directly to the caller
        rts
.z0     sta facx
        sta facs
        rts

!zone tsin
ttan    lda #0                  ; sin/cos, with the cosine from the same reduced angle
        sta tsg
        jsr tsin
        jsr tround
        ldx #5
.s      lda facx,x
        pha
        dex
        bpl .s
        ldx #4
.x      lda x1,x
        sta facx,x
        dex
        bpl .x
        inx
        stx facs
        stx ov
        lda tsg
        jsr .cos
        ldx #0
.a      pla
        sta arg,x
        inx
        cpx #6
        bne .a
        lda argsg
        eor facs
        sta arisgn
        jmp tdiv
.cos    pha
        jmp .neg
tcos    lda #<ksin
        ldy #>ksin
        jsr tcon
        jsr tadd
tsin    jsr tfa
        lda facs
        sta arisgn
        ldx #4
.t      lda ksin+5,x
        sta facx,x
        dex
        bpl .t
        lda facx+1              ; 2 * pi is positive
        ora #$80
        sta facx+1
        lda #0
        sta facs
        sta ov
        jsr tdiv
        jsr tfa
        jsr tint
        jsr tsub                ; fraction
        lda #<(ksin+10)
        ldy #>(ksin+10)
        jsr tcon
        jsr tsub                ; 0.25 - it
        lda facs
        pha
        bpl .neg
        lda #<khalf
        ldy #>khalf
        jsr tcon
        jsr tadd
        lda facs
        bmi .q
        dec tsg
.neg    jsr tneg
.q      lda #<(ksin+10)
        ldy #>(ksin+10)
        jsr tcon
        jsr tadd
        pla
        bpl .p
        jsr tneg
.p      lda #<(ksin+15)
        ldy #>(ksin+15)
        jmp tpolyx

!zone tatan
tatan   lda facs
        pha
        lda #0
        sta facs
        lda facx
        pha
        cmp #$81
        bcc .s
        lda #<klog              ; 1/x
        ldy #>klog
        jsr tcon
        jsr tdiv
.s      lda #<katn
        ldy #>katn
        jsr tpolyx
        pla
        cmp #$81
        bcc .e
        lda #<ksin              ; pi/2 - it
        ldy #>ksin
        jsr tcon
        jsr tsub
.e      pla
        bpl .r
        jmp tneg
.r      rts

; FAC = square root(FAC), x > 0, correctly rounded. Bit by bit: remainder r = (x - q*q) * 2^i, and the next bit is 1 if
; r >= q + t, t = half of the next bit. res = q + t (5 bytes), arg+1... = r (5 bytes, top byte in A and overflow in C)
!zone tsqrt
sqm     = ov2                   ; bit of t in byte X
tsqrt   jsr tround
        ldx #3
.m      lda facx+1,x
        sta arg+1,x
        lda #0
        sta res+1,x
        dex
        bpl .m
        sta arg+5
        inx
        ldy #32                 ; bits left, including the rounding bit
        sty sqm
        lda #$a0                ; the 1st bit is always 1
        sta res
        lda facx
        lsr
        php
        adc #$40
        sta facx
        lda arg+1
        plp
        bcs .odd
        asl arg+4
        rol arg+3
        rol arg+2
        rol
        clc
        adc #$80
        bcs .s
        bcc .l
.odd    eor #$80
.l      cmp res
        bcc .f
        bne .s
        sta arg+1
        lda arg+2
        cmp res+1
        bne .c
        lda arg+3
        cmp res+2
        bne .c
        lda arg+4
        cmp res+3
        bne .c
        lda arg+5
        cmp res+4
.c      lda arg+1
        bcc .f
.s      sta arg+1
        lda arg+5
        sbc res+4
        sta arg+5
        lda arg+4
        sbc res+3
        sta arg+4
        lda arg+3
        sbc res+2
        sta arg+3
        lda arg+2
        sbc res+1
        sta arg+2
        lda arg+1
        sbc res
        sta arg+1
        lda sqm                 ; bit 1: q + 2t, the new t is half
        lsr
        clc
        adc sqm
        adc res,x
        sta res,x
        bcc .n
        inc res-1,x
        bcs .n
.f      sta arg+1
        lda sqm
        lsr
        eor sqm
        eor res,x
        sta res,x
.n      lsr sqm
        bcc .sh
        ror sqm
        inx
        lda sqm
        sta res,x
.sh     asl arg+5
        rol arg+4
        rol arg+3
        rol arg+2
        lda arg+1
        rol
        dey
        beq .e
        bcs .s
        bcc .l
.e      lda res+4
        sta ov
        ldx #3
.r      lda res,x
        sta facx+1,x
        dex
        bpl .r
        rts

; x > 0
!zone tlog
tlog    lda facx
        sec
        sbc #$80
        pha
        lda #$80
        sta facx
        lda #<(klog+26)
        ldy #>(klog+26)
        jsr tcon
        jsr tadd
        lda #<(klog+31)
        ldy #>(klog+31)
        jsr tcon
        jsr tdiv
        lda #<klog
        ldy #>klog
        jsr tcon
        jsr tsub
        lda #<(klog+5)
        ldy #>(klog+5)
        jsr tpolyx
        lda #<(klog+36)
        ldy #>(klog+36)
        jsr tcon
        jsr tadd
        jsr tfa
        pla                     ; + exponent of two
        ldy #0
        sty facx+2
        sty facx+3
        sty facx+4
        sty facs
        tax
        bpl .pos
        dec facs
        eor #$ff
        clc
        adc #1
.pos    ldy #$88
        sty facx
        sta facx+1
        lda argsg
        eor facs
        sta arisgn
        jsr tnorm
        jsr tadd
        lda #<(klog+41)
        ldy #>(klog+41)
        jsr tcon
        jmp tmulg
