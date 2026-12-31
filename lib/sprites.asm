; Sprites: s = load("sprites")
; export sprite = l_sprite
; export shape = l_shape
; sprite(0-7, x, y, shape, color), sprite(n) off; shape(shape, bytes)
; Shape is 0-3 (normal text mode) or the address of a reserved area, a multiple of 64: it is shown with the vic.screen screen.
!source "lib/sys.inc"
!zone sprites
ptr     !fill 8, $0340/64       ; shape pointers of the sprites
far     !fill 8, 0              ; <>0: the pointer belongs to screen vscr and not to $0400
count   !byte 0
l_sprite
        sta count
        ldy #8
        jsr SYS_ARG
        sta t3
        tay
        lda count
        cmp #2
        bcs .on
        lda .bit,y
        eor #$ff
        and $d015
        sta $d015
        jmp end
.type   jmp type
.val    jmp val
.on     beq .type
        cpy #7                  ; sprite of the status display
        bne .own
        jsr statoff
.own
        lda typ+1,x
        cmp #TY_NONE
        beq .type
        lda typ+2,x
        cmp #TY_NONE
        beq .type
        tya
        asl
        tay
        lda lo+1,x
        sta $d000,y
        lda lo+2,x
        sta $d001,y
        ldy t3
        lda hi+1,x
        lsr
        lda .bit,y
        bcs .far
        eor #$ff
        and $d010
        bcc .x
.far    ora $d010
.x      sta $d010
        inx
        inx
        inx
        jsr SYS_NONE
        beq .col
        jsr pat
        lda #0
        bcc .near
        lda g1+1                ; the shape must be in the same VIC bank as the screen
        eor vscr
        and #$c0
        bne .val
        lda #1
.near   ldy t3
        sta far,y
        lda g1
        asl
        rol g1+1
        asl
        rol g1+1
        lda g1+1
        sta ptr,y
.col    inx
        jsr SYS_NONE
        beq .en
        ldy #16
        jsr SYS_ARG
        ldy t3
        sta $d027,y
.en     ldy t3
        lda #$07
        ldx far,y
        beq .scr
        lda vscr
        beq .on1                ; the screen no longer exists
        clc
        adc #3
.scr    sta .st+2
        lda ptr,y
.st     sta $fff8,y
.on1
        ldy t3
        lda .bit,y
        ora $d015
        sta $d015
        jmp end
.bit    !byte 1, 2, 4, 8, 16, 32, 64, 128

; status display (lib/status.asm) off if it is on; X and Y are preserved
!zone statoff
statoff lda IRQCODE+3
        cmp #gcon
        bne .e
        lda $0315
        cmp #>IRQCODE
        bne .e
        sei
        lda #$31
        sta $0314
        lda #$ea
        sta $0315
        cli
        asl $d015               ; sprite 7 off and back to normal width
        lsr $d015
        asl $d01d
        lsr $d01d
.e      rts

; shape from argument X -> address g1. C=1: address of a reserved area, C=0: number 0-3
!zone pat
pat     lda typ,x
        bne .num
        lda hi,x
        bne .adr
.num    ldy #4
        jsr SYS_ARG
        tay
        lda .lo,y
        sta g1
        lda .hi,y
        sta g1+1
        clc
        rts
.adr    cmp #$40
        bcc .val
        cmp ubase
        bcs .val
        sta g1+1
        and #$f0                ; $9000-$9FFF: the VIC sees the character ROM
        cmp #$90
        beq .val
        lda lo,x
        sta g1
        and #$3f
        bne .val
        sec
        rts
.val    jmp val
.lo     !byte $40, $80, $c0, $c0
.hi     !byte 3, 3, 3, 2

!zone shape
l_shape jsr pat
        bcs .free
        jsr statoff             ; the routine and the image are in the place of shapes 0-3
.free
        inx
        stx ls
        inx
        stx vs
        dex
        jsr SYS_SEQ
        lda n2+1
        bne .val
        lda n2
        cmp #64
        bcs .val
        sta t3
        lda #0
        sta idx
        sta idx+1
.f      lda idx
        cmp t3
        lda #0
        bcs .put
        jsr SYS_ITEM
        ldx vs
        ldy #0
        jsr SYS_ARG
.put    ldy idx
        sta (g1),y
        inc idx
        lda idx
        cmp #63
        bne .f
        jmp end
.val    jmp val
end     clc
        rts
type    lda #E_TYPE
        !byte $2c
val     lda #E_VALUE
        jmp SYS_ERR
libtab
