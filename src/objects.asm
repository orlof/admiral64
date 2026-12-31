; Strings, lists, tuples and bytearray.
; String: length(2), characters. Sequence: DATA pointer(3), 0+length(3), capacity(2);
; the elements themselves are in a separate object so that a list can grow.

; sequence in stack slot X: p = object, a1 = elements, n2 = length. Preserves X.
!zone loadseq
loadsls ldx ls
loadseq lda lo,x
        sta p
        lda hi,x
        sta p+1
        ldy #1
        lda (p),y
        sta a1
        iny
        lda (p),y
        sta a1+1
        ldy #4
        lda (p),y
        sta n2
        iny
        lda (p),y
        sta n2+1
        rts
lsdict  ldx ls                  ; is sequence ls a dictionary? Z=1: yes
isdict  lda typ,x
        cmp #TY_DICT
        rts
isstr   lda typ,x
        cmp #TY_STR
        rts
; like loadseq, but also for a string (a1 = characters). Others: TypeError
loadit  lda typ,x               ; loadany that also accepts a dictionary
        cmp #TY_DICT
        beq loadseq
loadany lda typ,x
        cmp #TY_STR
        beq .str
        cmp #TY_LIST
        bcc .bad
        cmp #TY_BARR+1
        bcc loadseq
.bad    jmp typeerr
.str    jsr ldp
        ldy #0
        lda (p),y
        sta n2
        iny
        lda (p),y
        sta n2+1
        lda p
        clc
        adc #2
        sta a1
        lda p+1
        adc #0
        sta a1+1
        rts

; index from stack slot X+1 -> idx (negative from the end), range check against n2
!zone getidx
getidx  lda typ+1,x
        beq .pos
        cmp #$ff
        bne .bad
        jsr idxneg
        bcc .range
        rts
.pos    lda lo+1,x
        sta idx
        lda hi+1,x
        sta idx+1
chkidx  jsr idxn2
        bcs .range
        rts
.range  lda #E_INDEX
        jmp error
.bad    jmp typeerr

; p = a1 + 3*idx
elptr   lda idx+1
        sta p+1
        lda idx
        asl
        rol p+1
        clc
        adc idx
        tay
        lda p+1
        adc idx+1
        sta p+1
        tya
        clc
        adc a1
        sta p
        lda p+1
        adc a1+1
        sta p+1
        rts
; p = a1 + idx
byptr   clc
        lda a1
        adc idx
        sta p
        lda a1+1
        adc idx+1
        sta p+1
        rts
; element p <-> stack slot X
getel   ldy #0
        lda (p),y
        sta typ,x
        iny
        lda (p),y
        sta lo,x
        iny
        lda (p),y
        sta hi,x
        rts
putel   ldy #0
        lda typ,x
        sta (p),y
        iny
        lda lo,x
        sta (p),y
        iny
        lda hi,x
        sta (p),y
        rts

; element idx of sequence ls -> stack slot vs (bounds checked). May allocate memory.
!zone fetch
fetchel ldx ls
        jsr loadit
        lda typ,x
        ldx vs
        cmp #TY_STR
        beq .str
        cmp #TY_BARR
        beq .by
        jsr elptr
        jmp getel
.by     jsr byptr
        ldy #0
        lda (p),y
        sta lo,x
        tya
        sta hi,x
        sta typ,x
        rts
.str    jsr byptr
        ldy #0
        lda (p),y
; one-character string A -> stack slot X (gcsp set)
; is in the value itself: high byte of the address 0, low byte the character
mkchr   sta lo,x
        lda #0
        sta hi,x
        lda #TY_STR
        sta typ,x
        rts
; allocate a string of n1 characters: p = object, a2 = characters. Preserves X
strnew  clc
        lda n1
        adc #2
        sta asz
        lda n1+1
        adc #0
        sta asz+1
        bcs .mem
        lda #0
        jsr alloc
        ldy #0
        jsr putn1
        clc
        lda p
        adc #2
        sta a2
        lda p+1
        adc #0
        sta a2+1
        rts
.mem    jmp memerr
; n1 -> (p),y; y += 2
putn1   lda n1
        sta (p),y
        iny
        lda n1+1
        sta (p),y
        iny
        rts
; same, reference to slot X
stralloc
        jsr strnew
setstr  lda #TY_STR
setobj  sta typ,x
        lda p
        sta lo,x
        lda p+1
        sta hi,x
        clc
        rts

; asz = n1 * element size (type b1), A = alloc flags
!zone seqsize
seqsize lda n1
        sta asz
        lda n1+1
        sta asz+1
        lda b1
        cmp #TY_BARR
        beq .b
        lda n1+1
        cmp #$38
        bcs .mem
        asl asz
        rol asz+1
        clc
        lda asz
        adc n1
        sta asz
        lda asz+1
        adc n1+1
        sta asz+1
        lda #$81
        rts
.b      lda #$80
        rts
.mem    jmp memerr

; new sequence: type b1, length n1, into stack slot X (lower slots are preserved).
; Returns a2 = elements (zeroed), p = object.
!zone newseq
newseq  stx gcsp
        jsr seqsize
        jsr alloc
        lda #TY_DATA
        jsr setobj
        inx
        stx gcsp
        dex
        lda #8
        sta asz
        lda #0
        sta asz+1
        lda #$81
        jsr alloc
        ldy #0
        lda #TY_DATA
        sta (p),y
        iny
        lda lo,x
        sta (p),y
        sta a2
        iny
        lda hi,x
        sta (p),y
        sta a2+1
        ldy #4
        jsr putn1
        jsr putn1
        lda b1
        jmp setobj

