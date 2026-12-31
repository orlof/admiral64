; Constants to the stack, storing a calculation result, and compare-and-jump opcodes
; constant to the stack: 2 bytes, 3 bytes, signed byte
pushk2  +fetch
        sta lo,x
        +fetch
        sta hi,x
        lda #0
pusht   sta typ,x
        inx
        rts
pushk3  jsr pushk2
        dex
        +fetch
        jmp pusht
pushk1a sta lo,x
        ora #$7f
        bmi .n
        lda #0
.n      sta hi,x
        jmp pusht

; result (type A, t0/t1) to stack slot xs, or straight to a global if the next opcode is stg
!zone
putt01  ldy ys
putty   cpy #254
        bcs .st
        sta t2
        lda (ip),y
        cmp #OP_stg
        beq .stg
        lda t2
.st     ldx xs
        sta typ,x
        lda t0
        sta lo,x
        lda t1
        sta hi,x
        inx
        jmp next
.stg    iny
        lda (ip),y
        iny
        tax
        lda t2
        sta gt,x
        lda t0
        sta gl,x
        lda t1
        sta gh,x
        ldx xs
        jmp next

; ---- compare + jump: condition, distance (2). Condition: 1 = less, 2 = greater, 4 = equal, and their sums.
; Jumps if the condition does not hold. cjsk: top of stack and a constant (2), cjss: both on the stack.
; Fast path for non-negative integers; other values cjgen: ==, != work for all, ordering for numbers and strings
!zone
op_cjsk cpy #251
        bcs .slow
        lda typ-1,x
        bne .slow
        dex
        iny
        lda hi,x
        cmp (ip),y
        bne .d
        dey
        lda lo,x
        cmp (ip),y
        beq .eq
        iny
.d      iny
cjd     lda #1                  ; A = 1, 2 or 4
        adc #0
cjm     and (ip),y
        beq .j
        iny
        iny
        iny
        jmp next
.j      iny
        jmp dojump
.eq     iny
        iny
cjeq    lda #4
        bne cjm
.slow   jsr pushk2
        jmp cjgen

!zone
op_cjss lda typ-1,x
        ora typ-2,x
        bne cjgen
        cpy #252
        bcs cjgen
        dex
        dex
        lda hi,x
        cmp hi+1,x
        bne cjd
        lda lo,x
        cmp lo+1,x
        bne cjd
        beq cjeq
cjgen   dex
        dex
        lda typ,x
        +isint .gen
        lda typ+1,x
        +isint .gen
        sec
        lda lo,x
        sbc lo+1,x
        sta t0
        lda hi,x
        sbc hi+1,x
        ora t0
        sta t0
        lda typ,x
        sbc typ+1,x
        bmi .lt
        ora t0
        beq .eq
.gt     lda #2
        !byte $2c
.lt     lda #1
        !byte $2c
.eq     lda #4
        and (ip),y
        beq .j
        +skip
        jmp nojump
.j      +skip
        jmp dojump
.gen    lda (ip),y
        and #3
        beq .q
        cmp #3
        beq .q
        jsr fcmp
        bmi .lt
        beq .eq
        bne .gt
.q      jsr eqval
        beq .eq
        bne .lt
