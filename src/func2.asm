; Compiler: global statement (runs with $01 = $34). In a function the prescan has handled the names.
!zone st_glob
st_nonl lda infunc
        beq .bad
st_glob lda tok
        cmp #T_ID
        bne .bad
        jsr adv
        jsr comma
        beq st_glob
        rts
.bad    jmp syntax

; variables of the compiler
mflag   !byte 0

; ---- default arguments ----
!zone defaults
; after a parameter name: = expression is skipped, A = tok
dfskip  cmp #T_ASSIGN
        beq .d
        ldx dfnd                ; after a default value all must have one
        bne .bad
        rts
.d      inc dfnd
        lda #0
        sta depth
.s      jsr adv
        beq .bad
        jsr track
        ldx depth
        bmi .e
        bne .s
        lda tok
        cmp #T_COMMA
        bne .s
.e      lda tok
        rts
.bad    jmp syntax
; to the start of the function: missing arguments from expressions that see only the names of the outer functions. tok = ':' is kept
defaults
        jsr pushtp
        lda nloc
        pha
        lda lbase
        sta nloc
        lda dfp
        sta tp
        lda dfp+1
        sta tp+1
        ldx #0
.p      txa
        pha
        jsr adv                 ; name
        jsr adv
        cmp #T_ASSIGN
        bne .n
        lda #OP_dflt
        jsr emit
        pla
        pha
        jsr hole
        jsr advexpr
        pla
        sta p+1
        pla
        sta p
        lda #OP_stl
        jsr emit
        pla
        pha
        jsr emit
        jsr patch1
.n      pla
        tax
        inx
        lda tok
        cmp #T_COMMA
        beq .p
        pla
        sta nloc
        jsr pulltp
        jmp adv
