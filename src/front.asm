; Tokenizer and one-pass compiler. Runs in RAM under I/O ($01 = $34).
;
; Tokenized line: indentation+1, tokens, 0. At the end of a block 0 in place of the indentation byte.
; Value tokens 1-7, the others from T_BIN0 on in the order of src/tokens.txt.
T_ID    = 1             ; + id
T_NUM8  = 2             ; + lo
T_NUM16 = 3             ; + lo hi
T_HEX   = 4             ; + lo hi (listing shows it in hex)
T_LBIG  = 5             ; + 5 bytes
T_LFLT  = 6             ; + 5 bytes
T_STR   = 7             ; + length, characters

; ================= tokenizer =================
; line LB (zero-terminated, 7-bit) -> (srcw)
!zone
tokline ldx #0
        lda tq                  ; multi-line string continues
        sta t1
        beq .far19
        jmp .s1
.far19
        lda bd                  ; bracket open: the line continues the previous one
        bne .next
.ind    lda LB,x
        cmp #$20
        bne .i2
        inx
        bne .ind
.i2     inx
        txa
        dex
        jsr put
.next   lda LB,x
        beq .eol
        cmp #$20
        beq .sp
        cmp #'#'
        beq .eol
        stx t0                  ; start of the token
        jsr isdigit
        bcc .num
        cmp #'.'
        bne .nodot
        lda LB+1,x
        jsr isdigit
        bcc .num
        lda #'.'
.nodot  jsr isalpha
        bcc .word
        cmp #$22
        beq .str
        cmp #$27
        beq .str
        lda #0                  ; symbol
        sta t3
        lda #<symtab
        ldy #>symtab
        ldx #T_BIN0
        jsr match
        bcs .bad
        cmp #T_DOT
        beq .dot
        jsr put
        sec
        sbc #T_LPAR             ; ( ) [ ] = 0-3
        cmp #4
        bcs .next
        lsr
        bcs .close
        inc bd
        bcc .next
.close  dec bd
        bpl .next
        bmi .bad
.dot    jsr dotname
        jmp .next
.sp     inx
        bne .next
.eol    lda bd
        beq .eol0
        inc tql
        rts
.eol0   jsr put
.eol1   lda tql                 ; multi-line: empty lines make the line count match
        beq .eolr
        dec tql
        lda #1
        jsr put0
        jmp .eol1
.eolr   rts
.bad    jmp syntax
.num    jsr number
        jmp .next
.word   jsr ident
        jmp .next
.str    sta t1                  ; quote character
        lda #0
        sta tq
        lda LB+1,x
        cmp t1
        bne .one
        lda LB+2,x
        cmp t1
        bne .one
        sta tq                  ; three: may continue on the following lines
        inx
        inx
.one    inx
        lda #T_STR
        jsr put
        lda srcw                ; the length is patched at the end
        sta tqp
        lda srcw+1
        sta tqp+1
        lda #0
        sta tqn
        sta tqn+1
        jsr put0
.s1     lda LB,x
        beq .snl
        inx
        cmp t1
        bne .s2
        ldy tq
        beq .sx
        cmp LB,x
        bne .s2
        cmp LB+1,x
        bne .s2
        inx
        inx
.sx     lda tqp
        sta p
        lda tqp+1
        sta p+1
        ldy #0
        sty tq
        lda tqn
        sta (p),y
        iny
        lda tqn+1
        sta (p),y
        jmp .next
.s2     cmp #$5c                ; \ (pound sign on the keyboard)
        bne .s3
        lda LB,x
        beq .cont               ; at the end of the line: the newline is left out
        inx
        cmp #$4e                ; \n
        bne .s3
        lda #13
.s3     jsr .sput
        jmp .s1
.sput   inc tqn
        bne .s4
        inc tqn+1
.s4     jmp put
.snl    lda #13
        jsr .sput
.cont   lda tq
        bne .far8
        jmp .bad
.far8
        inc tql
        rts

; byte to the source buffer; preserves A and X
put0    jsr put                 ; A and 0
        lda #0
put     ldy #0
        sta (srcw),y
        inc srcw
        bne .r
        inc srcw+1
        ldy srcw+1
        cpy whi
        bcs nomem
.r      rts
nomem   jmp memerr

; ================= helper routines =================
; byte to the code; preserves A, X
!zone
emit2   jsr emit                ; byte A twice
emit    ldy #0
        sta (cp),y
        inc cp
        bne .r
        inc cp+1
.r      rts

; Jump opcode A, the operand is added to the chain at zero page address X.
; The chain runs through the unpatched operands.
emitj   jsr emit
emitj2  lda cp
        pha
        lda cp+1
        pha
        lda 0,x
        jsr emit
        lda 1,x
        jsr emit
        pla
        sta 1,x
        pla
        sta 0,x
        rts
