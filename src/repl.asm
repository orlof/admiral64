; Interactive mode, printing and error messages ($E000-, run in mode $34).

; name record of id Y -> p: length (0 = free id), characters. The records are consecutive from page ubase on.
!zone symaddr
symaddr jsr symfst
        tya
        tax
        beq .r
.l      jsr symnxt
        dex
        bne .l
.r      rts
symfst  lda ubase
        sta p+1
        lda #0
        sta p
        rts
symnxt  ldy #0
        lda (p),y
symadd  sec
        adc p
        sta p
        bcc .r
        inc p+1
        rts

; ---- dir(): names of the globals as a list ----
!zone names
op_dir  jsr newlist
        lda #0
        sta .i
.l      ldy .i
        cpy nsym
        beq .e
        lda gt,y
        cmp #TY_UNDEF
        beq .n
        jsr symaddr
        ldy #0
        sty n1+1
        lda (p),y
        sta n1
        lda p
        ldy p+1
        clc
        adc #1
        bcc .m
        iny
.m      ldx vs
        jsr mkstr
        jsr addvs
.n      inc .i
        bne .l
.e      jmp ret
.i      !byte 0
; empty list as the result of the function: xs = ls = list, vs = the slot above it
newlist sty ys
        stx xs
        stx ls
        inx
        stx vs
        dex
        jsr emptyl
        jmp newseq
addvs   ldx vs                  ; value vs to the end of list ls
        inx
        stx gcsp
        jmp append
; n1 (< 256) characters from address A/Y (not in the heap) -> string in slot X
mkstr   sta .s+1
        sty .s+2
        stx gcsp
        jsr stralloc
        ldy n1
        beq .r
.c      dey
.s      lda $ffff,y
        sta (a2),y
        tya
        bne .c
.r      rts

; sbuf from position X up to character A -> string in slot Y; X = end
!zone sbfld
sbfld   sta .d+1
        sty .sl+1
        stx .fs+1
.f      lda sbuf,x
        beq .fe
.d      cmp #0
        beq .fe
        inx
        bne .f
.fe     stx .en+1
        txa
        sec
.fs     sbc #0
        sta n1
        lda #0
        sta n1+1
        lda .fs+1
        clc
        adc #<sbuf
        ldy #>sbuf
        bcc .sl
        iny
.sl     ldx #0
        jsr mkstr
.en     ldx #0
        rts

manymsg !word 14
        !pet "too many names"

!zone repl
; ---- main loop ----
repl    ldx #$ff
        txs
        stx errv
        stx exb
        inx
        stx hsp
        stx errcode
        stx csp
        stx fp
        stx cexec
        stx anon
        cld
        lda #TY_NONE
        sta typ
        sta typ+1
        lda #STACKBOT
        sta gcsp
        jsr need1
        bcc replin
        jmp nocomp
replin  jsr readblk
        bcs .eof
        jsr compblk
        lda #TY_CODE
        sta typ
        lda p
        sta lo
        lda p+1
        sta hi
        jsr savepend
        clc
        lda lo
        adc #4
        tay
        lda hi
        adc #0
        jsr vmrun
        jmp repl
.eof
!if TEST { jmp testend }
        jmp repl

!zone savepend
; save line LB as a string in the heap, because the text to be run uses LB
savepend
        lda pend
        beq .r
        jsr wspace
        bcc .mem
        beq .mem
        lda #0
        sta pend
        sta g1
        ldx wlo
        stx g1+1
        tax
        tay
        iny
        sta (g1),y
        iny
.s      lda LB,x
        beq .e
        sta (g1),y
        iny
        inx
        bne .s
.e      sty g3
        txa
        ldy #0
        sty g3+1
        sta (g1),y
        jsr commit
        ldx #2
        jmp setstr
.r      rts
.mem    jmp memerr

; limits of the work area
wspace  ldx perm+1
        inx
        stx wlo
        lda hp+1
        sta whi
        sec
        sbc wlo
        rts
; PETSCII -> 7 bits: uppercase letters $61-$7a, | = $7c
!zone norm
norm    cmp #$80
        bcc .r
        cmp #$a0
        beq .sp
        cmp #$dd                ; shift + minus
        beq .bar
        sec
        sbc #$60
        rts
.sp     lda #$20
.r      rts
.bar    lda #$7c
        rts

; ================= printing =================
outt01  lda #0
        sta t2
        jsr wide2fac
        jmp intout
!zone puts
puts    sta .a+1
        sty .a+2
        ldy #0
.a      lda $ffff,y
        beq .r
        jsr cout
        iny
        bne .a
.r      rts
newline lda #13
        jmp cout

!zone op_print
op_print                        ; operand is the number of values
        +fetch
        jsr .args
        jsr newline
.done   jmp retvoid
op_printe                       ; like print, but the topmost value is the line ending (end=)
        +fetch
        dex
        jsr .args
        ldy sgnb
        lda typ,y
        cmp #TY_STR
        bne .bad
        jsr printstr
        jmp .done
.bad    jmp typeerr
.args   sty ys                  ; A values below slot X
        sta t0
        stx sgnb
        txa
        sec
        sbc t0
        sta xs
        sta sgna
        inx
        stx ptop
.l      lda sgna
        cmp sgnb
        beq .e
        cmp xs
        beq .f
        lda #$20
        jsr cout
.f      lda sgna
        pha
        tay
        jsr printval
        pla
        sta sgna
        inc sgna
        bne .l
