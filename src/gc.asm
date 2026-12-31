; Heap and compacting garbage collection.
;
; The heap grows down from page htop. Object: size(2), forwarding address(2), data.
; The size is even and includes the header; bit 0 = the data is values (3-byte
; triples: type, lo, hi). Outside a collection the forwarding address is always 0.
; Compiled code and its constants are here too (see src/exec.asm).

; allocate asz bytes of data, A = flags: bit 0 = values, bit 7 = zero it.
; Returns p = data. Stack slots < gcsp are preserved. Preserves X.
!zone alloc
alloc   sta aflag
        stx ax
        lda #0
        sta atry
!if STRESS {
        jsr ballast             ; + gc
}
.try    lda asz                 ; t0/t1 = size rounded up to even
        clc
        adc #5
        and #$fe
        sta asize
        lda asz+1
        adc #0
        bcs .nomem
        sta asize+1
        sec
        lda hp
        sbc asize
        sta p
        lda hp+1
        sbc asize+1
        bcc .full
        cmp hlim
        bcc .full
        sta p+1
        sta hp+1
        lda p
        sta hp
        ldy #0
        lda aflag
        and #1
        ora asize
        sta (p),y
        iny
        lda asize+1
        sta (p),y
        iny
        lda #0
        sta (p),y
        iny
        sta (p),y
        lda p
        clc
        adc #4
        sta p
        bcc .c
        inc p+1
.c      bit aflag
        bpl .done
        lda p+1                 ; zeroing
        pha
        ldy #0
        ldx asz+1
        beq .z2
        tya
.z1     sta (p),y
        iny
        bne .z1
        inc p+1
        dex
        bne .z1
.z2     ldx asz
        beq .z4
        lda #0
.z3     sta (p),y
        iny
        dex
        bne .z3
.z4     pla
        sta p+1
.done   ldx ax
        rts
.full   ldy atry
        inc atry
        jsr gcmore
        bcs .nomem
        jmp .try
.nomem  jmp memerr


; ---- C=1 if the value (type A, address g1) points into the heap ----
!zone inheap
inheap  cmp #TY_STR
        bcs .obj
        cmp #TY_FLT
        beq .r
        cmp #TY_BIG
        beq .r
        cmp #TY_FUN
        bne .no
        lda #$cf                ; built-in functions are above the heap
        cmp g1+1
.r      rts
.obj    cmp #$40
        bcs .no
        lda g1+1                ; one-character string or a constant below the heap: C=0
        cmp #$d0                ; the system's own text
        bcs .no
inhlim  = *+1
        cmp #>USER
        rts
.no     clc
        rts

; g1 = address of a value -> header of the object, goff = offset from the start of the object's data.
; A value that points inside code is preceded by offset + $8000, otherwise the forwarding address is there.
hdr     sec
        lda g1
        sbc #4
        sta g1
        bcs .h
        dec g1+1
.h      ldy #3
        lda (g1),y
        bmi .in
        lda #0
        sta goff
        sta goff+1
        rts
.in     and #$7f
        sta goff+1
        dey
        lda (g1),y
        sta goff
        sec
        lda g1
        sbc goff
        sta g1
        lda g1+1
        sbc goff+1
        sta g1+1
        rts

; mark the value (A, g1) and add the size of a new object to the sum gnew; preserves X
!zone mark
mark    jsr inheap
        bcc .r
        jsr hdr
        ldy #2
        lda (g1),y
        bne .r
        tay
        lda (g1),y
        and #$fe
        clc
        adc gnew
        sta gnew
        iny
        lda (g1),y
        adc gnew+1
        sta gnew+1
        dey
        lda (g1),y
        lsr
        lda #2                  ; 2 = done
        bcc .s
        ldy mstk                ; the contents of a container are scanned later
        cpy #gt-hi
        bcs .full
        inc mstk
        lda g1
        sta lo,y
        lda g1+1
        sta hi,y
        lda #2
        bcc .s
.full   lda #1                  ; 1 = contents not scanned: the stack was full
        sta again
.s      ldy #2
        sta (g1),y
.r      rts