; copyall: the whole sequence/string ls -> a2, a2 advances
!zone copyto
copyall ldx ls
        jsr loadn1
        jsr idxzero
; copy n1 elements from position idx of ls -> a2, a2 advances. cpbytes: n1 bytes p -> a2
copypart
        ldx ls
        jsr loadany
        lda typ,x
        cmp #TY_STR
        beq .by
        cmp #TY_BARR
        beq .by
        jsr elptr
        lda n1
        sta g3
        lda n1+1
        sta g3+1
        asl g3
        rol g3+1
        clc
        lda g3
        adc n1
        sta g3
        lda g3+1
        adc n1+1
        sta g3+1
        jmp .go
.by     jsr byptr
cpbytes lda n1
        sta g3
        lda n1+1
        sta g3+1
.go     lda p
        sta g1
        lda p+1
        sta g1+1
        lda a2
        sta g2
        clc
        adc g3
        sta a2
        lda a2+1
        sta g2+1
        adc g3+1
        sta a2+1
        jmp movup

; ---- opcode tails: the result is in slot xs ----
retnone lda #TY_NONE
        !byte $2c
retz    lda #0
        ldx xs
        sta typ,x
        lda #0
        sta lo,x
        sta hi,x
ret     ldx xs
        inx
        ldy ys
        jmp next
; vs -> xs
retvsi  inx
        stx vs
retvs   ldy vs
        ldx xs
        jsr cpyx
        jmp ret
; idx as an integer
retidx  ldx xs
        lda idx
        sta lo,x
        lda idx+1
rethi   sta hi,x                ; A = high byte
        lda #0
        sta typ,x
        beq ret
; C -> truth value
retbool lda #0
        rol
        ldx xs
        sta lo,x
        lda #0
        sta hi,x
        lda #TY_BOOL
        sta typ,x
        bne ret

; ================= opcodes =================
!zone op_pushs
op_pushs                        ; string constant in the code: offset, length, characters
        +skip
        +skip
        lda #TY_STR
        sta typ,x
        tya
        sta lo,x
        lda ip+1
        sta hi,x
        inx
        lda (ip),y
        sta t0
        +skip
        lda (ip),y
        sta t1
        +skip
        tya
        clc
        adc t0
        tay
        lda ip+1
        adc t1
        sta ip+1
        jmp next

; op_mk type n: the n topmost values into a sequence
!zone op_mk
op_mk   +fetch
        sta b1
        +fetch
        sta n1
        sty ys
        jsr mkfrom
        stx vs
        txa
        sec
        sbc n1
        sta xs
        jmp retvs
; n1 values from the stack (X = just above them) -> sequence, type b1, into slot X
mkfrom   stx .top
        lda #0
        sta n1+1
        jsr newseq
        lda a2
        sta p
        lda a2+1
        sta p+1
        txa
        sec
        sbc n1
        tax
.ml     cpx .top
        beq .me
        jsr putel
        inx
        lda p
        clc
        adc #3
        sta p
        bcc .ml
        inc p+1
        bne .ml
.me     rts
.top    !byte 0

; unpack a sequence into n values (a, b = t)
!zone op_unpack
op_unpack
        +fetch
        sta b2
        sty ys
        dex
        stx xs
        stx ls
        jsr loadany
        lda n2+1
        bne .bad
        lda n2
        cmp b2
        bne .bad
        ; elements into slots xs+1.., then a move down by one
        jsr idxzero
        stx vs
.l      inc vs
        ldx vs
        stx gcsp
        jsr fetchel
        inc idx
        lda idx
        cmp b2
        bne .l
        ldx xs
.m      lda typ+1,x
        sta typ,x
        lda lo+1,x
        sta lo,x
        lda hi+1,x
        sta hi,x
        inx
        dec b2
        bne .m
        ldy ys
        jmp next
.bad    jmp valerr

op_dup  jsr dupx
        jmp next
op_dup2 jsr .d2
        jsr .d2
        jmp next
.d2     lda typ-2,x
        sta typ,x
        lda lo-2,x
        sta lo,x
        lda hi-2,x
        sta hi,x
        inx
        rts
; 0 below the topmost value
zundr   jsr dupx
        lda #0
        sta typ-2,x
        sta lo-2,x
        sta hi-2,x
        rts
dupx    lda typ-1,x
        sta typ,x
        lda lo-1,x
        sta lo,x
        lda hi-1,x
        sta hi,x
        inx
        rts

; slice: sequence, start|None, end|None
!zone op_slice
op_slice
        sty ys
        dex
        dex
        dex
        stx xs
        stx ls
        jsr loadany
        ldy #0                  ; start
        sty idx
        sty idx+1
        lda typ+1,x
        cmp #TY_NONE
        beq .s1
        jsr clamp
.s1     lda idx
        pha
        lda idx+1
        pha
        inx
        jsr idxend
        lda typ+1,x
        cmp #TY_NONE
        beq .s2
        jsr clamp
