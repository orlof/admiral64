; Disk functions: visible in all banks.

dev     !byte 8
blkline !word 1                 ; number of the first line of the block
fline   !word 0                 ; lines read
errno   !word 0
nbuf    !fill 36, 0

; ================= disk =================
!zone disk
; input channel X on / off ($90 is preserved)
inon    lda #KERN
        sta $01
        txa
        pha
        jsr $ffcc
        pla
        tax
        jsr $ffc6
        jmp .ram
inoff   lda #KERN
        sta $01
        lda $90
        pha
        jsr $ffcc
!if TEST {
        ldx #2
        jsr $ffc9
}
        pla
        sta $90
.ram    lda #NORM
        sta $01
        rts

; open: A = file and secondary address, name nbuf/nlen
; A busy bus may miss the call: four attempts.
fopen   tay
fopen2  sta ffile               ; A = file, Y = secondary address
        sty fsec
        lda #4
        sta ftry
.again  lda #KERN
        sta $01
        jsr $ffcc
        lda ffile
        ldx dev
        ldy fsec
        jsr $ffba
        lda nlen
        ldx #<nbuf
        ldy #>nbuf
        jsr $ffbd
        jsr $ffc0
        bcs .re
        lda $90
        bpl inoff
.re     dec ftry
        beq .fail
        lda ffile
        jsr fclose
        lda $a2                 ; about 0.1 s
        clc
        adc #6
.dl0    cmp $a2
        bne .dl0
        beq .again
ffile   !byte 0
fsec    !byte 0
ftry    !byte 0
.fail   jsr closeall
        lda #0                  ; no answer: "OSError: no device"
        sta sbuf
        beq .err
fclose  tax
        lda #KERN
        sta $01
        txa
        jsr $ffc3
        jmp inoff
closeall
        lda #1
        jsr fclose
        lda #4
        jsr fclose
        lda #15
        bne fclose

; read the drive status; error if code >= 20
status  ldx #15
        jsr inon
        ldx #0
.s      jsr chrin
        cmp #13
        beq .e
        sta sbuf,x
        inx
        lda $90
        bne .e
        cpx #39
        bcc .s
.e      lda #0
        sta sbuf,x
        jsr inoff
        lda sbuf
        cmp #'2'
        bcc .ok
        jsr closeall
.err    lda #E_IO
        jmp error
.ok     rts
sbuf    !fill 40, 0

; name without a suffix
getname0
        lda #<.none
        ldy #>.none
; name from stack slot X -> nbuf, suffix A/Y appended (0-terminated)
getname sta .suf+1
        sty .suf+2
        jsr isstr
        beq .str
        jmp typeerr
.str    jsr ldp
        ldy #1
        lda (p),y
        bne .val
        dey
        lda (p),y
        beq .val
        sta nlen
.max    cmp #17                 ; dos allows a longer one
        lda #17
        sta .max+1
        bcs .val
        ldy nlen
        iny
.n      lda (p),y
        sta nbuf-2,y
        dey
        cpy #1
        bne .n
        ldy nlen
        ldx #0
.suf    lda $ffff,x
        beq .nd
        sta nbuf,y
        iny
        inx
        bne .suf
.nd     sty nlen
        rts
.val    jmp valerr
.rd     !text ",S,R", 0
.wr     !text ",S,W", 0
.none   !byte 0

; open the command channel; no name
open15  lda nlen
        pha
        lda #0
        sta nlen
        lda #15
        jsr fopen
        pla
        sta nlen
        rts
openrd  jsr open15              ; open nbuf for reading
        lda #4
        jsr fopen
        jmp status

; save(name, value): deletes the old file and writes the value as an object graph (src/image.asm)
op_save sty ys
        dex
        dex
        stx xs
        jsr getname0            ; bad name or value: the disk is not touched
        jsr imgprep
; delete the old one and open the new one for writing
        ldx nlen                ; command S0:name
.mv     lda nbuf-1,x
        sta nbuf+2,x
        dex
        bne .mv
        lda #$53
        sta nbuf
        lda #'0'
        sta nbuf+1
        lda #':'
        sta nbuf+2
        lda nlen
        clc
        adc #3
        sta nlen
        lda #15
        jsr fopen
        jsr status
        ldx xs
        lda #<.wr
        ldy #>.wr
        jsr getname
        lda #4
        jsr fopen
        jsr status
        lda #KERN
        sta $01
        jsr $ffcc
        ldx #4
        jsr $ffc9
        lda #NORM
        sta $01
        jsr imgout
        jsr inoff
        jsr status
        lda #4
        jsr fclose
        jmp .st
; dos(command) to the drive: "s0:name" deletes, "r0:new=old" renames, "n0:name,id" formats the disk
op_dos  sty ys
        dex
        stx xs
        lda #37
        sta .max+1
        jsr getname0
        lda #15
        jsr fopen
.st     jsr status
        jsr closeall
; the opcode returns no value (the compiler adds None itself)
retvoid ldx xs
        ldy ys
        jmp next

; op_poke when the arguments are not numbers: poke(address, bytearray)
pokeb   lda typ,x
        bne .bad
        lda typ+1,x
        cmp #TY_BARR
        bne .bad
        sty ys
        stx xs
        lda lo,x
        sta a2
        lda hi,x
        sta a2+1
        inx
        stx ls
        lda #RAMIO
        sta $01
        jsr copyall
        jmp ioend2
.bad    jmp typeerr

; load(name) -> value
op_load sty ys
        dex
        stx xs
        stx gcsp
        lda #<.rd
        ldy #>.rd
        jsr getname
        inc gcsp
.open   jsr openrd
        jsr gcdrop              ; a deleted loader is freed here, so later collections cannot take it away during the load
        jsr capbegin
        lda #0                  ; characters directly, not through cout
        sta capt
        ldx #4
        jsr inon
        jsr chrin
        jsr capput
.r      ldx capp+1
        inx
        cpx whi
        bcs .full
.r2     jsr ldblk
        beq .r
        bpl .redo
        jsr ldend
        jsr capend
        ldx xs
        jsr imgin
        jmp ret
.full   jsr more                ; room above the read buffer
        jsr wspace
        ldx capp+1
        inx
        cpx whi
        bcc .r2
        jsr ldend
        jmp memerr
.redo   jsr ldend
        jmp .open
; All reading into memory goes through the vector vload: the next block of the open file to address capp, which must have
; 256 bytes of room. The routine runs in bank KERN. It returns Y = bytes and A: 0 = more to come, $80 = end, 1 = reopen the file
; and start from the beginning. At the end or on an abort ldend lets the loader clean up (vlend) and closes the file
ldblk   lda #KERN
        sta $01
        jsr .jload
        tax
        tya
        clc
        adc capp
        sta capp
        bcc .lc
        inc capp+1
.lc     txa
        jmp chrin2              ; bank NORM, flags A:sta
.jload  jmp (vload)
.jlend  jmp (vlend)
ldend   lda #KERN
        sta $01
        jsr .jlend
drend   jsr inoff
        jmp closeall

; The core's own loader: 254 bytes with the Kernal. Nothing to do at the end (kldend)
kload   ldy #0
.h      jsr $ffcf
        sta (capp),y
        iny
        lda $90
        bne .eof
        cpy #254
        bne .h
kldend  rts
.eof    lda #$80
        rts
