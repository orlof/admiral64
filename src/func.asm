; Compiler: functions and name scopes (runs with $01 = $34).
;
; A function in the code: mkfun, jump over the body(2), distance from the start of the code object(2),
; parameter count, count of other locals, code. If bit 7 of the parameter count = 1, the code is preceded by the number
; of required ones (1) and starts with this for each default: dflt slot jump, expression, stl slot.

; distance from the start of the code object to here + 2, bit 15 = 1
!zone emitoff
emitoff sec
        lda cp
        sbc cbase
        sta t0
        lda cp+1
        sbc cbase+1
        sta t1
        clc
        lda t0
        adc #2
        jsr emit
        lda t1
        adc #0
        ora #$80
        jmp emit

; own name tv of the function: a variable, or Y = marker. A marker takes a slot of its own before the name. A variable cannot be
; declared, and an inner function cannot be assigned to
!zone addloc
addtv   ldy #0
addloc  sty t1
        ldx nloc
.l      cpx lbase
        beq .new
        dex
        lda ltab,x
        cmp tv
        bne .l
        lda ltab-1,x
        ldy t1
        beq .var
        cmp t1
        bne .bad
.r      rts
.var    cmp #FUN
        bne .r
.bad    jmp syntax
.new    lda t1
        beq .v
        jsr .add
.v      lda tv
.add    ldx nloc
        cpx #MAXLOC
        bcs .bad
        inc nloc
        sta ltab,x
        rts

; ---- def ----
!zone st_def
st_def  tsx
        cpx #$60
        bcs .far1c
.bad    jmp syntax
.far1c  jsr adv
        cmp #T_ID
        beq .named
        cmp #T_LPAR             ; nameless: only as the sole statement of the text, see src/mc.asm
        bne .bad
        ldx infunc
        bne .bad
        ldx anon
        dex
        bne .bad
        inc anon
.named  lda tv
        pha
        lda lbase
        pha
        lda nloc
        pha
        sta lbase
        ldx infunc
        cpx #MAXLEV
        bcs .bad
        sta lvbase,x
        txa
        pha
        inc infunc
        lda tok
        cmp #T_LPAR
        beq .par0
        jsr adv
.par0   lda #0
        sta .nd
        jsr expl
        ldx tps
        stx dfp
        ldx tps+1
        stx dfp+1
        cmp #T_RPAR
        beq .pe
.par    cmp #T_ID
        bne .bad
        jsr addtv
        jsr adv
        jsr dfskip
        jsr comma
        beq .par
.pe     jsr expr2
        cmp #T_COLON
        bne .bad
        lda nloc
        sec
        sbc lbase
        pha
        jsr prescan
        pla
        sta .np
        lda #OP_mkfun
        jsr hole
        lda nloc
        sec
        sbc lbase
        sta .n
        jsr emitoff
        ldx infunc
        lda cp                  ; start of the function, see op_ldo
        sta lvlo-1,x
        lda cp+1
        sta lvhi-1,x
        lda .nd
        cmp #1
        lda #0
        ror
        ora .np
        jsr emit
        lda .n
        sec
        sbc .np
        jsr emit
        lda .nd
        beq .nd0
        lda .np
        sec
        sbc .nd
        jsr emit
.nd0
        jsr lpsave
        lda #0
        sta trydepth
        sta lptype
        lda .nd
        beq .nd1
        jsr defaults
.nd1    jsr suite
        jsr emnone
        lda #OP_ret
        jsr emit
        jsr lprest
        jsr fill
        pla
        sta infunc
        pla
        sta nloc
        pla
        sta lbase
        jmp stpull
.np     !byte 0
.n      !byte 0
.nd     !byte 0
dfnd    = .nd                   ; number of default values

; Prescan of the function body: names that are assigned to are local.
; Called when tok = ':', restores the same state.
!zone prescan
prescan jsr pushtp
        lda lineno
        pha
        lda #0
        sta pdepth
.chk    lda tok
        bne .far32
        jmp .line
.far32
  cmp #T_FOR
        bne .far31
        jmp .for
.far31
        cmp #T_DEF
        bne .nx
        jmp .def
.nx     cmp #T_AS
        bne .far30
        jmp .as
.far30
  sta t0
        lda pdepth
        sta depth
        lda t0
        jsr track
        lda depth
        sta pdepth
        bne .skip
        lda tok
        cmp #T_GLOBAL
        beq .glob
        cmp #T_NONLOCAL
        beq .glob
        cmp #T_COLON
        beq .sep
        cmp #T_SEMI
        beq .sep
        cmp #T_ASSIGN
        beq .sep
        cmp #T_COMMA
        bne .skip
        lda mflag
        bne .next
.skip   jsr adv
        jmp .chk
.sep    jsr adv
.start  jsr hasasg              ; start of a statement
        lda #0
        rol
        sta mflag
        jmp .tgt
.next   jsr adv
.tgt    lda tok
        cmp #T_ID
        bne .chk
        ldy #0
        lda (tp),y
        cmp #T_ASSIGN
        beq .add
        cmp #T_COMMA
        beq .com
        jsr isaug
        bcs .skip
.add    jsr addtv
        jmp .skip
.com    lda mflag
        bne .add
        beq .skip
.for    jsr adv
        cmp #T_ID
        bne .fx
        jsr addtv
        jsr adv
        cmp #T_COMMA
        beq .for
.fx     jmp .chk
.as     jsr adv
        jmp .add
.glob   lda #T_GLOBAL-1         ; GLOBAL or NONLOC
        sec
        sbc tok
        sta .mark
.gl     jsr adv
        ldy .mark
        jsr addloc
        jsr adv
        cmp #T_COMMA
        beq .gl
        jmp .chk
.def    lda lineind             ; inner function: only the name, the body is skipped
        sta .dind
        jsr adv
        cmp #T_ID
        bne .bad
        ldy #FUN
        jsr addloc
.ds     lda tok
        beq .dl
        jsr adv
        jmp .ds
.dl     jsr nextline
        lda .dind
        cmp lineind
        bcc .ds
        bcs .l2
.line   jsr nextline
.l2     lda curind
        cmp lineind
        bcs .end
        jmp .start
.end    pla
        sta lineno
        jsr pulltp
        jmp adv
.bad    jmp syntax
.dind   !byte 0
.mark   !byte 0

