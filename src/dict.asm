; Dictionaries: a sequence whose elements are alternately key and value. The pairs are in key order (keycmp).

; key vs in dictionary ls by binary search: C=1 found, p = address of the key; C=0: dpos = insertion point (in bytes).
; Uses stack slots from gcsp up when needed.
!zone dictfind
dictfind
        ldx vs
        lda typ,x
        sta .ktyp
        cmp #TY_STR
        beq .kstr
        cmp #TY_TUPLE
        beq .tup
        jsr keyok
        cmp #0                  ; direct comparison for integers and short strings
        beq .kint
        cmp #$ff
        bne .ks
.kint   ldy lo,x
        sty .kl+1
        ldy hi,x
        sty .kh+1
        bcs .kf                 ; C=1
.tup    jsr loadseq             ; no mutables allowed inside a tuple either
        jsr idxzero
.t1     jsr idxn2
        bcs .ks
        jsr elptr
        ldy #0
        lda (p),y
        jsr keyok
        inc idx
        bne .t1
        inc idx+1
        bne .t1
.kstr   jsr ldt2
        ldy #1
        lda (t2),y
        bne .ks
        dey
        lda (t2),y
        cmp #254
        lda #TY_STR
        bcc .kf
.ks     lda #$fe                ; keycmp for the others
.kf     sta .kt+1
        jsr loadsls
        lda a1                  ; g1 = last pair smaller than the key, initially a1-6
        sec
        sbc #6
        sta g1
        sta dbase
        lda a1+1
        sbc #0
        sta g1+1
        sta dbase+1
        lda n2+1                ; g2 = end
        sta g2+1
        lda n2
        asl
        rol g2+1                ; C=0
        adc n2
        sta g2
        lda g2+1
        adc n2+1
        sta g2+1
        lda #0                  ; g3 = step: 6 * the largest power of two that is at most the number of pairs; halves each time
        sta g3+1
        lda #3
        sta g3
        lda n2                  ; 2 * pairs
        bcc .sn
.st     asl g3
        rol g3+1
.sn     lsr n2+1
        ror
        bne .st
        ldy n2+1
        bne .st
        clc
        lda g2
        adc a1
        sta g2
        lda g2+1
        adc a1+1
        sta g2+1
        bcc .next               ; C=0
.l      clc
        lda g1
        adc g3
        sta p
        lda g1+1
        adc g3+1
        sta p+1
        cmp g2+1
        bcc .in
        bne .skip
        lda p
        cmp g2
        bcs .skip
.in     ldy #0
        lda (p),y
.kt     cmp #0
        bne .tn
        cmp #TY_STR
        beq .str
        ldy #2
        lda (p),y
.kh     cmp #0
        bne .c
        dey
        lda (p),y
.kl     cmp #0
        beq .yes
.c      bcs .skip               ; pair > key
        lda p
        sta g1
        lda p+1
        sta g1+1
.skip   lsr g3+1
        ror g3
.next   lda g3
        cmp #3
        bne .l
        sec
        lda g1
        sbc dbase
        sta dpos
        lda g1+1
        sbc dbase+1
        sta dpos+1
        clc
        rts
.yes    sec
        rts
.str    iny
        lda (p),y
        sta a2
        iny
        lda (p),y
        sta a2+1
        bne .s0
        lda a2
        sta chrk+2
        lda #<chrk
        sta a2
        lda #>chrk
        sta a2+1
.s0     dey
        lda (a2),y
        bne .slow
        dey                     ; X = length of the shorter one
        lda (a2),y
        cmp (t2),y
        bcc .s1
        lda (t2),y
.s1     tax
        beq .se
        ldy #2
.s2     lda (a2),y
        cmp (t2),y
        bne .c
        iny
        dex
        bne .s2
        ldy #0
.se     lda (a2),y
        cmp (t2),y
        beq .yes
        bne .c
.tn     tax                     ; $00 and $ff: integers with different signs
        eor .ktyp
        cmp #$ff
        bne .slow
        cpx #1                  ; $00 is larger: C=0 -> pair > key
        bcc .skip
        clc
        bcc .c
.slow   ldx gcsp
        jsr getel
        ldy vs
        jsr cpyx1
        lda p
        pha
        lda p+1
        pha
        jsr keycmp
        sta a2
        ldx vs                  ; the comparison uses t2
        jsr ldt2
        pla
        sta p+1
        pla
        sta p
        lda a2
        beq .yes
        asl                     ; $ff -> C=1: pair < key
        bcs .less
        sec
        bcc .far5
        jmp .c
.far5
.less   clc
        bcs .far4
        jmp .c
.far4
.ktyp   !byte 0
dbase   !word 0                 ; dictfind
dpos    !word 0

; total order of keys: numbers by value, others by type, strings and tuples by contents.
; X, X+1 -> A = $ff/0/1; preserves X
!zone keycmp
keycmp  lda typ+1,x
        jsr .class
        sta t0
        lda typ,x
        jsr .class
        cmp t0
        bne .d
        cmp #0
        beq .num
        jsr keyok
        cmp #TY_STR
        beq .str
        cmp #TY_TUPLE
        beq .tup
        lda hi,x                ; others: same object or not (the collection preserves the order of addresses)
        cmp hi+1,x
        bne .d
        lda lo,x
        cmp lo+1,x
        bne .d
.eq     lda #0
        rts
.d      jmp ltgt
.num    jmp cmpval
.str    jmp strcmp
.class  cmp #TY_BOOL+1
        bcc .c0
        cmp #$ff
        beq .c0
        rts
