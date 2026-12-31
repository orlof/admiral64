; Shared conventions of the fast loader and the C64 transfer code: drive (drive.asm), boot (boot.asm), library (lib/qdisk.asm).
QDCODE  = $0600                 ; code in the drive
QDRUN   = QDCODE+5
QDSA    = 4                     ; secondary address of the file
QDID0   = $51                   ; id and version at address QDCODE+3. Change the version when the code changes
QDID1   = 2
QDFLAG  = $02ff                 ; QDID0: the loader got the system with fast loading, so qdisk on (src/intro.asm)
; Block: checksum, data length (254, or less in the last block) and data 2-255. The XOR of all 256 bytes is QDMORE or, in the last
; block, QDLAST. Any other result is a transfer error, also all zeros and all ones (dead bus).
QDMORE  = $5a
QDLAST  = QDMORE+$80            ; only bit 7 differs

; line values from the VIC bank: .up = released, .key = bits to invert, X and $dd00 = DATA low
!macro qlines .up, .key {
        lda $dd00
        and #7
        sta .up
        lsr
        lsr
        eor .up
        eor #$ff
        sta .key
        lda .up
        ora #$20
        tax
        stx $dd00
}
; 256 bytes to pointer .buf: bytes 2-255 to the start, bytes 0 and 1 to $fe and $ff. X = DATA low.
; The first read of a byte is 16 cycles after DATA rises (working range 14-17), and no read may fall on lines where the VIC stops
; the processor: in the screen area a byte is started only when the lowest three bits of the line are not 2 or 3. .spr = 1: also
; avoids lines 229-250 of the status display sprite. A round takes at least 85 cycles, 83 in the drive
!macro qrecv .buf, .up, .spr {
        ldy #$fe
.w      lda $d012
        cmp #50
        bcc .pad
!if .spr {
        cmp #229
        bcs .hi
} else {
        cmp #247
        bcs .pad
}
        adc #6
        and #6
        beq .w
.go     lda .up
        sta $dd00
        nop
        nop
        nop
        nop
        nop
        nop
        lda $dd00
        lsr
        lsr
        bit .up
        eor $dd00
        lsr
        lsr
        bit .up
        eor $dd00
        lsr
        lsr
        bit .up
        eor $dd00
        stx $dd00
        sta (.buf),y
        iny
        cpy #$fe
        bne .w
        beq .done
!if .spr {
.hi     cmp #251
        bcc .w
}
.pad    jmp .go
.done
}
; bits into place: the pairs come in the order 3 1, 2 0, 7 5, 6 4, so bits 0 and 3 as well as 4 and 7 change places.
; At the end A = .sum = XOR of all bytes
!macro qconv .buf, .key, .sum, .t, .v {
        ldy #0
        sty .sum
.c      lda (.buf),y
        eor .key
        sta .t
        lsr
        lsr
        lsr
        eor .t
        and #$11
        sta .v
        asl
        asl
        asl
        eor .v
        eor .t
        sta (.buf),y
        eor .sum
        sta .sum
        iny
        bne .c
}
