; Editor: edit = load("edit"), then f = edit(f). edit(text="") -> edited text (F1); F2 and RUN/STOP return the original.
; export = l_edit
; Gap buffer in free memory below the heap: text before the cursor edlo..egs, after it ege..edhi. The clipboard is below the gap
; buffer: CLIPP pages before edlo. The pointers must not be in $14-$19 (movup). The screen is drawn directly to memory when the text
; or the view changes. Otherwise only the cursor moves.
!source "lib/sys.inc"
!zone edit
egs     = $3c           ; start of the gap = cursor
ege     = $3e           ; end of the gap. Same place as perm, which is saved during editing
etop    = $42           ; start of the topmost visible line
eln     = $1a           ; start of the cursor line
erp     = $1c           ; read pointer of drawing
esp     = $1e           ; screen pointer
erow    = $20
exoff   = $21           ; horizontal scroll
ecol    = $3a
ecnt    = $3b
edhi    = $aa           ; end of the text area (page)
edlo    = $f9           ; start of the text area (page)
ROWS    = 24
CLIPP   = 4

l_edit  stx .slot
        cmp #2
        bcs .type
        jsr SYS_NONE            ; A = type
        beq .ok
        cmp #TY_STR
        beq .ok
.type   lda #E_TYPE
        jmp SYS_ERR
.ok     jsr SYS_TEXT            ; show the text screen; sprites and sounds belong to other programs
        lda .kept               ; every other time the heap has just been collected
        eor #1
        sta .kept
        beq .go
        lda htop
.top    jmp SYS_TOP             ; the call starts from the beginning
.go     sta n2                  ; A = 0
        sta n2+1
        ldx .slot
        jsr SYS_NONE
        beq .new
        jsr SYS_SEQ
.new    lda perm
        sta .perm
        lda perm+1
        sta .perm+1
        clc
        adc #1
        sta .clip+1
        sta .cend+1
        adc #CLIPP
        sta edlo
        lda hp+1
        sta edhi
        lda n2
        sta g3
        lda n2+1
        sta g3+1
        sec                     ; text to the end of the buffer
        lda #0
        sbc n2
        sta g2
        lda edhi
        sbc n2+1
        bcc .mem
        sta g2+1
        ldx #2                  ; this many pages free: the compiler's space is taken for the heap only when necessary
        ldy htop
        cpy #>HEAPTOP
        beq .last
        ldx #4
.last   stx t0
        clc
        lda edlo
        adc t0
        cmp g2+1
        bcc .fits
.mem    lda #0
        beq .top
.fits   lda g2
        sta ege
        lda g2+1
        sta ege+1
        lda a1
        sta g1
        lda a1+1
        sta g1+1
        jsr movup
        lda #0
        sta egs
        sta etop
        sta .cend
        sta .cutf
        sta exoff
        sta .chg
        lda edlo
        sta egs+1
        sta etop+1
        sta .dirty
        ldx #0                  ; colors
        lda $0286
.col    sta $d800,x
        sta $d900,x
        sta $da00,x
        sta $db00,x
        inx
        bne .col
        lda $028a
        sta .rpt
        lda #$80                ; all keys repeat
        sta $028a
        jsr setln
.el     lda errline             ; cursor to the line of the latest error
        ora errline+1
        beq .main
        lda errline
        bne .e1
        dec errline+1
.e1     dec errline
        lda errline
        ora errline+1
        beq .main
        jsr down
        jmp .el

.main   jsr eview
        lda $c6                 ; first all waiting keys
        bne .key
        jsr draw
.key    jsr getkey
        beq .key
        lsr .cutf               ; consecutive cuts accumulate: 2 -> 1 -> 0
        ldx #.nk-1
.f      cmp .keys,x
        beq .cmd
        dex
        bpl .f
        cmp #$20                ; other control characters are ignored
        bcc .key
        cmp #$80
        bcc .ins
        cmp #$a0
        bcc .key
.ins    jsr insert
        jmp .main
.cmd    jsr .call
        jmp .main
.call   txa
        asl
        tax
        lda .cmds+1,x
        pha
        lda .cmds,x
        pha
        rts