jmpt    lda #OP_jmp
        ldx #tchain
        bne emitj
jmptf   jsr jmpt                ; if chain: jump to the end, false comes here
patchf  ldx #fchain
; patch the jumps of chain X to this point and clear the chain
!zone
patch   lda 1,x
        beq .r
        sta p+1
        lda 0,x
        sta p
        ldy #0
        lda (p),y
        sta 0,x
        iny
        lda (p),y
        sta 1,x
        jsr patch1
        jmp patch
.r      rts
; operand of one jump at address p to this point; Y = 1, X is preserved
patch1  ldy #0
        sty laste+1             ; jump target: opcodes must not be combined across it
        sec
        lda cp
        sbc p
        sta (p),y
        iny
        lda cp+1
        sbc p+1
        sta (p),y
        rts
; jump operand: target A (lo), X (hi)
emitrel sec
        sbc cp
        pha
        txa
        sbc cp+1
        tax
        pla
emitax  jsr emit                ; bytes A and X
        txa
        jmp emit

; jump to the start of the loop
; X = from the start of the loop to here, Z=0: over 255
looplen sec
        lda cp
        sbc lptop
        tax
        lda cp+1
        sbc lptop+1
        rts
jmptop  jsr looplen
        bne .far
        cpx #250
        bcs .far
        inx
        lda #OP_jback
        jmp emitax
.far    lda #OP_jmp
        jsr emit
        lda lptop
        ldx lptop+1
        jmp emitrel

; next token -> tok, value to tv. Does not move at the end of the line.
!zone
adv     ldy tp
        sty tps
        ldy tp+1
        sty tps+1
        ldy #0
        lda (tp),y
        sta tok
        beq .r
        iny
        cmp #T_BIN0
        bcs .one
        cmp #T_STR
        beq .str
        tax
        lda .len-1,x
        sta t0
.l      lda (tp),y
        sta tv-1,y
        iny
        cpy t0
        bne .l
.one    tya
        clc
        adc tp
        sta tp
        bcc .r
        inc tp+1
.r      lda tok
        rts
.str    lda (tp),y              ; length + 3
        clc
        adc #3
        tax
        iny
        lda (tp),y
        adc #0
        pha
        txa
        clc
        adc tp
        sta tp
        pla
        adc tp+1
        sta tp+1
        lda tok
        rts
.len    !byte 2, 2, 3, 3, 6, 6

; go to the start of the next line
nextline
        inc tp
        bne .n
        inc tp+1
.n      inc lineno
firstline
        ldy #0
        lda (tp),y
        sta lineind
        beq .r
        iny
        lda (tp),y
        php
        inc tp
        bne .f1
        inc tp+1
.f1     plp
        beq nextline            ; empty line
        bne adv

expl    lda #T_LPAR
        !byte $2c
expr2   lda #T_RPAR
expect  cmp tok
        beq adv
syntax  jmp synerr
; tok = comma: skip it, Z=1. A = tok
comma   lda tok
        cmp #T_COMMA
        bne .cr
        jsr adv
        cmp tok
.cr     rts
; token position to the stack and back. Change X and Y
pushtp  pla
        tay
        pla
        tax
        lda tps
        pha
        lda tps+1
        pha
        bne .pr                 ; the source is not in zero page
pulltp  pla
        tay
        pla
        tax
        pla
        sta tp+1
        pla
        sta tp
.pr     txa
        pha
        tya
        pha
        rts

; comparison or not -> truth value to the stack
!zone
toval   lda ek
        cmp #OP_jf
        beq .r
        jsr emitek
        lda #OP_jf
        sta ek
        ldx #emstv-emstab
; ready-made opcode sequence: X = position in emstab
emits   lda emstab,x
        cmp #$ff
        beq .r
        jsr emit
        inx
        bne emits
.r      rts
emstab
emsch   !byte OP_dup, OP_rev, 3, OP_rev, 2, $ff
emsj4   !byte OP_jmp, 4, 0, $ff
emspf   !byte OP_pop, OP_pfalse, $ff
emstv   !byte 3, 0, OP_ptskip, OP_pfalse, $ff

; ================= expressions =================
; A whole expression as a value to the stack. "a if c else b": a is already compiled when
; the condition is found, so go back in the tokens and compile again.
!zone
advexpr jsr adv
expr    tsx
        cpx #$38
        bcc .deep
        jsr pushtp
        lda cp
        pha
        lda cp+1
        pha
        jsr orexpr
        lda tok
        cmp #T_IF
        beq .tern
        pla
        pla
        pla
        pla
        rts
