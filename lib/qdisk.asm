; Fast loader: qdisk = load("qdisk")() speeds up load on a 1541, del qdisk restores the normal one. The value of the call is a
; function that does nothing; the code lives as long as a variable refers to it (collection restores the vectors, src/mem.asm).
; The drive part is the file &QDISK on the disk (boot/drive.asm), which the drive reads itself. If that fails, load reads with
; the Kernal as before. The core calls this through the vectors vload and vlend (src/disk.asm), $01 = KERN. The file works only
; with the same build of the system, otherwise OSError. Uppercase names not in lib/sys.inc come from the system (NEEDS,
; tools/makelib.py).
; export = l_qdisk
!source "lib/sys.inc"
!source "boot/qdisk.inc"
up      = t0
key     = t1
sum     = t2
tmp     = t3
tmp2    = n1
!zone qdisk
; Next block to address CAPP. A: 0 = more to come, $80 = last (Y = bytes), 1 = reopen the file
.load   lda .st
        beq .first
        bpl .go
.slow   jmp KLOAD
.set    sta .skip
        lda #1
        rts
; End: successful or not
.close  lda .st
        beq .x
        lda .spr
        sta $d015
        lda #0
        sta .st
.x      tay
        rts
.first  dec .st                 ; this load with the Kernal unless the drive code starts
        lda $d015
        sta .spr
        lsr .skip
        bcs .slow
        jsr $ffcc
        jsr .sign               ; only after the open: the open may have taken the buffer
        beq .ok
        lda #$ff
        ldx .skip
        bne .set                ; installing did not help: the next 8 opens directly with the Kernal
        lda #4                  ; the drive loads its code itself and needs the buffers for that
        jsr $ffc3
        ldy #.cload-.cmds
        jsr .cmd
        lda #2                  ; one more attempt
        bne .set
.ok     sta .skip
        ldy #.crun-.cmds
        jsr .cmd
        dec CAPP                ; the first byte has already been read with the Kernal, the drive starts from the beginning
        lda .spr                ; sprites would disturb the timing. The status display may stay
        and #$80
        ldx $d00f
        cpx #229
        beq .k
        lda #0
.k      sta $d015
        lda #1
        sta .st
        lda #$40                ; CLK low: code running
        jsr .wait
.go     +qlines up, key
        lda #0                  ; CLK high: block ready
        jsr .wait               ; if no block comes, the receiver reads a constant and the checksum reveals it
        sei                     ; X = DATA low (qlines)
        +qrecv CAPP, up, 1
        cli
        +qconv CAPP, key, sum, tmp, tmp2
        eor #QDMORE
        tax
        asl
        bne .fail
        dey                     ; the data length is last
        lda (CAPP),y
        tay
        txa
        rts
.fail   lda #1                  ; next attempt with the Kernal
        jmp .set

l_qdisk lda .adr
        sta p
        lda .adr+1
        sta p+1
        lda $02a6               ; NTSC machine: the timing does not fit, the vectors are left as they are
        beq .ntsc
        jmp SYS_MOD
.ntsc   lda #TY_FUN
        jmp SYS_VAL
        !word (qfun-BASE)+$8000 ; the value is inside an object, see hdr (src/gc.asm)
qfun    !byte 0, 0, OP_PNONE, OP_RET
        !word IDENT
        !byte <vload            ; vectors
        !word .load
        !byte <vlend
        !word .close
        !byte 1
.adr    !word qfun

; waits at most about a second for CLK to be low (A = $40) or high (A = 0). Preserves X
.wait   sta tmp
        ldy #0
        sty tmp2
.w      lda $dd00
        eor tmp
        asl
        bmi .w1
        iny
        bne .w
        inc tmp2
        bne .w
.w1     rts

; Z=1: the drive code is in place
.sign   ldy #.cread-.cmds
        jsr .cmd
        ldx #15
        jsr $ffc6
        jsr $ffcf
        eor #QDID0
        sta tmp
        jsr $ffcf
        eor #QDID1
        ora tmp
        sta tmp
        jsr $ffcc
        lda tmp
        rts
.cmd    ldx #15                 ; command Y to the drive
        jsr $ffc9
.n      lda .cmds,y
        beq .e
        jsr $ffd2
        iny
        bne .n
.e      jmp $ffcc
!convtab pet
.cmds
.cread  !text "m-r", <(QDCODE+3), >(QDCODE+3), 2, 0
.crun   !text "m-e", <QDRUN, >QDRUN, 0
.cload  !text "&qdisk", 0
!convtab raw
.st     !byte 0                 ; 0 = new file, 1 = the drive is sending, $ff = Kernal
.skip   !byte 0                 ; bit 0: next open with the Kernal
.spr    !byte 0
libtab
