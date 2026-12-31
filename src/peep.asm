; Compiler: constant operand into the same opcode. lastp = start of the last constant opcode, laste = its end; valid only if
; the opcode ends at cp and no jump lands there (patch1 invalidates). kval = its value.
laste   !word 0
kval    !fill 3
vid     !byte 0                 ; id of the variable
!zone peep
k8      lda kval                ; Z=1: the constant is -128...127
        asl
        lda #0
        bcc .p
        lda #$ff
.p      cmp kval+1
        bne .r
        cmp kval+2
.r      rts
; the last opcode is a constant: take it off, C=0. The record is invalidated:
; addk is as long as pushi8 and would end at the same point
getk    lda cp
        cmp laste
        bne .no
        lda cp+1
        cmp laste+1
        bne .no
        lda #0
        sta laste+1
        lda lastp
        sta cp
        lda lastp+1
        sta cp+1
        clc
        rts
.no     sec
        rts
; constant kval to the stack
emitk   lda cp
        sta lastp
        lda cp+1
        sta lastp+1
        lda kval+1
        ora kval+2
        beq .k8
        lda #OP_pushk
        jsr emit
        jsr emitk2
        lda kval+2
        jsr emit
        jmp .s
.k8     lda #OP_pushi8
        ldx kval
        jsr emitax
.s      lda cp
        sta laste
        lda cp+1
        sta laste+1
        rts
emitk2  lda kval
        ldx kval+1
        jmp emitax

; binary operation X. Addition and subtraction with a small constant are combined
!zone
emitbin lda binop,x
        cmp #OP_add
        beq .k
        cmp #OP_sub
        bne .e
.k      pha
        jsr getk
        pla
        bcs .e
        cmp #OP_sub
        bne .a
        ldx #0                  ; a - k = a + -k
        ldy #3
        sec
.n      lda #0
        sbc kval,x
        sta kval,x
        inx
        dey
        bne .n
.a      jsr k8
        bne .big
        lda #OP_addk
        ldx kval
        jmp emitax
.big    jsr emitk
        lda #OP_add
.e      jmp emit

; load (Y=0) or store (Y=2) of variable A. The name is searched for among the function's own names and then those of the outer
; functions, nearest first
!zone emitvar
stpull  pla                     ; id from the stack: store to it
        ldy #2
emitvar sta vid
        sty t1
        lda #0
        sta t0                  ; <>0: nonlocal
        ldx nloc
.l      dex
        bmi .glob
        lda ltab,x
        cmp vid
        bne .l
        ldy ltab-1,x
        cpy #FUN
        bcc .v
        beq .fun
        cpy #NONLOC
        bne .glob
        sty t0                  ; continue to the outer one
        beq .l
.fun    lda t1                  ; an inner function can only be called
        bne .v
        tay
        lda (tp),y
        cmp #T_LPAR
        bne .bad
.v      ldy infunc              ; whose name
.lv     txa
        sec
        sbc lvbase-1,y
        bcs .f
        dey
        bne .lv
.f      tax
        lda #OP_ldl
        cpy infunc
        beq .e
        sty vid                 ; t2 and t3 belong to the caller (names)
        lda t1                  ; store only to a nonlocal name (del and comprehension in a default value)
        beq .o
        lda t0
        beq .bad
.o      lda #OP_ldo
        jsr .e
        ldy vid
        ldx infunc
        sec
        lda lvlo-1,y
        sbc lvlo-1,x
        pha
        lda lvhi-1,y
        sbc lvhi-1,x
        tax
        pla
        jmp emitax
.glob   lda t0
        bne .bad
        ldx vid
        lda #OP_ldg
.e      clc
        adc t1
        jmp emitax
.bad    jmp syntax

!zone loopbot
; the loop body ended: a counted for loop continues with a loop opcode, the others jump to the start
loopbot lda lptype
        cmp #2
        bne .j
        jsr looplen
        bne .j
        cpx #250
        bcs .j
        lda lptop               ; forr distance, stg/stl name
        sta p
        lda lptop+1
        sta p+1
        ldy #3
        lda (p),y
        cmp #OP_stg
        beq .ok
        cmp #OP_stl
        bne .j
.ok     clc
        adc #OP_loopg-OP_stg
        jsr emit
        ldy #4
        lda (p),y
        jsr emit
        txa
        sec
        sbc #3
        jmp emit
.j      jmp jmptop
