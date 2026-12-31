; Display mode, screen, keys and joystick (drawing, sprites and sound: lib/): opcode lib <function> <number of arguments>.
; Text mode is in VIC bank 0: screen $0400, sprite shapes $0340, $0380, $03c0 and $02c0. The other modes are selected by lib/vic.asm
; from the area that the program has reserved with heap().

lfn     !byte 0
larg    !byte 0

!zone lib
op_lib  jsr fetchb
        sta lfn
        jsr fetchb
        sta lcnt
        sty ys
        txa
        sec
        sbc lcnt
        sta lxs
        sta xs
        tax
        ldy lfn
        lda lcnt
        cmp .min,y
        bcc .args
        cmp .max,y
        beq .n
        bcs .args
.n      jsr argconv
        ldy lfn
        lda .h,y
        pha
        lda .l,y
        pha
        ldx lxs
.cr     rts
.args   jmp argerr
; arguments from slot X on to integers, missing ones = None. lcnt = count
argconv ldy lcnt
        beq .none
.a      lda typ,x
        beq .nx
        cmp #TY_BOOL
        beq .bool
        bcs .nx
        cmp #TY_FLT
        bcc .nx
        sty larg
        jsr toint
        ldy larg
        bcs .nx
.bool   lda #0
        sta typ,x
        sta hi,x
.nx     inx
        dey
        bne .a
.none   lda #6
        sec
        sbc lcnt
        beq .cr
        bcc .cr
        tay
        lda #TY_NONE
.f      sta typ,x
        inx
        dey
        bne .f
        rts
;            cls color at key joy wait heap reset
.min    !byte 0, 1, 2, 0, 0, 0, 1, 0
.max    !byte 0, 3, 2, 0, 1, 1, 1, 0
.l      !byte <(l_cls-1), <(l_color-1), <(l_at-1), <(l_key-1), <(l_joy-1), <(l_wait-1), <(l_heap-1), <(l_reset-1)
.h      !byte >(l_cls-1), >(l_color-1), >(l_at-1), >(l_key-1), >(l_joy-1), >(l_wait-1), >(l_heap-1), >(l_reset-1)

; float in stack slot X -> integer (rounding down)
toint   txa
        pha
        inx
        jsr load1
        jsr romint
        lda lxs
        sta xs
        pla
        tax
        lda #0
        sta typ,x
        lda facx
        beq .zero
        cmp #$91
        bcs valerr
.sh     cmp #$90
        beq .sd
        lsr facx+1
        ror facx+2
        clc
        adc #1
        bne .sh
.sd     lda facx+2
        sta lo,x
        lda facx+1
        sta hi,x
        lda facx+5
        bpl .tr
        sec
        lda #0
        sbc lo,x
        sta lo,x
        lda #0
        sbc hi,x
        sta hi,x
        lda #$ff
        sta typ,x
.tr     sec
        rts
.zero   sta lo,x
        sta hi,x
        beq .tr

; value of stack slot X to A, 0 <= A < Y (Y = 0: 256)
argb    sty t0
        lda typ,x
        beq .int
badnum  cmp #$ff
        beq valerr
        jmp typeerr
.int    ora hi,x
        bne valerr
        lda lo,x
        cpy #0
        beq .r
        cmp t0
        bcs valerr
.r      rts
valerr  lda #E_VALUE
        jmp error
memerr  lda #E_MEM
        jmp error

ioend   ldx lxs                 ; I/O out of view
        stx xs
ioend2  lda #NORM
        sta $01
        jmp retvoid
libend  ldx lxs
        stx xs
        jmp retvoid

; ---- screen ----
!zone screen
l_cls   lda #147
        jsr cout
        jmp libend
l_color lda #RAMIO
        sta $01
        ldy #16
        jsr isnone
        beq .bg
        jsr argb
        sta $0286
.bg     inx
        jsr isnone
        beq .bd
        jsr argb
        sta $d021
.bd     inx
        jsr isnone
        beq .e
        jsr argb
        sta $d020
.e      jsr mkcol
        jmp ioend
mkcol   lda $0286
        asl
        asl
        asl
        asl
        sta t0
        lda $d021
        and #15
        ora t0
        sta gcol
        rts
