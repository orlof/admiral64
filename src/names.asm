; Collection of names: a name is in use if the global has a value, compiled code
; refers to it or it is in the block being read.
; The code is scanned byte by byte without decoding opcodes: a false hit only keeps a name.
; a2 = mark page in front of the source
!zone symmark
symmark ldy #0
        sty a2
        tya
.z      sta (a2),y
        iny
        bne .z
.g      lda gt,y                ; globals
        cmp #TY_UNDEF
        beq .gn
        jsr symset
.gn     iny
        bne .g
        ldy errsym
        jsr symset
        ldx #T_ID               ; tokens of the block being read
        ldy #1
        stx symop+1
        sty symopn+1
        lda src
        sta g2
        lda src+1
        sta g2+1
        lda srcw                ; t2/t3: loadseq overwrites srcw (n2)
        sta g3
        sta t2
        lda srcw+1
        sta g3+1
        sta t3
        jsr symscan
        lda #OP_ldg             ; heap objects that contain no values: code (and strings)
        sta symop+1
        lda #OP_loopg+2-OP_ldg
        sta symopn+1
        jsr stepini
        bcs .r
.h      ldy #0
        lda (gs),y
        lsr
        bcs .hn
        jsr kids
        jsr symscan
.hn     jsr step
        bcc .h
        rts
symset  lda #1
        sta (a2),y
.r      rts