.deep   jmp syntax
.tern   lda #0
        sta laste+1
        pla
        sta cp+1
        pla
        sta cp
        pla
        sta t3
        pla
        sta t2
        ldx #3                  ; save the chains of the outer condition
.sv     lda fchain,x
        pha
        dex
        bpl .sv
        lda t2
        pha
        lda t3
        pha
        jsr advcond
        lda tok
        cmp #T_ELSE
        bne .deep
        pla
        tay
        pla
        tax
        lda tp                  ; start of the else part
        pha
        lda tp+1
        pha
        stx tp
        sty tp+1
        lda fchain
        pha
        lda fchain+1
        pha
        jsr adv
        jsr orexpr
        pla
        sta fchain+1
        pla
        sta fchain
        jsr pulltp
        lda #0
        sta tchain
        sta tchain+1
        jsr jmptf
        lda tchain
        pha
        lda tchain+1
        pha
        jsr advexpr
        pla
        sta tchain+1
        pla
        sta tchain
        ldx #tchain
        jsr patch
        ldx #0
.rs     pla
        sta fchain,x
        inx
        cpx #4
        bne .rs
        rts

; and/or as a value: the result is one of the operands
!zone
orexpr  jsr andexpr
        lda tok
        cmp #T_OR
        bne .r
        lda #OP_jtk
        jsr hole
        jsr adv
        jsr orexpr
        jmp .pt
andexpr jsr notexpr
        jsr toval
        lda tok
        cmp #T_AND
        bne .r
        lda #OP_jfk
        jsr hole
        jsr adv
        jsr andexpr
.pt     jsr fill
.r      rts
; jump opcode A whose distance is filled in later: its address is left on the stack
!zone
hole    jsr emit
hole2   pla
        sta t2
        pla
        sta t3
        lda cp
        pha
        lda cp+1
        pha
        jsr emit2
retra   lda t3                  ; return to address t2
        pha
        lda t2
        pha
        rts
; the jump whose address is on the stack goes to this point
fill    pla
        sta t2
        pla
        sta t3
        pla
        sta p+1
        pla
        sta p
        jsr patch1
        jmp retra

; condition (if/while): fchain = jumps when false
!zone
nofch   lda #0
        sta fchain
        sta fchain+1
        rts
advcond jsr adv
cond    jsr nofch
        sta tchain
        sta tchain+1
.or     jsr .and
        lda tok
        cmp #T_OR
        bne .end
        jsr jmptf
        jsr adv
        jmp .or
.end    ldx #tchain
        jmp patch
.and    lda tok
        cmp #T_TRUE             ; while True: no test
        bne .t
        ldy #0
        lda (tp),y
        cmp #T_COLON
        bne .t
        jmp adv
.t      jsr notexpr
        jsr emitek
        ldx #fchain
        jsr emitj2
        lda #OP_jf
        sta ek
        lda tok
        cmp #T_AND
        bne .r
        jsr adv
        jmp .and
.r      rts

!zone
notexpr lda tok
        cmp #T_NOT
        bne .b
        jsr adv
        jsr notexpr
        lda ek
        cmp #OP_jt              ; not not x: truth value of the value
        bne .tg
        jsr toval
.tg     lda ek                  ; opposite condition: jf <-> jt, in comparison conditions all three bits
        cmp #OP_jf
        eor #7
        bcc .t2
        eor #5
.t2     sta ek
        rts
.b      lda #4
; levels 4 (comparison) ... 10 (multiplication)
binexpr pha
        jsr unary
        jmp .l
binnext pha
.l      lda tok
        cmp #T_IS
        bne .n
        ldy #0                  ; is / is not -> == / !=
        lda (tp),y
        cmp #T_NOT
        bne .is
        jsr adv
        lda #T_NE
        !byte $2c
.is     lda #T_EQ
        sta tok
.n      ldy #0
        lda tok
        cmp #T_IN
        beq .in
        cmp #T_NOT
        bne .op
        lda (tp),y
        cmp #T_IN
        beq .in
        lda tok
.op     sec
        sbc #T_BIN0
        cmp #NBIN
        bcs .done
        tax
        pla
        pha
        sta t0
        lda binprec,x
        cmp t0
        bcc .done
        cmp #5                  ; op= belongs to the statement
        bcc .op2
        lda (tp),y
        cmp #T_ASSIGN
        beq .done
.op2    lda binprec,x
        ldy ek
        cpy #OP_jf
        bne .chain
        tay
        txa
        pha
        tya
        clc
        adc #1
        pha
        jsr adv
        pla
        jsr binexpr
        pla
        tax
        lda binprec,x
        cmp #4
        beq .cmp
        jsr emitbin
        jmp .l
