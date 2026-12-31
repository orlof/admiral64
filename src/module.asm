; The compiler is at the top of the heap (M1BASE-HEAPTOP). It comes with the system, so the disk is not usually needed. When the
; program runs out of memory, the heap takes the compiler's place. When needed, the heap is moved back down and the compiler is read
; from the disk the system was loaded from (file COMPILER). htop = upper limit of the heap tells whether it is in memory.
!zone module

; Next block of the running text for compilation, see x_read (src/block.asm). C=1: the text ended.
; When the compiler is not in memory, "del name" does not need it. If it does not fit, other lines that free memory help too.
!zone exread
exread  ldx exb
        jsr isstr
        bne .end                ; the last block has already been run
        lda #TY_NONE
        sta typ+4,x
        txa
        clc
        adc #5
        sta gcsp
        lda htop
        cmp #>HEAPTOP
        bne .in
        jsr .line
        ldy #0
        jsr freevar
        bcc .done
        jsr need1
        bcc .in
        cmp #E_MEM
        bne .err
        ldy #1
        jsr freevar
        bcs .mem
        jsr need1
        bcs .err
.in     jmp x_read
.mem    lda #E_MEM
.err    jmp error
.done   ldx exb
        lda #TY_NONE
        sta typ,x
.end    sec
        rts
; short text not yet run -> LB, otherwise LB is made empty
.line   lda lo+1,x
        ora hi+1,x
        bne .no
        jsr ldp
        ldy #1
        lda (p),y
        bne .no
        dey
        lda (p),y
        cmp #80
        bcc .cp
.no     lda #0
.cp     tay
        lda #0
        sta LB,y
        iny
.c      cpy #2
        bcc .cr
        lda (p),y
        jsr norm
        sta LB-2,y
        dey
        bne .c
.cr     rts

; not enough memory, Y = attempt: 0 = collection, otherwise the next means; C=1: nothing left
!zone gcmore
gcmore  cpy #0
        beq .gc
more    lda typ+CACHE           ; compiled nameless defs
        cmp #TY_NONE
        bne .drop
        lda phase
        bne .no
        lda htop
        cmp #>HEAPTOP
        beq .no                 ; C=1
        lda #>HEAPTOP
        sta gtop
.gc     jsr gc
        clc
        rts
.no     sec
        rts
.drop   jsr gcdrop
        clc
        rts
gcdrop  lda #TY_NONE
        sta typ+CACHE
        jmp gc

; C=1: the space reserved for compilation remains after the move too
lowfits sec
        lda htop
        sbc hp+1
        eor #$ff
        sec
        adc lowto
        bcc .f
        clc                     ; one of the reserved pages may be missing: 4 are enough for compiling (see newblk)
        adc #1
        cmp hlim
.f      rts

!zone need
; compiler into memory through the vector vload. C=1: failed, A = error
need1   ldx htop
        cpx #>HEAPTOP
        clc
        bne .f
        lda #>M1BASE
        jsr lower
        bcs .f
        lda #0                  ; <> low byte of IDENT; the id is at the end of the file
        sta M1IDENT
        tsx                     ; a disk error returns to needback
        stx needsp
.open   ldx #8
        stx nlen
.nm     lda .n0-1,x
        sta nbuf-1,x
        dex
        bne .nm
        jsr openrd
        ldx #4
        jsr inon
        lda #<M1LOAD
        sta capp
        lda #>M1LOAD
        sta capp+1
        jsr chrin
        jsr capput
.l      jsr ldblk
        bmi .e
        bne .uud
        lda capp                ; the low byte decreases by two until all 28 blocks have been read
        bpl .l
.e      jsr ldend
        lda M1IDENT
        cmp #<IDENT
        bne needback
        lda M1IDENT+1
        cmp #>IDENT
        clc
        beq .x
needback
        lda #>HEAPTOP
        sta gtop                ; there is no file: heap back up
        jsr gc
        ldx #.msge-.msg
.b      lda .msg-1,x
        sta sbuf-1,x
        dex
        bne .b
        lda #E_IO
        sec
.x      ldx #0
        stx needsp
.f      rts
.uud    jsr ldend
        jmp .open
.n0     !text "COMPILER"
!convtab pet
.msg    !text "no system disk", 0
.msge
!convtab raw

; Lines that free memory, without the compiler. LB holds "del name": the variable is removed, t0 = 4. Y = 1: also
; "name = constant" with no letters in it, and "heap(...": the old value or reservation is freed, and the line must still be run
; (t0 = 0). "reset()" does not return. C=1: the line is not one of these.
!zone freevar
freevar sty .all
        ldx #.rese-.res-1       ; "reset()"
