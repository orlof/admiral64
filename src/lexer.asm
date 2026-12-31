; Names and numbers of the tokenizer
; ---- names (keywords: ident, src/front.asm) ----
!zone
; end of the word -> t3
!zone word
word
.h      lda LB,x
        jsr isdigit
        bcc .in
        jsr isalpha
        bcs .end

.in     inx
        bne .h
.end    stx t3
        rts
; find the name t0..t3: C=0, tok = number. t2 = length
symfind lda t3
        sec
        sbc t0
        sta t2
        jsr symfst
        sta tok
.l      ldx tok
        cpx nsym
        beq .no                 ; C=1
        ldy #0
        lda (p),y
        cmp t2
        bne .nxt
        ldx t0
.cmp    iny
        lda (p),y
        cmp LB,x
        bne .nxt
        inx
        cpx t3
        bne .cmp
        clc
.no     rts
.nxt    jsr symnxt
        inc tok
        bne .l

; ---- numbers ----
!zone
number  lda #0
        sta facx                ; integer facx:facx+1
        sta facx+1
        sta t1                  ; <>0: float
        tay
        lda LB,x
        cmp #'0'
        bne .c
        lda LB+1,x
        cmp #$58                ; 0x
        bne .c
        jmp .hex
.c      lda LB,x
        jsr isdigit
        bcc .put
        cmp #'.'
        beq .fl
        cmp #$45                ; e
        bne .end
        lda LB+1,x
        cmp #'+'
        beq .sg
        cmp #'-'
        beq .sg
        jsr isdigit
        bcs .end
.sg     lda LB,x                ; e followed by a sign or a digit
        sta $0100,y
        iny
        inx
        lda LB,x
.fl     inc t1
.put    sta $0100,y
        iny
        inx
        cpy #40
        bcc .c
.bad    jmp syntax
.end    jsr isalpha
        bcc .bad
        stx t0
        lda #0
        sta $0100,y
        tay
        lda t1
        bne .flt
.i      lda $0100,y             ; 10 * value so far + digit
        beq .int
        and #$0f
        sta t2
        lda facx+1
        sta t3
        lda facx
        asl
        rol facx+1
        bcs .big
        asl
        rol facx+1
        bcs .big
        adc facx
        sta facx
        lda facx+1
        adc t3
        bcs .big
        asl facx
        rol
        bcs .big
        sta facx+1
        lda facx
        adc t2
        sta facx
        bcc .i2
        inc facx+1
        beq .big
.i2     iny
        bne .i
.int    lda facx+1
        bne .n16
        lda #T_NUM8
        ldy #1
        bne .out
.n16    lda #T_NUM16
.two    ldy #2
        bne .out
.big    lda #T_LBIG
        !byte $2c
.flt    lda #T_LFLT
        pha
        jsr fin
        asl facx+1              ; sign bit off
        lsr facx+1
        pla
        ldy #5
.out    sty .n+1                ; token A and Y bytes
        jsr put
        ldx #0
.o      lda facx,x
        jsr put
        inx
.n      cpx #0
        bne .o
        ldx t0
        rts
.hex    inx
        inx
        stx t1
.hl     lda LB,x
        jsr isdigit
        bcc .hd
        cmp #$61                ; capital A-F
        bcc .hu
        sbc #$20
.hu     cmp #$41
        bcc .hend
        cmp #$47
        bcs .hend
        sbc #$36                ; C=0: a -> 10
        bne .hv
.hd     and #$0f
.hv     sta t2
        lda facx+1              ; over 4 digits
        and #$f0
        bne .hbad2
        ldy #4
.hs     asl facx
        rol facx+1
        dey
        bne .hs
        lda facx
        ora t2
        sta facx
        inx
        bne .hl
.hend   cpx t1
        beq .hbad2
        jsr isalpha
        bcc .hbad2
        stx t0
        lda #T_HEX
        bne .two
.hbad2  jmp syntax

