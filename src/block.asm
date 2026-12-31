; Reading and compiling blocks: in the compiler module (see src/module.asm).

; ================= read a block: C=1 if the source ended =================
!zone readblk
readblk lda #0
        sta tq
        sta bd
        sta tql
        sta blkopen
        sta lineno
        lda #1
        sta phase
        sta blkline
        lda #0
        sta blkline+1
.l      jsr srcline
        bcs .eof
        lda tq
        ora bd
        bne .add                ; multi-line string or bracket unfinished
        ldx #0
.b      lda LB,x
        beq .blank
        cmp #'#'
        beq .blank
        cmp #$20
        bne .text
        inx
        bne .b
.blank  lda blkopen
        beq .l
        lda cexec               ; on the keyboard an empty line ends the block
        ora mode
        beq .ready
        jsr dotok               ; otherwise included because of the line numbers
        jmp .l
.text   lda blkopen
        beq .new
        txa
        bne .add                ; indented: continues the block
        ldy #<(.else-.cont)
        jsr .is
        beq .add
        ldy #<(.elif-.cont)
        jsr .is
        beq .add
        ldy #<(.exc-.cont)
        jsr .is
        beq .add
        inc pend
.ready  clc
        rts
.new    jsr newblk
.add    jsr dotok
        lda tq
        ora bd
        bne .l
        ldy #1                  ; a compound statement waits for a continuation
        lda (src),y
        cmp #T_IF
        bcc .ready
        cmp #T_ELIF
        bcc .l
        bcs .ready
.eof    lda tq
        ora bd
        bne .bad
        lda blkopen
        bne .ready
        lda #0
        sta phase
        sec
        rts
.bad    jmp synerr
.is     ldx #0
.i      lda .cont,y
        beq .w
        cmp LB,x
        bne .r
        iny
        inx
        bne .i
.w      lda LB,x                ; next character: space or :
        cmp #$20
        beq .r
        cmp #':'
.r      rts
.cont
.else   !byte $45,$4c,$53,$45,0
.elif   !byte $45,$4c,$49,$46,0
.exc    !byte $45,$58,$43,$45,$50,$54,0

dotok   inc lineno
        jmp tokline

; source to the middle of the work area, compiled code to its start
!zone newblk
newblk  jsr .ok
        bcs .room
        jsr gc
.dr     jsr .ok
        bcs .room
        jsr more
        bcc .dr
        jsr wspace
        bcs .room
.mem    jmp memerr
.ok     jsr wspace              ; C=1: there are at least 12 pages
        bcc .r
        cmp #12
.r      rts
.room   clc
        lda wlo
        adc whi
        ror
        sta src+1
        lda wlo                 ; when space is tight, the reserved pages are used (RESERVE)
        clc
        adc #RESERVE-2
        cmp src+1
        bcc .mid
        sta src+1
.mid    lda src+1
        cmp whi
        bcs .mem
        sta srcw+1
        lda #0
        sta src
        sta srcw
        sta lineno
        lda #1
        sta blkopen
        lda cexec
        beq .r
fl2blk  lda fline
        sta blkline
        lda fline+1
        sta blkline+1
        rts

; compile the block that was read: p = code object
compblk lda #0
        sta blkopen
        tay
        sta (srcw),y            ; end of the block
        ldx perm+1              ; code to the start of the work area; the names may have grown
        inx
        stx cbase+1
        lda #0
        sta cbase
        jsr compile
        jsr linetab
        lda cbase
        sta g1
        lda cbase+1
        sta g1+1
        sec
        lda cp
        sbc cbase
        sta g3
        lda cp+1
        sbc cbase+1
        sta g3+1
        jsr commit
        lda #0
        sta phase
        jmp calclim

; ================= read a line -> LB =================
!zone srcline
srcline lda cexec
        bne strline
  lda pend
        beq .p2
        lda #0
        sta pend
        clc
        rts
.p2     lda typ+2
        cmp #TY_STR
        beq .p3
        jmp getline
.p3     ldx #2                  ; line saved for the duration of the run
        jsr ldp
        lda #TY_NONE
        sta typ+2
        ldy #0
        lda (p),y
        tax
        ldy #2
.c      txa
        beq .z
        lda (p),y
        sta LB-2,y
        iny
        dex
        jmp .c
.z      sta LB-2,y
        clc
        rts
; next line from the string being run
!zone strline
strline ldx exb
        jsr isstr
        beq .t
.end    sec
        rts