; move gs to the next object; C=1 when the heap ended
!zone step
!macro step {
        ldy #0
        lda (gs),y
        and #$fe
        clc
        adc gs
        tax
        iny
        lda (gs),y
        adc gs+1
        sta gs+1
        stx gs
        cmp htop
}
step    +step
        rts
gcini   lda #0                  ; marking begins
        sta again
        sta gnew
        sta gnew+1
        lda gcsp
        sta mstk
stepini lda hp
        sta gs
        lda hp+1
        sta gs+1
        cmp htop
        rts

; g2 = first triple of object gs, g3 = end of the data. kids, kidnext and kid return the triple g2:
; A = type, g1 = address, or C=1 if there is no full triple left
!zone kids
kids    ldy #0
        lda (gs),y
        and #$fe
        clc
        adc gs
        sta g3
        iny
        lda (gs),y
        adc gs+1
        sta g3+1
        lda gs+1
        sta g2+1
        lda gs
        clc
        adc #4
        bcc .n
        bcs .c
kid     lda g2
        clc
        bcc .n
kidnext lda g2
        clc
        adc #3
        bcc .n
.c      inc g2+1
        clc
.n      sta g2
        adc #2
        tax
        lda g2+1
        adc #0
        cpx g3
        sbc g3+1
        bcs .r
        ldy #1
        lda (g2),y
        sta g1
        iny
        lda (g2),y
        sta g1+1
        ldy #0
        lda (g2),y
.r      rts

; scan the contents of the marked containers
!zone scanall
scanall lda mstk                ; the mark stack is on top of the value stack
        cmp gcsp
        beq .e
        dec mstk
        tay
        lda lo-1,y
        sta gs
        lda hi-1,y
        sta gs+1
        jsr .obj
        bcs scanall
.obj    jsr kids
        bcs .r
.k      jsr mark
        jsr kidnext
        bcc .k
.r      rts
.e      lda again               ; those that did not fit on the stack, by walking the heap
        beq .r
        lda #0
        sta again
        jsr stepini
.p      ldy #2
        lda (gs),y
        cmp #1
        bne .n
        lda #2
        sta (gs),y
        lda gs
        pha
        lda gs+1
        pha
        jsr .obj
        pla
        sta gs+1
        pla
        sta gs
.n      jsr step
        bcc .p
        bcs scanall
!zone assign
; new addresses for the marked objects in ascending order: gnew = bytes, they end at page gtop
assign  sec
        lda #0
        sbc gnew
        sta gnew
        lda gtop
        sbc gnew+1
        sta gnew+1
        lda #0
        sta g1+1                ; start of consecutive dead objects or 0
        jsr stepini
.a1     ldy #2
        lda (gs),y
        beq .dead
        lda g1+1
        beq .live
        ldy #0                  ; the dead ones into one piece
        sec
        lda gs
        sbc g1
        sta (g1),y
        iny
        lda gs+1
        sbc g1+1
        sta (g1),y
        dey
        sty g1+1
        ldy #2
.live
        lda gnew+1              ; new address / 2, so that bit 15 is 0
        lsr
        tax
        lda gnew
        ror                     ; even: C=0
        sta (gs),y
        iny
        txa
        sta (gs),y
        ldy #0
        lda (gs),y
        and #$fe
        adc gnew
        sta gnew
        iny
        lda (gs),y
        adc gnew+1
        sta gnew+1
.a2     +step
        bcc .a1
        rts
.dead   lda g1+1
        bne .a2
        lda gcon                ; save: unmarked ones are live too
        beq .a2
        lda gs
        sta g1
        lda gs+1
        sta g1+1
        bne .a2

; global or stack slot X: type A, address g1
rootg   lda gl,x
        sta g1
        lda gh,x
        sta g1+1
        lda gt,x
        rts
rootp   lda lo,x
        sta g1
        lda hi,x
        sta g1+1
        lda typ,x
        rts

!zone gc
gc      jsr gcini
        bcc .go
        lda gtop                ; empty heap
        sta htop
        sta hp+1
        rts
.go     inc gcon
        ldx #0
.g      cpx nsym
        beq .gs
        jsr rootg
        jsr mark
        inx
        bne .g
.gs     ldx #0
.st     cpx gcsp
        beq .scan
        jsr rootp
        jsr mark
        inx
        bne .st
