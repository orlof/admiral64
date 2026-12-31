; Exceptions. Code 40 + n corresponds to keyword T_EXC0 + n (src/tokens.txt), from which
; the name in the message is also printed. The handler stack is in the BASIC input buffer.
NHANDLERS = 16
h_x     = $0200
h_csp   = $0210
h_fp    = $0220
h_y     = $0230
h_hi    = $0240

vmsp    !byte 0

!zone errmain
errmain ldx #0                  ; <> 0: reading the compiler was interrupted, see need1
needsp  = *-1
        beq .n
        txs
        jmp needback
.n      stx capt
        cmp #40                 ; the ROM's own error codes
        bcs .own
        ldx #E_ZERO
        cmp #20
        beq .map
        ldx #E_OVF
        cmp #15
        beq .map
        ldx #E_VALUE
.map    txa
.own    sta errcode
        jsr calclim
        jsr errinfo
erragain
        ldx hsp
        beq .show
        ldx vmsp                ; clean up the stacks and continue from the handler
        txs
        dec hsp
        ldx hsp
        lda #0
        sta phase
        lda h_csp,x
        sta csp
        jsr fixexb
        lda h_fp,x
        sta fp
        lda h_hi,x
        sta ip+1
        lda h_y,x
        sta ys
        lda h_x,x
        tax
        ldy errv
        cpy #$ff
        beq .none
        jsr cpyx
        jmp .go
.none   lda #TY_NONE
        sta typ,x
.go     inx
        lda #$ff
        sta errv
        ldy ys
        jmp next
.show   ldx #$ff
        txs
        lda errcode
        jmp showerr

; Save the error details before the stacks are cleaned up: errno = line (0 = not known), stack slot 1 = value
!zone errinfo
errinfo lda csp
        pha
        lda fp
        pha
        lda exb
        pha
        jsr findline
        pla
        sta exb
        pla
        sta fp
        pla
        sta csp
        lda errcode             ; at the prompt a line only for a syntax error
        cmp #E_SYNTAX
        beq .k
        lda phase
        beq .k
        lda cexec
        bne .k
        sta errno
        sta errno+1
.k      ldx #1
        ldy errv
        cpy #$ff
        bne .v
        lda #TY_UNDEF
        sta typ,x
        rts
.v      jmp cpyx

!zone excops
op_setup                        ; try: address of the handler
        lda ip+1
        sta t1
        clc
        tya
        adc (ip),y
        sta t0
        php
        +skip
        lda (ip),y
        plp
        adc t1
        sta t1
        +skip
        sty ys
        ldy hsp
        cpy #NHANDLERS
        bcs .deep
        txa
        sta h_x,y
        lda csp
        sta h_csp,y
        lda fp
        sta h_fp,y
        lda t0
        sta h_y,y
        lda t1
        sta h_hi,y
        inc hsp
        ldy ys
        jmp next
.deep   jmp recerr
op_popblk
        dec hsp
        jmp next
op_jnexc                        ; code, address: jump if the exception is a different one
        jsr fetchb
        cmp #E_ANY
        beq .any
        cmp errcode
        beq .m
.no     jmp dojump
.any    lda errcode
        cmp #E_STOP
        beq .no
.m      jmp nojump
op_raise
        jsr fetchb
        sta errcode
        dex
        jsr isnone
        beq .nv
        stx errv
.nv     lda errcode
        jmp error
op_reraise                      ; the same error again: value and line are saved (errinfo)
        lda typ+1
        cmp #TY_UNDEF
        beq .na
        lda #1
        sta errv
.na     jmp erragain
; except X as e: value of the exception or, if it has none, the name as text
op_excstr
        dex
        jsr isnone
        beq .mk
        inx
        jmp next
.mk     sty ys
        stx xs
        inx
        stx gcsp
        jsr capbegin
        lda errcode
        cmp #E_IO
        bne .nm
        jsr putsbuf
        jmp .e
.nm     jsr errname
.e      jsr capend
        jmp ret
op_error                        ; error(): latest error as text, as at the prompt
        sty ys
        stx xs
        stx gcsp
        stx ptop
        jsr capbegin
        lda errcode
        beq .e
        jsr fmterr
        jmp .e
; returning from a function inside a try block removes the handlers of that function
dropblk ldy hsp
        beq .r
        lda csp
        cmp h_csp-1,y
        bcs .r
        dec hsp
        bcc dropblk
.r      rts

; name of exception A to the screen
!zone errname
errname sec
        sbc #40-(T_EXC0-T_TRUE)
        tax
        lda #<uptab
        sta p
        lda #>uptab
        sta p+1
        ldy #0
        cpx #0
        beq .p
.s      lda (p),y
        php
        inc p
        bne .s1
        inc p+1
.s1     plp
        bpl .s
        dex
        bne .s
.p      lda (p),y
        pha
        and #$7f
        jsr cout
        pla
        bmi .r
        iny
        bne .p
.r      rts
putsbuf lda #<sbuf
        ldy #>sbuf
        ldx sbuf
        bne .io1
        lda #<.nodev
        ldy #>.nodev
.io1    jmp puts
!convtab pet
.nodev  !text "no device", 0
!convtab raw
