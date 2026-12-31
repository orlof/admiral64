; ---- opcodes: from the stack directly into the calculation and the result directly into the heap ----
!macro tld .o, .b {             ; stack slot X+.o -> FAC or ARG
        lda typ+.o,x
        cmp #TY_FLT
        beq .f
        cmp #TY_BIG
        beq .f
        txa
        clc
        adc #.o
        tay
        ldx #.b-facx
        jsr ldnum
        ldx xs
        bne .e
.f      lda lo+.o,x
        sta p
        lda hi+.o,x
        sta p+1
        ldy #4
        lda (p),y
        sta .b+4
        dey
        lda (p),y
        sta .b+3
        dey
        lda (p),y
        sta .b+2
        dey
        lda (p),y
        sta .b+5
        ora #$80
        sta .b+1
        dey
        lda (p),y
        sta .b
.e
}
!zone tbin
tbin    ldy ysf                 ; like farith: the two topmost on the stack -> ARG, FAC
        sty ys
        dex
        dex
        stx xs
        +tld 0, arg
        +tld 1, facx
        lda argsg
        eor facs
        sta arisgn
        lda #0
        sta ov
        lda typ,x
        cmp #TY_FLT
        beq .k
        lda typ+1,x
        cmp #TY_FLT
        beq .k
        lda #TY_BIG
.k      sta kind
        rts
!zone tops
tfadd   jsr tbin
        jsr tadd
        jmp .end
tfsub   jsr tbin
        jsr tsub
        jmp .end
tfdiv   sty ysf
        jsr tbin
        lda #TY_FLT
        sta kind
        jsr tdiv
        jmp .end
tfmul   jsr tbin
        lda arg+3               ; the short number as the multiplier: zero bytes are fast
        ora arg+4
        bne .m
        lda facx+3              ; not when the middle bytes of FAC are zeros (see .z)
        beq .m
        ldy #4
.x      lda arg,y
        ldx facx,y
        sta+2 facx,y
        stx arg,y
        dey
        bne .x
.m      jsr tmulg
.end    jsr tround
        lda kind
        cmp #TY_FLT
        beq tstore
        jmp storebig
; FAC -> new float into stack slot xs, or directly into a global if the next opcode is stg. tstbig: big integer
tstbig  lda #TY_BIG
        !byte $2c
tstore  lda #TY_FLT
        sta kind
!if STRESS = 0 {
        lda hp
        sec
        sbc #10
        tax
        lda hp+1
        sbc #0
        cmp hlim
        bcs .room
}
        lda kind
        jmp storenum
.room   stx hp
        sta hp+1
        ldy #0
        lda #10
        sta (hp),y
        tya
        iny
        sta (hp),y
        iny
        sta (hp),y
        iny
        sta (hp),y
        iny
        lda facx
        sta (hp),y
        iny
        lda facs
        ora #$7f
        and facx+1
        sta (hp),y
        iny
        lda facx+2
        sta (hp),y
        iny
        lda facx+3
        sta (hp),y
        iny
        lda facx+4
        sta (hp),y
        clc
        lda hp
        adc #4
        sta t0
        lda hp+1
        adc #0
        sta t1
        lda kind
        jmp putt01
; sin cos tan atan exp log sqrt; other types with the ROM
.rom    jmp op_fn
tffn    cpy #$ff
        beq .rom
        lda (ip),y
        sta t3
        sty ysf
        iny
        sty ys
        dex
        stx xs
        +tld 0, facx
        lda #0
        sta ov
        lda t3
        beq .sin
        cmp #2
        bcc .cos
        beq .tan
        cmp #4
        bcc .atan
        beq .exp
        lda facx                ; log and sqrt: zero and negative to the ROM
        beq .rom2
        lda facs
        bmi .rom2
        lda t3
        cmp #5
        beq .log
        jsr tsqrt
        jmp .fe
.sin    jsr tsin
        jmp .fe
.cos    jsr tcos
        jmp .fe
.tan    jsr ttan
        jmp .fe
.atan   jsr tatan
        jmp .fe
.exp    jsr texp
        jmp .fe