.s2     pla
        sta t1
        pla
        sta t0
        sec
        lda idx
        sbc t0
        sta n1
        lda idx+1
        sbc t1
        sta n1+1
        bcs .s3
        lda #0
        sta n1
        sta n1+1
.s3     lda t0
        sta idx
        lda t1
        sta idx+1
        jsr sub_seq
        jmp ret
; X+1 -> idx clamped to the range 0..n2
clamp   lda typ+1,x
        beq .p
        cmp #$ff
        bne .bad
        jsr idxneg
        bcs .ok
        jsr idxzero
.ok     rts
.p      lda lo+1,x
        sta idx
        cmp n2
        lda hi+1,x
        sta idx+1
        sbc n2+1
        bcc .ok
        jmp idxend
.bad    jmp typeerr
; n1 elements from position idx of sequence ls as a new object into slot xs
sub_seq ldx ls
        jsr isstr
        beq .str
        sta b1
        ldx xs
        cpx ls
        bne .in
        inx
.in     stx vs
        jsr newseq
        jsr copypart
        ldy vs
        ldx xs
        jmp cpyx
.short  rts
.str    jsr shortstr
        bcc .short
        ldx ls
        cpx xs
        bcs .g
        ldx xs
.g      inx
        stx gcsp
        jsr strnew
        lda p
        pha
        lda p+1
        pha
        jsr copypart
        pla
        sta p+1
        pla
        sta p
        ldx xs
        jmp setstr

; ---- + and * for non-numbers (jumped to from the slow path of op_add/op_mul) ----
!zone concat
concat  sty ys
        dex
        dex
        stx xs
        stx ls
        lda typ,x
        cmp typ+1,x
        bne .bad
        sta b1
        jsr loadn1
        inx
        jsr loadany
        jsr addn2
        jsr .new
        jsr copyall
        inc ls
        jsr copyall
        jmp .fin
.bad    jmp typeerr
; new b1 object, n1 elements, into slot xs+2; a2 = data
.new    ldx xs
        inx
        inx
        stx vs
        lda b1
        cmp #TY_STR
        beq .str
        jmp newseq
.str    stx gcsp
        jmp stralloc
.fin    jmp retvs

repeat  sty ys
        dex
        dex
        stx xs
        stx ls
        lda typ,x
        sta b1
        jsr loadany
        lda typ+1,x
        beq .k
        cmp #$ff
        bne .bad
        lda #0                  ; negative -> 0
        sta lo+1,x
        sta hi+1,x
.k      lda #0                  ; n1 = length * k
        sta n1
        sta n1+1
        lda lo+1,x
        sta t0
        lda hi+1,x
        sta t1
        ldy #16
.m      asl n1
        rol n1+1
        bcs .mem
        asl t0
        rol t1
        bcc .m0
        jsr addn2
        bcs .mem
.m0     dey
        bne .m
        lda n1
        ora n1+1
        php
        jsr .new
        plp
        beq .fin1
        lda a2
        pha
        lda a2+1
        pha
        jsr seqsize             ; asz = whole result in bytes
        lda b1
        cmp #TY_STR
        bne .c
        lda n1
        sta asz
        lda n1+1
        sta asz+1
.c      jsr copyall             ; first copy, the rest from it by overlapping
        pla
        sta g1+1
        pla
        sta g1
        lda a2
        sta g2
        lda a2+1
        sta g2+1
        clc                     ; g3 = asz - (a2 - start)
        lda g1
        adc asz
        sta g3
        lda g1+1
        adc asz+1
        sta g3+1
        sec
        lda g3
        sbc a2
        sta g3
        lda g3+1
        sbc a2+1
        sta g3+1
        jsr movup
.fin1   jmp .fin
.mem    jmp memerr

; ---- iteration: sequence, index, ITER ----
!zone iter
op_iter lda typ-1,x
        cmp #TY_STR
        bcc .bad
        cmp #TY_DICT+1
        bcs .bad
        lda #0
        sta typ,x
        sta lo,x
        sta hi,x
        lda #TY_ITER
        sta typ+1,x
        inx
        inx
        jmp next
.bad    jmp typeerr
; continuation of op_forr when the topmost value is ITER
forseq  sty ys
        stx vs
        stx gcsp
        dex
        dex
        dex
        stx ls
        jsr loadit
        lda lo+1,x
        sta idx
        lda hi+1,x
        sta idx+1
        lda idx
        cmp n2
        lda idx+1
        sbc n2+1
        bcs .end
        lda typ,x
        cmp #TY_DICT
        bne .one
        inc lo+1,x              ; keys: every other one (an even value does not wrap)
.one    inc lo+1,x
        bne .n
        inc hi+1,x
.n      jsr fetchel
        ldx vs
        inx
        ldy ys
        jmp fornext
.end    ldx vs
        ldy ys
        jmp forexit

; ---- append: value vs to list ls (gcsp covers both) ----
!zone append
append  ldx ls
        jsr loadseq
        ldy #6
        lda n2
        cmp (p),y
        iny
        lda n2+1
        sbc (p),y
        bcc .room
        lda n2+1                ; new capacity = 1.5 * length + 4
        lsr
        sta n1+1
        lda n2
        ror
        adc #4
        bcc .a
        inc n1+1
        clc