l_at    ldy #40
        jsr argb
        pha
        inx
        ldy #25
        jsr argb
        tax
        pla
        tay
        lda #KERN
        sta $01
        clc
        jsr $fff0
        lda #NORM
        sta $01
        bne libend

; A character of the line like chrin, but the cursor stays on the input line ($c9/$ca = start position, moved by the Kernal when the
; screen scrolls). Keys are handled here until RETURN, and then the Kernal reads the line from the screen.
!zone linein
!if TEST {
linein  = chrin                 ; the test build reads the program from a file: keyboard tests use the real build
} else {
.dev    jmp chrin
linein  lda $99                 ; another device, or reading a line already in progress
        ora $d0
        bne .dev
        lda #KERN
        sta $01
.start  lda $d3
        sta $ca
        lda $d6
        sta $c9
.k      lda $c6                 ; the cursor blinks while the buffer is empty
        sta $cc
        sta $0292
        beq .k
        lda $0277
        cmp #13
        beq .cr
        sei                     ; cursor off
        lda $cf
        beq .n
        ldy #0
        sty $cf
        lda $ce
        ldx $0287
        jsr $ea13
.n      jsr $ffe4               ; enables interrupts
        ldy $d3
        ldx #.nk-1
.f      cmp .keys,x
        beq .cmd
        dex
        bpl .f
        tax
        and #$7f
        cmp #$20
        bcc .pr
        cpy #79                 ; the Kernal reads a line of at most 80 characters: the rest are ignored
        bcs .k
        jsr tail                ; in the middle of the line a character pushes the rest to the right
        bcc .pr
        ldy $d5
        cpy #79
        bne .in
        dey                     ; the line is full
        lda ($d1),y
        cmp #$20
        bne .k
.in     lda #0
        sta $d4
        sta $d8
        lda #$94
        jsr $ffd2
.pr     txa
.o      jsr $ffd2
        cmp #147                ; the screen was cleared: the line starts at the top left corner
        beq .start
        jmp .k
.cr     jsr $e632
        jmp chrin2
.keys   !byte $1d, $14, $9d, $13, $91, $11
.nk     = *-.keys
.cmd    dex
        bmi .right
        cpx #2
        bcc .left
        bne .jk                 ; up and down: no effect
        jsr linebeg
.jk     jmp .k
.left   cpy $ca                 ; DEL too: not past the start
        beq .jk
.mv     ldx #0                  ; the arrows work inside quotes too
        cmp #$14
        beq .o
        stx $d4
        stx $d8
        bne .o
.right  jsr tail                ; not past the end of the text
        bcc .jk
        lda #$1d
        bne .mv
; C=1: there is text at or after the cursor. Preserves X
tail    ldy $d5
.r      cpy $d3
        bcc .no
        lda ($d1),y
        cmp #$20
        bne .yes
        dey
        bpl .r
        clc
.no     rts
.yes    sec
        rts
}

; ---- input and timing ----
!zone input2
l_key   lda #KERN               ; does not allocate from the heap: the character is in the value itself and the empty one is a constant
        sta $01
        jsr $ffe4
        ldx #NORM
        stx $01
        ldx xs
        jsr mkchr
        lda lo,x
        bne .r
        jsr mkempty
.r      jmp ret
; empty string to slot X: a constant outside the heap
mkempty lda #<.empty
        jsr mkchr
        lda #>.empty
        sta hi,x
        rts
.empty  !word 0
l_joy   lda #RAMIO
        sta $01
        ldy #3
        lda lcnt
        beq .two
        jsr argb
        cmp #1
        beq .one
        bcs .two
        jmp valerr
.two    lda $dc00
        jmp .j
.one    sei                     ; keyboard rows off
        lda #$ff
        sta $dc00
        lda $dc01
        ldy #$7f
        sty $dc00
        cli
.j      eor #$ff
        and #$1f
        ldx #NORM
        stx $01
        ldx xs
        sta lo,x
        lda #0
        jmp rethi
l_wait  lda lcnt
        beq .ras
        lda typ,x
        beq .w0
        cmp #TY_NONE
        beq .ras
        jmp badnum