.log    jsr tlog
.fe     jsr tround
        jmp tstore
.rom2   inx
        ldy ysf
        jmp op_fn

; -x for a float
tfneg   lda typ-1,x
        cmp #TY_FLT
        beq .ng
        jmp op_neg
.ng     sty ys
        dex
        stx xs
        +tld 0, facx
        jsr tneg
        jmp tstore

; ---- integer division: t1:t0 / t3:t2 -> t1:t0, remainder r3:r2 ----
!zone tdivr
tdivr   ldx t3
        bne .wide
        lda t2
        beq .org
        bmi .org                ; 128-255: the intermediate result does not fit in a byte
        stx r3
        lda t1
        cmp t2
        bcc .one
        ldy t0                  ; high byte first, the remainder stays in the division
        sta t0
        txa
        jsr .s8
        ldx t0
        sty t0
        stx t1
        jsr .s8
        sta r2
        rts
.one    stx t1
        jsr .s8
        sta r2
        rts
.org    lda t2
        ora t3
        jmp divrom+4
.wide   lda t1                  ; small quotient by subtracting
        lsr
        lsr
        cmp t3
        beq .w
        bcs .org
.w      ldx #0
.l      lda t0
        sec
        sbc t2
        tay
        lda t1
        sbc t3
        bcc .d
        sta t1
        sty t0
        inx
        bne .l
.d      lda t0
        sta r2
        lda t1
        sta r3
        stx t0
        lda #0
        sta t1
        rts
; A:t0 / t2 -> t0, remainder A; A < t2 < 128
.s8     asl t0
        !for .i, 1, 8 {
        rol
        cmp t2
        bcc *+4
        sbc t2
        rol t0
        }
        rts

; ---- integer multiplication ----
!zone timul
timul   lda typ-1,x
        ora typ-2,x
        bne .sl
        sty ys
        lda hi-1,x
        ora hi-2,x
        bne .w
        ldy lo-1,x              ; both below 256
        lda lo-2,x
        jsr .m8
        sta hi-2,x
        lda r2
        sta lo-2,x
        dex
        ldy ys
        jmp next
.w      lda lo-2,x
        sta t0
        lda hi-2,x
        sta t1
        lda lo-1,x
        sta t2
        lda hi-1,x
        sta t3
        dex
        dex
        stx xs
        lda #0
        sta sgna
        sta sgnb
        beq tmulreg
.sl     lda typ-1,x
        cmp #TY_FLT
        beq .fl
        +isint .res
        lda typ-2,x
        +isint .res
        dex
        dex
        jsr mags
        bcs .big
        sty ys
        stx xs
; t1:t0 * t3:t2, signs sgna and sgnb. A result over 16 bits takes the ordinary route
tmulreg lda t1
        beq .a
        lda t3
        bne .long
        ldy t0                  ; swap: t0 is the 8-bit multiplier
        lda t2
        sta t0
        sty t2
        lda t1
        sta t3
        lda #0
        sta t1
.a      lda t0
        ldy t2
        jsr .m8
        ldy t3
        beq .ok
        sta r3
        ldx r2
        jsr .m8b
        cmp #0
        bne .long
        lda r2
        clc
        adc r3
        bcs .long
        stx r2
.ok     sta t1
        lda r2
        sta t0
        lda sgna
        eor sgnb
        beq .pos
        lda t0
        ora t1
        beq .pos
        jsr negt
        lda #$ff
        !byte $2c
.pos    lda #0
        jmp putt01
.big    inx
        inx
.res    jmp op_mul
.fl     sty ysf
        jmp tfmul
.long   jmp mulreg
; A * Y -> A:r2; .m8b: same A again. Preserves X
.m8     sta .a1+1
        sta .c1+1
        eor #$ff
        sta .b1+1
        sta .d1+1
.m8b    sec
.a1     lda f1lo,y
.b1     adc f2lo,y
        sta r2
.c1     lda f1hi,y
.d1     adc f2hi,y
        rts

; tools/build.py: relocation table as in the libraries. The module only moves by whole pages, so
; lone high bytes get relocated too
trel    !fill TAB-*, 0
