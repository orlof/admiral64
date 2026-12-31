; New name LB+t0..t3, length t2 -> tok = id
!zone newsym
newsym  ldx perm+1              ; does the name fit below the source?
        inx
        cpx src+1
        bcs .mem
        ldx nsym
        cpx #FUN                ; larger ones are markers, see ltab
        bcs .full
        inc nsym                ; empty record at the end
        lda #0
        tay
        sta (perm),y
        inc perm
        bne .use
        inc perm+1
        bne .use
.full   jsr symfree
        bcc .use
        jsr symgc
        jsr symfree
        bcs .many
.use    stx tok                 ; t2 characters into the empty record: move the rest
        txa
        tay
        jsr symaddr
        ldx p+1
        ldy p
        sty g1
        stx g1+1
        sec
        lda perm
        sbc g1
        sta g3
        lda perm+1
        sbc g1+1
        sta g3+1
        clc
        tya
        adc t2
        sta g2
        txa
        adc #0
        sta g2+1
        jsr movdn
        ldy #0
        lda t2
        sta (p),y
        ldx t0
.cp     iny
        lda LB,x
        sta (p),y
        inx
        cpx t3
        bne .cp
        tya
        clc
        adc perm
        sta perm
        bcc .p
        inc perm+1
.p      rts
.mem    jmp memerr
.many   ldx gcsp
        stx errv
        lda #<manymsg
        sta p
        lda #>manymsg
        sta p+1
        jsr setstr
        bcc .mem