.e      rts

op_prx  dex                     ; value of an expression at the prompt
        lda typ,x
        cmp #TY_NONE
        beq .n
        sty ys
        stx xs
        inx
        stx ptop
        dex
        txa
        tay
        jsr printrepr
        jsr newline
        ldx xs
        ldy ys
.n      jmp next

; value of stack slot Y to the screen
!zone printval
printval
        lda typ,y
        cmp #TY_BOOL
        beq .bool
        cmp #TY_NONE
        beq .none
        cmp #TY_FUN
        beq .fun
        cmp #TY_STR
        beq .str
        cmp #TY_LIST
        bcc .num
        cmp #TY_BARR
        beq .barr
        cmp #TY_DICT+1
        bcc .seq
.num    pha
        ldx #0
        stx $70
        jsr ldnum
        pla
        cmp #TY_FLT
        bne intout
        jmp fltout
.str    jmp printstr
.seq    jmp printseq
.barr   tya                     ; <bytearray: length>
        pha
        lda #<s_barr
        ldy #>s_barr
        jsr puts
        pla
        tax
        jsr loadseq
        lda n2
        sta facx+4
        lda n2+1
        sta facx+3
        lda #0
        sta facx+2
        sta facx+1
        jsr intdig
        lda #'>'
        jmp cout
.bool   lda lo,y
        beq .false
        lda #<s_true
        !byte $2c               ; skip the next lda
.false  lda #<s_false
        !byte $2c
.none   lda #<s_none
        !byte $2c
.fun    lda #<s_fun
        ldy #>s_true
        jmp puts

; FAC as an integer, exact up to 32 bits
!zone intout
intout  lda facx
        beq .zero
        cmp #$a1
        bcs fltraw
        lda facx+5
        bpl .pos
        lda #'-'
        jsr cout
.pos    lda facx
.sh     cmp #$a0                ; shift the units to the right edge
        beq .dig
        lsr facx+1
        ror facx+2
        ror facx+3
        ror facx+4
        clc
        adc #1
        bne .sh
.dig
intdig  ldy #0                  ; digits to the stack, number in facx+1...+4
.d      lda #0
        ldx #32
.v      asl facx+4
        rol facx+3
        rol facx+2
        rol facx+1
        rol
        cmp #10
        bcc .v0
        sbc #10
        inc facx+4
.v0     dex
        bne .v
        pha
        iny
        lda facx+1
        ora facx+2
        ora facx+3
        ora facx+4
        bne .d
.o      pla
        ora #'0'
        jsr cout
        dey
        bne .o
        rts
.zero   lda #'0'
        jmp cout
fltraw  jsr fout
        ldy #0
        beq outs

; float the Python way: 0.5, 3.0, 1e+20
!zone fltout
fltout  jsr fout
        ldy #0
        lda $0100
        cmp #'-'
        bne .s
        jsr cout
.s      iny
        lda $0100,y
        cmp #'.'
        bne .d
        lda #'0'
        jsr cout
.d      tya
        tax
.c      lda $0100,x             ; is there a . or e
        beq .none
        cmp #'.'
        beq outs
        cmp #$45
        beq outs
        inx
        bne .c
.none   jsr outs
        lda #'.'
        jsr cout
        lda #'0'
        jmp cout
outs    lda $0100,y
        beq .r
        cmp #$20
        beq .sk
        jsr cout
.sk     iny
        bne outs
.r      rts

; ================= errors: A = code =================
!zone showerr
showerr jsr quiet
        jsr newline
        ldx #STACKBOT           ; the stack is no longer needed
        stx ptop
        jsr fmterr
        lda #0
        sta phase
        jsr newline
        jmp repl
quiet   jsr textmode            ; text visible, sprites and sounds off
        lda #RAMIO
        sta $01
        lda #0
        sta $d015
        sta $d404
        sta $d40b
        sta $d412
        sta $d418
        ldx #NORM
        stx $01
        sta blkopen
        sta pend
        rts
; latest error: name, value and line. ptop = free stack slot
fmterr  lda errcode
        jsr errname
        ldy #1
        lda typ,y
        cmp #TY_UNDEF
        bne .val
        lda errcode
        cmp #E_IO
        beq .io
        cmp #E_NAME
        bne .end
        ldy errsym
        cpy #$ff
        beq .end
        jsr .col
        ldy errsym
        jsr symaddr
        ldy #0
        lda (p),y
        tax
.nl     iny
        lda (p),y
        jsr cout
        dex
        bne .nl
        beq .end
.val    jsr .col
        ldy #1
        jsr printval
        jmp .end
.io     jsr .col
        jsr putsbuf
.end    lda errno
        ora errno+1
        beq .done
        lda #<.line
        ldy #>.line
        jsr puts
        ldx errno
        ldy errno+1
        stx t0
        sty t1
        lda cexec               ; editor cursor
        beq .nc
        stx errline
        sty errline+1
.nc     jmp outt01
.done   rts
.col    lda #<.colon
        ldy #>.colon
        jmp puts

!convtab pet
.colon  !text ": ", 0
.line   !text " line ", 0
prompt1 !text ">>> ", 0
prompt2 !text "... ", 0
s_true  !text "True", 0
s_false !text "False", 0
s_none  !text "None", 0
s_fun   !text "<function>", 0
!if >s_true != >s_fun { !error "printval: s_true...s_fun must be on the same page" }
!convtab raw
