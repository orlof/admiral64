; Sound: a = load("sound")
; export sound = l_sound
; sound(1-3, Hz, wave, ad, sr), sound(n) silences
!source "lib/sys.inc"
!zone sound
swave   !byte $40, $40, $40      ; waveforms of the voices
l_sound ldy #4
        jsr SYS_ARG
        tay
        beq .val
        dey
        sty t2
        lda .off,y
        sta t3
        lda #15
        sta $d418
        inx
        jsr SYS_NONE
        beq .quiet
        cmp #0
        bne .val
        lda lo,x
        ora hi,x
        bne .play
.quiet  ldy t2
        lda swave,y
        ldy t3
        sta $d404,y
        jmp end
.val    jmp val
.play   lda hi,x                ; register = Hz * 17.03 (PAL)
        cmp #16
        bcs .val
        sta t1
        lda lo,x
        sta t0
        ldy #4
.m      asl t0
        rol t1
        dey
        bne .m
        clc
        lda lo,x
        adc t0
        sta t0
        lda hi,x
        adc t1
        sta t1
        bcs .val
        lda lo,x                ; + Hz/32
        lsr
        lsr
        lsr
        lsr
        lsr
        sta n1
        lda hi,x
        asl
        asl
        asl
        ora n1
        clc
        adc t0
        sta n1
        lda #0
        adc t1
        sta n1+1
        bcs .val
        inx
        lda #3
        sta b1
        jsr SYS_NONE
        beq .ad
        ldy #5
        jsr SYS_ARG
        sta b1
        cmp #0
        beq .val
.ad     inx
        lda #$09
        sta b2
        jsr SYS_NONE
        beq .sr
        ldy #0
        jsr SYS_ARG
        sta b2
.sr     inx
        jsr SYS_NONE
        bne .s1
        lda #$a6
        bne .s2
.s1     ldy #0
        jsr SYS_ARG
.s2     ldy t3
        pha
        ldx b1
        lda .wave,x
        ldx t2
        sta swave,x
        sta $d404,y
        pla
        sta $d406,y
        lda b2
        sta $d405,y
        lda n1
        sta $d400,y
        lda n1+1
        sta $d401,y
        lda #0
        sta $d402,y
        lda #8
        sta $d403,y
        lda swave,x
        ora #1
        sta $d404,y
        jmp end
.off    !byte 0, 7, 14
.wave   !byte 0, 16, 32, 64, 128
end     clc
        rts
type    lda #E_TYPE
        !byte $2c
val     lda #E_VALUE
        jmp SYS_ERR
libtab
