; Drive part of the fast loader (file &QDISK on the disk, see wiki/Disk.md). The drive's own command "&QDISK" reads it into
; memory at $0600 and runs it from the start. The code stays there until the drive is reset or DOS needs the buffer. M-E QDRUN
; sends the file of channel QDSA. Bus: CLK low = the drive is reading, high = block ready (format: qdisk.inc). The C64 holds
; DATA low and releases it when it takes a byte; the byte comes as four bit pairs 11 cycles apart. On a read error the code just
; quits: the C64 then reads zeros, and the checksum reveals it. ATN aborts.
!cpu 6502
!source "boot/qdisk.inc"
BUF     = $0300                 ; buffer 0: job $00, track and sector $06/$07

        * = QDCODE
        jmp init
        !byte QDID0, QDID1      ; id read by the C64
!if * != QDRUN { !error "QDRUN" }
        lda #8                  ; CLK low: busy
        sta $1800
.j      lda $00                 ; unfinished DOS reads
        ora $01
        ora $02
        bmi .j
        lda $022b+QDSA          ; channel -> its buffer, which holds the first block of the file
        and #$0f
        tax
        lda $a7,x
        bpl .a
        lda $ae,x
.a      and #$0f
        asl
        tay
        ldx $07,y
        lda $0006,y
        sta $06
        stx $07
.next   ldy #5                  ; attempts
.r      lda #$80                ; read job of the ROM
        cli
        sta $00
.w      lda $00
        bmi .w
        cmp #2
        bcc .ok
        dey
        bne .r
        beq .end
.ok     sei                     ; save the link, put the checksum and the data length in its place
        ldx #254
        ldy #QDMORE
        lda BUF+1
        sta $07
        lda BUF
        sta $06
        bne .m
        ldx BUF+1
        dex
        ldy #QDLAST
.m      tya
        eor $3a                 ; XOR of the block from the disk
        eor BUF
        eor BUF+1
        stx BUF+1
        eor BUF+1
        sta BUF
        jsr send
        bcs .end
        lda #8
        sta $1800
        lda $06
        bne .next
.end    lda #0
        sta $1800
        cli
        rts

; X = $1800 while waiting: any change ends the wait. C=1: aborted by ATN
send    lda $1800
        and #$60                ; device number switches
        ora #1
        tax
        ldy #0
        sty $1800               ; CLK high: block ready
.b      lda BUF,y
        lsr
        lsr
        lsr
        lsr
        sta $86
        lda BUF,y
        and #$0f
.p      cpx $1800               ; 7-cycle loop
        beq .p
        sta $1800               ; CLK, DATA = bits 3, 1 (1 = low)
        asl
        and #$0f
        bit $86
        sta $1800               ; 2, 0
        lda $86
        nop
        nop
        sta $1800               ; 7, 5
        asl
        and #$0f
        bit $86
        sta $1800               ; 6, 4
        lda $1800
        asl                     ; C = ATN
        lda #0
        sta $1800
        bcs .q
        iny
        bne .b
.q      rts

init    lda $f8e0               ; is the ROM like that of a 1541? The 1581 is not
        cmp #$a9
        bne .bad
        lda $f8e2
        cmp #$85
        beq .good
.bad    lda #0                  ; unknown drive: its memory is not touched
        sta QDCODE+3
        rts
.good   lda $024f               ; buffer 3 ($0600) permanently allocated: DOS copying (c0:) leaves it free
        ora #8
        sta $024f
        ldx #13                 ; and off the channels, so that DOS does not free it: the & command may have been read through it
.g      lda $a7,x
        and #$0f
        cmp #3
        bne .h
        lda #$ff
        sta $a7,x
.h      dex
        bpl .g
        rts
!if * > QDCODE+250 { !error "does not fit in one block" }
