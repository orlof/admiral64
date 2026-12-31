; Fast math module: qmath = load("qmath")() loads it, del qmath frees it. The value of the call is the module (src/qmath.asm),
; which tools/makelib.py appends to this. It lives as long as a variable refers to it. The file works only with the same build
; of the system, otherwise OSError. Uppercase names not in lib/sys.inc come from the system (NEEDS).
; export = l_qmath
; attach module
!source "lib/sys.inc"
TOPS    = >M3TOP
PAGES   = TOPS-(>M3BASE)         ; this many pages for the module, the start of the partial page is a dead object
BASICIN = $37                   ; $01: BASIC ROM visible
!zone qmath
l_qmath lda sysid
        cmp #<IDENT
        bne .bad
        lda sysid+1
        cmp #>IDENT
        beq .ok
.bad    lda #E_IO
        jmp SYS_ERR
.ok     lda vadd+1              ; already in use: the same module
        cmp #>USER
        bcc .new
        sec
        lda vadd
        sbc #<(TFADD-MFUN)
        sta p
        lda vadd+1
        sbc #>(TFADD-MFUN)
        sta p+1
        jmp SYS_MOD
.new    ldx htop                ; 1st time: move the heap out of the module's place and restart the call
        cpx #>HEAPTOP
        beq .low
        cpx #>M1BASE
        bne .put
.low    txa                     ; C=1
        sbc #PAGES
        jmp SYS_TOP
.put    stx g1+1                ; filler for the partial page
        stx g2+1
        ldy #0
        sty g1
        lda #<(M3BASE&$ff)
        sta (g1),y
        sta g2
        tya
        iny
        sta (g1),y
        iny
        sta (g1),y
        iny
        sta (g1),y
        lda .modp               ; module into place; the end runs over into the area of the tables
        sta g1
        lda .modp+1
        sta g1+1
        ldx #>(TAB-M3BASE+255)
        ldy #0
.c      lda (g1),y
        sta (g2),y
        iny
        bne .c
        inc g1+1
        inc g2+1
        dex
        bne .c
; f1(x) = x*x/4: the difference x -> x+1 is (x+1)/2
        clc
        lda htop
        adc #>(TAB-(M3BASE&$ff00))
        sta n1                  ; page of the tables
        sta g1+1
        adc #2
        sta g2+1
        lda #0
        sta g1
        sta g2
        sta t0
        sta t1
        sta t2                  ; 9th bit of x
        tay
.f      lda t0
        sta (g1),y
        lda t1
        sta (g2),y
        iny
        bne .n
        lda t2
        bne .f2
        inc t2
        inc g1+1
        inc g2+1
.n      lda t2
        lsr
        tya
        ror
        clc
        adc t0
        sta t0
        bcc .f
        inc t1
        bcs .f
; f2(255-y) = 255-f1(y) and f2(256+y) = 255-f1(y+1), low bytes first
.f2     clc
        lda n1
        jsr .half
        lda n1
        adc #2
        jsr .half
; coefficients of the series
        ldx #.rome-.rom-1
.r1     lda .rom,x
        sta LB,x
        dex
        bpl .r1
        lda htop
        adc #>(KEXP-(M3BASE&$ff00))     ; C=0
        sta g2+1
        lda #<(KEXP&$ff)
        sta g2
        ldx #0
.r2     lda .src,x
        sta g1
        lda .src+1,x
        sta g1+1
        jsr LB
        lda g2
        clc
        adc #46
        sta g2
        bcc .r3
        inc g2+1
.r3     inx
        inx
        cpx #8
        bne .r2
; linking in
        clc
        lda htop
        adc #PAGES
        sta htop
        sta gtop
        sec
        sbc #TOPS
        clc                     ; shift in pages
        adc #>MFUN
        sta p+1
        lda #<(MFUN&$ff)
        sta p
        jmp SYS_MOD             ; the core relocates the addresses and links it in
.half   sta g1+1
        sta g2+1
        adc #4                  ; C=0
        sta a1+1
        sta a2+1
        inc a2+1
        ldy #0
        sty g1
        sty a1
        sty a2
        iny
        sty g2
        dey
.h      lda (g2),y
        eor #$ff
        sta (a2),y
        lda (g1),y
        eor #$ff
        tax
        tya
        eor #$ff
        tay
        txa
        sta (a1),y
        tya
        eor #$ff
        tay
        iny
        bne .h
        clc
        rts
; run in place of the input line, because the library may be under the BASIC ROM: 61 bytes g1 -> g2. Tables other than
; the last one have 46 bytes, and the next one is written over the extra ones
.rom    lda #BASICIN
        sta $01
        ldy #60
.rc     lda (g1),y
        sta (g2),y
        dey
        bpl .rc
        lda #RAMIO
        sta $01
        rts
.rome
.src    !word $bfbf, $e2e0, $b9bc, $e33e
.modp   !word libtab
libtab