.cmp    lda binop,x
        sta ek
        bne .l1
.done   pla
        rts
.in     pla                     ; in / not in
        pha
        cmp #5
        bcs .done
        lda ek
        cmp #OP_jf
        bne .bad
        lda tok
        cmp #T_IN
        beq .in1
        jsr adv
        lda #OP_jt
        !byte $2c
.in1    lda #OP_jf
        pha
        jsr adv
        lda #5
        jsr binexpr
        lda #OP_in
        jsr emit
        pla
        sta ek
.l1     jmp .l
; a < b < c: b stays on the stack, false jumps over the result. The rest is an ordinary comparison, so the chain can be long
.chain  cpy #OP_jt
        beq .bad
        ldx #emsch-emstab
        jsr emits
        jsr emitek
        jsr hole2
        lda #OP_jf
        sta ek
        lda #4
        jsr binnext
        jsr toval
        ldx #emsj4-emstab
        jsr emits
        jsr fill
        ldx #emspf-emstab
        jsr emits
        jmp .l
.bad    jmp syntax

!zone
unary   lda tok
        cmp #T_SUB
        beq .neg
        cmp #T_ADD
        beq .plus
        cmp #T_BXOR             ; ^x inverts the bits: the keyboard has no tilde
        beq .inv
        bne primary
.plus   jsr adv
        jmp unary
.inv    jsr adv
        jsr unary
        lda #OP_inv
        jmp emit
.neg    jsr adv
        lda tok                 ; -constant
        cmp #T_NUM8
        beq .k8
        cmp #T_NUM16
        bne .gen
        lda tv+1
        jmp .k
.k8     lda #0
        sta tv+1
.k      sec
        lda #0
        sbc tv
        sta tv
        lda #0
        sbc tv+1
        sta tv+1
        ora tv
        beq .kz
        lda #$ff
.kz     jsr pushka
        jmp postfix
.gen    jsr unary
        lda #OP_neg
        jmp emit

pushk   ldx #2
.pk     lda tv,x
        sta kval,x
        dex
        bpl .pk
        jmp emitk

!zone
primary lda #OP_jf
        sta ek
        lda tok
        ldx #.npr-1
.k      cmp .prt,x
        beq .kf
        dex
        bpl .k
        cmp #T_FN0
        bcc .const
        pha
        jsr builtin
        pla
        cmp #T_LOAD             ; load(...)(...): the loaded text is freed as it is run
        bne .pf
        lda tok
        cmp #T_LPAR
        bne .pf
        jsr args
        ldx #OP_exec
        jmp callx
.pf     jmp postfix
.kf     lda .prh,x
        pha
        lda .prl,x
        pha
        rts
.prt    !byte T_ID, T_NUM8, T_NUM16, T_HEX, T_LBIG, T_LFLT, T_LPAR, T_STR, T_LBRA
.npr    = *-.prt
.prl    !byte <(.id-1), <(.n8-1), <(.n16-1), <(.n16-1), <(.big-1), <(.flt-1), <(.par-1), <(.str-1), <(listexpr-1)
.prh    !byte >(.id-1), >(.n8-1), >(.n16-1), >(.n16-1), >(.big-1), >(.flt-1), >(.par-1), >(.str-1), >(listexpr-1)
.const  ldx #0
        stx tv+1
        cmp #T_FALSE
        beq .bool
        inx
        cmp #T_TRUE
        beq .bool
        cmp #T_NONE
        bne .bad
        jsr emnone
        jmp adv
.bool   stx tv
        lda #TY_BOOL
        !byte $2c
.n16    lda #0
pushka  sta tv+2                ; constant whose type is A
        jsr pushk
        jmp adv
.bad    jmp syntax
.str    jsr strk
        jmp postfix
strk    lda #OP_pushs
        jsr emit
        jsr emitoff
        lda tps
        sta p
        lda tps+1
        sta p+1
        ldy #1
        clc                     ; including the length
        lda (p),y
        adc #2
        sta t2
        iny
        lda (p),y
        adc #0
        sta t3
.sl     inc p
        bne .s1
        inc p+1
.s1     ldy #0
        lda (p),y
        jsr emit
        lda t2
        bne .s2
        dec t3
.s2     dec t2
        lda t2
        ora t3
        bne .sl
        jmp adv
.id     lda tv
        ldy #0
        jsr emitvar
        jmp advpost
.n8     lda #0
        sta tv+1
        sta tv+2
        jsr pushk
        jmp adv
.big    lda #TY_BIG
        !byte $2c
.flt    lda #TY_FLT
        pha
        lda #OP_pushf
        jsr emit
        pla
        jsr emit
        jsr emitoff
        ldx #0
