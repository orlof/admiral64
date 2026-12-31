; Reading and compiling blocks, running program text, and keeping track of code objects.
;
; The source is read one block (a statement or a def) at a time. A compiled block is an object of its own on the heap:
; distance of the line table (2, 0 = no table), first line of the block (2), bytecode, line table.
; Functions and constants point inside the code object; they are preceded by the distance from the start of the object
; with bit 15 set, from which garbage collection finds the owner.
;
; Bottom of the stack: 0 = prompt code, 1 = value of the latest error (errinfo), 2 = pending line, 3 = compiled nameless defs.
; Running a text (see src/mc.asm) reserves from the stack, base exb: +0 text, +1 position, +2 line, +3 (flags, previous exb,
; frame number), +4 code. Flags: $01 = the text is temporary. The code is at global level (fp = 0).

STACKBOT = 4
CACHE    = 3             ; compiled nameless defs, see src/mc.asm

; ================= running program text =================
!zone exec
setnone lda #TY_NONE            ; None to slot X; comparison looks at the value bytes too
        sta typ,x
        lda #0
        sta lo,x
        sta hi,x
        rts
op_res  sty ys                  ; value of the expression as the value of the program
        dex
        txa
        tay
        ldx exb
        dex
        jsr cpyx
        tya
        tax
        ldy ys
        jmp next
op_xend                         ; the block has been run: next one
        jsr exread
        bcs .done
        jsr compblk
exrun   ldx exb                 ; run block p
        dex                     ; value of the program: the expression of the last block
        jsr setnone
        inx
        lda #TY_CODE
        sta typ+4,x
        lda p
        sta lo+4,x
        clc
        adc #4
        tay
        lda p+1
        sta hi+4,x
        adc #0
        sta ip+1
        txa
        clc
        adc #5
        tax
        jmp next
.deep   jmp recerr
.done
exdone  jsr expop               ; the value None is already on the stack
        ldy ys
        jmp next
; frame of a text: text in slot X, t2 = flags
expush  cpx #STACKMAX-8
        bcs .deep
        ldy csp
        cpy #NFRAMES-1
        bcs .deep
        lda ys
        sta fr_y,y
        lda ip+1
        sta fr_h,y
        lda fp
        sta fr_fp,y
        lda #0
        sta typ+1,x
        sta lo+1,x
        sta hi+1,x
        sta typ+2,x
        sta lo+2,x
        sta hi+2,x
        lda t2
        sta typ+3,x
        lda exb
        sta lo+3,x
        tya
        sta hi+3,x
        stx exb
        inc csp
        rts
; remove the topmost text frame: X = top of the stack, ys and ip+1 = return address
expop   ldx exb
        dec csp
        lda lo+3,x
        sta exb
        jsr dropblk
        ldy csp
        lda fr_fp,y
        sta fp
        lda fr_h,y
        sta ip+1
        lda fr_y,y
        sta ys
        rts
; function to the stack and jump over the body
op_mkfun
        sty ys
        clc
        tya
        adc #4
        sta lo,x
        lda ip+1
        adc #0
        sta hi,x
        lda #TY_FUN
        sta typ,x
        inx
        ldy ys
        jmp dojump

; ================= frames =================
; X = stack slot whose code (csp, fp, exb) is running
!zone frames
owner   ldx exb
        cpx #$ff
        beq .n
        lda hi+3,x
        clc
        adc #1
        cmp csp
        bne .n
        txa
        clc
        adc #4
        tax
        rts
.n      ldx csp
        beq .r
        ldx fp
        dex
.r      rts
; state of the caller; the return address is in fr_y/fr_h,csp
popstate
        dec csp
        ldy csp
        lda fr_fp,y
        sta fp
; make exb match csp
fixexb  ldy exb
        cpy #$ff
        beq .f
        lda hi+3,y
        cmp csp
        bcc .f
        lda lo+3,y
        sta exb
        bcs fixexb
.f      rts

; Garbage collection moves code: corrects ip, return addresses and handlers.
; Called when the new addresses have been computed but nothing has been moved.
!zone codefix                   ; again = running frame, g2 = old location, g3 = offset
codefix lda csp
        pha
        lda fp
        pha
        lda exb
        pha
        lda #1
        sta again
