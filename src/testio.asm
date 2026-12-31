; Test build: the program is read from file SRC on drive 9 and the output goes to file OUT.
!zone testio
testopen
        lda #KERN
        sta $01
        lda #3
        ldx #9
        ldy #3
        jsr $ffba
        lda #7
        ldx #<.src
        ldy #>.src
        jsr $ffbd
        jsr $ffc0
        lda #2
        ldx #9
        ldy #2
        jsr $ffba
        lda #7
        ldx #<.out
        ldy #>.out
        jsr $ffbd
        jsr $ffc0
        lda #1
        sta mode
testinoff
        jmp inoff
testin  ldx #3
        jmp inon
testend lda #KERN
        sta $01
        jsr $ffcc
        lda #2
        jsr $ffc3
        lda #3
        jsr $ffc3
        lda #0
        sta $d7ff               ; VICE -debugcart: quit
.h      jmp .h
.src    !text "SRC,S,R"
.out    !text "OUT,S,W"