.t      jsr ldp
        lda lo+1,x
        sta lstart
        lda hi+1,x
        sta lstart+1
        ldy #0                  ; g3 = remaining
        sec
        lda (p),y
        sbc lstart
        sta g3
        iny
        lda (p),y
        sbc lstart+1
        sta g3+1
        ora g3
        beq .end
        clc
        lda p
        adc #2
        sta p
        bcc .p
        inc p+1
        clc
.p      lda p
        adc lstart
        sta g1
        lda p+1
        adc lstart+1
        sta g1+1
        inc fline
        bne .f
        inc fline+1
.f      jsr lineinit
.l      lda g3
        ora g3+1
        beq .e
        lda g3
        bne .d
        dec g3+1
.d      dec g3
        ldy #0
        lda (g1),y
        inc g1
        bne .g
        inc g1+1
.g      cmp #13
        beq .e
        jsr chline
        jmp .l
.e      jsr lineend
        ldx exb
        sec
        lda g1
        sbc p
        sta lo+1,x
        lda g1+1
        sbc p+1
        sta hi+1,x
        clc
        rts

; character A to line LB at X; the contents of strings are kept as they are
!zone chline
lineinit
        ldx #0
        stx chesc
        stx chlong
        stx chstart
        dex
        stx chempty
        inx
        lda tq
        sta chq
        sta chtri
        rts
chline  ldy chq
        bne .in
        jsr norm
        cmp #$22
        beq .open
        cmp #$27
        bne .put
.open   sta chq
        ldy #0
        sty chtri
        cpx chempty              ; right after an empty string: third quote
        bne .o1
        cmp cheq
        bne .o1
        sta chtri
.o1     inx
        stx chstart
        dex
        jmp .put
.in     ldy chesc
        beq .ne
        ldy #0
        sty chesc
        beq .put
.ne     cmp #$5c
        bne .nb
        inc chesc
        bne .put
.nb     cmp chq
        bne .put
        ldy chtri
        bne .t3
        ldy #0
        sty chq
        cpx chstart
        bne .put
        inx                     ; an empty string ended here
        stx chempty
        dex
        sta cheq
        beq .put
        bne .put
.t3     cpx #2
        bcc .put
        cmp LB-1,x
        bne .put
        cmp LB-2,x
        bne .put
        dex
        dex
        cpx chstart
        inx
        inx
        bcc .put
        ldy #0
        sty chq
.put    cpx #LBMAX
        bcs .over
        sta LB,x
        inx
        rts
.over   inc chlong
        rts
lineend lda #0
        sta LB,x
        lda chlong
        beq .r
        inc lineno
        lda cexec
        beq synerr
        lda #1
        sta lineno
        jsr fl2blk
synerr  lda #E_SYNTAX
        jmp error
.r      rts

; ---- line from the keyboard or the test file -> LB (7-bit). C=1: ended ----
!zone getline
getline lda mode
        bne .f0
        jsr textmode
        lda #<prompt1
        ldy #>prompt1
        ldx blkopen
        beq .p
        lda #<prompt2
        ldy #>prompt2
.p      jsr puts
        jmp .go
.f0     lda ateof
        cmp #1
        bcs .r
        ldx #3
        jsr inon
.go     jsr lineinit
.l      stx .x+1
        jsr linein
.x      ldx #0
        cmp #13
        beq .e
        jsr chline
        lda mode
        beq .l
        lda $90
        beq .l
.e      lda mode
        beq .kb
        stx .y+1
        jsr inoff
        lda $90
        beq .y
        inc ateof
.y      ldx #0
        jsr lineend
        clc
.r      rts
.kb     jsr lineend
        jsr newline
        clc
        rts
; the next block is read (exread), C=1: the text ended
!zone exec
x_read  ldx exb
        lda #1
        sta cexec
        lda lo+2,x
        sta fline
        lda hi+2,x
        sta fline+1
        jsr readblk
        bcs .xr
        ldx exb
        lda pend
        beq .np
        lda #0                  ; the line is read again for the next block
        sta pend
        lda lstart
        sta lo+1,x
        lda lstart+1
        sta hi+1,x
        lda fline
        bne .fl
        dec fline+1
.fl     dec fline
.np     lda fline
        sta lo+2,x
        lda fline+1
        sta hi+2,x
        jsr ldp                ; last block read: the text can be freed
        ldy #0
        lda (p),y
        cmp lo+1,x
        bne .more
        iny
        lda (p),y
        cmp hi+1,x
        bne .more
        lda #TY_NONE
        sta typ,x
.more   jsr trim
        clc
.xr     rts
; load(...)(): the part already read becomes a dead object of its own, so that memory suffices for a large program.
; p = text; the new header and length fit on top of the characters already read
trim    jsr isstr
        bne .tr0
        lda typ+3,x
        lsr
        bcc .tr0
        lda lo+1,x              ; g3 = to be removed: even, at least 8
        and #$fe
        sta g3
        ldy hi+1,x
        sty g3+1
        bne .t1
        cmp #8
        bcs .t1
