; ---- end of a loop: next value to the variable and back to the start of the body. Operands: variable, distance backwards.
; On the stack the next value, end and step. Step type 1 (see op_forr) = all non-negative. Otherwise back to the forr opcode
!macro loop .t, .l, .h, .loc, .slow, .end, .wrap {
        cpy #254
        bcs .slow
        lda typ-1,x
        cmp #1
        bne .slow
        lda lo-3,x
        cmp lo-2,x
        lda hi-3,x
        sbc hi-2,x
        bcs .end
        lda (ip),y
        iny
        sty ys
        !if .loc { adc fp }
        tay
        lda lo-3,x
        sta .l,y
        adc lo-1,x
        sta lo-3,x
        lda hi-3,x
        sta .h,y
        adc hi-1,x
        sta hi-3,x
        lda #0
        sta .t,y
        bcs .wrap
        jmp loopbk
}
!zone
op_loopg
        +loop gt, gl, gh, 0, .slow, .end, .wrap
.slow   jmp loopslow
.end    jmp loopend
.wrap   jmp loopwrap
!zone
op_loopl
        +loop typ, lo, hi, 1, .slow, .end, .wrap
.end
loopend dex
        dex
        dex
        iny
        iny
        jmp next
.wrap
loopwrap
        lda #$ff                ; 65535 is no longer less than the end
        sta lo-3,x
        sta hi-3,x
loopbk  bit $91
        bpl .stop
        ldy ys
        tya
        sec
        sbc (ip),y
.go     tay
        bcs .n
        dec ip+1
.n      jmp next
.stop   jmp stopkey
.slow
loopslow
        +skip
        lda (ip),y              ; forr and stg/stl are in front of the body
        clc
        adc #5
        sta t0
        tya
        sec
        sbc t0
        jmp .go

; end of a subroutine without a value: pnone and ret in one, and the caller's pop if the value is not used
!zone
retn    dec csp
        ldx fp
        ldy csp
        lda fr_fp,y
        sta fp
        lda fr_h,y
        sta ip+1
        lda fr_y,y
        tay
        lda (ip),y
        cmp #OP_pop
        beq .pop
        dex
        jmp pnone1
.pop    dex
        iny
        bne .n
        dey
        sty ipy
        iny
        jsr pageinc
.n      jmp next
