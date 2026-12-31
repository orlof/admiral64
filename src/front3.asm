; Parts of the compiler
!zone dictexpr
dictexpr                        ; tp = first key
        lda #0
        ldx #TY_DICT
        jsr mkseq
.l      jsr adv
        cmp #T_RBRA
        beq .e
        jsr expr
        lda #T_COLON
        jsr expect
        jsr expr
        lda #OP_dset
        jsr emit
        lda tok
        cmp #T_COMMA
        beq .l
.e      jmp endbra

; min, max, sum, sorted, enumerate: call to ready-made bytecode
!zone pyfn
pyfn    sec
        sbc #T_MIN
        cmp #5
        bcs .bad
        pha
        tax
        lda .lo,x
        sta tv
        lda .hi,x
        sta tv+1
        lda #TY_FUN
        jsr pushka
        jsr args
        tax
        pla
        cmp #2                  ; min(a, b, ...) = min((a, b, ...))
        bcs .c
        cpx #2
        bcc .c
        txa
        jsr mktuple
        ldx #1
.c      lda #OP_call
        jmp emitax
.bad    jmp syntax
.lo     !byte <py_min, <py_max, <py_sum, <py_sorted, <py_enum
.hi     !byte >py_min, >py_max, >py_sum, >py_sorted, >py_enum

; ---- tokenizer helper routines ----
!zone lexutil
; C=0 if it is
isdigit cmp #'9'+1
        bcs .no
        cmp #'0'
        bcc .no
        clc
        rts
.no     sec
        rts
isalpha cmp #$5f                ; _ (left arrow on the keyboard)
        beq .y
        cmp #$41
        bcc .no
        cmp #$5b
        bcc .y
        cmp #$61
        bcc .no
        cmp #$7b
        rts                     ; C=0 if <= Z
.y      clc
        rts

; Search table A/Y (tokens from X on) for the text at LB+t0. t3 = end of the word or 0.
; C=0: A = token, X = after the token
!zone
match   sta p                   ; the table is under 256 bytes: Y runs through it, X is the token
        sty p+1
        ldy t0
        lda LB,y
        sta .f
        ldy #0
        beq .in
.sk     iny
        inx
.in     lda (p),y
        beq .end
.f      = *+1
        eor #0                  ; 1st character
        asl
        beq .cand
        bcs .sk
.s      iny
        lda (p),y
        bpl .s
        bmi .sk
.cand   stx tok
        ldx t0
.c      lda (p),y
        and #$7f
        cmp LB,x
        bne .no
        inx
        lda (p),y
        bmi .hit
        iny
        bne .c
.hit    lda t3
        beq .ok
        cpx t3
        bne .no
.ok     lda tok
        clc
        rts
.no     ldx tok
        lda (p),y
        bmi .sk
        bpl .s
.end    sec
        rts

; the "jump if false" opcode of condition ek without the distance. ek = OP_jf, OP_jt or comparison condition 1-6 (src/fast.asm)
!zone
emitek  lda ek
        cmp #OP_jf
        bcs .e
        jsr getk
        bcs .ss
        lda kval+2
        bne .neg
        lda #OP_cjsk
        jsr emit
        jsr emitk2
        jmp .m
.neg    jsr emitk
.ss     lda #OP_cjss
        jsr emit
.m      lda ek
.e      jmp emit

; a[i] read; unget (src/front2.asm) removes it if it turns out to be the target of a store
!zone getfast
getfast lda cp
        sta lastget
        lda cp+1
        sta lastget+1
        lda #OP_getitem
        jmp emit