.keys   !byte $1d, $9d, $11, $91, $14, $0d, $13, $85, $89, $03, $86, $8a, $87, $8b
.nk     = *-.keys
.cmds   !word .right-1, .left-1, down-1, up-1, .del-1, .ret-1, .home-1, .quit-1, .cancel-1, .cancel-1, .cut-1, .paste-1, .pgdn-1, .pgup-1
getkey  lda #KERN
        sta $01
        jsr $ffe4
        ldx #RAMIO
        stx $01
        cmp #0
        rts

; discard the changes; if there are any, confirmation on the status line (Y)
.cancel lda .chg
        beq .drop
        ldy #39
.ask    lda .sure,y
        ora #$80
        sta $0400+40*ROWS,y
        lda $0286
        sta $d800+40*ROWS,y
        dey
        bpl .ask
        sty .dirty              ; status line back
.wait   jsr getkey
        beq .wait
        and #$7f                ; y or Y
        cmp #$59
        beq .drop
        rts
.drop   ldx .slot
        jsr SYS_NONE
        bne .orig
        lda edlo                ; edit() without text: empty string
        sta egs+1
        lda edhi
        sta ege+1
        lda #0
        sta egs
        sta ege
        beq .quit
.orig   pla                     ; drop the return to .cmd from the stack
        pla
        jsr .leave
        ldx .slot
        lda lo,x
        sta p
        lda hi,x
        sta p+1
        lda #TY_STR
        jmp SYS_VAL

.quit   pla
        pla
        lda egs                 ; close the gap
        sta g2
        lda egs+1
        sta g2+1
        lda ege
        sta g1
        lda ege+1
        sta g1+1
        sec
        lda #0
        sbc g1
        sta g3
        lda edhi
        sbc g1+1
        sta g3+1
        clc                     ; length = egs - edlo + g3
        lda egs
        adc g3
        sta .len
        lda egs+1
        adc g3+1
        sec
        sbc edlo
        sta .len+1
        jsr movup
        jsr .leave
        lda #$fe                ; length before the text
        sta g1
        ldx edlo
        dex
        stx g1+1
        lda .len+1
        ldy #1
        sta (g1),y
        sta g3+1
        lda .len
        dey
        sta (g1),y
        clc
        adc #2
        sta g3
        bcc .cl
        inc g3+1
.cl     jmp SYS_STR
.leave  lda .rpt
        sta $028a
        lda .perm
        sta perm
        lda .perm+1
        sta perm+1
        lda #147
        jmp SYS_OUT

; cursor by one character; C=1 if at the edge, otherwise A = character passed
.right  jsr right
        jmp setln
.left   jsr left
        jmp setln
left    lda egs
        cmp #0
        bne .l1
        lda egs+1
        cmp edlo
        beq .stop
.l1     lda egs
        bne .l2
        dec egs+1
.l2     dec egs
        lda ege
        bne .l3
        dec ege+1
.l3     dec ege
        ldy #0
        lda (egs),y
        sta (ege),y
        clc
        rts
.stop   sec
        rts
right   lda ege+1
        cmp edhi
        beq .stop
        ldy #0
        lda (ege),y
        sta (egs),y
        inc egs
        bne .r1
        inc egs+1
.r1     inc ege
        bne .r2
        inc ege+1
.r2     cmp #13
        clc
        bne .r3
        pha
        jsr setln
        pla
        clc
.r3     rts
; eln = start of the cursor line, ecol = column
setln   lda egs
        sta eln
        lda egs+1
        sta eln+1
        lda #0
        sta ecol
.s1     lda eln
        cmp #0
        bne .s2
        lda eln+1
        cmp edlo
        beq .s4
.s2     lda eln
        bne .s3
        dec eln+1
.s3     dec eln
        ldy #0
        lda (eln),y
        cmp #13
        beq .s5
        inc ecol
        bne .s1
        lda #255                ; overlong line: the column stays at 255
        sta ecol
        bne .s1
.s5     inc eln
        bne .s4
        inc eln+1
.s4     rts
.home   lda egs
        cmp eln
        bne .h1
        lda egs+1
        cmp eln+1
        bne .h1
        lda #0
        sta ecol
        rts
.h1     jsr left
        jmp .home
; to column ecnt or to the end of the line
tocol   lda ecnt
        beq .tc
        lda ege+1
        cmp edhi
        beq .tc
        ldy #0
        lda (ege),y
        cmp #13
        beq .tc
        jsr right
        dec ecnt
        jmp tocol
.tc     jmp setln
up      jsr setln
        lda ecol
        sta ecnt
        jsr .home
        jsr left
        bcs .tc
        jsr setln
        jsr .home
        jmp tocol
