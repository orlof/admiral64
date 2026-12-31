; Compiler, continued (runs with $01 = $34).

NEXC    = 13
lastget !word 0

; .name to tokens: a built-in method if a parenthesis follows; otherwise ["name"],
; and when called T_DOT + string
!zone dotname
dotname stx t0
        jsr word
        cpx t0
        beq .bad
.sk     lda LB,x
        inx
        cmp #$20
        beq .sk
        dex
        stx t1
        eor #'('
        sta t2
        bne .attr
        lda #<methtab
        ldy #>methtab
        ldx #T_METH0
        jsr match
        bcs .attr
        lda #T_DOT
        jsr put
        lda tok
        bne .end
.attr   lda #T_DOT
        ldy t2
        beq .a1
        lda #T_LBRA
.a1     jsr put
        lda #T_STR
        jsr put
        lda t3
        sec
        sbc t0
        jsr put0
        ldx t0
.c      lda LB,x
        jsr put
        inx
        cpx t3
        bne .c
        ldx t1
        lda t2
        beq .r
        lda #T_RBRA
.end    jsr put
        ldx t1
.r      rts
.bad    jmp synerr
; object.name(...): object, object["name"] -> function, object, arguments; A = number of arguments
objcall lda #OP_dup
        jsr emit
        jsr strk
        lda #OP_getitem
        jsr emit
        lda #OP_rev
        ldx #2
        jsr emitax
        jsr args
        clc
        adc #1
        ldx #OP_callm
        rts

; bracket depth in depth according to token A; Z=1 if on the outermost level
!zone brackets
track   cmp #T_LPAR
        beq .in
        cmp #T_LBRA
        beq .in
        cmp #T_RPAR
        beq .out
        cmp #T_RBRA
        bne .r
.out    dec depth
        lda #1
        rts
.in     inc depth
.r      lda depth
        rts

; C=1 if the statement has a comma before the = sign on the outermost level
hasasg  jsr pushtp
        lda #0
        sta depth
        sta bare
.l      lda tok
        beq .no
        jsr track
        bne .n
        lda tok
        cmp #T_SEMI
        beq .no
        cmp #T_COMMA
        bne .a
        inc bare
.a      cmp #T_ASSIGN
        beq .yes
.n      jsr adv
        jmp .l
.no     lda #0
        sta bare
.yes    jsr pulltp
        jsr adv
        lda bare
        cmp #1
        rts

; target, target, ... = values. A target is a name or a[i].
!zone multi
multi   lda #0
        sta lptmp
        sta depth
        sta allid
        jsr pushtp              ; first target
.t      inc lptmp
        jsr isname
        beq .s
        inc allid
.s      lda tok
        jsr track
        bne .n
        lda tok
        cmp #T_COMMA
        beq .c
        cmp #T_ASSIGN
        beq .rhs
.n      jsr adv
        jmp .s
.c      jsr adv
        jmp .t
.rhs    jsr adv
        lda lptmp
.m3     pha
        jsr expr
        lda tok
        cmp #T_COMMA
        beq .m3a
        pla                     ; a, b = t is unpacked at run time
        cmp lptmp
        bne .m3b
        lda #OP_unpack
        ldx lptmp
        jsr emitax
        jmp .m4
.m3a    pla
.m3b    sec
        sbc #1
        beq .m4
        pha
        lda #T_COMMA
        jsr expect
        pla
        jmp .m3
.m4     lda tps
        sta mend
        lda tps+1
        sta mend+1
        pla
        sta t3
        pla
        sta t2
        lda allid
        bne .fw
        lda lptmp               ; names only: straight from the stack, last one first
        asl
        adc lptmp
        sec
        sbc #2
        jsr names
        jmp .end
.fw     lda t2                  ; otherwise from left to right
        sta tp
        lda t3
        sta tp+1
        lda #OP_rev
        ldx lptmp
        jsr emitax
.st     jsr adv
        jsr target
        dec lptmp
        bne .st
.end    lda mend
        sta tp
        lda mend+1
        sta tp+1
        jmp adv
; Z=1 if the target is a plain name
isname  lda tok
        cmp #T_ID
        bne .r
        ldy #0
        lda (tp),y
        cmp #T_COMMA
        beq .r
        cmp #T_ASSIGN
.r      rts
; store the top stack value in the target; tok is left at the token after the target
target  jsr isname
        bne .g
        lda tv
        ldy #2
        jsr emitvar
        jmp adv
.g      jsr itemtgt
        lda #OP_rsetitem
        jmp emit

; remove the last compiled getitem (target is a[i])
!zone unget
itemtgt lda #0                  ; compile the target a[i] without getitem
        sta lastget+1
        jsr primary