.fl     lda tv,x
        jsr emit
        inx
        cpx #5
        bne .fl
        jmp adv
.par    jsr adv
        cmp #T_RPAR
        beq .unit
        jsr exprlist
.pe     jsr expr2
        jmp postfix
.unit   lda #0
        jsr mktuple
        jmp .pe

; calls f(...)
!zone
advpost jsr adv
postfix lda tok
        cmp #T_LPAR
        beq .call
        cmp #T_LBRA
        beq .sub
        cmp #T_DOT
        beq .meth
        rts
.call   jsr args
        ldx #OP_call
callx   pha
        txa
        jsr emit
.arg    pla
        jsr emit
        jmp postfix
.meth   jsr adv
        cmp #T_STR
        bne .m1
        jsr objcall
        jmp callx
.m1     sec
        sbc #T_METH0
        pha
        jsr adv
        jsr args
        tax
        lda #OP_meth
        jsr emit
        pla
        jsr emit
        txa
        pha
        jmp .arg
.sub    jsr adv
        cmp #T_COLON
        bne .s1
        jsr emnone
        jmp .s2
.s1     jsr expr
        lda tok
        cmp #T_COLON
        bne .item
.s2     jsr adv
        cmp #T_RBRA
        bne .s3
        jsr emnone
        jmp .s4
.s3     jsr expr
.s4     lda #OP_slice
        jsr emit
endbra
.end    lda #T_RBRA
        jsr expect
        jmp postfix
.item   jsr getfast
        jmp .end

mktuple ldx #TY_TUPLE
; A values from the stack into a sequence of type X
mkseq   pha
        lda #OP_mk
        jsr emitax
        pla
        jmp emit

; expression or comma-separated tuple
!zone
exprlist
        jsr expr
        lda tok
        cmp #T_COMMA
        bne .r
        lda #1
        pha
.l      jsr adv
        beq .e                  ; trailing comma
        cmp #T_RPAR
        beq .e
        jsr expr
        pla
        clc
        adc #1
        cmp #40
        bcs .many
        pha
        lda tok
        cmp #T_COMMA
        beq .l
.e      pla
        jmp mktuple
.r      rts
.many   jmp syntax

; [a, b, ...] or [expression for name in sequence if condition]
!zone
listexpr
        jsr adv
        cmp #T_COLON            ; [:] = empty dictionary
        beq .nodict
        cmp #T_RBRA
        bne .some
        lda #0
.mk     ldx #TY_LIST
        jsr mkseq
.end    jmp endbra
.nodict jsr adv
        lda #0
        ldx #TY_DICT
        jsr mkseq
        jmp .end
.some   jsr pushtp
        lda cp
        pha
        lda cp+1
        pha
        jsr expr
        lda tok
        cmp #T_FOR
        beq .comp
        cmp #T_COLON
        beq .dict
        pla
        pla
        pla
        pla
        lda #1
.l      pha
        jsr comma
        bne .le
        cmp #T_RBRA
        beq .le
        jsr expr
        pla
        clc
        adc #1
        cmp #32
        bcc .l
        bne .ap
        ldx #TY_LIST
        jsr mkseq
        lda #32
        bne .l
.ap     lda #OP_lapp0
        jsr emit
        lda #33
        bne .l
.le     pla
        cmp #32
        bcs .end
        bcc .mk
.dict   pla                     ; [key: value, ...]: from the start as a dictionary
        sta cp+1
        pla
        sta cp
        jsr pulltp
        lda #0
        sta laste+1
        jmp dictexpr
.comp   lda #0                  ; start the code over: the loop first
        sta laste+1
        pla
        sta cp+1
        pla
        sta cp
        lda #0
        ldx #TY_LIST
        jsr mkseq
        ldx #3
.sv     lda fchain,x
        pha
        dex
        bpl .sv
        jsr adv
        jsr pushtp              ; target variables
        jsr forhead
        lda cp                  ; start of the loop
        pha
        lda cp+1
        pha
        lda #OP_forr
        jsr hole
        tsx
        lda $0105,x
        sta t3
        lda $0106,x
        sta t2
        jsr fortarg
        jsr nofch
        lda tok
        cmp #T_IF
        bne .body
        jsr advcond
.body   lda tok
        cmp #T_RBRA
        bne .bad
        jsr pushtp
        lda fchain
        pha
        lda fchain+1
        pha
        tsx                     ; back to the start: the expression
        lda $010f,x
        sta tp+1
        lda $0110,x
        sta tp
        jsr advexpr
        lda #OP_lapp
        jsr emit
        pla
        sta fchain+1
        pla
        sta fchain
        jsr patchf
        jsr pulltp
        pla
        sta t3
        pla
        sta t2
        lda #OP_jmp
        jsr emit
        pla
        tax
        pla
        jsr emitrel
        lda t2
        sta p
        lda t3
        sta p+1
        jsr patch1
        pla                     ; target variables
        pla
        ldx #0
