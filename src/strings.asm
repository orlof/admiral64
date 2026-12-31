; String methods ($D000).
; ---- string methods ----

; two passes: first the length, then copying. Separator xs, sequence xs+1, element xs+2
m_join  lda #0
        sta .ph
        sta .tot
        sta .tot+1
.pass   lda #0
        sta .i
        sta .i+1
.jl     ldx vs
        lda typ,x
        cmp #TY_LIST
        bcc .bad
        cmp #TY_TUPLE+1
        bcs .bad
        jsr loadseq
        lda .i
        sta idx
        cmp n2
        bne .j1
        lda .i+1
        cmp n2+1
        beq .pend
.j1     lda .i+1
        sta idx+1
        jsr elptr
        inx
        jsr getel
        jsr isstr
        bne .bad
        lda .i
        ora .i+1
        beq .j2
        ldx xs
        jsr .one
.j2     ldx vs
        inx
        jsr .one
        inc .i
        bne .jl
        inc .i+1
        bne .jl
.bad    jmp typeerr
.one    stx ls
        lda .ph
        bne .copy
        jsr loadany
        clc
        lda .tot
        adc n2
        sta .tot
        lda .tot+1
        adc n2+1
        sta .tot+1
        bcs .jmem
        rts
.jmem   jmp memerr
.copy   jmp copyall
.pend   lda .ph
        bne .fin
        inc .ph
        lda .tot
        sta n1
        lda .tot+1
        sta n1+1
        jsr strnew
        lda p
        sta .o
        lda p+1
        sta .o+1
        jmp .pass
.fin    lda .o
        sta p
        lda .o+1
        sta p+1
        jmp setret
.ph     !byte 0
.i      !word 0
.tot    !word 0
.o      !word 0

; split(): runs of spaces; split(separator). Result xs+2, piece xs+3
m_split ldx xs                  ; make the slot of the piece valid as a root
        lda #0
        sta typ+3,x
        lda b2
        bne .sep
        ldx vs                  ; default separator: space
        stx gcsp
        lda #$20
        jsr mkchr
.sep    ldx vs
        jsr loadany
        jsr isstr
        beq .far7
        jmp .bad
.far7
        lda n2
        ora n2+1
        bne .far34
        jmp .val
.far34
        jsr emptyl
        ldx xs
        inx
        inx
        jsr newseq
        lda #0
        sta .pos
        sta .pos+1
.sl     lda xs                  ; find the next separator from .pos on
        sta ls
        clc
        adc #1
        sta vs
        adc #3
        sta gcsp
        lda .pos
        sta idx
        lda .pos+1
        sta idx+1
        jsr strfind
        lda #0
        rol
        sta .more
        bne .found
        jsr idxend              ; the rest
.found  ldx vs                  ; next start = idx + length of the separator
        lda idx
        sta .next
        lda idx+1
        sta .next+1
        jsr loadany
        lda .next
        sec
        sbc .pos
        sta n1
        lda .next+1
        sbc .pos+1
        sta n1+1
        clc
        lda .next
        adc n2
        sta .next
        lda .next+1
        adc n2+1
        sta .next+1
        lda .pos
        sta idx
        lda .pos+1
        sta idx+1
        lda n1
        ora n1+1
        bne .piece
        lda b2                  ; empty piece: only with a given separator
        beq .skip
.piece  lda xs
        pha
        clc
        adc #3
        sta xs
        jsr sub_seq
        ldx xs
        stx vs
        dex
        stx ls
        inx
        inx
        stx gcsp
        jsr append
        pla
        sta xs
.skip   lda .next
        sta .pos
        lda .next+1
        sta .pos+1
        lda .more
        beq .far3
        jmp .sl
.far3
        ldx xs
        inx
        jmp retvsi
.val    jmp valerr
.pos    !word 0
.next   !word 0
.more   !byte 0

!zone strmeth
m_find  jsr idxzero
        jsr strfind
        bcc .no
        jmp retidx
.no     lda #$ff
        ldx xs
        sta typ,x
        sta lo,x
        sta hi,x
        jmp ret

m_upper lda #$41
        !byte $2c
m_lower lda #$c1
        sta b1
        ldx ls
        jsr loadn1
        jsr strnew
        ldx ls
        lda p
        pha
        lda p+1
        pha
        jsr loadany
.cl     lda n2
        bne .c1
        lda n2+1
        beq .ce
        dec n2+1
.c1     dec n2
        ldy #0
        lda (a1),y
        cmp b1
        bcc .cp
        sbc #26
        cmp b1
        lda (a1),y
        bcs .cp
        eor #$80
.cp     sta (a2),y
        inc a1
        bne .c2
        inc a1+1
.c2     inc a2
        bne .cl
        inc a2+1
        bne .cl
.ce     pla
        sta p+1
        pla
        sta p
setret  ldx xs                  ; string p as the value
        jsr setstr
        jmp ret

!convtab pet
s_barr  !text "<bytearray: ", 0  ; see printval, here only for reasons of space
!convtab raw