.a      adc n2
        and #$fe                ; even: a dictionary pair always fits as a whole (C is preserved)
        sta n1
        lda n1+1
        adc n2+1
        sta n1+1
        lda #TY_LIST
        sta b1
        jsr seqsize
        jsr alloc
        lda p
        sta g2
        sta a2
        lda p+1
        sta g2+1
        sta a2+1
        jsr loadsls
        lda a1
        sta g1
        lda a1+1
        sta g1+1
        lda n2+1
        sta g3+1
        lda n2
        asl
        rol g3+1
        clc
        adc n2
        sta g3
        lda g3+1
        adc n2+1
        sta g3+1
        ldy #1
        lda a2
        sta (p),y
        sta a1
        iny
        lda a2+1
        sta (p),y
        sta a1+1
        ldy #6
        jsr putn1
        jsr movup
.room   jsr idxend
        jsr elptr
        ldx vs
        jsr putel
        inc n2
        bne .s
        inc n2+1
; set the length of list ls to n2
.s
setlen  ldx ls
        jsr ldp
        ldy #4
        lda n2
        sta (p),y
        iny
        lda n2+1
        sta (p),y
        rts

op_lapp sty ys                  ; list comprehension: the list is below the 3-slot loop state
        stx gcsp
        dex
        stx vs
        stx xs
        txa
        sec
        sbc #4
.ap     sta ls
        jsr append
        jmp retvoid
op_lapp0                        ; value directly on top of the list
        sty ys
        stx gcsp
        dex
        stx vs
        stx xs
        dex
        txa
        jmp .ap

; range state (3 slots) -> list
!zone op_rlist
op_rlist
        sty ys
        stx ls
        inx
        stx vs
        dex
        dex
        dex
        dex
        stx xs
        jsr emptyl
        ldx ls
        jsr newseq
        lda #0
        sta typ+1,x
        inc gcsp
.l      ldx xs
        lda typ+2,x
        bmi .down
        jsr cmpval
        cmp #$ff
        beq .go
        bne .end
.down   jsr cmpval
        cmp #1
        bne .end
.go     ldx xs
        ldy vs
        clc
        lda lo,x
        sta lo,y
        adc lo+2,x
        sta lo,x
        lda hi,x
        sta hi,y
        adc hi+2,x
        sta hi,x
        lda typ,x
        sta typ,y
        adc typ+2,x
        sta typ,x
        jsr append
        jmp .l
.end    lda ls
        sta vs
        jmp retvs

; ---- list(x), tuple(x), bytearray(n) ----
!zone conv
op_list lda #TY_LIST
        !byte $2c
op_tuple
        lda #TY_TUPLE
        sta b2
        +fetch
        sty ys
        cmp #0
        beq .empty
        dex
        stx xs
        stx ls
        cmp #1
        beq .go
        bne argerr
.empty  stx xs
        sta typ,x
        inx
        stx ls
.go     php
        jsr emptyl
        ldx xs
        inx
        jsr newseq
        plp
        bne .done               ; empty
        ldx xs
        inx
        stx vs
        inx
        stx .el
        lda #0
        sta typ,x
        inx
        stx gcsp
        jsr idxzero
.l      ldx xs                  ; source xs, result xs+1, element xs+2
        stx ls
        lda .el
        sta vs
        jsr loadit
        jsr idxn2
        bcs .done
        lda idx
        pha
        lda idx+1
        pha
        jsr fetchel
        inc ls
        jsr append
        pla
        sta idx+1
        pla
        sta idx
        ldx xs
        jsr isdict
        bne .one
        inc idx
.one    jsr incidx
        bne .l
.done   ldx xs
        inx
        stx vs
        lda b2
        sta typ,x
        jmp retvs
.el     !byte 0
argerr  lda #E_ARGS
        jmp error
recerr  lda #E_RECUR
        jmp error

op_bytearray
        sty ys
        dex
        stx xs
        lda #TY_BARR
        sta b1
        lda typ,x
        bne .seq
        lda lo,x
        sta n1
        lda hi,x
        sta n1+1
        jsr newseq
        jmp ret
.seq    stx ls                  ; from a sequence: result xs+1, element xs+2
        jsr loadn1
        inx
        jsr newseq
        jsr idxzero
.bl     ldx xs
        inx
        inx
        stx vs
        jsr fetchit
        bcs .bd
        ldx vs
        ldy #0
        jsr argb
        pha
        dex
        jsr loadany
        jsr byptr
        pla
        ldy #0
        sta (p),y
        jsr incidx
        bne .bl
.bd     ldx xs
        jmp retvsi
; ls[idx] -> vs; C=1 at the end
fetchit ldx ls
        jsr loadany
        jsr idxn2
        bcs .fr
        jsr fetchel
        clc
.fr     rts

; ---- len, chr, ord ----
!zone len
; start of a one-argument opcode: X = xs = argument, A = type with the flags set
arg1    sty ys
        dex
        stx xs
        lda typ,x
        rts
op_len  jsr arg1
        jsr loadit
        jsr idxend
        lda typ,x
        cmp #TY_DICT
        bne .nd
        lsr idx+1
        ror idx
.nd     jmp retidx
op_chr  jsr arg1
        stx gcsp
        ora hi,x
        bne .val
        lda lo,x
        jsr mkchr
        jmp ret
