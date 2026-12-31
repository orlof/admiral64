; Reading and storing a sequence element. Fast path: list, tuple or bytearray and a non-negative integer index

; p = sequence, b1 = its type, t2 (2) = index -> a1 = element, Y = 0, C=0; Z=1: bytearray. C=1: not the ordinary case
!zone elp
elp     ldy #4                  ; the type is checked only after the length: reading from a wrong place does no harm
        lda t2
        cmp (p),y
        iny
        lda t3
        sbc (p),y
        bcs .r
        ldy #1
        lda b1
        cmp #TY_BARR
        beq .by
        bcs .r
        cmp #TY_LIST
        bcc .no
        lda t3                  ; 3 * index
        sta t1
        lda t2
        asl
        rol t1
        adc t2
        tay
        lda t1
        adc t3
        sta t1
        tya
        ldy #1
        adc (p),y
        sta a1
        iny
        lda t1
        adc (p),y
        sta a1+1
        ldy #0
        lda #1
.r      rts
.no     sec
        rts
.by     clc
        lda (p),y
        adc t2
        sta a1
        iny
        lda (p),y
        adc t3
        sta a1+1
        ldy #0
        rts

; sequence in slot X-2, index in X-1; otherwise like elp, Y saved to ys
itemptr sty ys
        lda typ-1,x
        bne .no
        lda lo-2,x
        sta p
        lda hi-2,x
        sta p+1
        lda lo-1,x
        sta t2
        lda hi-1,x
        sta t3
        lda typ-2,x
        sta b1
        jmp elp

!zone op_getitem
op_getitem
        jsr itemptr
        bcs .slow
        beq .by
        dex
        bne getel1
.by     dex
getby1  lda (a1),y
        sta lo-1,x
        tya
        sta hi-1,x
        sta typ-1,x
        ldy ys
        jmp next
getel1  lda (a1),y
        sta typ-1,x
        iny
        lda (a1),y
        sta lo-1,x
        iny
        lda (a1),y
        sta hi-1,x
        ldy ys
        jmp next
.slow   ldy ys
        dex
        dex
        stx xs
        lda typ,x
        cmp #TY_DICT
        bne .nd
        jmp d_getitem
.nd     jsr loadany
        jsr getidx
        stx ls
        stx vs
        inx
        stx gcsp
        jsr fetchel
        jmp ret

!zone op_setitem
op_setitem
        dex
        jsr itemptr
        bcs .slow
        beq .by
        lda typ-2,x
        cmp #TY_LIST
        bne .slow
        dex
        dex
        lda typ+2,x
        sta (a1),y
        iny
        lda lo+2,x
        sta (a1),y
        iny
        lda hi+2,x
        jmp .st
putel1  lda typ,x
        sta (a1),y
        iny
        lda lo,x
        sta (a1),y
        iny
        lda hi,x
        jmp .st
.by     lda typ,x
        ora hi,x
        bne .slow
        lda lo,x
        dex
        dex
putby1
.st     sta (a1),y
        ldy ys
        jmp next
.slow   dex
        dex
        stx xs
        lda typ,x
        cmp #TY_LIST
        beq .l
        cmp #TY_DICT
        bne .nd
        jmp d_setitem
.nd     cmp #TY_BARR
        bne .bad
        jsr loadseq
        jsr getidx
        jsr byptr
        lda typ+2,x
        +isint .bad
        ora hi+2,x
        bne .val
        lda lo+2,x
        ldy #0
        sta (p),y
        ldy ys
        jmp next
.l      jsr loadseq
        jsr getidx
        jsr elptr
        inx
        inx
        jsr putel
        jmp retvoid
.val    jmp valerr
.bad    jmp typeerr

