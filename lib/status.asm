; Status display: load("status").status() turns it on. Normal text mode only.
; export status = l_status
; An example of a custom interrupt routine (wiki/Machine-code.md): copies the routine to IRQCODE and sets the vector.
; Sprite 7 in the lower right corner on top of the text, double width, shape 3 ($02c0). The routine fills the space of shapes 0-2.
; Line 1: what the machine is doing. Line 2: unallocated heap, kB, including the space of modules that the heap can take.
; Bar: used heap, collection comes at the right edge.
; Vertical line: where the bar was after the last collection.
!source "lib/sys.inc"
!zone status
SHAPE    = $02c0
words    = DATA                 ; characters of state n from last to first: n, n+5, n+10
num      = DATA+15              ; second line
tokt     = DATA+18
old      = SHAPE+63             ; state drawn
l_status
        sei
        ldx #204
.copy   lda .code-1,x
        sta IRQCODE-1,x
        dex
        bne .copy
        ldx #25
.copy2  lda .data-1,x
        sta DATA-1,x
        dex
        bne .copy2
        lda #$ff
        ldx #4                  ; the lowest row is the base line; state $ff: the first interrupt draws everything
.line   sta SHAPE+59,x
        dex
        bne .line
        lda #3                  ; cyan: the shell does not use it for text
        sta $d02e
        lda #SHAPE/64
        sta $07ff
        lda #296-256            ; x 296-343, y 229-249: lower right corner
        sta $d00e
        lda #229
        sta $d00f
        lda #$80
        ora $d01d               ; double width
        sta $d01d
        lda #$80
        ora $d010
        sta $d010
        lda #$7f
        and $d01b
        sta $d01b
        lda #$80
        ora $d015
        sta $d015
        lda #<IRQCODE
        sta $0314
        lda #>IRQCODE
        sta $0315
        cli
        clc
        rts

.data   !scr " kypncsemugdkcr  k"
        sbc htop                ; tokt: C = 1 -> 0, pages to kilobytes
        adc #$d0
        lsr
        lsr
        rts

; lib/sprites.asm recognizes the routine by the byte IRQCODE+3 (gcon)
.code
!pseudopc IRQCODE {
        ldx #0                  ; state, most important first: collection
        lda gcon
        bne .sel
        inx                     ; disk: open files
        lda $98
        bne .sel
        inx                     ; waiting for a key: cursor blinks
        lda $cc
        beq .sel
        inx                     ; compiling
        lda phase
        bne .sel
        inx                     ; running
.sel    lda $a2                 ; memory twice a second, state changes at once
        and #31
        beq .draw
        cpx old
        bne .draw
        jmp $ea31
.draw   stx old
        stx .st+1
        ldx #57                 ; shape rows 19 and 18 bar, 17 and 16 line
.row    lda #$ff
        ldy hp+1
        cpx #54
        bcs .bar
        lda #0
        ldy live
.bar    sta SHAPE,x
        sta SHAPE+1,x
        ora #1                  ; line: pixel at the right edge
        sta SHAPE+2,x
        tya
        sbc hlim                ; C = 0 for the line: an error of one page does not show
        lsr                     ; free pages (0-132) -> pixels 3/16 (0-24)
        lsr
        lsr
        sta num
        lsr
        adc num
        tay
        beq .next
.shift  asl SHAPE+2,x           ; left by the free amount; before the first collection (live = 0) the line disappears
        rol SHAPE+1,x
        rol SHAPE,x
        dey
        bne .shift
.next   dex
        dex
        dex
        cpx #45
        bne .row
        lda hp+1                ; C = 1
        sbc hlim
        jsr tokt
        ldx #$2f
        sec
.ten    inx
        sbc #10
        bcs .ten
        adc #$3a
        sta num+1
        cpx #$30
        bne .two
        ldx #$20
.two    stx num
        lda $01                 ; character ROM in place of I/O, NMI is just rti
        pha
        and #$fb
        sta $01
        ldx #2                  ; column
.st     ldy #0
        lda words,y
        jsr .glyph
        lda num-24,x
        jsr .glyph
        lda .st+1               ; C = 1
        adc #4
        sta .st+1
        txa                     ; C = 0
        sbc #48
        tax
        bpl .st
        pla
        sta $01
        nop
        jmp $ea31
; character A from sprite byte X on, X += 24, C = 1
.glyph  asl
        asl
        asl
        sta .src+1
        lda #$d0/2
        rol
        sta .src+2
        ldy #0
.src    lda $d000,y
        sta SHAPE,x
        inx
        inx
        inx
        iny
        cpy #8
        bne .src
        rts
!if * != $0400 { !error "the length of the routine is not 204" }
}
libtab