.val    jmp valerr
; peek(start, end) -> bytearray, end is not included
op_peekr
        dex
        jsr arg1
        ora typ+1,x
        bne .bad
        sec
        lda lo+1,x
        sbc lo,x
        sta n1
        lda hi+1,x
        sbc hi,x
        sta n1+1
        bcc .val
        lda #TY_BARR
        sta b1
        inx                     ; start is a number, so the collection does not touch it
        jsr newseq
        stx vs
        lda lo-1,x              ; not ldp: the address may be in the zero page
        sta p
        lda hi-1,x
        sta p+1
        lda #RAMIO
        sta $01
        jsr cpbytes
        lda #NORM
        sta $01
        jmp retvs
op_ord  jsr arg1
        cmp #TY_STR
        bne .bad
        jsr loadany
        ldx n2
        dex
        txa
        ora n2+1
        bne .bad
        tay
        lda (a1),y
        sta idx
        sty idx+1
        jmp retidx
.bad    jmp typeerr

; ---- capturing printed output into a string (at the start of free memory) ----
!zone capture
capbegin
        lda #0
        sta .t
.try    jsr wspace
        bcc .no
        cmp #RESERVE+3
        bcs .ok
.no     ldy .t
        inc .t
        jsr gcmore
        bcc .try
        jmp memerr
.ok     lda wlo
        clc
        adc #RESERVE
        sta capb
        sta capp+1
        lda #2                  ; room for the length
        sta capp
        lda #$80
        sta capt
        rts
.t      !byte 0
capb    !byte 0
capredo !byte 0                 ; <>0: str() may start over after a collection
; captured text -> slot xs
capend  lda #0
        sta capt
        sta capredo
        tay
        sta g1
        lda capb
        sta g1+1
        sec                     ; g3 = length and characters, length = g3 - 2
        lda capp+1
        sbc capb
        sta g3+1
        lda capp
        sta g3
        sbc #2
        sta (g1),y
        iny
        lda g3+1
        sbc #0
        sta (g1),y
        jsr commit
        ldx xs
        jmp setstr
; cout is redirected here when capt <> 0. Preserves A, X, Y
capput  sty .y+1
        pha
        ldy #0
        sta (capp),y
        inc capp
        bne .p
        inc capp+1
        lda capp+1
        cmp whi
        bcs .full
.p
.y      ldy #0
        pla
        rts
.full   ldy capredo
        beq .mem
        ldx vmsp
        txs
        lda #0
        sta capt
        dey                     ; collection first, then the other means
        jsr gcmore
        bcs .mem
        lda #2
        sta capredo
        bne .redo
.mem    jmp memerr

op_str  jsr arg1
        cmp #TY_STR
        beq .s
        inx
        stx gcsp
        stx ptop
        inc capredo
.redo   jsr capbegin
        ldy xs
        jsr printval
        jsr capend
.s      jmp ret

op_input                        ; the operand is the number of arguments 0-1
        +fetch
        sty ys
        tay
        beq .noarg
        dex
        stx xs
        dey
        bne .args
        inx
        stx gcsp
        stx ptop
        ldy xs
        jsr printval
        jmp .rd
.args   jmp argerr
.noarg  stx xs
        stx gcsp
.rd     jsr capbegin
!if TEST { jsr testin }
.i      jsr linein
        cmp #13
        beq .e
        jsr capput
        jmp .i
.e
!if TEST { jsr testinoff }
        lda #0
        sta capt
        jsr newline
        jsr capend
        jmp ret

; string in slot X -> FAC
!zone str2fac
str2fac jsr loadany
        lda n2+1
        bne .bad
        ldy n2
        beq .bad
        cpy #40
        bcs .bad
        lda #0
        sta $0100,y
.c      dey
        lda (a1),y
        cmp #$41                ; of the letters only e
        bcc .ok
        cmp #$45
        bne .bad
.ok     sta $0100,y
        cpy #0
        bne .c
        jsr fin
        bne .bad
        rts
.bad    jmp valerr
op_float
        jsr arg1
        cmp #TY_STR
        beq .str
        txa
        tay
        ldx #0
        stx $70
        jsr ldnum
        jmp storeflt
.str    jsr str2fac
        jmp storeflt

; ---- comparisons ----
; stack slots X and X+1: A = $ff/0/1. Integers fast.
!zone cmpval
cmpval  lda typ,x
        +isint .slow
        lda typ+1,x
        +isint .slow
        lda lo,x
        cmp lo+1,x
        bne .d
        lda hi,x
        cmp hi+1,x
        bne .d
        lda typ,x
        cmp typ+1,x
        bne .d
        lda #0
        rts
.d      lda lo,x
        cmp lo+1,x
        lda hi,x
        sbc hi+1,x
        lda typ,x
        sbc typ+1,x
        bmi .lt
        bpl .gt
ltgt    bcc .lt                 ; C=0: $ff, C=1: 1
.gt     lda #1
        rts
.lt     lda #$ff
        rts
.slow   lda xs                  ; fcmp uses these
        pha
        lda ys
        pha
        jsr fcmp
        tay
        pla
        sta ys
        pla
        sta xs
        tya
        rts

