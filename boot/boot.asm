; Boot loader, the first file on the disk, LOADER: reads the system (file ADMIRAL) with the fast loader and starts it.
; If the drive cannot do fast loading or something goes wrong, the file is read with the Kernal LOAD. SUM is the checksum of the
; file, ENTRY the start of the system (tools/makedisk.py). See wiki/Disk.md.
!cpu 6502
!source "boot/qdisk.inc"
HERE    = $c000                 ; to here, out of the way of the file being loaded
RAW     = HERE+$300             ; data of the block, followed by the checksum and the data length
p       = $fb
sum1    = $fd
sum2    = $fe
tmp     = $02
buf     = $2d                   ; BASIC variable pointers: the system does not need them
up      = $2f
key     = $30
xor     = $31
tmp2    = $32
last    = $33

        * = $0801
        !word .bend
        !word 10
        !byte $9e
        !text "2061"
        !byte 0
.bend   !word 0
        ldx #0
.c      lda body,x
        sta HERE,x
        lda body+256,x
        sta HERE+256,x
        lda body+512,x
        sta HERE+512,x
        inx
        bne .c
        jmp HERE

body
!pseudopc HERE {
        ldx #t_hello-texts
        jsr print
        lda $02a6               ; the timing is for a PAL machine
        beq .slow
        jsr fast
        bcs .slow
        lda #QDID0              ; the same transfer works on this machine: the system takes qdisk into use
        sta QDFLAG
        bne run
.slow   ldx #t_slow-texts
        jsr print
        lda #1                  ; LOAD "ADMIRAL",drive,1
        tay
        ldx $ba
        jsr $ffba
        lda #7
        ldx #<name
        ldy #>name
        jsr $ffbd
        lda #0
        jsr $ffd5
        bcs .err
        lda $90
        and #$bf
        beq run
.err    ldx #t_err-texts
        jsr print
        jmp ($a002)             ; back to BASIC
run     jmp ENTRY

!zone
; ----- fast loading. C=1: failed
fast    jsr sign
        beq .open
        ldy #cmd_load-cmds      ; the drive reads its code itself
        jsr command
        jsr status
        jsr sign
        beq .open
.no     sec
        rts
.open   lda #$f0+QDSA
        ldy #name-cmds
        jsr send
        jsr status
        cmp #'0'
        bne .no
        jsr sign                ; the open may have taken the buffer
        bne .no
        ldy #cmd_run-cmds
        jsr command
        ldx #0
        stx sum1
        stx sum2
        stx blocks
        lda #<($0801-2)         ; the load address of the file is left below the program
        sta p
        lda #>($0801-2)
        sta p+1
        lda #<RAW
        sta buf
        lda #>RAW
        sta buf+1
        lda #$40                ; code running?
        jsr wait
        bcc .block
.x      jmp .off
.block  +qlines up, key
        lda #0                  ; block ready?
        jsr wait
        bcs .x
        sei                     ; X = DATA low (qlines)
        +qrecv buf, up, 0
        cli
        +qconv buf, key, xor, tmp, tmp2
        eor #QDMORE
        sta last
        asl                     ; 0 = more to come, $80 = last
        sec
        bne .off
        tay
.s      lda (buf),y
        sta (p),y
        clc
        adc sum1
        sta sum1
        clc
        adc sum2
        sta sum2
        iny
        cpy RAW+$ff
        bcc .s
        clc
        lda p
        adc #254
        sta p
        bcc .c
        inc p+1
.c      inc blocks
        lda blocks
        and #3
        bne .nd
        lda #'.'
        jsr $ffd2
.nd     lda last
        bne .end
        jmp .block
.end
        lda sum1
        eor #<SUM
        sta tmp
        lda sum2
        eor #>SUM
        ora tmp
        cmp #1                  ; C=1: the sum is wrong
.off    php
        lda up                  ; release the lines, close the file
        sta $dd00
        lda #$e0+QDSA
        jsr listen
        jsr $ffae
        plp
        rts

; waits at most 3 s for CLK to be low (A = $40) or high (A = 0). C=1: it did not happen
wait    sta tmp
        lda $a2
        sta since
.w      lda $dd00
        eor tmp
        and #$40
        clc
        bne .rts
        lda $a2
        sec
        sbc since
        cmp #180
        bcc .w
.rts    rts

!zone
; Z=1: the drive code is in place
sign    ldy #cmd_read-cmds
        jsr command
        jsr talk
        ldy #0
        sty tmp
.r      jsr $ffa5
        eor id,y
        ora tmp
        sta tmp
        iny
        cpy #2
        bne .r
        jsr $ffab
        lda tmp
        rts
!zone
; the status line is read to the end, A = first character
status  jsr talk
        jsr $ffa5
        pha
.s      lda $90
        bne .e
        jsr $ffa5
        jmp .s
.e      jsr $ffab
        pla
        rts
talk    lda #0
        sta $90
        jsr pause
        lda $ba
        jsr $ffb4
        lda #$6f
        jmp $ff96
; 3 ms before ATN: the drive must have finished with the previous one. If its disk interrupt delays the end of an UNTALK, the
; 1541 loses the next LISTEN and its command, and answers with the status line. Without the pause about 2 % of the starts in VICE were slow.
; Preserves A and Y
pause   ldx #0
.p      pha
        pla
        dex
        bne .p
        rts
listen  jsr pause
        pha
        lda $ba
        jsr $ffb1
        pla
        jmp $ff93
!zone
; command cmds+Y to the drive; send: A = secondary address. The text starts with its length
command lda #$6f
send    jsr listen
        lda cmds-1,y
        sta tmp
.s      lda cmds,y
        jsr $ffa8
        iny
        dec tmp
        bne .s
        jmp $ffae
print   lda texts,x
        beq .rts
        jsr $ffd2
        inx
        bne print
.rts    rts

!convtab pet
cmds = * + 1
        !byte 6
cmd_read !text "m-r", <(QDCODE+3), >(QDCODE+3), 2
        !byte 5
cmd_run !text "m-e", <QDRUN, >QDRUN
        !byte 7
cmd_load !text "&qdisk", 13
        !byte 7
name    !text "admiral"
texts
t_hello !text 13, "admiral ", 0
t_slow  !text 13, "no fast load, please wait", 0
t_err   !text 13, "disk error", 0
!convtab raw
id      !byte QDID0, QDID1
since   !byte 0
blocks  !byte 0
}
!if * - $0801 > 3*254-2 { !error "more than three blocks" }