.w0     lda lo,x
        sta t0
        lda hi,x
        sta t1
.w      lda t0
        ora t1
        beq .e
        ldy $a2
.s      bit $91
        bpl .stop
        cpy $a2
        beq .s
        lda t0
        bne .d
        dec t1
.d      dec t0
        jmp .w
.ras    lda #RAMIO
        sta $01
.r1     lda $d012               ; bottom edge of the next frame
        cmp #250
        bcs .r1
.r2     lda $d012
        cmp #250
        bcc .r2
.e      jmp ioend
.stop   jmp stopkey

; ---- modes ----
!zone modes
; The program does not get the last RESERVE pages: when memory has filled up, x = 0 can still be compiled in them.
RESERVE = 5             ; code 1 + safety margin 2, source 1, line table 1
calclim lda perm+1
        clc
        adc #RESERVE+1
        sta hlim
        rts
; the selected locations of the bitmap, screen and charset are forgotten
novic   lda #0
        sta vmap
        sta vscr
        sta vchr
        jmp calclim
; Lower limit of the heap to page A: the block of names moves, the heap grows from top to bottom and does not move. C=1: does not
; fit, nothing changed. Changes g1-g3. Downward always fits.
setbase sta .new+1
        sec
        sbc ubase
        beq .lim
        tax
        php                     ; C=1: upward
        clc
        adc perm+1
        sta .p+1
        plp
        bcc .mv
        txa
        adc #RESERVE            ; C=1
        sta .d+1
        lda hp+1
        sec
        sbc perm+1
.d      cmp #0
        bcc .no
.mv     php
        lda #0
        sta g1
        sta g2
        lda ubase
        sta g1+1
.new    lda #0
        sta g2+1
        sta ubase
        lda perm
        sta g3
        sec
        lda perm+1
        sbc g1+1
        sta g3+1
.p      lda #0
        sta perm+1
        plp
        bcs .up
        jsr movup
        jmp .lim
.up     jsr movdn
.lim    jsr calclim
        clc
        rts
.no     sec
        rts
; heap(address): lower limit of the heap. $3000 - address is left for the program's own use: bitmap, sprites, charset, music...
; The selections of the vic library are forgotten, so nothing draws into the heap even if the limit goes down.
l_heap  lda typ,x
        beq .int
        jmp badnum
.int    lda #0
        cmp lo,x                ; to the next full page; C=0 if the low byte <> 0
        lda hi,x
        bcs .full
        adc #1
        bcs .mem
.full   cmp #>USER
        bcc .val
        cmp #>M1BASE            ; the compiler must fit back in
        bcs .mem
        sta larg
        jsr room
.try    lda larg
        jsr setbase
        bcc .set
        jsr more
        bcc .try
        bcs .mem
.set    jsr novic
        jsr textmode
        jmp libend
.val    jmp valerr
.mem    jmp memerr
room    lda lxs                 ; compact the heap
        sta gcsp
        jmp gcdrop
; Text screen $0400 is intact, but the bitmap or another screen may have changed the color memory.
textmode
        lda $01
        pha
        lda #RAMIO
        sta $01
        asl gfx                 ; $80 -> 0
        bcc .regs
        jsr colfill
        ldy $d00f               ; lib/vic.asm hid the status display
        bne .regs
        ldy #229
        sty $d00f
.regs   jsr mkcol
        lda #4                  ; print and the cursor line to screen $0400
        sta $0288
        eor $d2
        and #$fc
        eor $d2
        sta $d2
        lda $dd00
        ora #3
        sta $dd00
        lda #8
        sta $d016
        lda #$17                ; screen $0400, lowercase charset of the ROM
        sta $d018
        lda $d011
        and #$5f
        sta $d011
        pla
        sta $01
        rts

colfill lda $01
        pha
        lda #RAMIO
        sta $01
        ldx #0
        lda $0286
.col    sta $d800,x
        sta $d900,x
        sta $da00,x
        sta $db00,x
        inx
        bne .col
        pla
        sta $01
        rts

!zone needgfx
; is a bitmap selected? Then it is also reserved.
needgfx lda vmap
        beq .no
        lda vscr
        beq .no
        rts
.no     jmp valerr
