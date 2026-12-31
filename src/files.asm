; files(): list of (name, blocks, type). Last comes ("", free blocks, "").
!zone files
op_files
        jsr newlist
        lda vs                  ; slots: list, name, blocks, type, tuple
        sta .slot
        clc
        adc #3
        sta vs
        lda #'$'
        sta nbuf
        lda #1
        sta nlen
        sta .head
        jsr open15
        lda #1
        ldy #0
        jsr fopen2
        jsr status
        ldx #1
        jsr inon
        jsr chrin
        jsr chrin
.dl     jsr chrin               ; link
        jsr chrin
        lda $90
        beq .li
        jsr drend
        jmp ret
.li     jsr chrin
        sta .blk
        jsr chrin
        sta .blk+1
        ldx #0
.dc     jsr chrin
        cpx #39
        bcs .dk
        jsr norm
        sta sbuf,x
        inx
.dk     ldy $90
        bne .dz
        cmp #0
        bne .dc
.dz     lda #0
        sta sbuf,x
        jsr inoff
        dec .head               ; the disk name is skipped
        beq .nx
        ldx #0
        stx .head
.q      lda sbuf,x
        beq .nm
        inx
        cmp #$22
        bne .q
.nm     lda #$22
        ldy .slot
        jsr sbfld
.sk     lda sbuf,x              ; quotation mark and spaces
        beq .ty
        cmp #$23
        bcs .ty
        inx
        bne .sk
.ty     lda #$20
        ldy .slot
        iny
        iny
        jsr sbfld
        ldx .slot
        inx
        lda .blk
        sta lo,x
        lda .blk+1
        sta hi,x
        lda #0
        sta typ,x
        lda #TY_TUPLE
        sta b1
        lda #3
        sta n1
        ldx vs
        jsr mkfrom
        jsr addvs
.nx     ldx #1
        jsr inon
        jmp .dl
.slot   !byte 0
.head   !byte 0
.blk    !word 0
