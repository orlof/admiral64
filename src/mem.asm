; ---- memory moves g1 -> g2, g3 bytes; change X, Y, g1-g3 ----
!zone mov
movdn   lda g1+1                ; from end to start (destination is higher)
        clc
        adc g3+1
        sta g1+1
        lda g2+1
        clc
        adc g3+1
        sta g2+1
        ldy g3
        beq .pg
.l      dey
        lda (g1),y
        sta (g2),y
        tya
        bne .l
.pg     lda g3+1
        beq .r
        dec g3+1
        dec g1+1
        dec g2+1
        ldy #0
        beq .l
movup   ldy #0                  ; from start to end
        ldx g3+1
        beq .rem
.p      lda (g1),y
        sta (g2),y
        iny
        bne .p
        inc g1+1
        inc g2+1
        dex
        bne .p
.rem    ldx g3
        beq .r
.u      lda (g1),y
        sta (g2),y
        iny
        dex
        bne .u
.r      rts

; Allocating memory for data that has already been put together.

; g3 bytes from address g1 (below the heap) to the heap: p = data of the new object. No collection.
; The destination may overlap the source, because the move is upward.
!zone commit
commit  clc
        lda g3
        adc #5
        and #$fe
        sta .size
        lda g3+1
        adc #0
        sta .size+1
        sec
        lda hp
        sbc .size
        sta .new
        lda hp+1
        sbc .size+1
        sta .new+1
        bcc .mem
        clc
        lda .new
        adc #4
        sta p
        sta g2
        lda .new+1
        adc #0
        sta p+1
        sta g2+1
        lda p
        cmp g1
        lda p+1
        sbc g1+1
        bcc .mem
        jsr movdn
        lda .new
        sta hp
        lda .new+1
        sta hp+1
        ldy #0
        lda .size
        sta (hp),y
        iny
        lda .size+1
        sta (hp),y
        iny
        lda #0
        sta (hp),y
        iny
        sta (hp),y
        rts
.mem    jmp memerr
.size   !word 0
.new    !word 0

!zone delpair
; remove pair p from dictionary ls
delpair lda p
        sta g2
        clc
        adc #6
        sta g1
        lda p+1
        sta g2+1
        adc #0
        sta g1+1
        jsr loadsls
        jsr n2n1
        jsr n1x3
        clc                     ; g3 = a1 + 3 * n2 - g1
        lda g3
        adc a1
        sta g3
        lda g3+1
        adc a1+1
        tay
        sec
        lda g3
        sbc g1
        sta g3
        tya
        sbc g1+1
        sta g3+1
        jsr movup
        lda n2
        sec
        sbc #2
        sta n2
        bcs .dp
        dec n2+1
.dp     jmp setlen

keyok   cmp #TY_LIST            ; a mutable key will not do
        beq .bad
        cmp #TY_BARR
        beq .bad
        cmp #TY_DICT
        beq .bad
        rts
.bad    jmp typeerr

!zone toval3
; p += 3: from key to value
toval3  lda p
        clc
        adc #3
        sta p
        bcc .r
        inc p+1
.r      rts

!zone rsetitem
; value, object, index -> object, index, value; then a[i] = v
op_rsetitem
        sty ys
        stx xs
        dex
        dex
        txa
        tay
        dex
        jsr swapxy
        inx
        iny
        jsr swapxy
        ldx xs
        ldy ys
        jmp op_setitem

; reverse the order of the top n values of the stack
!zone op_rev
op_rev  +fetch
        sty ys
        stx xs
        sta t0
        txa
        sec
        sbc t0
        tay                     ; lowest
        dex                     ; topmost
.l      stx t0
        cpy t0
        bcs .e
        jsr swapxy
        iny
        dex
        jmp .l
.e      jmp retvoid

swapxy  lda typ,x
        pha
        lda typ,y
        sta typ,x
        pla
        sta typ,y
        lda lo,x
        pha
        lda lo,y
        sta lo,x
        pla
        sta lo,y
        lda hi,x
        pha
        lda hi,y
        sta hi,x
        pla
        sta hi,y
        rts

