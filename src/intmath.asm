; Multiplication and division of integers. Type $ff = negative (17-bit).

; Absolute values: slot X -> t1:t0, slot X+1 -> t3:t2. C=1 if |value| = 65536
!zone mags
mags    lda typ,x
        sta sgna
        bmi .n1
        lda lo,x
        sta t0
        lda hi,x
        sta t1
        jmp .b
.n1     sec
        lda #0
        sbc lo,x
        sta t0
        lda #0
        sbc hi,x
        sta t1
        ora t0
        beq .big
.b      lda typ+1,x
        sta sgnb
        bmi .n2
        lda lo+1,x
        sta t2
        lda hi+1,x
        sta t3
        clc
        rts
.n2     sec
        lda #0
        sbc lo+1,x
        sta t2
        lda #0
        sbc hi+1,x
        sta t3
        ora t2
        beq .big
        clc
        rts
.big    sec
        rts

!zone mul
op_mul
        lda typ-1,x
        +isint .slow
        lda typ-2,x
        +isint .slow
        dex
        dex
        jsr mags
        bcc .go
        inx
        inx
.slow   lda typ-2,x             ; string or sequence * n
        and #$f0
        cmp #$30
        bne .flt
        jmp repeat
.flt    lda #<$ba2b             ; ROM: ARG * FAC
        sty ysf
        ldy #>$ba2b
        jmp (vmul)
.go     sty ys
        stx xs
mulreg  lda t3                  ; t1:t0 * t3:t2, signs sgna and sgnb
        beq .short
        lda t1
        bne .long
        ; swap: the 8-bit t0 becomes the multiplier
        ldy t0
        lda t2
        sta t0
        lda t3
        sta t1
        sty t2
.short  ; t1:t0 * t2 -> r3:A:t2
        lda #0
        sta r3
        ldy #8
        lsr t2
        ldx t1
        bne .s
.b      bcc .b0                 ; both below 256: product A:t2
        clc
        adc t0
.b0     ror
        ror t2
        dey
        bne .b
        sty r2
        sta t1
        jmp .low
.s      bcc .s0
        clc
        adc t0
        tax
        lda r3
        adc t1
        sta r3
        txa
.s0     ror r3
        ror
        ror t2
        dey
        bne .s
        ldy r3
        sta t1
        sty r2
.low    lda t2
        sta t0
        lda #0
        sta r3
        beq .sign
.long   lda #0
        sta r3
        ldy #16
        lsr t3
        ror t2
.l      bcc .l0
        clc
        adc t0
        tax
        lda r3
        adc t1
        sta r3
        txa
.l0     ror r3
        ror
        ror t3
        ror t2
        dey
        bne .l
        sta r2
        lda t2
        sta t0
        lda t3
        sta t1
.sign   ; result r3:r2:t1:t0
        lda sgna
        eor sgnb
        sta sgn
        lda r2
        ora r3
        bne .wide
        ldx xs
        lda t0
        ora t1
        beq .pos
        lda sgn
        beq .pos
        sec
        lda #0
        sbc t0
        sta lo,x
        lda #0
        sbc t1
        sta hi,x
        lda #$ff
        bne .put
.pos    lda t0
        sta lo,x
        lda t1
        sta hi,x
        lda #0
.put    sta typ,x
        inx
        ldy ys
        jmp next
.wide   lda t0
        sta facx+4
        lda t1
        sta facx+3
        lda r2
        sta facx+2
        lda r3
        sta facx+1
        lda sgn
        sta facx+5
        lda #$a0
        sta facx
        ldx #0
        jsr normal
        jmp storebig

!zone div
; t1:t0 / t3:t2 -> quotient t1:t0, remainder r3:r2. Division by zero = error.
divide  lda typ-1,x
        +isint .bad
        lda typ-2,x
        +isint .bad
        dex
        dex
        jsr mags
        bcs .big                ; -65536
        sty ys
        stx xs
divreg  jmp (vdiv)
divrom  lda t2
        ora t3
        beq .zero
        lda #0
        sta r3
        ldy #8
        ldx t3
        bne .wide
        lda t1
        cmp t2
        bcc .n8                 ; the quotient fits in a byte: the high byte is directly the remainder
        ldy #16
        lda #0
        beq .n
.n8     stx t1
        bcc .m
.n      asl t0
        rol t1
        rol
        bcs .sub                ; 9-bit intermediate result
        cmp t2
        bcc .n0
.sub    sbc t2
        inc t0
.n0     dey
        bne .n
        sta r2
        rts
.big    inx
        inx