.scan   jsr scanall
        jsr assign
        jsr codefix
        jsr modoff              ; modules detached for the duration of the move, unused ones for good
        ; updating pointers: roots
        ldx #0
.u1     cpx nsym
        beq .u2
        jsr rootg
        jsr fwd
        bcc .u1n
        sta gh,x
        lda g1
        sta gl,x
.u1n    inx
        bne .u1
.u2     ldx #0
.u3     cpx gcsp
        beq .u4
        jsr rootp
        jsr fwd
        bcc .u3n
        sta hi,x
        lda g1
        sta lo,x
.u3n    inx
        bne .u3
        ; ... and containers. The size is replaced by a link to the previous live object (bit 0 = flag)
.u4     lda #0
        sta gprev
        sta gprev+1
        jsr stepini
.w1     ldy #3
        lda (gs),y
        beq .w3
        ldy #0
        lda (gs),y
        lsr
        bcc .w2
        jsr kids
        bcs .w2
.wk     jsr fwd
        bcc .wn
        ldy #2
        sta (g2),y
        dey
        lda g1
        sta (g2),y
.wn     jsr kidnext
        bcc .wk
.w2     lda gtop
        cmp htop
        bcc .w3                 ; move down
        ldy #0
        lda (gs),y
        tax
        and #1
        ora gprev
        sta (gs),y
        txa
        and #$fe
        clc
        adc gs
        tax
        iny
        lda (gs),y
        pha
        lda gprev+1
        sta (gs),y
        lda gs
        sta gprev
        lda gs+1
        sta gprev+1
        pla
        adc gs+1
        sta gs+1
        stx gs
        cmp htop
        bcc .w1
        bcs .move
.w3     jsr step
        bcs .move
        jmp .w1

        ; move from the top down following the links
.move   lda gtop
        cmp htop
        bcs .up
        jmp .down
.up
        lda #0
        sta gnew
        lda gtop
        sta gnew+1
.m1     lda gprev+1
        beq .end
        sta g1+1
        lda gprev
        sta g1
        ldy #0
        lda (g1),y
        and #1
        sta gcx
        lda (g1),y
        and #$fe
        sta gprev
        iny
        lda (g1),y
        sta gprev+1
        iny
        lda (g1),y
        asl
        sta g2
        iny
        lda (g1),y
        rol
        sta g2+1
        sec                     ; size = previous new address - own new address
        lda gnew
        sbc g2
        sta g3
        lda gnew+1
        sbc g2+1
        sta g3+1
        lda g2
        sta gnew
        lda g2+1
        sta gnew+1
        cmp g1+1
        bne .mv
        lda g2
        cmp g1
        beq .hd
.mv     lda g3+1
        pha
        jsr movdn
        pla
        sta g3+1
.hd     ldy #0
        lda g3
        ora gcx
        sta (gnew),y
        iny
        lda g3+1
        sta (gnew),y
        iny
        lda #0
        sta (gnew),y
        iny
        sta (gnew),y
        jmp .m1
.end    lda gnew
        sta hp
        lda gnew+1
        sta hp+1
        sta live
        lda gtop
        sta htop
        jsr modon               ; modules attached again
        dec gcon
        jmp calclim
; The heap moves down by whole pages: a module needs its place (need). The heap has just been collected, so
; all objects are live and consecutive.
.down   jsr imgclr
        lda hp
        sta gnew
        sta g1
        sta g2
        lda hp+1
        sta g1+1
        sbc htop
        clc
        adc gtop
        sta gnew+1
        sta g2+1
        sec
        lda #0
        sbc hp
        sta g3
        lda htop
        sbc hp+1
        sta g3+1
        jsr movup
        jmp .end

; value (A, g1) -> new address g1 (and A = high byte of g1), C=1 if a heap value. Preserves X
!zone fwd
fwd     jsr inheap
        bcc .r
        stx gcx
        jsr hdr
        ldy #2
        lda (g1),y
        asl
        tax
        iny
        lda (g1),y
        rol
        sta g1+1
        txa                     ; + 4 + goff
        clc
        adc #4
        bcc .c
        inc g1+1
        clc
.c      adc goff
        sta g1
        lda g1+1
        adc goff+1
        sta g1+1
        ldx gcx
        sec
.r      rts