; strings X, X+1 -> A = $ff/0/1; preserves X
!zone strcmp
strcmp  inx
        jsr ldt2
        dex
        jsr ldp
        ldy #0                  ; .tie = result if the shorter one ends first
        sty .tie
        lda (p),y
        cmp (t2),y
        iny
        lda (p),y
        sbc (t2),y
        bcs .ge
        dec .tie
        lda (p),y
        sta t1
        dey
        lda (p),y
        sta t0
        bcc .go
.ge     lda (t2),y
        sta t1
        eor (p),y
        sta .tie
        dey
        lda (t2),y
        sta t0
        eor (p),y
        ora .tie
        beq .go
        lda #1
        sta .tie
.go     clc
        lda p
        adc #2
        sta p
        bcc .g1
        inc p+1
        clc
.g1     lda t2
        adc #2
        sta t2
        bcc .l
        inc t3
.l      lda t1
        bne .f
        cpy t0
        beq .end
.f      lda (p),y
        cmp (t2),y
        bne .d
        iny
        bne .l
        inc p+1
        inc t3
        dec t1
        jmp .l
.d      jmp ltgt
.end    lda .tie
        rts
.tie    !byte 0

; equality X, X+1: Z=1 if equal. Preserves X and Y.
!zone eqval
eqval   lda typ,x
        cmp typ+1,x
        bne .num
        lda lo,x
        cmp lo+1,x
        bne .diff
        lda hi,x
        cmp hi+1,x
        beq .r                  ; same value or object
.diff   lda typ,x
        beq .r1
        cmp #$ff
        beq .r1
        cmp #TY_STR
        beq .str
        cmp #TY_LIST
        bcc .num
        cmp #TY_TUPLE+1
        bcc .seq
        cmp #TY_DICT
        beq .seq
.r1     lda #1
.r      rts
.num    lda xs
        pha
        lda ys
        pha
        sty ys
        jsr eqslow
        php
        pla
        sta t0
        pla
        sta ys
        pla
        sta xs
        lda t0
        and #2
        eor #2
        rts
.str    tya
        pha
        jsr strcmp
        sta t0
        pla
        tay
        lda t0
        rts
.seq    tya                     ; one element at a time into slots X+2, X+3
        pha
        cpx #240
        bcs .deep
        inx
        jsr loadseq
        jsr n2n1
        dex
        jsr loadseq
        lda n2
        cmp n1
        bne .ne
        lda n2+1
        cmp n1+1
        bne .ne
        jsr idxzero
.sl     jsr loadseq
        lda idx
        cmp n2
        bne .m
        lda idx+1
        cmp n2+1
        beq .same
.m      jsr elx2
        jsr loadseq
        jsr elx2
        lda idx
        pha
        lda idx+1
        pha
        jsr eqval
        php
        pla
        sta t0
        pla
        sta idx+1
        pla
        sta idx
        dex
        dex
        lda t0
        and #2
        beq .ne
        jsr incidx
        bne .sl
.same   pla
        tay
        lda #0
        rts
.ne     pla
        tay
        lda #1
        rts
.deep   jmp recerr

; find value vs in sequence ls: C=1 found, idx = position. Uses two slots from gcsp up.
!zone seqfind
seqfind jsr idxzero
.l      ldx ls
        jsr loadany
        jsr idxn2
        bcs .no
        lda vs
        pha
        ldx gcsp
        stx vs
        jsr fetchel
        pla
        sta vs
        tay
        ldx gcsp
        jsr cpyx1
        lda idx
        pha
        lda idx+1
        pha
        jsr eqval
        php
        pla
        sta t0
        pla
        sta idx+1
        pla
        sta idx
        lda t0
        and #2
        bne .yes
        inc idx
        bne .l
        inc idx+1
        bne .l
.yes    sec
        rts
.no     clc
        rts

; string vs in string ls starting at idx: C=1 found, idx = position. Uses n1
!zone strfind
strfind ldx vs
        jsr isstr
        bne .bad
        jsr loadany
        lda n2+1                ; the string searched for has at most 255 characters
        bne .val
        lda n2
        sta t0
        lda a1
        sta a2
        lda a1+1
        sta a2+1
        ldx ls
        jsr loadany
        sec
        lda n2                  ; last possible starting position
        sbc t0
        sta n1
        lda n2+1
        sbc #0
        sta n1+1
        bcc .no
.l      lda n1
        cmp idx
        lda n1+1
        sbc idx+1
        bcc .no
        jsr byptr
        ldy #0
.c      cpy t0
        beq .yes
        lda (p),y
        cmp (a2),y
        bne .n
        iny
        bne .c
.n      inc idx
        bne .l
        inc idx+1
        bne .l
.no     clc
        rts
.yes    sec
        rts
.val    jmp valerr
.bad    jmp typeerr

op_in   sty ys                  ; value, sequence -> bool
        stx gcsp
        dex
        stx ls
        dex
        stx xs
        stx vs
        jsr infind
        jmp retbool
infind  jsr idxzero
        jsr lsdict
        bne .nd
        jmp dictfind
.nd
        cmp #TY_STR
        bne .sf
        jmp strfind
.sf
        jmp seqfind

; ================= methods: operands number, argument count =================
!zone op_meth
op_meth +fetch
        sta t2
        +fetch
        sta b2
        sty ys
        stx gcsp
        txa
        clc
        sbc b2                  ; xs = object, arguments xs+1...
        sta xs
        sta ls
        tax
        stx vs
        inc vs
        ldy t2
        lda b2
        cmp methmin,y
        bcc .args
        cmp methmax,y
        beq .n
        bcs .args