.rs     pla
        sta fchain,x
        inx
        cpx #4
        bne .rs
        pla
        pla
        jsr adv
        jmp .end
.bad    jmp syntax

; "name, ... in sequence" (tok = name): loop state to the stack
!zone
forhead lda tok
        cmp #T_ID
        bne .bad
        jsr adv
        jsr comma
        beq forhead
        lda #T_IN
        jsr expect
        cmp #T_RANGE
        bne .seq
        jsr adv
        jsr args
        tax
        beq .bad
        cmp #4
        bcs .bad
        lda #OP_range
        jmp emitax
.seq    jsr orexpr              ; no conditional expression: the if belongs to the comprehension
        lda #OP_iter
        jmp emit
.bad    jmp syntax

; ( expressions ) to the stack, A = count
!zone
args    lda #0
        pha
        jsr expl
        cmp #T_RPAR
        beq .end
.l      jsr expr
        pla
        clc
        adc #1
        cmp #40
        bcs .many
        pha
        jsr comma
        beq .l
.end    jsr expr2
        pla
        rts
.many   jmp syntax

; built-ins: opcode, possible operand, number of arguments
!zone
builtin cmp #T_PRINT
        bne .b0
        jmp prints
.b0     cmp #T_MIN
        bcc .b
        jmp pyfn
.b      sec
        sbc #T_FN0
        pha
        jsr adv
        jsr args
        sta t0
        pla
        tax
        lda fnargs,x
        bmi .var
        and #$0f
        cmp t0
        bne .bad
        lda fnop,x
        jsr emit
        cmp #OP_fn
        bne .v
        txa
        sec
        sbc #FN_MATH0
        jsr emit
.v      lda fnargs,x
        and #$40                ; does not return a value
        beq .r
.void
void    lda cp
        sta lastvoid
        lda cp+1
        sta lastvoid+1
emnone  lda #OP_pnone
        jmp emit
.r      rts
.var    lda fnop,x              ; number of arguments as the operand
        jsr emit
        cmp #OP_range
        bne .v1
        lda t0
        beq .bad
        cmp #4
        bcs .bad
        jsr emit
        lda #OP_rlist
        jmp emit
.v1     cmp #OP_lib
        bne .v2
        txa
        sec
        sbc #T_LIB0-T_FN0
        jsr emit
.v2     lda t0
        jsr emit
        jmp .v
.bad    cpx #FN_PEEK            ; peek(start, end)
        bne .err
        lda t0
        cmp #2
        bne .err
        lda #OP_peekr
        jmp emit
.err    jmp argerr

; print(a, b, end="")
!zone
prints  jsr adv
        jsr expl
        lda #0
.l      pha
.l1     lda tok
        cmp #T_RPAR
        beq .e
        cmp #T_ID
        bne .x
        ldy #0
        lda (tp),y
        cmp #T_ASSIGN
        beq .kw
.x      jsr expr
        pla
        clc
        adc #1
        pha
        jsr comma
        beq .l1
.e      ldx #OP_print
.fin    txa
        jsr emit
        jsr expr2
        pla
        jsr emit
        jmp void
.kw     ldy tv                  ; only end=
        jsr symaddr
        ldy #3
.c      lda (p),y
        cmp .end,y
        bne .bad
        dey
        bpl .c
        jsr adv
        jsr advexpr
        ldx #OP_printe
        bne .fin
.end    !byte 3, $45, $4e, $44
.bad    jmp syntax

; ================= statements =================
; Compiles block src -> cp (starts at cbase)
!zone
compile lda #0
        sta ltp
        lda whi
        sta ltp+1
        lda src
        sta tp
        lda src+1
        sta tp+1
        lda cbase
        sta cp
        lda cbase+1
        sta cp+1
        lda #0
        jsr emit2
        lda blkline
        jsr emit
        lda blkline+1
        jsr emit
        lda #0
        sta infunc
        sta lbase
        sta nloc
        sta lptype
        sta lptry
        sta trydepth
        sta lpbrk
        sta lpbrk+1
        sta lastvoid+1
        sta laste+1
        lda #OP_jf
        sta ek
        lda #1
        sta lineno
        sta curind
        jsr firstline
.l      lda lineind
        beq .end
        cmp #1
        bne .ind
        jsr stmtline
        jmp .l
.end    lda #OP_halt
        ldx cexec
        beq .h
        lda #OP_xend
