; save and load: an object graph to disk and back.
; File: version, end of the heap when saved (page), size of the objects (2), address of the root (2), objects as in the heap.
; The addresses are computed as if the objects were packed at the end of the heap. The root is a 1-tuple whose element is the
; value. On the stack xs = name, xs+1 = value, xs+2 = root.
IMGVER  = 1
IMGHDR  = 6

; prepare: root, constants from code into objects of their own, type check. An error leaves no traces.
!zone imgprep
imgprep ldx #1
        stx n1
        dex
        stx n1+1
        lda #TY_TUPLE
        sta b1
        ldx xs
        inx
        inx
        jsr newseq
        lda a2
        sta p
        lda a2+1
        sta p+1
        ldx xs
        inx
        jsr putel
        inx
        inx
        stx gcsp
        jsr gcdrop
        jsr imgmark
        lda #0
        sta .full
        jsr stepini
        lda gs
        sta .top
        lda gs+1
        sta .top+1
.o      jsr triples
        bcc .on
.k      jsr kid
        bcs .on
        cmp #TY_DATA
        beq .slack
        cmp #TY_STR
        beq .ref
        cmp #TY_FLT
        beq .ref
        cmp #TY_BIG
        bne .kn
.ref    jsr .own
.kn     jsr kidnext
        jmp .k
.slack  jsr .clean
.on     jsr step
        bcc .o
        jsr stepini             ; put the original distance back in front of the constants
.r      lda gs
        cmp .top
        bne .r1
        lda gs+1
        cmp .top+1
        beq .rd
.r1     ldy #2
        lda (gs),y
        sta p
        iny
        lda (gs),y
        sta p+1
        jsr .last
        lda (g2),y
        sta (p),y
        iny
        lda (g2),y
        sta (p),y
        jsr step
        jmp .r
.rd     jsr imgclr
        lda .full
        beq .fits
        jsr more
        bcs .mem
        jmp imgprep
.mem    jmp memerr
.fits   jsr imgmark
        jsr stepini
.t      jsr triples
        bcc .tn
.tk     jsr kid
        bcs .tn
        cmp #TY_BOOL+1
        bcc .ok
        cmp #$ff
        beq .ok
        cmp #TY_NONE
        beq .ok
        cmp #TY_STR
        bcc .bad
        cmp #TY_DATA+1
        bcs .bad
.ok     jsr kidnext
        jmp .tk
.tn     jsr step
        bcc .t
        jmp imgclr
.bad    jsr imgclr              ; function
        jmp typeerr
.full   !byte 0
.top    !word 0
.dummy  !word $8000

; g2 = last two bytes of object gs, Y = 0
.last   ldy #0
        lda (gs),y
        and #$fe
        sec
        sbc #2
        sta g2
        iny
        lda (gs),y
        sbc #0
        tax
        clc
        lda gs
        adc g2
        sta g2
        txa
        adc gs+1
        sta g2+1
        dey
        rts

; clear the spare room of a list: it may hold deleted values. g1 = elements
.clean  sec
        lda g1
        sbc #4
        sta p
        lda g1+1
        sbc #0
        sta p+1
        ldy #0
        lda (p),y
        lsr
        bcc .cr                 ; bytearray
        ldy #8
        lda (gs),y
        sta n1
        iny
        lda (gs),y
        sta n1+1
        jsr n1x3
        clc
        lda g1
        adc g3
        sta g1
        lda g1+1
        adc g3+1
        sta g1+1
        ldy #10
        sec
        lda (gs),y
        sbc n1
        sta n1
        iny
        lda (gs),y
        sbc n1+1
        sta n1+1
        jsr n1x3
        ldy #0
.z      lda g3
        bne .z1
        lda g3+1
        beq .cr
        dec g3+1
.z1     dec g3
        tya
        sta (g1),y
        inc g1
        bne .z
        inc g1+1
        bne .z
.cr     rts

; triple g2 (A, g1): if the value is inside code, replace it with an object of its own. The word in front of the constant
; is meanwhile the address of the copy / 2, so the same constant gets a single copy.
.own    tax
        lda g1+1
        beq .cr                 ; one-character string
        cmp #$d0                ; the system's own text
        bcs .sys
        cmp #>USER
        bcs .o1
.sys
        lda #<.dummy
        ldy #>.dummy
        bne .o2
.o1     tay
        lda g1
        sec
        sbc #2
        bcs .o2
        dey
.o2     sta p
        sty p+1
        ldy #1
        lda (p),y
        beq .cr
        bmi .new
        sta t0
        dey
        lda (p),y
        asl
        iny
        sta (g2),y
        lda t0
        rol
        iny
        sta (g2),y
        rts
.new    lda #5                  ; t0/t1 = length
        ldy #0
        cpx #TY_STR
        bne .n1
        lda (g1),y
        clc
        adc #2
        tax
        iny
        lda (g1),y
        adc #0
        tay
        txa