unget   lda lastget+1
        beq .ub
        sta p+1
        lda lastget
        sta p
        lda #1                  ; is it the last opcode?
        clc
        adc p
        tax
        lda p+1
        adc #0
        cmp cp+1
        bne .ub
        cpx cp
        bne .ub
        lda p
        sta cp
        lda p+1
        sta cp+1
        rts
.ub     jmp syntax

; for targets: names in the tokens from address t3:t2 on (3 bytes apart)
!zone fortarg
fortarg ldx #1
        ldy #2
.c      lda (t2),y
        cmp #T_COMMA
        bne .n
        inx
        iny
        iny
        iny
        bne .c
.n      dey                     ; id of the last name
        tya
        pha
        cpx #1
        beq .s
        lda #OP_unpack
        jsr emitax
.s      pla
names   tay
.l      tya
        pha
        lda (t2),y
        ldy #2
        jsr emitvar
        pla
        sec
        sbc #3
        tay
        bcs .l
        rts

; ---- try/except ----
!zone st_try
st_try  lda #OP_setup
        jsr hole
        inc trydepth
        jsr adv
        jsr suite
        dec trydepth
        lda #OP_popblk
        jsr emit
        lda #0
        sta tchain
        sta tchain+1
        jsr jmpt
        jsr fill
        jsr .isx
        beq .far33
        jmp .bad
.far33
.x      jsr nofch
        jsr adv
        ldx #1
        cmp #T_COLON
        beq .pop                ; bare except:
        jsr exccode
        pha
        lda #OP_jnexc
        jsr emit
        pla
        ldx #fchain
        jsr emitj
        lda tok
        ldx #0
        cmp #T_AS
        bne .pop
        lda #OP_excstr
        jsr emit
        jsr adv
        cmp #T_ID
        bne .bad
        lda tv
        ldy #2
        jsr emitvar
        jsr adv
        ldx #0
        beq .body
.pop    lda #OP_pop
        jsr emit
.body   txa
        pha
        ldx #3
.sv     lda fchain,x
        pha
        dex
        bpl .sv
        jsr suite
        ldx #0
.rs     pla
        sta fchain,x
        inx
        cpx #4
        bne .rs
        jsr jmptf
        pla
        bne .end                ; the bare except was the last one
        jsr .isx
        beq .x
        lda #OP_reraise
        jsr emit
.end    ldx #tchain
        jmp patch
.isx    lda lineind
        cmp curind
        bne .r
        lda tok
        cmp #T_EXCEPT
.r      rts
.bad    jmp syntax
; tok = name of an exception -> A = code, move forward
exccode lda tok
        sec
        sbc #T_EXC0
        cmp #NEXC
        bcs .bad
        adc #40
        pha
        jsr adv
        pla
        rts

!zone st_raise
st_raise
        lda tok
        beq .re
        cmp #T_SEMI
        beq .re
        jsr exccode
        pha
        lda tok
        cmp #T_LPAR
        bne .nov
        jsr args
        cmp #1
        beq .e
        bcs .bad
.nov    jsr emnone
.e      lda #OP_raise
        jsr emit
        pla
        jmp emit
.re     jsr emnone
        lda #OP_reraise
        jmp emit
.bad    jmp syntax

st_del  lda tok
        cmp #T_ID
        bne .item
        ldy #0
        lda (tp),y
        beq .name
        cmp #T_SEMI
        bne .item
.name   lda tv
        pha
        lda #TY_UNDEF
        jsr pushka
        jmp stpull
.item   jsr itemtgt
        lda #OP_delitem
        jmp emit

; break/continue from a try block to the level of the loop
unwind  lda trydepth
        sec
        sbc lptry
        tax
.u      dex
        bmi .ur
        lda #OP_popblk
        jsr emit
        bne .u
.ur     rts

; Is A = function token in use as a name? C=1: treat as an ordinary name.
; So e.g. line and text can be variables and def plot(): replaces the built-in function.
!zone fnname
fnname  sta fntok
        lda srcw                ; previous token def?
        sec
        sbc #1
        sta p
        lda srcw+1
        sbc #0
        sta p+1
        ldy #0
        lda (p),y
        cmp #T_DEF
        bne .use
        inc isdef
        sec
        rts
.use    ldx t3
        dex
.s      inx
        lda LB,x
        cmp #$20
        beq .s
        cmp #'('
        bne .name
        jsr symfind
        bcs .fn
        ldy tok
        lda gt,y
        cmp #TY_UNDEF
        bne .name
.fn     lda fntok
        ldx t3
        clc
        rts
.name   sec
        rts
defmark lda isdef               ; the function's own recursive calls hit the new name
        beq .r
        dec isdef
        ldy tok
        lda gt,y
        cmp #TY_UNDEF
        bne .r
        lda #TY_NONE
        sta gt,y
.r      rts
isdef   !byte 0