.h      jmp emit
.ind    jmp syntax

; one line (and the blocks that belong to it); leaves the position at the start of the next line
!zone
stmtline
        jsr addline
        lda cp+1                ; the code must not run over the source
        clc
        adc #2
        cmp tp+1
        bcs .mem
        lda tok
        beq .empty
        cmp #T_IF
        beq .if
        cmp #T_WHILE
        beq .while
        cmp #T_FOR
        beq .for
        cmp #T_DEF
        beq .def
        cmp #T_TRY
        beq .try
simples jsr simple
        lda tok
        beq .empty
        lda #T_SEMI
        jsr expect
        bne simples
.empty  jmp nextline
.if     jmp st_if
.while  jmp st_while
.for    jmp st_for
.def    jmp st_def
.try    jmp st_try
.mem    jmp nomem

; : block
!zone
suite   lda #T_COLON
        jsr expect
        bne simples
.block  lda curind
        pha
        jsr nextline
        lda lineind
        cmp curind
        beq .bad
        bcc .bad
        sta curind
.l      jsr stmtline
        lda lineind
        cmp curind
        beq .l
        bcs .bad
        pla
        sta curind
        cmp lineind             ; must return to one of the outer levels
        bcs .r
.bad    jmp syntax
.r      rts

!zone
st_if   lda #0
        pha                     ; chain to the end of the statement
        pha
.again  jsr advcond
        lda fchain
        pha
        lda fchain+1
        pha
        jsr suite
        pla
        sta fchain+1
        pla
        sta fchain
        pla
        sta tchain+1
        pla
        sta tchain
        lda lineind
        cmp curind
        bne .none
        lda tok
        cmp #T_ELIF
        beq .more
        cmp #T_ELSE
        beq .more
.none   jsr patchf
.end    ldx #tchain
        jmp patch
.more   jsr jmpt
        jsr patchf
        lda tchain
        pha
        lda tchain+1
        pha
        lda tok
        cmp #T_ELIF
        beq .again
        jsr adv
        jsr suite
        pla
        sta tchain+1
        pla
        sta tchain
        jmp .end

; loop state to the stack / from the stack (below the return address)
!zone
lpsave  pla
        sta t2
        pla
        sta t3
        ldx #3
.l      lda lpbrk,x             ; lpbrk, lptop
        pha
        dex
        bpl .l
        lda lptype
        pha
        lda lptry
        pha
        lda trydepth
        pha
        jmp retra
lprest  pla
        sta t2
        pla
        sta t3
        pla
        sta trydepth
        pla
        sta lptry
        pla
        sta lptype
        ldx #0
.r      pla
        sta lpbrk,x
        inx
        cpx #4
        bne .r
        jmp retra
lptophere
        lda cp
        sta lptop
        lda cp+1
        sta lptop+1
        rts

!zone
st_while
        jsr lpsave
        jsr lptophere
        jsr advcond
        ldy #1
loopbody                        ; Y = type, fchain = exit
        sty lptype
        lda trydepth
        sta lptry
        lda #0
        sta lpbrk
        sta lpbrk+1
        lda fchain
        pha
        lda fchain+1
        pha
        jsr suite
        jsr loopbot
        pla
        sta fchain+1
        pla
        sta fchain
        jsr patchf
        ldx #lpbrk
        jsr patch
        jsr lprest
        rts

st_for  jsr lpsave
        jsr adv
        jsr pushtp
        jsr forhead
        jsr lptophere
        jsr nofch
        lda #OP_forr
        ldx #fchain
        jsr emitj
        pla
        sta t3
        pla
        sta t2
        jsr fortarg
        ldy #2
        bne loopbody

; C=0 if (tp) = arithmetic operator and '=' (e.g. +=)
!zone
isaug   ldy #0
        lda (tp),y
        sec
        sbc #T_BIN0
        cmp #NBIN
        bcs .no
        tax
        lda binprec,x
        cmp #5
        bcc .no2
        iny
        lda (tp),y
        cmp #T_ASSIGN
        bne .no2
        clc
        rts
.no2    sec
.no     rts

; simple statement
!zone
simple  lda tok
        cmp #T_ID
        bne .kw
        ldy #0
        lda (tp),y
        cmp #T_ASSIGN
        beq .assign
        cmp #T_COMMA
        beq .expr
        jsr isaug
        bcs .expr
        ; name op= expression
        lda tv
        pha
        ldy #0
        jsr emitvar
        jsr adv
        jsr augment
        jmp stpull
; tok = operator, then = and an expression
augment sec
        sbc #T_BIN0
        pha
        jsr adv
        jsr advexpr
        pla
        tax
        jmp emitbin
