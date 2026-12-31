; Machine code calls: bytearray(...) or (bytearray, position)(...).
; Code object: $02, address the code was last relocated to (2), distance of the relocation table (2), code, table.
; The table holds the gap from the previous word to relocate (1st gap from the start of the object), 255 = advance without
; relocating, 0 = end. Without $02 the bytes are run as they are. The position is counted from the first byte of the code.
;
; For the code: X = stack slot of the 1st argument, A = number of arguments. Numbers are integers, missing ones (up to 6) None.
; Return: C=0 -> None, C=1 -> number A + 256 * Y. The code must not allocate memory: garbage collection would move it.
; Free to use: p, t0-t3, g1-g3, a1, a2, n1, n2, b1, b2, idx, ls and vs.
MCMAGIC = 2
MCHDR   = 5
!zone mc
mself   !byte 0                 ; <>0: object.name(...), where the 1st argument is the object
.res    !byte 0
mcent   = gnew                  ; position in the code (2). modon calls mcadr at the end of a collection, so the location must be the collector's own
mccall                          ; Y = slot of the callee, t0 = number of arguments
        stx .top
        sty .res
        lda typ,y
        cmp #TY_STR
        bne .nstr
        jmp strcall
.nstr
        tya
        tax
        inx
        lda t0
        ldy mself               ; machine code is not given the object
        dey
        bne .ns
        inx
        sec
        sbc #1
.ns     sta lcnt
        stx lxs
        lda #0
        sta mcent
        sta mcent+1
        ldx .res
        lda typ,x
        cmp #TY_TUPLE
        bne .code
        jsr loadseq
        lda n2
        cmp #2
        bne .type
        ldy #5
        lda (a1),y
        sta mcent+1
        dey
        lda (a1),y
        sta mcent
        dey
        lda (a1),y
        bne .type
        dey
        lda (a1),y
        sta hi,x
        dey
        lda (a1),y
        sta lo,x
        dey
        lda (a1),y
        sta typ,x
.code   cmp #TY_BARR
        beq .barr
.type   jmp typeerr
.barr   jsr loadseq
        jsr mcadr
        ldx lxs
        jsr argconv
        lda #RAMIO
        sta $01
        ldx lxs
        lda lcnt
mcjmp   jsr $ffff
        ldx #NORM
        stx $01
        ldx .res
        stx xs
        bcc .none
        sta lo,x
        tya
        jmp rethi
.none   jmp retnone
; machine code object a1, position mcent: relocates the addresses of a moved object and sets the jump mcjmp
mcadr   ldy #0
        lda (a1),y
        cmp #MCMAGIC
        bne .run
        lda mcent                ; C=1
        adc #MCHDR-1
        sta mcent
        bcc .e1
        inc mcent+1
.e1     iny                     ; g1 = distance moved since the last relocation
        sec
        lda a1
        sbc (a1),y
        sta g1
        iny
        lda a1+1
        sbc (a1),y
        sta g1+1
        ora g1
        beq .run
        lda a1+1
        sta g3+1
        sta (a1),y
        dey
        lda a1
        sta g3
        sta (a1),y
        ldy #3
        clc
        lda (a1),y
        adc a1
        sta g2
        iny
        lda (a1),y
        adc a1+1
        sta g2+1
.rl     ldy #0
        lda (g2),y
        beq .run
        inc g2
        bne .r1
        inc g2+1
.r1     tax
        clc
        adc g3
        sta g3
        bcc .r2
        inc g3+1
.r2     inx
        beq .rl
        clc
        lda (g3),y
        adc g1
        sta (g3),y
        iny
        lda (g3),y
        adc g1+1
        sta (g3),y
        jmp .rl
.run    clc
        lda a1
        adc mcent
        sta mcjmp+1
        lda a1+1
        adc mcent+1
        sta mcjmp+2
        rts
; Module whose function is p into the vectors of the core; the function is the value of the call
sysmod  lda #NORM
        sta $01
        jsr modnew
        lda #TY_FUN
        bne sysval
; Services that do not return to the library: the library's return address is pulled off the stack.
; Value of the call: a string (length and characters, g3 bytes at address g1), or type A and address p
sysstr  jsr commit
        lda #TY_STR
sysval  ldx .res
        stx xs
        jsr setobj
        pla
        pla
        lda #NORM
        sta $01
        jmp ret
; Upper limit of the heap to page A, a collection, and the call from the start, because the library may have moved. If the heap
; does not fit, the compiler makes room and finally there is a MemoryError; A = 0: the compiler makes room at once. The library
; sees this in htop.
systop  tay
        pla
        pla
        lda #NORM
        sta $01
        ldx .top
        stx gcsp
        tya
        jsr lower
        bcc .again
        jsr more
        bcc .again
        jmp memerr

; A called string. If it contains only a nameless def, it is a function: it is compiled on the 1st call, the function replaces the
; callee on the stack and the call is made again. Any other text is a program: it is run one block at a time as global code
; (op_xend), and the value is None. The string itself does not change.
; The compiled functions are in a chain in stack slot CACHE: object (text, function, TY_DATA next / None).
; A text is recognized by its address. The chain is dropped when memory runs out.
strcall
        lda typ+CACHE
        ldx lo+CACHE
        ldy hi+CACHE
.w      cmp #TY_DATA
        bne .miss
        stx p
        sty p+1
        ldx .res
        ldy #1
        lda (p),y
        cmp lo,x
        bne .nx
        iny
        lda (p),y
        cmp hi,x
        beq .hit
.nx     ldy #7
        lda (p),y
        tax
        iny
        lda (p),y
        sta t0
        ldy #6
        lda (p),y
        ldy t0
        jmp .w
.hit    jsr toval3
        jsr getel
.again  ldx .top                ; the opcode (2 bytes) again
        sec
        lda ys
        sbc #2
        tay
        bcs .a1
        dec ip+1
.a1     jmp next
.miss   ldx .top
        ldy .res
        jsr cpyx
        lda mself               ; bit 7: temporary text
        asl
        lda #0
        rol
        sta t2
        jsr expush
        lda #0                  ; the caller's variables are not visible
        sta fp
        jsr exread
        bcs .prog
        lda #1
        sta anon
        jsr compblk
        lsr anon                ; 2 -> 1, C=0; 1 -> 0, C=1
        bcc .fun
        clc
.prog   ldx exb                 ; C=1: empty text
        dex
        php
        cpx .res                ; a program has no arguments
        bne .args
        jsr setnone             ; return value; the text can be freed
        plp
        bcs .empty
        jmp exrun
.empty  jmp exdone
.args   jmp typeerr
.syn    lda #E_SYNTAX
        jmp error
.fun    ldx exb                 ; was the def the only statement of the text?
        lda typ,x
        cmp #TY_NONE
        bne .syn
        ldy #4
        lda (p),y
        cmp #OP_mkfun
        bne .syn
        lda p                   ; like op_mkfun
        clc
        adc #9
        sta lo,x
        lda p+1
        adc #0
        sta hi,x
        lda #TY_FUN
        sta typ,x
        jsr expop
        ldx .top
        inx
        stx gcsp
        lda #9
        sta asz
        lda #0
        sta asz+1
        lda #1
        jsr alloc
        ldx .res
        jsr putel
        jsr toval3
        ldx .top
        jsr putel
        jsr toval3
        ldx #CACHE
        jsr putel
        lda #TY_DATA
        sta typ+CACHE
        clc
        lda hp
        adc #4
        sta lo+CACHE
        lda hp+1
        adc #0
        sta hi+CACHE
        ldx .res
        ldy .top
        jsr cpyx
        jmp .again
.top    !byte 0