.n      lda typ,x               ; does this type have the method?
        sec
        sbc #TY_STR
        cmp #5
        bcs .bad
        tax
        lda .tmask,x
        and methmask,y
        beq .bad
.go     lda methhi,y
        pha
        lda methlo,y
        pha
        rts
.args   jmp argerr
.bad    jmp typeerr
; string, list, tuple, bytearray, dictionary
.tmask  !byte 2, 1, 8, 0, 4
methmask !byte 1, 5, 1, 1, 11, 1, 1, 2, 2, 2, 2, 2, 4, 4, 4, 4
methlo  !byte <(m_append-1), <(m_pop-1), <(m_insert-1), <(m_remove-1), <(m_index-1), <(m_sort-1), <(m_reverse-1)
        !byte <(m_find-1), <(m_split-1), <(m_join-1), <(m_upper-1), <(m_lower-1), <(m_keys-1), <(m_values-1), <(m_items-1), <(m_get-1)
methhi  !byte >(m_append-1), >(m_pop-1), >(m_insert-1), >(m_remove-1), >(m_index-1), >(m_sort-1), >(m_reverse-1)
        !byte >(m_find-1), >(m_split-1), >(m_join-1), >(m_upper-1), >(m_lower-1), >(m_keys-1), >(m_values-1), >(m_items-1), >(m_get-1)
methmin !byte 1, 0, 2, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 1
methmax !byte 1, 1, 2, 1, 1, 0, 0, 1, 1, 1, 0, 0, 0, 0, 0, 2

m_append
        jsr append
        jmp retnone

m_index jsr infind
        bcc .noval
        jmp retidx
.noval  jmp valerr
m_remove
        jsr seqfind
        bcc .noval
        jsr loadsls
        jsr delidx
        jmp retnone
m_pop   jsr lsdict
        bne .list
        jmp d_pop
.list
        jsr loadseq
        lda n2
        ora n2+1
        beq .empty
        lda b2
        bne .at
        lda #$ff                ; default: the last one
        sta typ+1,x
        sta lo+1,x
        sta hi+1,x
.at     jsr getidx
        jsr elptr
        inx
        jsr getel
        jsr delidx
        jmp retvs
.empty  lda #E_INDEX
        jmp error
; delete element idx from list ls (a1, n2 loaded)
delidx  jsr elptr
        lda p
        sta g2
        clc
        adc #3
        sta g1
        lda p+1
        sta g2+1
        adc #0
        sta g1+1
        clc                     ; to be moved: 3 * (n2 - idx - 1)
        jsr restx3
        jsr movup
        lda n2
        bne .d
        dec n2+1
.d      dec n2
        jmp setlen
n1x3    lda n1+1
        sta g3+1
        lda n1
        asl
        rol g3+1
        clc
        adc n1
        sta g3
        lda g3+1
        adc n1+1
        sta g3+1
        rts

m_insert
        ldx xs                  ; append to the end, move the others
        inx
        inx
        stx vs
        jsr append
        jsr loadsls
        lda n2                  ; the index is clamped to the old length
        sec
        sbc #1
        sta n2
        bcs .i1
        dec n2+1
.i1     jsr clamp
        jsr elptr
        lda p
        sta g1
        clc
        adc #3
        sta g2
        lda p+1
        sta g1+1
        adc #0
        sta g2+1
        sec
        jsr restx3
        jsr movdn
        ldx vs
        jsr putel
        jmp retnone

m_reverse
        jsr loadsls
        jsr idxzero
.rl     lda n2                  ; n2 = other end + 1
        bne .r1
        dec n2+1
        bmi .rend
.r1     dec n2
        jsr idxn2
        bcs .rend
        jsr elptr
        ldx vs
        jsr getel
        lda p
        pha
        lda p+1
        pha
        jsr .swap
        jsr elptr
        inx
        jsr getel
        dex
        jsr putel
        pla
        sta p+1
        pla
        sta p
        inx
        jsr putel
        jsr .swap
        jsr incidx
        bne .rl
.rend   jmp retnone
.swap   lda idx
        ldy n2
        sta n2
        sty idx
        lda idx+1
        ldy n2+1
        sta n2+1
        sty idx+1
        rts

; Shell sort; g1 = gap, g2 = i, g3 = j (no memory allocation during it)
!zone sort
m_sort  ldx ls
        jsr loadseq
        lda n2+1
        sta g1+1
        lda n2
        sta g1
.gap    lsr g1+1
        ror g1
        lda g1
        ora g1+1
        beq .end
        lda g1
        sta g2
        lda g1+1
        sta g2+1
.i      lda g2
        cmp n2
        lda g2+1
        sbc n2+1
        bcs .gap
        lda g2
        sta g3
        sta idx
        lda g2+1
        sta g3+1
        sta idx+1
        jsr elptr
        ldx xs                  ; value to be sorted into slot xs+2
        inx
        inx
        jsr getel