.bad    pla                     ; big integers and floats with the ROM
        pla
        jmp slowdiv
.zero   lda #20                 ; same code as DIVISION BY ZERO of the ROM
        jmp error
.m      asl t0
        rol
        bcs .msub
        cmp t2
        bcc .m0
.msub   sbc t2
        inc t0
.m0     dey
        bne .m
        sta r2
        rts
.wide   ldx t1                  ; divisor at least 256: quotient below 256
        stx r2
        sta t1
.w      asl t0
        rol r2
        rol r3
        bcs .wsub
        lda r2
        cmp t2
        lda r3
        sbc t3
        bcc .w0
.wsub   lda r2
        sbc t2
        sta r2
        lda r3
        sbc t3
        sta r3
        inc t0
.w0     dey
        bne .w
        rts

op_floordiv
        lda #0
        sta divmode
        jsr divide
fdivr   lda sgna
        eor sgnb
        beq .fpos
        lda r2
        ora r3
        beq .exact
        inc t0                  ; rounding down
        bne .neg
        inc t1
        jmp .neg
.exact  lda t0
        ora t1
        beq .fpos
.neg    jsr negt
        lda #$ff
        bne .put
.fpos   lda #0
.put    jmp putt01

op_mod  lda #1
        sta divmode
        jsr divide
modr    ldx xs
        lda r2
        ora r3
        beq .mzero
        lda sgna
        eor sgnb
        beq .same
        sec                     ; the remainder gets the sign of the divisor
        lda t2
        sbc r2
        sta r2
        lda t3
        sbc r3
        sta r3
.same   lda sgnb
        beq .mpos
        sec
        lda #0
        sbc r2
        sta r2
        lda #0
        sbc r3
        sta r3
        lda #$ff
        bne .mput
.mzero
.mpos   lda #0
.mput   sta typ,x
        lda r2
        sta lo,x
        lda r3
        sta hi,x
        inx
        ldy ys
        jmp next

; ---- bit operations: the type byte is a sign extension, so it goes along ----
!macro bits .op {
        lda typ-1,x
        +isint bitbad
        lda typ-2,x
        +isint bitbad
        dex
        lda typ-1,x
        !if .op = 0 { and typ,x }
        !if .op = 1 { ora typ,x }
        !if .op = 2 { eor typ,x }
        sta typ-1,x
        lda lo-1,x
        !if .op = 0 { and lo,x }
        !if .op = 1 { ora lo,x }
        !if .op = 2 { eor lo,x }
        sta lo-1,x
        lda hi-1,x
        !if .op = 0 { and hi,x }
        !if .op = 1 { ora hi,x }
        !if .op = 2 { eor hi,x }
        sta hi-1,x
        jmp next
        !if .op = 1 { 
bitbad  jmp typeerr             ; shared: within reach of all the branches
        }
}
!zone
op_band +bits 0
op_bor  +bits 1
op_bxor +bits 2

op_inv  lda typ-1,x
        +isint bitbad
        eor #$ff
        sta typ-1,x
        lda lo-1,x
        eor #$ff
        sta lo-1,x
        lda hi-1,x
        eor #$ff
        sta hi-1,x
        jmp next

op_neg  lda typ-1,x
        +isint .n
        sec
        lda #0
        sbc lo-1,x
        sta lo-1,x
        sta t0
        lda #0
        sbc hi-1,x
        sta hi-1,x
        sta t1
        lda #0
        sbc typ-1,x
        sta typ-1,x
        cmp #1
        beq .big
        jmp next
.big    jmp ovf1                ; 65536
.n      jsr zundr               ; 0 - x
        jmp op_sub

!zone
; shift count from slot X-1 -> t0
shcount lda typ-1,x
        bne .bad
        lda hi-1,x
        bne .bad
        lda lo-1,x
        sta t0
        rts
.bad    jmp valerr
op_shl  jsr shcount             ; x << n = x * 2**n, the multiplication takes care of overflow
        cmp #16
        bcs .bad
        lda #0
        sta hi-1,x
        lda #1
        sta lo-1,x
.l      dec t0
        bmi .d
        asl lo-1,x
        rol hi-1,x
        jmp .l
.d      jmp op_mul
op_shr  jsr shcount
        dex
        cmp #18
        bcc .ok
        lda #17
        sta t0
.ok     lda typ-1,x
        +isint .t
.r      dec t0
        bmi .e
        lda typ-1,x
        asl
        ror hi-1,x
        ror lo-1,x
        jmp .r
.e      jmp next
.t      jmp typeerr
