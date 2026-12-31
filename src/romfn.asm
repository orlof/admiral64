; Rarely needed VM opcodes (in the core, visible in all banks).

!zone
op_range                        ; 1-3 arguments
        +fetch
        cmp #3
        beq .three
        cmp #2
        beq .two
        jsr zundr               ; range(n): start 0
.two    lda #1                  ; step 1
        sta lo,x
        lda #0
        sta hi,x
        sta typ,x
        inx
.three
        lda typ-1,x
        +isint .bad
        lda typ-2,x
        +isint .bad
        lda typ-3,x
        +isint .bad
        lda typ-1,x
        ora lo-1,x
        ora hi-1,x
        beq .bad                ; step 0
        jmp next
.bad    jmp typeerr

; // and % when the operands do not fit the 16-bit division
!zone slowdiv
slowdiv lda #TY_BIG
        sta kind
        jsr setkind
        jsr loadargs
        lda #$12                ; q = floor(a / b)
        ldy #$bb
        jsr .rom
        jsr romint
        lda divmode
        beq .end
        ldy xs                  ; a - q * b
        iny
        jsr .arg
        lda #$2b
        ldy #$ba
        jsr .rom
        ldy xs
        jsr .arg
        lda #$53
        ldy #$b8
        jsr .rom
.end    jmp arithend
.arg    ldx #8
        jmp ldsgn
romint  lda #$cc                ; INT
        ldy #$bc
.rom    sta fvec
        sty fvec+1
        jmp callrom
divmode !byte 0

!zone
op_fn                           ; ROM function, operand is its number
        +fetch
        sty ys
        tay
        lda fntab_lo,y
        sta fvec
        lda fntab_hi,y
        sta fvec+1
        jsr load1
        jsr callrom
        jmp storeflt
load1   dex
        stx xs
        txa
        tay
        ldx #0
        stx $70
        jmp ldnum
;           sin  cos  tan  atan exp  log  sqrt
fntab_lo !byte $6b, $64, $b4, $0e, $ed, $ea, $71
fntab_hi !byte $e2, $e2, $e2, $e3, $bf, $b9, $bf

!zone
; XABC generator (8-bit, 32 bits of state): four bytes to the FAC mantissa, 0 <= x < 1. Seed: repl_cold (src/intro.asm)
rx      !byte 0
ra      !byte 1
rb      !byte 2
rc      !byte 3
op_random
        sty ys
        stx xs
        lda #1
        sta typ,x               ; not a reference, if the allocation starts a collection
        ldx #4
.b      inc rx
        lda rc
        eor ra
        eor rx
        sta ra
        clc
        adc rb
        sta rb
        lsr                     ; rotate, not shift: otherwise consecutive numbers depend on each other
        bcc .k
        ora #$80
        clc
.k      adc rc
        eor ra
        sta rc
        sta facx,x
        dex
        bne .b
        stx facx+5
        stx $70
        ldy #$80                ; normalization; all zeros -> exponent 0
.n      lda facx+1
        bmi .ok
        asl facx+4
        rol facx+3
        rol facx+2
        rol facx+1
        dey
        bne .n
.ok     sty facx
        jmp storeflt

!zone
op_int                          ; truncation toward zero
        sty ys
        lda typ-1,x
        cmp #TY_STR
        bne .num
        dex
        stx xs
        jsr str2fac
        lda #0
        sta $70
        beq .conv
.num    jsr load1
.conv
        lda facx+5
        sta sgn
        lda #0
        sta facx+5
        jsr romint
        lda sgn
        sta facx+5
        jmp storebig
op_abs  sty ys
        jsr load1
        lda #0
        sta facx+5
        ldx xs
        lda typ,x
        cmp #TY_FLT
        beq .f
        jmp storebig
.f      jmp storeflt

!zone
op_ticks                        ; 1/60 s, lowest 16 bits
        sei
        lda $a2
        sta lo,x
        lda $a1
        cli
        sta hi,x
        lda #0
        sta typ,x
        inx
        jmp next

!zone
op_sys  dex
        lda typ,x
        +isint .bad
        lda lo,x
        sta fvec
        lda hi,x
        sta fvec+1
        sty ys
        stx xs
        lda #ROMS
        sta $01
        jsr jfvec
        cld
        cli
        lda #NORM
        sta $01
        jmp retvoid
.bad    jmp typeerr
jfvec   jmp (fvec)