down    jsr setln
        lda ecol
        sta ecnt
.d1     jsr right
        bcs .tc
        cmp #13
        bne .d1
        beq tocol
.pgup   lda #ROWS-2
        sta .n
.pu     jsr up
        dec .n
        bne .pu
        rts
.pgdn   lda #ROWS-2
        sta .n
.pd     jsr down
        dec .n
        bne .pd
        rts
.n      !byte 0

insert  jsr .put
        jmp setln
.put    sta .dirty              ; insert A (<>0); ignored when memory is full
        sta .chg
        tax
        sec
        lda ege+1
        sbc egs+1
        cmp #4
        bcc .ir
        txa
        ldy #0
        sta (egs),y
        inc egs
        bne .ir
        inc egs+1
.ir     rts
.del    lda egs
        cmp #0
        bne .x1
        lda egs+1
        cmp edlo
        beq .xr
.x1     lda egs
        bne .x2
        dec egs+1
.x2     dec egs
        lda #1
        sta .chg
        sta .dirty
        jmp setln
.xr     rts
; cut to the end of the line; at the end of the line the line break, so F3 F3 cuts a whole line. Consecutive cuts accumulate.
.cut    ldx #0                  ; X = something cut by this keypress
        lda .cend
        sta g1
        lda .cend+1
        sta g1+1
.k1     lda ege+1
        cmp edhi
        beq .kr                 ; end of the text
        ldy #0
        lda (ege),y
        cmp #13
        bne .kt
        txa
        bne .kr                 ; end of the line
.kt     txa
        ora .cutf
        bne .ka
        sta g1                  ; new cut: drop the old one
        lda .clip+1
        sta g1+1
.ka     ldx g1+1                ; the last 2 bytes are for the length of the text
        inx
        cpx edlo
        bne .kc
        ldx g1
        cpx #$fe
        bcs .kr                 ; clipboard full
.kc     lda (ege),y
        sta (g1),y
        sta .dirty
        sta .chg
        inc ege
        bne .k2
        inc ege+1
.k2     inc g1
        bne .k3
        inc g1+1
.k3     tax
        cmp #13
        bne .k1
.kr     lda g1
        sta .cend
        lda g1+1
        sta .cend+1
        lda #2
        sta .cutf
        rts
.paste  lda .clip
        sta g1
        lda .clip+1
        sta g1+1
.p1     lda g1
        cmp .cend
        bne .p2
        lda g1+1
        cmp .cend+1
        beq .p3
.p2     ldy #0
        lda (g1),y
        jsr .put
        inc g1
        bne .p1
        inc g1+1
        bne .p1
.p3     jmp setln
.p4     rts
.clip   !word 0                 ; start and end of the clipboard
.cend   !word 0
.cutf   !byte 0                 ; 1 = the previous key cut
.ret    jsr setln               ; new line, same indentation (+2 after a colon)
        ldy #0
        ldx #0
.i1     cpy ecol
        beq .i2
        lda (eln),y
        cmp #$20
        bne .i2
        iny
        inx
        bne .i1
.i2     ldy ecol
.i3     dey
        cpy #$ff
        beq .i4
        lda (eln),y
        cmp #$20
        beq .i3
        cmp #':'
        bne .i4
        inx
        inx
.i4     stx ecnt
        lda #13
        jsr insert
.i5     lda ecnt
        beq .p4
        lda #$20
        jsr insert
        dec ecnt
        jmp .i5

; ---- drawing ----
eview   lda eln                 ; the view starts at the cursor line at the latest, so etop is always at the start of a line
        cmp etop
        lda eln+1
        sbc etop+1
        bcs .v1
        lda eln
        sta etop
        lda eln+1
        sta etop+1
.v1     rts
draw    lda etop                ; erow = lines between etop and eln
        sta erp
        lda etop+1
        sta erp+1
        lda #0
        sta erow
.v2     lda erp
        cmp eln
        bne .v3
        lda erp+1
        cmp eln+1
        beq .v5
.v3     ldy #0
        lda (erp),y
        inc erp
        bne .v4
        inc erp+1
.v4     cmp #13
        bne .v2
        inc erow
        lda erow
        cmp #ROWS
        bcc .v2
        dec erow
.v6     ldy #0                  ; scroll one line
        lda (etop),y
        inc etop
        bne .v7
        inc etop+1