.l      jsr owner
        lda lo,x
        sta g1
        sta g2
        lda hi,x
        sta g1+1
        sta g2+1
        lda typ,x
        jsr fwd
        bcc .nodj
        sec
        lda g1
        sbc g2
        sta g3
        lda g1+1
        sbc g2+1
        sta g3+1
        ldx csp
        lda again
        beq .fr
        ldx ip+1                ; start of the current opcode for error lines
        lda ipy
        cmp crossed
        bne .c
        dex
.c      clc
        adc g3
        sta ipy
        txa
        adc g3+1
        sta g2
        clc
        lda ys
        adc g3
        sta ys
        lda ip+1
        adc g3+1
        sta ip+1
        eor g2                ; same page?
        beq .same
        lda #$ff
.same   eor #$ff
        eor ipy
        sta crossed
        jmp .h
.nodj   jmp .nod
.fr     clc
        lda fr_y,x
        adc g3
        sta fr_y,x
        lda fr_h,x
        adc g3+1
        sta fr_h,x
.h      ldx hsp
.hl     dex
        bmi .nod
        lda h_csp,x
        cmp csp
        bne .hl
        clc
        lda h_y,x
        adc g3
        sta h_y,x
        lda h_hi,x
        adc g3+1
        sta h_hi,x
        jmp .hl
.nod    lda #0
        sta again
        lda csp
        beq .end
        jsr popstate
        jmp .l
.end    pla
        sta exb
        pla
        sta fp
        pla
        sta csp
        rts

; Line of the error -> errno (0 = not known). Unwinds frames, so the run cannot continue.
!zone findline
findline
        lda #0
        sta errno
        sta errno+1
        lda phase
        beq .run
        lda lineno
        sta t2
        lda blkline
        sta t0
        lda blkline+1
        sta t1
        jmp .set
.run    lda ip+1                ; address of the opcode; corrected for an opcode that crossed a page boundary
        sta t1
        lda ipy
        sta t0
        cmp crossed
        bne .s
        dec t1
.s      jsr owner
        lda typ,x
        cmp #TY_CODE
        beq .code
        cmp #TY_FUN
        bne .up
.code   sta t2
        jsr ldp
        cmp #$d0                ; built-in function: line of the caller
        bcs .up
        lda t2
        cmp #TY_CODE
        beq .u
        sec                     ; from the function to the start of the code object
        lda p
        sbc #2
        sta p
        bcs .f1
        dec p+1
.f1     ldy #0
        lda (p),y
        sta t2
        iny
        lda (p),y
        and #$7f
        sta t3
        clc
        lda p
        adc #2
        sta p
        bcc .f2
        inc p+1
.f2     sec
        lda p
        sbc t2
        sta p
        lda p+1
        sbc t3
        sta p+1
.u      ldy #0
        lda (p),y
        sta t2
        iny
        lda (p),y
        sta t3
        ora t2
        bne .hit
.up     lda csp
        beq .rr
        jsr popstate            ; the opcode before the return address
        ldx csp
        lda fr_h,x
        sta t1
        lda fr_y,x
        bne .u1
        dec t1
.u1     sec
        sbc #1
        sta t0
        jmp .s
.rr     rts
.hit    sec                     ; distance from the start of the code object
        lda t0
        sbc p
        sta t0
        lda t1
        sbc p+1
        sta t1
        iny
        lda (p),y
        pha
        iny
        lda (p),y
        pha
        clc
        lda p
        adc t2
        sta p
        lda p+1
        adc t3
        sta p+1
        lda #1
        sta t2
.w      ldy #1
        lda (p),y
        beq .f
        tax
        dey
        lda t0
        sec
        sbc (p),y
        sta t0
        bcs .c
        lda t1
        beq .f
        dec t1
.c      stx t2
        lda p
        clc
        adc #2
        sta p
        bcc .w
        inc p+1
        bne .w
.f      pla
        sta t1
        pla
        sta t0
.set    clc                     ; first line of the block + line - 1
        lda t0
        adc t2
        sta errno
        lda t1
        adc #0
        sta errno+1
        lda errno
        bne .d
        dec errno+1
.d      dec errno
.r      rts