.c0     lda #0
        rts
.tup    cpx #240
        bcs .deep
        jsr idxzero
.l      jsr loadseq
        jsr .more
        bcs .end
        jsr elx2
        jsr loadseq
        jsr .more
        dex
        bcs .gt
        inx
        jsr elx2
        lda idx
        pha
        lda idx+1
        pha
        jsr keycmp
        dex
        dex
        tay
        pla
        sta idx+1
        pla
        sta idx
        tya
        bne .r
        jsr incidx
        bne .l
.gt     lda #1
.r      rts
.end    inx
        jsr loadseq
        dex
        jsr .more
        bcs .eq
        bcc .d                  ; C=0: smaller
; C=1 if idx >= n2
.more
idxn2   lda idx
        cmp n2
        lda idx+1
        sbc n2+1
        rts
.deep   jmp recerr

; ls[vs] = vs+1 (gcsp covers all)
!zone dictset
dictset jsr dictfind
        bcc .new
        jsr toval3
        ldx vs
        inx
        jmp putel
.new    jsr append              ; the allocated capacity is even: the second append does not allocate
        inc vs
        jsr append
        jsr loadsls
        clc                     ; g1 = insertion point
        lda a1
        adc dpos
        sta g1
        sta a2
        lda a1+1
        adc dpos+1
        sta g1+1
        sta a2+1
        dec idx                 ; append left the position of the last element: p = new pair
        jsr elptr
        sec                     ; g3 = bytes to move
        lda p
        sbc g1
        sta g3
        lda p+1
        sbc g1+1
        sta g3+1
        ora g3
        beq .r
        ldy #5
.sv     lda (p),y
        sta facx,y
        dey
        bpl .sv
        clc
        lda g1
        adc #6
        sta g2
        lda g1+1
        adc #0
        sta g2+1
        jsr movdn
        ldy #5
.rs     lda facx,y
        sta (a2),y
        dey
        bpl .rs
.r      rts

d_getitem                       ; xs = dictionary, xs+1 = key
        stx ls
        inx
        stx vs
        inx
        stx gcsp
        jsr dictfind
        bcc keyerr
        jsr toval3
        ldx xs
        jsr getel
        jmp ret
keyerr  lda vs
        sta errv
        lda #E_KEY
        jmp error

d_setitem
        stx ls
        jsr .set
        jmp retvoid
.set    inx
        stx vs
        inx
        inx
        stx gcsp
        jmp dictset
op_dset sty ys                  ; dictionary literal: leaves the dictionary on the stack
        dex
        dex
        dex
        stx xs
        stx ls
        jsr .set
        jmp ret

; del a[i]
!zone delitem
op_delitem
        sty ys
        stx gcsp
        dex
        stx vs
        dex
        stx xs
        stx ls
        jsr isdict
        beq .d
        cmp #TY_LIST
        bne .bad
        jsr loadseq
        jsr getidx
        jsr delidx
        jmp .r
.d      jsr dictfind
        bcc .key
        jsr delpair
.r      jmp retvoid
.key    jmp keyerr
.bad    jmp typeerr

d_pop   lda b2
        bne .p1
        jmp argerr
.p1     jsr dictfind
        bcc .key
        jsr toval3
        ldx vs
        jsr getel
        lda p                   ; from the value back to the key
        sec
        sbc #3
        sta p
        bcs .p2
        dec p+1
.p2     jsr delpair
        jmp retvs

m_get   jsr dictfind
        bcc .miss
        jsr toval3
        ldx vs
        jsr getel
        jmp retvs
.miss   lda b2
        cmp #2
        beq .def
        jmp retnone
.def    inc vs
        jmp retvs

; keys/values/items: new list into slot xs+1, element xs+2
!zone keys
m_keys  lda #0
        !byte $2c
m_values
        lda #1
        !byte $2c
m_items lda #2
        sta b2
        ldx xs
        lda #0
        sta typ+2,x
        sta n1
        sta n1+1
        sta idx
        sta idx+1
        lda #TY_LIST
        sta b1
        inx
        jsr newseq
.l      ldx xs
        jsr loadseq
        jsr idxn2
        bcs .end
        lda b2
        cmp #2
        beq .pair
        jsr elptr
        lda b2
        beq .k
        jsr toval3
.k      ldx xs
        inx
        inx
        jsr getel
        jmp .add
.pair   lda #2
        sta n1
        lda #0
        sta n1+1
        lda #TY_TUPLE
        sta b1
        ldx xs
        inx
        inx
        jsr newseq
        ldx xs
        jsr loadseq
        jsr elptr
        ldy #5
.c      lda (p),y
        sta (a2),y
        dey
        bpl .c
.add    lda idx
        pha
        lda idx+1
        pha
        ldx xs
        inx
        stx ls
        inx
        stx vs
        inx
        stx gcsp
        jsr append
        pla
        sta idx+1
        pla
        sta idx
        inc idx
        jsr incidx
        bne .l
.end    ldx xs
        jmp retvsi

!zone lower
; heap upper limit down to page A. C=1: does not fit, A = error. gcsp and ys as when allocating
lower   sta lowto
        jsr gc
        jsr lowfits
        bcs .down
        jsr gcdrop
        jsr lowfits
        lda #E_MEM
        bcc .no2
.down   lda lowto
        sta gtop
        jsr gc
        clc
        rts
.no2    sec
        rts
lowto   !byte 0