; ---- modules attached to the core (wiki/Modules.md) ----
; mods = functions of the modules in the order of attachment, nmod = bytes. The function (4 bytes) is followed by the system id
; and a table: low byte of the vector and address in the module, an odd byte at the end. While a module is attached, the table
; holds the vector's previous value.
!zone modules
MODMAX  = 4
nmod    !byte 0
mods    !fill 2*MODMAX, 0
; function p into the list, unless it is already there
modnew  ldx nmod
        beq .new
.f      lda mods-2,x
        cmp p
        bne .fn
        lda mods-1,x
        cmp p+1
        beq .r
.fn     dex
        dex
        bne .f
.new    ldy #4                  ; a module of another build will not do
        lda (p),y
        cmp #<IDENT
        bne .bad
        iny
        lda (p),y
        cmp #>IDENT
        beq .ok
.bad    lda #E_IO
        jmp error
.ok     lda nmod
        cmp #2*MODMAX
        bcc .fits
        jmp memerr
.fits   lda p
        ldy p+1
; function A/Y to the end of the list: addresses of the object relocated and vectors swapped. Changes a1
modadd  ldx nmod
        sta mods,x
        sta g1
        tya
        sta mods+1,x
        sta g1+1
        inx
        inx
        stx nmod
        jsr hdr
        clc
        lda g1
        adc #4
        sta a1
        lda g1+1
        adc #0
        sta a1+1
        jsr mcadr
        ldx nmod
        jsr .at
; swap the addresses in the table of module g1 with the vectors
.swap   ldy #6
.s      lda (g1),y
        tax
        lsr
        bcs .r
        iny
        jsr .b
        inx
        jsr .b
        bne .s
.b      lda (g1),y
        pha
        lda CORE,x
        sta (g1),y
        pla
        sta CORE,x
        iny
.r      rts
.at     lda mods-2,x
        sta g1
        lda mods-1,x
        sta g1+1
        rts
; collection, new addresses computed: detach starting from the last. The new address of an unmarked object is below the heap
modoff  ldx nmod
        beq .r
.o      jsr .at
        txa
        pha
        jsr .swap
        pla
        tax
        lda #TY_FUN
        jsr fwd
        sta mods-1,x
        lda g1
        sta mods-2,x
        dex
        dex
        bne .o
        rts
; objects moved: the live ones back in the same order
modon   lda nmod
        beq .r
        sta .n+1
        lda a1
        pha
        lda a1+1
        pha
        ldx #0
        stx nmod
.a      txa
        pha
        lda mods,x
        ldy mods+1,x
        cpy #>USER
        bcc .dead
        jsr modadd
.dead   pla
        tax
        inx
        inx
.n      cpx #0
        bne .a
        pla
        sta a1+1
        pla
        sta a1
        rts
; remove all globals and names. Only the module that speeds up disk reading (qdisk) stays: its table starts with the vector vload.
; No code may be left to run, because it refers to names
clrvars ldx #0
        stx nsym
.v      lda gt,x
        cmp #TY_FUN
        bne .u
        ldy nmod
        beq .u
.m      lda gl,x
        cmp mods-2,y
        bne .mn
        sta g1
        lda gh,x
        cmp mods-1,y
        beq .mf
.mn     dey
        dey
        bne .m
.u      lda #TY_UNDEF
        sta gt,x
.k      inx
        bne .v
        ldy nsym                ; after the last one that is kept
        jsr symaddr
        lda p
        sta perm
        lda p+1
        sta perm+1
        rts
.mf     sta g1+1
        ldy #6
        lda (g1),y
        cmp #<vload
        bne .u
        inx
        stx nsym
        bne .v
; mark what is reachable from the root
!zone imgmark
imgmark jsr gcini
        ldx xs
        jsr .root
        jsr mark
        jmp scanall
.root   lda lo+2,x
        sta g1
        lda hi+2,x
        sta g1+1
        lda typ+2,x
        rts
imgroot = .root
; clear the marks
imgclr  jsr stepini
.c      ldy #2
        lda #0
        sta (gs),y
        iny
        sta (gs),y
        jsr step
        bcc .c
        rts

!zone triples
; C=1: object gs is marked and contains values, g2/g3 as in kids
triples ldy #2
        lda (gs),y
        beq .no3
tripl2  ldy #0
        lda (gs),y
        lsr
        bcc .no3
        jsr kids
        sec
        rts
.no3    clc
        rts