.v7     cmp #13
        bne .v6
        beq .v2
.v5     lda ecol                ; horizontal scroll in steps of 20 characters
        ldx #0
.h2     cmp #39
        bcc .h3
        sbc #20
        pha
        txa
        clc
        adc #20
        tax
        pla
        jmp .h2
.h3     sta .cx
        lda .dirty
        bne .full
        cpx exoff
        bne .full
        lda etop
        cmp .otop
        bne .full
        lda etop+1
        cmp .otop+1
        bne .full
        lda .ocu                ; only the cursor moved: remove the old one
        sta esp
        lda .ocu+1
        sta esp+1
        ldy .ocx
        lda (esp),y
        eor #$80
        sta (esp),y
        jmp .curs
.full   stx exoff
        lda etop
        sta erp
        sta .otop
        lda etop+1
        sta erp+1
        sta .otop+1
        lda #0
        sta .dirty
        sta esp
        lda #4
        sta esp+1
        lda #ROWS
        sta .rows
        lda #0
        sta .end
.row    ldx #0                  ; X = column of the text
        ldy #0                  ; Y = column of the screen
        lda .end
        bne .fill
.c      lda erp
        cmp egs
        bne .c1
        lda erp+1
        cmp egs+1
        bne .c1
        lda ege
        sta erp
        lda ege+1
        sta erp+1
.c1     lda erp+1
        cmp edhi
        bne .c2
        sta .end
        beq .fill
.c2     sty .y
        ldy #0
        lda (erp),y
        ldy .y
        inc erp
        bne .c3
        inc erp+1
.c3     cmp #13
        beq .fill
        cpx exoff
        inx
        bcc .c
        cpy #40
        bcs .c
        jsr scode
        sta (esp),y
        iny
        bne .c
.fill   lda #$20
.fl     cpy #40
        bcs .nr
        sta (esp),y
        iny
        bne .fl
.nr     lda esp
        clc
        adc #40
        sta esp
        bcc .nr1
        inc esp+1
.nr1    dec .rows
        bne .row
        ldy #39                 ; status line: labels in reverse
.st     lda .bar,y
        sta $0400+40*ROWS,y
        lda $0286
        sta $d800+40*ROWS,y
        dey
        bpl .st
.curs   lda #0                  ; cursor
        sta esp
        lda #4
        sta esp+1
        ldx erow
        beq .cu
.cr     lda esp
        clc
        adc #40
        sta esp
        bcc .cr1
        inc esp+1
.cr1    dex
        bne .cr
.cu     ldy .cx
        sty .ocx
        lda (esp),y
        eor #$80
        sta (esp),y
        lda esp
        sta .ocu
        lda esp+1
        sta .ocu+1
        rts
.dirty  !byte 0                 ; <>0: the text or the status line changed
.otop   !word 0                 ; start of the drawn view
.ocu    !word 0                 ; row and column of the drawn cursor
.ocx    !byte 0
.cx     !byte 0
.rows   !byte 0
.end    !byte 0
.y      !byte 0
!convtab scr
.bar    !text "f1"
        !scrxor $80, "exit "
        !text "f2"
        !scrxor $80, "cancel "
        !text "f3"
        !scrxor $80, "cut "
        !text "f4"
        !scrxor $80, "paste "
        !text "f5/f6"
        !scrxor $80, "page "
.sure   !text " discard changes? y/n                   "
!convtab raw
; PETSCII -> screen code
scode   cmp #$40
        bcc .sr
        cmp #$60
        bcc .s40
        cmp #$80
        bcc .s20
        cmp #$c0
        bcc .s40
        and #$7f
.sr     rts
.s20    sbc #$1f                ; C=0
        rts
.s40    sec
        sbc #$40
        rts

; g3 bytes g1 -> g2 downwards or to the same place, may overlap
movup   ldy #0
        ldx g3+1
        beq .rem
.mp     lda (g1),y
        sta (g2),y
        iny
        bne .mp
        inc g1+1
        inc g2+1
        dex
        bne .mp
.rem    ldx g3
        beq .mr
.mu     lda (g1),y
        sta (g2),y
        iny
        dex
        bne .mu
.mr     rts
.kept   !byte 0
.slot   !byte 0
.rpt    !byte 0
.chg    !byte 0                 ; <>0: the text changed
.perm   !word 0
.len    !word 0
libtab