.rc     lda LB,x
        cmp .res,x
        bne .nr
        dex
        bpl .rc
; reset(): memory to its state after startup and back to the prompt. Programs in progress end, the shell too. Only qdisk stays
l_reset lda #RAMIO
        sta $01
        sei                     ; own interrupt routine off: its memory may be freed
        lda #<$ea31
        sta $0314
        lda #>$ea31
        sta $0315
        lda #$81                ; the Kernal's timer interrupt, if the program changed it to raster
        sta $dc0d
        lda #0
        sta $d01a
        sta $d01d               ; wide sprite of the status display
        cli
        sta csp                 ; no program is in progress
        sta cexec
        lda #STACKBOT
        sta gcsp
        jsr clrvars
        jsr freeheap
        jsr quiet
        sta phase               ; A = 0
        jsr gcdrop              ; modules detached and compiled texts dropped
        jmp repl
.nr     ldx #.heape-.heap-1
.h      lda LB,x
        cmp .heap,x
        bne .nh
        dex
        bpl .h
        dey
        bne .no
        sty t0
freeheap
        lda #>USER
        jsr setbase
        jsr novic
        jsr textmode
        clc
        rts
.nh     ldx #3
.d      lda LB,x
        cmp .del,x
        bne .name
        dex
        bpl .d
        ldx #4
        !byte $2c
.name   ldx #0
        stx t0
.w      lda LB,x
        beq .we
        cmp #'='
        beq .we
        cmp #$20
        beq .we
        inx
        bne .w
.we     stx t3
.sp     lda LB,x
        inx
        cmp #$20
        beq .sp
        ldy t0
        beq .as
        cmp #0
        beq .find
.no     sec
        rts
.as     ldy .all
        beq .no
        cmp #'='
        bne .no
        cmp LB,x
        beq .no
.c      lda LB,x
        beq .find
        inx
        cmp #$41
        bcc .c
        cmp #$5b
        bcc .no
        cmp #$60
        bcc .c
        bcs .no
.find   jsr symfst
        ldx #0
.s      cpx nsym
        beq .no
        stx .id+1
        lda t3
        sec
        sbc t0
        ldy #0
        cmp (p),y
        bne .nx
        ldx t0
.m      iny
        lda (p),y
        cmp LB,x
        bne .nx
        inx
        cpx t3
        bne .m
.id     ldx #0
        lda #TY_UNDEF
        sta gt,x
        clc
        rts
.nx     jsr symnxt
        ldx .id+1
        inx
        bne .s
.all    !byte 0
.del    !byte $44, $45, $4c, $20
.heap   !byte $48, $45, $41, $50, $28, $30, $58, $33, $30, $30, $30, $29, 0
.heape
.res    !byte $52, $45, $53, $45, $54, $28, $29, 0
.rese

; Prompt without the compiler (A = error): there is no disk, or the program left so much in its variables that the compiler does
; not fit.
!zone nocomp
nocomp  cmp #E_IO
        beq .disk
        lda #<prompt1
        ldy #>prompt1
        jsr .read
        beq .rep                ; empty line
        ldy #1
        jsr freevar
        bcs .hint
        lda t0
        bne .rep
        jsr need1
        bcs nocomp
        inc pend                ; the line is still in LB
        jmp replin
.hint   lda #<.full
        ldy #>.full
        jsr puts
.rep    jmp repl
.disk   lda #<.ins
        ldy #>.ins
        jsr .read
        jmp repl
; prompt A/Y, line -> LB. Z=1: empty
.read   jsr puts
!if TEST {
        lda mode
        beq .kb
        lda typ+2               ; the line that ended the previous block, see savepend
        cmp #TY_STR
        bne .f0
        ldx #TY_NONE
        stx typ+2
        ldx #2
        jsr ldp
        ldy #0
        lda (p),y
        tax
        tay
        iny
        lda #0
        sta LB,x
.fc     lda (p),y
        cpy #1
        beq .fd
        sta LB-2,y
        dey
        bne .fc
.fd     lda LB
        rts
.f0     lda ateof
        beq .f1
        jmp testend
.f1     ldx #3
        jsr inon
.kb
}
        ldx #0
.l      stx .lx+1
        jsr linein
        jsr norm
.lx     ldx #0
        cmp #13
        beq .e
        sta LB,x
        inx
        cpx #80
        bcc .l
.e      lda #0
        sta LB,x
!if TEST {
        lda mode
        beq .kb2
        lda $90
        beq .f2
        inc ateof
.f2     jsr inoff
        lda LB
        rts
.kb2
}
        jsr newline
        lda LB
        rts
!convtab pet
.full   !text "MemoryError: del name or reset()", 13, 0
.ins    !text "insert system disk, press return ", 0
!convtab raw