.assign lda tv
        pha
        jsr advrhs
        jmp stpull
; right side of an assignment; a = b = value stores the inner names on the way
advrhs  jsr adv
        jsr adv
        lda tok
        cmp #T_ID
        bne .rv
        ldy #0
        lda (tp),y
        cmp #T_ASSIGN
        bne .rv
        lda tv
        pha
        jsr advrhs
        lda #OP_dup
        jsr emit
        jmp stpull
.rv     jmp exprlist
.kw     ldx #.nkw-1
.k      cmp .kwt,x
        beq .kf
        dex
        bpl .k
.expr   jsr hasasg
        bcc .e1
        jmp multi
.e1     lda #0
        sta lastget+1
        jsr exprlist
        lda tok
        cmp #T_ASSIGN
        beq .item
        sec
        sbc #T_BIN0
        cmp #NBIN
        bcs .void
        jsr unget               ; a[i] op= value
        lda #OP_dup2
        ldx #OP_getitem
        jsr emitax
        lda tok
        jsr augment
        jmp .set
.item   jsr unget               ; a[i] = value
        jsr adv
        jsr exprlist
.set    lda #OP_setitem
        jmp emit
.void   lda lastvoid            ; print() etc.: drop the useless None
        cmp cp
        bcs .ev                 ; at a page boundary only the optimization is lost
        adc #1
        cmp cp
        bne .ev
        lda lastvoid+1
        cmp cp+1
        bne .ev
        lda lastvoid
        sta cp
        rts
.ev     lda infunc
        bne .pop
        lda cexec
        bne .res
        lda mode
        beq .prx
.pop    lda #OP_pop
        !byte $2c
.res    lda #OP_res
        !byte $2c
.prx    lda #OP_prx
        jmp emit
.kf     lda .kwh,x
        pha
        lda .kwl,x
        pha
        jmp adv
.kwt    !byte T_PASS, T_BREAK, T_CONTINUE, T_RETURN, T_GLOBAL, T_NONLOCAL, T_RAISE, T_DEL
.nkw    = *-.kwt
.kwl    !byte <(.pass-1), <(dobreak-1), <(docont-1), <(.ret-1), <(st_glob-1), <(st_nonl-1), <(st_raise-1), <(st_del-1)
.kwh    !byte >(.pass-1), >(dobreak-1), >(docont-1), >(.ret-1), >(st_glob-1), >(st_nonl-1), >(st_raise-1), >(st_del-1)

.pass   rts
.bad    jmp syntax
dobreak lda lptype
        beq .bad
        jsr unwind
        lda lptype
        cmp #2
        bne .b1
        lda #OP_pop3
        jsr emit
.b1     lda #OP_jmp
        ldx #lpbrk
        jmp emitj
docont  lda lptype
        beq .bad
        jsr unwind
        jmp jmptop
.ret    lda infunc
        beq .bad
        lda tok
        beq .rn
        cmp #T_SEMI
        beq .rn
        jsr exprlist
        jmp .re
.rn     jsr emnone
.re     lda #OP_ret
        jmp emit

; the tables (build/tables.inc) are at the end of the compiler module

; ---- name or keyword ----
; kwhead: position + 1 of the first word with initial a-z in table kwlow (kwlow2 from KWSPLIT on), 0 = no words.
; In the table: token (bit 7 = last of the letter) and the word without its initial, bit 7 set in the last character.
!zone ident
ident   jsr word
        ldx t0
        ldy LB,x
        cpy #$5b
        bcs .up
        cpy #KWSPLIT
        lda kwhead-$41,y
        beq .name
        tay
        lda #<(kwlow-1)
        ldx #>(kwlow-1)
        bcc .t
        lda #<(kwlow2-1)
        ldx #>(kwlow2-1)
.t      sta p
        stx p+1
.e      lda (p),y
        sta tok
        ldx t0
.c      iny
        inx
        lda (p),y
        and #$7f
        cmp LB,x
        bne .no
        lda (p),y
        bpl .c
        inx
        cpx t3
        beq .hit
.no     lda (p),y
        bmi .sk
        iny
        bne .no
.sk     iny
        lda tok
        bpl .e
.name   jsr symfind
        bcc .found
        jsr newsym
.found  lda #T_ID
        jsr put
        lda tok
        jsr put
        jsr defmark
        ldx t3
        rts
.up     lda #<uptab             ; capital letters: True, False, None and exceptions
        ldy #>uptab
        ldx #T_TRUE
        jsr match
        bcs .name
        bcc .put
.hit    lda tok
        and #$7f
        cmp #T_FN0
        bcc .put
        jsr fnname
        bcs .name
.put    jmp put