.n1     sta t0
        sty t1
        clc                     ; size: header + room for the original word
        adc #7
        and #$fe
        sta t2
        tya
        adc #0
        sta t3
        sec
        lda hp
        sbc t2
        tax
        lda hp+1
        sbc t3
        bcc .no
        cmp hlim
        bcs .room
.no     inc .full
        rts
.room   stx hp
        sta hp+1
        ldy #0
        lda t2
        sta (hp),y
        iny
        lda t3
        sta (hp),y
        iny
        lda p
        sta (hp),y
        iny
        lda p+1
        sta (hp),y
        lda gs                  ; word to the end of the copy
        pha
        lda gs+1
        pha
        lda g2
        pha
        lda g2+1
        pha
        lda g3
        pha
        lda g3+1
        pha
        jsr stepini
        jsr .last
        lda (p),y
        sta (g2),y
        iny
        lda (p),y
        sta (g2),y
        clc
        lda hp
        adc #4
        sta g2
        sta t2
        lda hp+1
        adc #0
        sta g2+1
        sta t3
        lsr
        sta (p),y
        lda t2
        ror
        dey
        sta (p),y
        lda t0
        sta g3
        lda t1
        sta g3+1
        jsr movup
        pla
        sta g3+1
        pla
        sta g3
        pla
        sta g2+1
        pla
        sta g2
        pla
        sta gs+1
        pla
        sta gs
        ldy #1
        lda t2
        sta (g2),y
        iny
        lda t3
        sta (g2),y
        rts

; write to the opened file
!zone imgout
imgout  jsr imgmark
        lda #IMGVER
        jsr .out
        lda htop
        jsr .out
        lda gnew
        jsr .out
        lda gnew+1
        jsr .out
        jsr assign
        ldx xs
        jsr imgroot
        jsr .ref
        jsr stepini
.o      ldy #3
        lda (gs),y
        beq .on
        ldy #0
        lda (gs),y
        jsr .out
        iny
        lda (gs),y
        jsr .out
        lda #0
        jsr .out
        lda #0
        jsr .out
        jsr kids
        jsr tripl2
        bcc .raw
.k      jsr kid
        bcs .raw
        pha
        jsr .out
        pla
        jsr .ref
        jsr kidnext
        jmp .k
.raw    lda g2
        cmp g3
        bne .b
        lda g2+1
        cmp g3+1
        beq .on
.b      ldy #0
        lda (g2),y
        jsr .out
        inc g2
        bne .raw
        inc g2+1
        bne .raw
.on     jsr step
        bcc .o
        jmp imgclr
.ref    jsr fwd
        lda g1
        jsr .out
        lda g1+1
.out    sta .a+1                ; preserves X and Y, not A
        lda $90
        bne .r
        lda #KERN
        sta $01
.a      lda #0
        jsr $ffd2
        lda #NORM
        sta $01
.r      rts

; the string in stack slot X is an object graph read from disk: replace it with the value.
; The objects stay in place, the start of the text becomes a dead object.
!zone imgin
imgin   jsr loadany
        ldy #0
        lda (a1),y
        cmp #IMGVER
        bne .val
        ldy #2                  ; length = 6 + size
        clc
        lda (a1),y
        adc #IMGHDR
        tax
        iny
        lda (a1),y
        adc #0
        cmp n2+1
        bne .val
        cpx n2
        beq .ok
.val    jmp valerr
.ok     sec
        lda a1
        sbc #6
        sta p
        lda a1+1
        sbc #0
        sta p+1
        ldy #0
        lda #6+IMGHDR
        sta (p),y
        tya
        iny
        sta (p),y
        clc                     ; .d = end now - end when saved
        lda a1
        adc n2
        sta .d
        sta .top
        lda a1+1
        adc n2+1
        sta .top+1
        ldy #1
        sec
        sbc (a1),y
        sta .d+1
        clc
        lda a1
        adc #IMGHDR
        sta gs
        lda a1+1
        adc #0
        sta gs+1
        ldx #1                  ; addresses in the file may go below USER
        stx inhlim
.o      jsr tripl2
        bcc .on
.k      jsr kid
        bcs .on
        jsr inheap
        bcc .kn
        ldy #1
        lda g1
        jsr .add
        sta (g2),y
        iny
        txa
        sta (g2),y
.kn     jsr kidnext
        jmp .k
.on     jsr step
        lda gs
        cmp .top
        lda gs+1
        sbc .top+1
        bcc .o
        ldx #>USER
        stx inhlim
        ldy #5                  ; root -> its element
        lda (a1),y
        sta g1+1
        dey
        lda (a1),y
        jsr .add
        sta p
        stx p+1
        ldy #1
        lda (p),y
        tax
        iny
        lda (p),y
        sta p+1
        stx p
        ldx xs
        jmp getel
; A = low byte, g1+1 = high byte -> A, X relocated
.add    clc
        adc .d
        pha
        lda g1+1
        adc .d+1
        tax
        pla
.r      rts
.d      !word 0
.top    !word 0
