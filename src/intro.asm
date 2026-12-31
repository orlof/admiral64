; Startup: the intro screen before the system is copied, and cold after it. All of this runs at the end of the PRG, which the heap
; then takes over, so it costs no memory.
!source "boot/qdisk.inc"
!zone intro
LOGOW   = 22
LOGOC   = 17                    ; 64 starts at this column
intro   ldx #.zpe-.zpt-1
        lda #0
.zp     ldy .zpt,x
        sta $0000,y
        dex
        bpl .zp
        sta $d020
        sta $d021
        ldx #0
.t      lda .text,x
        beq .dev
        jsr $ffd2
        inx
        bne .t
.dev    ldx $ba                 ; same drive as in repl_cold
        cpx #8
        bcs .d
        ldx #8
.d      lda #0
        jsr $bdcd               ; BASIC ROM: integer A/X
        ldx #0
.h      lda .home,x
        beq .logo
        jsr $ffd2
        inx
        bne .h
.logo   ldx #LOGOW-1
.l      lda .r1,x
        sta $0400+40+1,x
        lda .r2,x
        sta $0400+80+1,x
        lda .r3,x
        sta $0400+120+1,x
        lda #14                 ; ADMIRAL light blue, 64 yellow
        cpx #LOGOC
        bcc .c
        lda #7
.c      sta $d800+40+1,x
        sta $d800+80+1,x
        sta $d800+120+1,x
        dex
        bpl .l
        rts
!convtab pet
.text   !byte 147, 14, 152      ; clear, lower case, gray
        !fill 3, 13
        !fill 24, 29
        !text "1.0", 13
        !fill 24, 29
        !text "drive ", 0
.home   !byte 19, 13, 13, 13, 13, 29, 155, 0    ; position of the memory size, color of the output
!convtab raw
; block characters of 2x2 pixels (screen codes)
.r1     !byte $ff,$7f,$e1,$e2,$7b,$fc,$6c,$61,$61,$ec,$7f,$6c,$e2,$7b,$61,$20,$20,$ff,$7e,$e1,$20,$61
.r2     !byte $ec,$fb,$e1,$20,$61,$61,$7e,$61,$61,$ec,$61,$e1,$e2,$61,$61,$20,$20,$ec,$7f,$7c,$e2,$61
.r3     !byte $7e,$7c,$7c,$e2,$20,$7e,$20,$7e,$7e,$7e,$7c,$7c,$20,$7e,$e2,$7e,$20,$7c,$7e,$20,$20,$7e
; zero page variables to clear (src/main.asm)
.zpt    !byte gcsp, exb, nlen, cexec, hsp, errsym, anon, lptmp, pend, lbase, errv, trydepth
        !byte whi, bd, lcnt, lxs, capt, phase, errcode, wlo, lptry, tq, ptop, depth, gcon, live
.zpe

; ---- the system is in place, $01 = NORM, interrupts off
!zone
cold
        ldx #$ff
        txs
        lda #<irqstub
        sta $fffe
        lda #>irqstub
        sta $ffff
        lda #<nmistub
        sta $fffa
        sta $0318
        lda #>nmistub
        sta $fffb
        sta $0319
        lda #<romerr
        sta $0300
        lda #>romerr
        sta $0301
        jsr vminit
        lda #>M1BASE            ; the compiler came with the system
        sta htop
        sta gtop
        lda #NORM
        sta $01
        cli
repl_cold
        lda #0
        sta mode
        ldx $ba                 ; drive the program was loaded from
        cpx #8
        bcc .nodev
        stx dev
.nodev  lda $a2                 ; random number seed: clock and timer at the moment of RUN
        sta ra
        ldx #RAMIO
        stx $01
        lda $dc04
        sta rb
        ldx #NORM
        stx $01
resetall
        ldx #0
        stx nsym
        stx blkopen
        stx perm
        lda #TY_NONE
        sta typ+2
        sta typ+CACHE
        lda #TY_UNDEF
.gt     sta gt,x
        inx
        bne .gt
        lda #>USER
        sta ubase
        sta perm+1
        lda #0
        sta hp
        lda htop
        sta hp+1
        jsr novic
        jsr textmode
        lda QDFLAG              ; the quick start succeeded: qdisk on
        cmp #QDID0
        bne .free
        lda #<(m3_src+4)        ; tools/makedisk.py: length, position of the function and the library code after the system
        sta g1
        lda #>(m3_src+4)
        sta g1+1
        lda m3_src
        sta g3
        lda m3_src+1
        sta g3+1
        jsr commit
        clc
        lda p
        adc m3_src+2
        sta gl
        lda p+1
        adc m3_src+3
        sta gh
        tay
        lda gl
        jsr modadd
        lda #TY_FUN
        sta gt
        ldx #.qname_e-.qname-1  ; first name (newsym, src/names2.asm)
.q      lda .qname,x
        sta USER,x
        dex
        bpl .q
        stx QDFLAG
        inc nsym
        lda #.qname_e-.qname
        sta perm
.free   sec                     ; free memory below the logo
        lda hp
        sbc perm
        sta t0
        lda hp+1
        sbc perm+1
        clc
        adc #>(HEAPTOP-M1BASE)  ; the heap also gets the space of the compiler
        sta t1
        jsr outt01
        lda #<bfree
        ldy #>bfree
        jsr puts
!if TEST { jsr testopen }
        jmp repl
.qname  !byte 5, $51, $44, $49, $53, $4b        ; qdisk in internal characters
.qname_e
!convtab pet
bfree   !text " bytes free", 13, 13, 0
!convtab raw