.j      sec                     ; idx = j - gap
        lda g3
        sbc g1
        sta idx
        lda g3+1
        sbc g1+1
        sta idx+1
        bcc .put
        jsr elptr
        ldx xs
        inx
        jsr getel
        jsr cmpval
        cmp #1
        bne .put
        lda idx
        pha
        lda idx+1
        pha
        jsr .atj
        ldx xs
        inx
        jsr putel
        pla
        sta g3+1
        pla
        sta g3
        jmp .j
.put    jsr .atj
        ldx xs
        inx
        inx
        jsr putel
        inc g2
        bne .i
        inc g2+1
        jmp .i
.end    jmp retnone
.atj    lda g3
        sta idx
        lda g3+1
        sta idx+1
        jmp elptr

; ================= printing containers =================
; sequence in stack slot Y; free slots from ptop up
!zone printseq
printseq
        tsx
        cpx #$30
        bcc .far
        ldx ptop
        cpx #245
        bcc .ok
.far    jmp .deep
.ok
        tya
        pha
        lda typ,y
        pha
        ldx #'['
        cmp #TY_TUPLE
        bne .o
        ldx #'('
.o      txa
        jsr cout
        jsr idxzero
.l      tsx                     ; on the stack: type, slot
        lda $0102,x
        sta ls
        tax
        jsr loadit
        lda idx
        cmp n2
        bne .m
        lda idx+1
        cmp n2+1
        beq .end
.m      lda idx
        ora idx+1
        beq .f
        lda idx                 ; in a dictionary : after the key without a space, the screen is narrow
        lsr
        bcc .comma
        jsr lsdict
        bne .comma
        lda #':'
        bne .sep
.comma  lda #','
        jsr cout
        lda #$20
.sep    jsr cout
.f      lda idx
        pha
        lda idx+1
        pha
        ldx ptop
        stx vs
        jsr fetchel             ; does not allocate memory
        ldy ptop
        inc ptop
        jsr printrepr
        dec ptop
        pla
        sta idx+1
        pla
        sta idx
        jsr incidx
        bne .l
.end    pla
        cmp #TY_TUPLE
        bne .b
        lda idx                 ; (1,)
        cmp #1
        bne .t
        lda idx+1
        bne .t
        lda #','
        jsr cout
.t      lda #')'
        bne .c
.b      cmp #TY_DICT
        bne .b1
        lda idx                 ; empty dictionary [:]
        ora idx+1
        bne .b1
        lda #':'
        jsr cout
.b1     lda #']'
.c      jsr cout
        pla
        tay
        rts
.deep   jmp recerr
; like printval, but a string in quotes
printrepr
        lda typ,y
        cmp #TY_STR
        bne .v
        lda #$27
        jsr cout
        jsr printval
        lda #$27
        jmp cout
.v      jmp printval
printstr
        tya
        tax
        jsr ldp
        ldy #0
        lda (p),y
        sta .n
        iny
        lda (p),y
        sta .n+1
        iny
.s      lda .n
        bne .a
        lda .n+1
        beq .r
        dec .n+1
.a      dec .n
        lda (p),y
        jsr cout
        iny
        bne .s
        inc p+1
        bne .s
.r      rts
.n      !word 0

;---- shared helper routines ----
incidx  inc idx                 ; Z=0
        bne .ir
        inc idx+1
.ir     rts
idxzero lda #0
        sta idx
        sta idx+1
        rts
idxend  lda n2
        sta idx
        lda n2+1
        sta idx+1
        rts
; idx = negative index X+1 + length; C=0: before the start
idxneg  clc
        lda lo+1,x
        adc n2
        sta idx
        lda hi+1,x
        adc n2+1
        sta idx+1
        rts
loadn1  jsr loadany
n2n1    lda n2
        sta n1
        lda n2+1
        sta n1+1
        rts
; n1 += n2
addn2   lda n1
        clc
        adc n2
        sta n1
        lda n1+1
        adc n2+1
        sta n1+1
        rts
; g3 = 3 * (n2 - idx), C = 0: 3 * (n2 - idx - 1)
restx3  lda n2
        sbc idx
        sta n1
        lda n2+1
        sbc idx+1
        sta n1+1
        jmp n1x3
; for a following newseq: empty list
emptyl  lda #0
        sta n1
        sta n1+1
        lda #TY_LIST
        sta b1
        rts
; stack slot Y -> X and Y -> X+1
cpyx1   inx
        jsr cpyx
        dex
        rts
cpyx    lda typ,y
        sta typ,x
        lda lo,y
        sta lo,x
        lda hi,y
        sta hi,x
        rts
; element idx -> X+2, X grows by one
elx2    jsr elptr
        inx
        inx
        jsr getel
        dex
        rts
negt    sec
        lda #0
        sbc t0
        sta t0
        lda #0
        sbc t1
        sta t1
        rts
; p = pointer in stack slot X
ldp     lda lo,x
        sta p
        lda hi,x
        sta p+1
        beq .imm
        rts
.imm    tya                     ; one-character string: object into a fixed place (X mod 4)
        pha
        txa
        and #3
        asl
        asl
        tay
        lda lo,x
        sta chrs+2,y
        tya                     ; C=0
        adc #<chrs
        sta p
        lda #>chrs
        adc #0
        sta p+1
        pla
        tay
        rts
chrs    !byte 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0
chrk    !byte 1, 0, 0
; same into t2
ldt2    jsr ldp
        lda p
        sta t2
        lda p+1
        sta t3
        rts
