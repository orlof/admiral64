; Helper routines for names
; mark the names in the opcodes g2..g3 (see src/names.asm)
!zone symscan
symscan lda g2
        cmp g3
        lda g2+1
        sbc g3+1
        bcs .r
        ldy #0
        lda (g2),y
        sec
symop   sbc #OP_ldg             ; opcodes ldg...loopg: followed by a name
symopn  cmp #OP_loopg+2-OP_ldg
        bcc .y1
.sn     inc g2
        bne symscan
        inc g2+1
        bne symscan
.y1     ldy #1
        lda (g2),y
        tay
        jsr symset
        bne .sn
.r      rts

; X = first free id, C=1 none
!zone symfree
symfree jsr symfst
        ldx #0
.f      ldy #0
        lda (p),y
        beq .fr
        jsr symnxt
        inx
        cpx nsym
        bne .f
        rts
.fr     clc
        rts