.tr0    rts
.t1     lda lo+1,x
        and #1
        sta lo+1,x
        lda #0
        sta hi+1,x
        ldy #0                  ; new length
        sec
        lda (p),y
        sbc g3
        pha
        iny
        lda (p),y
        sbc g3+1
        pha
        sec                     ; g1 = old header, g2 = new
        lda p
        sbc #4
        sta g1
        lda p+1
        sbc #0
        sta g1+1
        clc
        lda g1
        adc g3
        sta g2
        lda g1+1
        adc g3+1
        sta g2+1
        ldy #5
        pla
        sta (g2),y
        dey
        pla
        sta (g2),y
        lda #0
        dey
        sta (g2),y
        dey
        sta (g2),y
        ldy #0
        sec
        lda (g1),y
        sbc g3
        sta (g2),y
        iny
        lda (g1),y
        sbc g3+1
        sta (g2),y
        lda g3+1
        sta (g1),y
        dey
        lda g3
        sta (g1),y
        clc
        lda g2
        adc #4
        sta lo,x
        lda g2+1
        adc #0
        sta hi,x
        rts
; ================= line table =================
; The compiler records (address, line) pairs at the end of the work area; the table goes after the code:
; (address increment, line)..., 0, 0
!zone lines
addline lda ltp
        sec
        sbc #3
        sta ltp
        bcs .a
        dec ltp+1
.a      lda srcw                ; the source has already been read completely
        cmp ltp
        lda srcw+1
        sbc ltp+1
        bcs .mem
        ldy #0
        lda cp
        sta (ltp),y
        iny
        lda cp+1
        sta (ltp),y
        iny
        lda lineno
        sta (ltp),y
        rts
.mem    jmp nomem

.no     rts
linetab lda cexec
        beq .no
        lda cp+1
        clc
        adc #2
        cmp ltp+1
        bcs .mem
        sec                     ; distance of the table from the start of the object
        lda cp
        sbc cbase
        ldy #0
        sta (cbase),y
        lda cp+1
        sbc cbase+1
        iny
        sta (cbase),y
        lda cbase
        sta t0
        lda cbase+1
        sta t1
        lda #0
        sta p
        lda whi
        sta p+1
        ldx #1                  ; previous line
.l      lda p
        cmp ltp
        bne .n
        lda p+1
        cmp ltp+1
        beq .end
.n      lda p
        sec
        sbc #3
        sta p
        bcs .b
        dec p+1
.b      ldy #0
        sec
        lda (p),y
        sbc t0
        sta t2
        iny
        lda (p),y
        sbc t1
        sta t3
.far    lda t3                  ; a gap of over 255 bytes in parts
        beq .near
        lda #255
        jsr emit
        txa
        jsr emit
        lda t2
        sec
        sbc #255
        sta t2
        bcs .far
        dec t3
        bcc .far
.near   lda t2
        jsr emit
        ldy #0
        lda (p),y
        sta t0
        iny
        lda (p),y
        sta t1
        iny
        lda (p),y
        tax
        jsr emit
        jmp .l
.end    lda #0
        jsr emit2
.r      rts

!zone symgc
; free the names that nothing uses. The ids do not change.
symgc   lda lineno              ; = gs
        pha
        ldx #3
.sv     lda t0,x
        pha
        dex
        bpl .sv
        jsr gcdrop
        ldx src+1               ; mark page right below the source
        dex
        cpx perm+1
        bcc .mem
        beq .mem
        stx a2+1
        jsr symmark
        lda t2
        sta srcw
        lda t3
        sta srcw+1
        jsr symfst
        sta g2
        lda p+1
        sta g2+1
        ldx #0
.c      ldy #0
        lda (p),y
        sta t0                  ; old length
        txa
        tay
        lda (a2),y
        beq .w
        lda t0
.w      sta t1                  ; new length
        ldy #0
        sta (g2),y              ; g2 <= p
.m      cpy t1
        beq .n
        iny
        lda (p),y
        sta (g2),y
        bne .m
.n      tya
        sec
        adc g2
        sta g2
        bcc .n1
        inc g2+1
.n1     lda t0
        jsr symadd
        inx
        cpx nsym
        bne .c
        lda g2
        sta perm
        lda g2+1
        sta perm+1
        ldx #$fc                ; t0...t3 (the address wraps around in zero page)
.rs     pla
        sta t0+4,x
        inx
        bne .rs
        pla
        sta lineno
        rts
.mem    jmp memerr

