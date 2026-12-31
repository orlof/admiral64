; Places of the bitmap, screen and charset, and the display mode: v = load("vic"). The area is reserved first: heap(address)
; export bitmap = l_bitmap
; export screen = l_screen
; export charset = l_charset
; export copyrom = l_copyrom
; export clear = l_clear
; export hires = l_hires
; export multi = l_multi
; export text = l_text
; bitmap(address) 8 kB, screen(address) 1 kB, charset(address) 2 kB: the choice shows only when hires(), multi() or text() is
; called. The choices are in the core (vmap, vscr, vchr), so hires, mc and sprites see them. heap() forgets them.
!source "lib/sys.inc"
!zone vic
l_bitmap
        lda #$1f
        jsr area
        sta vmap
        clc
        rts
l_screen
        lda #3
        jsr area
        sta vscr
        clc
        rts
l_charset
        jsr SYS_NONE            ; charset(): the ROM charset
        bne .own
        lda #0
        beq .st
.own    lda #7
        jsr area
.st     sta vchr
        clc
        rts

; address from argument X -> page A. A = pages of the area - 1. The area must be aligned and reserved; in bank 2 the VIC sees
; the character ROM instead of RAM at addresses $9000-$9FFF.
area    sta t3
        lda typ,x
        beq .int
        cmp #$ff
        beq .val
        lda #E_TYPE
        !byte $2c
.val    lda #E_VALUE
        jmp SYS_ERR
.int    lda lo,x
        bne .val
        lda hi,x
        bit t3
        bne .val
        cmp #$40
        bcc .val
        ora t3                  ; last page
        cmp ubase
        bcs .val
        and #$f0
        cmp #$90
        beq .val
        lda hi,x
        rts

; copyrom(address): lower and upper case letters of the ROM (2 kB) to RAM
l_copyrom
        lda #7
        jsr area
        sta g2+1
        lda #$d8
        sta g1+1
        lda #0
        sta g1
        sta g2
        tay
        ldx #8
.pg     sei
        lda #$31                ; character generator visible
        sta $01
.b      lda (g1),y
        sta (g2),y
        iny
        bne .b
        lda #$35
        sta $01
        cli
        inc g1+1
        inc g2+1
        dex
        bne .pg
        clc
        rts

; clear(): empties the bitmap and sets the colors of color(). The 192 bytes after the bitmap and the sprite pointers are kept.
l_clear jsr SYS_GFX
        lda vmap
        sta p+1
        lda #0
        sta p
        tay
        ldx #$1f
.c      sta (p),y
        iny
        bne .c
        inc p+1
        dex
        bne .c
.e      sta (p),y
        iny
        cpy #$40
        bne .e
        ldx vscr
        stx .s0+2
        inx
        stx .s1+2
        inx
        stx .s2+2
        stx .s3+2
        ldy #0
        lda gcol
.s0     sta $ff00,y
.s1     sta $ff00,y
.s2     sta $ff00,y
.s3     sta $ffe8,y
        iny
        bne .s0
        clc
        rts

l_multi lda #$18
        bne .g
l_hires lda #$08
.g      sta t3
        jsr SYS_GFX
        ldy vmap
        ldx #4                  ; print writes to the normal text screen
        lda #$20
        bne show
l_text  ldy vchr
        bne .chr
        jsr SYS_TEXT
        clc
        rts
.bad    lda #E_VALUE
        jmp SYS_ERR
.chr    ldx vscr
        beq .bad
        lda #8
        sta t3
        lda #0
; t3 = $d016, A = bitmap bit of $d011, Y = page of the bitmap or charset, X = screen that print writes to
show    sta t0
        tya
        eor vscr                ; same VIC bank?
        and #$c0
        bne .bad
        tya
        and #$38
        lsr
        lsr
        sta t1
        lda vscr
        and #$3c
        asl
        asl
        ora t1
        sta t1
        txa
        sta $0288
        eor $d2                 ; the cursor row too
        and #$fc
        eor $d2
        sta $d2
        lda #$80
        sta gfx
        lda vscr
        asl
        rol
        rol
        and #3
        eor #3
        sta t2
        lda $dd00
        and #$fc
        ora t2
        sta $dd00
        lda t1
        sta $d018
        lda t3
        sta $d016
        lda $d011
        and #$5f
        ora t0
        sta $d011
        lda $0315               ; the shape of the status display (lib/status.asm) is only in text screen $0400: hide it, SYS_TEXT restores it
        cmp #>IRQCODE
        bne .nost
        lda IRQCODE+3
        cmp #gcon
        bne .nost
        lda #0
        sta $d00f
.nost   clc
        rts
libtab
