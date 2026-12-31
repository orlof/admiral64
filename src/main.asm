; Admiral: a Python-like language for the C64 - VM core and loader.
; Built with: tools/build.py
!cpu 6510

; ---- memory banks ($01) ----
NORM    = $34           ; RAM only: normal running, so code can also be at $D000
RAMIO   = $35           ; + I/O: only while touching it and for the machine code of programs
KERN    = $36           ; + Kernal
ROMS    = $37           ; + BASIC (floats)

; ---- zero page: the BASIC float routines write to addresses
; $07 $12 $22-$29 $47 $56 $5d-$72, so values that must survive them cannot be there ----
VMLOOP  = $73           ; interpreter loop (16 bytes), see next
ip      = VMLOOP+3      ; low byte is always 0, high byte = code page, Y = offset. Located in an instruction of the interpreter loop
ltp     = $02           ; start of the line table during compilation (2), see addline
ys      = $04
xs      = $05
fp      = $06           ; base of the function's locals on the stack
csp     = $10           ; frame stack pointer ($07 will not do: INT in the ROM writes to it)
p       = $08           ; general pointer (2)
hp      = $2b           ; next free heap address (2)
t0      = $2d
t1      = $2e
t2      = $2f
t3      = $30
r2      = $31
r3      = $32
sgn     = $33
kind    = $34
fvec    = $35           ; address of the ROM routine (2)
sgna    = $37
sgnb    = $38
ysf     = $39           ; ip offset during a farith call
ipy     = $11           ; low byte of the address of the current opcode (for error lines)
hlim    = $0c           ; lower limit of the heap (page)
htop    = $9e           ; upper limit of the heap (page), see src/module.asm

; ---- objects and garbage collection (shared with the compiler's variables, not at the same time) ----
g1      = $14
g2      = $16
g3      = $18
gs      = $1a
gnew    = $1c
a1      = $1e           ; elements of a sequence
a2      = $20           ; destination of a copy
gprev   = $22
goff    = $24
mstk    = $26           ; mark stack: topmost container not yet traversed + 1
gcx     = $26
asize   = $27           ; allocation size, attempt and X. Arithmetic does not allocate midway, so the ROM's locations will do
atry    = $29
ax      = $2a
n1      = $3a           ; lengths
asz     = $3c           ; size to allocate
ls      = $40           ; stack slots
vs      = $41
n2      = $42
b1      = $44
b2      = $45
idx     = $46
again   = $fb
aflag   = $fc
capp    = $fd           ; address of the captured output

; ---- interactive mode and compiler ----
mode    = $0a           ; 0 = keyboard, 1 = file
blkopen = $0b           ; multi-line block in progress
tv      = $14           ; token value (5)
lineind = $19           ; line indentation + 1, 0 = end of block
lineno  = $1a
infunc  = $1b
nloc    = $1c
lpbrk   = $1e           ; chain of break jumps (2)
lptop   = $20           ; start of the loop (2)
curind  = $33
lptype  = $34           ; 0 = no loop, 1 = while, 2 = for
tps     = $37           ; address of the current token (2)
tp      = $3a           ; next token (2)
cp      = $3c           ; bytecode write pointer (2)
perm    = $3e           ; end of the names, start of free memory (2)
cbase   = $49           ; start of the code being compiled (2)
src     = $40           ; tokenized block (2)
srcw    = $42           ; its write pointer (2)
tok     = $44
ek      = $45           ; expression state: "jump if false" opcode
lastp   = $46           ; start of the last value opcode (2), see src/peep.asm
nsym    = $48
fchain  = $fb           ; chain of false jumps (2)
tchain  = $fd           ; chain of true jumps (2)

; ---- locations of tape, RS-232 and BASIC's RND: the most referenced variables. Cleared by src/intro.asm ----
gcsp    = $8b           ; top of the stack for garbage collection
exb     = $8c           ; frame of the running text on the stack, $ff = no text (src/exec.asm)
nlen    = $8d           ; length of the file name
cexec   = $8e           ; 1 = the source is a called string
hsp     = $8f           ; number of exception handlers
errsym  = $92           ; id of the unknown name, $ff = not known
anon    = $96           ; nameless def: 1 = allowed, 2 = found
lptmp   = $9b
pend    = $9c           ; LB already holds the line of the next block
lbase   = $9f           ; names of the current function: ltab[lbase..nloc-1]
errv    = $a7           ; stack slot of the raise value, $ff = no value
trydepth= $a8
whi     = $ab           ; work space: pages wlo..whi-1
bd      = $b0           ; open brackets: the expression continues on the next line
lcnt    = $b1           ; number of arguments of the library call
gcon    = $b2           ; <>0: collection in progress. This and live are only for programs to read (lib/sys.inc)
live    = $b3           ; bottom of the heap (page) after the last collection, 0 = no collection yet
lxs     = $b4           ; and the slot of the 1st argument
capt    = $b5           ; <>0: output goes to a string
phase   = $b6           ; 1 = reading or compilation in progress
errcode = $bd           ; latest error, 0 = no error during this command
wlo     = $be
lptry   = $bf
tq      = $f7           ; <>0: multi-line string in progress
ptop    = $f8           ; free stack slot for printing
depth   = $fa

facx    = $61           ; FAC: exp, 4 mantissa bytes, sign. ARG = +8

; ---- value stack and globals: type, lo, hi in parallel ----
; offset 8 so that table-2,x does not cross a page boundary
typ     = $0808
lo      = $0908
hi      = $0a08
gt      = $0b00
gl      = $0c00
gh      = $0d00
fr_y    = $0e00
fr_h    = $0e40
fr_fp   = $0e80
ltab    = $0ec0         ; ids of the function's local names. A marker before a name gives its kind
MAXLOC  = 64
GLOBAL  = $ff           ; kinds: global, nonlocal and inner function. They are not ids; ltab-1 = last slot of fr_fp, always below STACKMAX
NONLOC  = $fe
FUN     = $fd
MAXLEV  = 9             ; nested functions
DATA    = $02a7         ; -$02ff and
IRQCODE = $0334         ; -$03ff are promised to programs: machine code, data or sprite shapes 0-3. The core must not use them
LBMAX   = 190           ; length of the input line LB
CORE    = $0f00         ; -$2fff: core, visible in all banks
USER    = $3000         ; default lower limit of the heap, see setbase
HEAPTOP = $d000         ; upper limit of the heap when the compiler is not in memory. The current one is in htop (page)
M1BASE  = $b400         ; compiler at the top of the heap, see src/module.asm
M1LOAD  = HEAPTOP-2-28*254  ; the part read from disk: full blocks, so the fast loader does not write past $CFFF
M1IDENT = HEAPTOP-4             ; the build id is at its end
M3TOP   = M1BASE-RELOC  ; the fast math module is assembled for this address, load relocates it (src/qmath.asm, lib/qmath.asm)
M3BASE  = M3TOP-$154a
TAB     = M3TOP-$800    ; multiplication tables

SYSTAB  = CORE+$104        ; services for machine code libraries

TY_ITER = $22
TY_STR  = $30           ; $30-$3f point to the heap (or to a constant in code)
TY_LIST = $31
TY_TUPLE = $32
TY_BARR = $33
TY_DICT = $34
TY_DATA = $35           ; internal element object of a sequence
TY_CODE = $36           ; compiled block
; the type of an integer is $00 (>=0) or $ff (<0), so it is also the 17th bit
TY_FLT   = $10
TY_BIG   = $11           ; integer in float form (overflow)
TY_BOOL  = $12           ; <= $12 and $ff are numbers
TY_FUN   = $20
TY_NONE  = $21
TY_UNDEF = $70

STACKMAX = 210
NFRAMES  = 64

; error codes (<40 = those of the BASIC ROM)
E_ANY   = 40            ; order as in src/tokens.txt, see src/errors.asm
E_TYPE  = 41
E_ARGS  = E_TYPE
E_NAME  = 42
E_VALUE = 43
E_INDEX = 44
E_KEY   = 45
E_ZERO  = 46
E_OVF   = 47
E_MEM   = 48
E_RECUR = 49
E_IO    = 50
E_STOP  = 51
E_SYNTAX = 52

!source "build/gen.inc"

!macro fetch {
        lda (ip),y
        iny
        bne .s
        jsr pageinc
.s
}
!macro skip {
        iny
        bne .s
        jsr pageinc
.s
}
; branches to .slow if A is not the type of an integer
!macro isint .slow {
        beq .ok
        cmp #$ff
        bne .slow
.ok
}

; ================= loader ($0801) =================
        * = $0801
        !word .bend
        !word 10
        !byte $9e
        !text "2064"
        !byte 0
.bend   !word 0
        !fill $0810-*, 0
!zone
start
        jsr intro
!if STRESS {
        ldx #17                 ; ballast in four pieces into the free gaps of low memory
.bal    lda bal2_src,x
        sta $0302,x
        lda bal1_src,x
        cpx #13
        bcs .b1
        sta $07e8,x
.b1     lda bal3_src,x
        cpx #8
        bcs .b2
        sta $0250,x
        lda bal4_src,x
        sta $0800,x
.b2     dex
        bpl .bal
}
        sei
        lda #NORM
        sta $01
        ldy #0                  ; parts into place; the low area last, because it goes over the other parts of the file
.part   lda .tab,y
        sta .c+2
        lda .tab+1,y
        sta .c+1
        lda .tab+2,y
        sta .d+2
        lda .tab+3,y
        sta .n
        beq .go
        ldx #0
.c      lda $ffff,x
.d      sta $ff00,x
        inx
        bne .c
        inc .c+2
        inc .d+2
        dec .n
        bne .c
        iny
        iny
        iny
        iny
        bne .part
.go     jmp cold
.n      !byte 0
!macro part .src, .dst, .end { !byte >.src, <.src, >.dst, (.end-.dst+255)/256 }
.tab    +part m1_src, M1BASE, HEAPTOP
        +part mid_src, $d000, mid_end
        +part lib_src, $e000, lib_end
        +part core_src, CORE, core_end
        !byte 0, 0, 0, 0

!zone ballast
!if STRESS {                    ; garbage object, so that later objects have to move. In low memory, so that it takes no space from the core
bal1_src
!pseudopc $07e8 {
ballast lda hp
        sec
        sbc #4
        tay
        lda hp+1
        sbc #0
        jmp bal2
}
bal2_src
!pseudopc $0302 {
bal2    cmp hlim
        bcc .r
        sty hp
        sta hp+1
        ldy #3
        lda #0
        jmp bal3
.r      jmp gc
}
bal3_src
!pseudopc $0250 {
bal3    sta (hp),y
        dey
        bne bal3
        jmp bal4
}
bal4_src
!pseudopc $0800 {
bal4    lda #4
        sta (hp),y
        jmp gc
}
        !byte 0
}

; ================= compiler at the top of the heap =================
!macro pad .to { !if * > .to { !error "module does not fit: ", * - .to }
        !fill .to-*, 0 }
!zone
m1_src
!pseudopc M1BASE {
; variables that are set before use: this part is not in the disk file COMPILER
tql     !byte 0                 ; newlines
tqp     !word 0
tqn     !word 0
mend    !word 0
allid   !byte 0
fntok   !byte 0
pdepth  !byte 0
bare    !byte 0
dfp     !word 0                 ; token of the 1st parameter
chq     !byte 0                 ; reading a string, see chline (src/block.asm)
chtri   !byte 0
chesc   !byte 0
chlong  !byte 0
chstart !byte 0
chempty !byte 0
cheq    !byte 0
lvbase  !fill MAXLEV            ; 1st name in ltab and start address of nested functions, level 1 first
lvlo    !fill MAXLEV
lvhi    !fill MAXLEV
        +pad M1LOAD
!source "src/front.asm"
!source "src/func2.asm"
!source "src/block.asm"
!source "src/func.asm"
!source "src/front2.asm"
!source "src/names2.asm"
!source "build/tables.inc"
m1_end
        +pad M1IDENT
        !word IDENT, 0
}
; ================= $D000: RAM under I/O: visible only in mode NORM =================
!zone
mid_src
!pseudopc $d000 {
!source "src/gc.asm"
!source "src/dict.asm"
!source "src/strings.asm"
!source "src/fast2.asm"
!source "src/exec.asm"
!source "src/peep.asm"
!source "src/lexutil.asm"
mid_end
}
        !fill 256, 0            ; copying is done in whole pages

; ================= $E000: RAM under the Kernal =================
!zone
lib_src
!pseudopc $e000 {
!source "src/intmath.asm"
!source "src/mem.asm"
!source "src/objects.asm"
!source "src/item.asm"
!source "src/repl.asm"
!source "src/pyfuncs.asm"
!source "src/errors.asm"
!source "src/front3.asm"
lib_end
}
        !fill 256, 0

; ================= CORE: always visible RAM =================
!zone
core_src
!pseudopc CORE {
; --- jump table at the start of a page ---
!zone
optab
!source "build/optab.inc"
        !fill $0fd0-*, 0        ; room for five new opcodes
; Vectors that a module can replace with its own address (modadd, src/mem.asm; wiki/Modules.md). The locations are
; fixed: add a new one at the end and to lib/sys.inc. Call: jmp (vector)
vload   !word kload             ; $0fd0 next block of the open file, see ldblk (src/disk.asm)
vlend   !word kldend            ; $0fd2 loading ended or was interrupted
vadd    !word farith            ; $0fd4 floats ARG + FAC, A/Y = ROM routine
vsub    !word farith            ; $0fd6 ARG - FAC
vmul    !word farith            ; $0fd8 ARG * FAC
vdiv    !word divrom            ; $0fda integer division, see divreg (src/intmath.asm)
        !fill $0fee-*, 0
; Newer services for libraries. Add at the start of this table, the locations of the old ones must not change
        jmp sysmod              ; $0fee SYS_MOD   attach module p to the core, value of the call = its function
        jmp systop              ; $0ff1 SYS_TOP   upper limit of the heap to page A, then the library call from the start
        jmp sysstr              ; $0ff4 SYS_STR   value of the call = string (length and characters) at address g1, g3 bytes
        jmp sysval              ; $0ff7 SYS_VAL   value of the call = type A, address p
sysid   !word IDENT             ; $0ffa: build id of the system
gtop    !byte 0                 ; $0ffc: htop after the collection, see gc
errline !word 0                 ; $0ffd: latest error line in the text that was run
        !byte 0
ubase   !byte 0                 ; $1000: first page of the names = lower limit of the heap, see setbase
vmap    !byte 0                 ; $1001: page of the bitmap, 0 = not selected (lib/vic.asm)
vscr    !byte 0                 ; $1002: page of the bitmap colors or the text screen
vchr    !byte 0                 ; $1003: page of the charset, 0 = ROM
; Services for machine code libraries (see src/mc.asm). Fixed locations. They are called in mode RAMIO,
; so they must not use code in the $D000 area.
        jmp textmode            ; $1004 SYS_TEXT  normal text mode
        jmp cout                ; $1007 SYS_OUT   character A
        jmp needgfx             ; $100a SYS_GFX   ValueError if no bitmap and screen are selected
        jmp fetchel             ; $100d SYS_ITEM  element idx of sequence ls to slot vs
        jmp loadany             ; $1010 SYS_SEQ   sequence X: a1 = elements, n2 = length
        jmp isnone              ; $1013 SYS_NONE  Z=1: argument X is missing
        jmp argb                ; $1016 SYS_ARG   argument X -> A, 0 <= A < Y (0 = 256)
        jmp error               ; $1019 SYS_ERR   error A
gfx     !byte 0                 ; $101c: $80 = something other than the normal text mode is visible
gcol    !byte 0                 ; $101d: drawing color * 16 + background

!zone
; Run the prompt code at address A/Y (hi/lo); returns to the caller at the halt opcode
vmrun   sta ip+1
        lda #0
        sta csp
        sta fp
        sta hsp
        tsx
        stx vmsp
        ldx #$ff
        stx errv
        ldx #STACKBOT
        jmp next

; ================= VM loop =================
; X = next free slot of the value stack, Y = low byte of the instruction pointer
; The loop is in the zero page in place of CHRGET: faster, because the instruction itself points to the code. FIN in the ROM
; needs CHRGET, so fin swaps them for a moment.
CHRGET  = 24                    ; length, in the ROM at $e3a2
vmsrc
!pseudopc VMLOOP {
next    sty ipy
nxip    lda $0100,y             ; the high byte is never 0, see finip
        iny
        beq nxpage
nx1     sta+1 nxj+1
nxj     jmp (optab)
nxpage  jmp nxcross
}
!if ip != nxip+1 { !error "ip" }
nxcross jsr pageinc
        jmp nx1
vminit  lda finip
        sta .h+1
        ldx #15
.l      lda vmsrc,x
        sta VMLOOP,x
        dex
        bpl .l
.h      lda #0
        sta ip+1
        lda #0
        sta finip
        rts
finip   !byte 0                 ; <>0: CHRGET is in place of the loop, ip+1 is here
; the opcode fetch crossed a page boundary; remember which opcode (see findline)
pageinc inc ip+1
        pha
        lda ipy
        sta crossed
        pla
        rts
crossed !byte 0

!zone
op_pushi8
        +fetch
        sta lo,x
        lda #0
        sta hi,x
        sta typ,x
        inx
        jmp next

!zone
op_pushk                        ; lo hi type
        jsr pushk3
        jmp next

!zone
op_ldg
        +fetch
        sty ys
        tay
        lda gt,y
        cmp #TY_UNDEF
        beq .undef
        sta typ,x
        lda gl,y
        sta lo,x
        lda gh,y
        sta hi,x
        inx
        ldy ys
        jmp next
.undef  sty errsym
nameerr lda #E_NAME
        jmp error

!zone
op_stg
        dex
        +fetch
        sty ys
        tay
        lda typ,x
        sta gt,y
        lda lo,x
        sta gl,y
        lda hi,x
        sta gh,y
        ldy ys
        jmp next

!zone
op_ldl
        +fetch
        sty ys
        clc
        adc fp
        tay
ldly    lda typ,y
        cmp #TY_UNDEF
        beq .undef
        sta typ,x
        lda lo,y
        sta lo,x
        lda hi,y
        sta hi,x
        inx
        ldy ys
        jmp next

undefl
.undef  lda #$ff
        sta errsym
        bne nameerr

!zone
op_pushf                        ; type, distance, 5 bytes; the reference points into the code
        +fetch
        sta typ,x
        +skip
        +skip
        tya
        sta lo,x
        lda ip+1
        sta hi,x
        inx
        tya
        clc
        adc #5
        tay
        bcc .n
        inc ip+1
.n      jmp next

!zone
op_ptskip                       ; stack <- True, skip the next opcode (pfalse)
        +skip
        lda #1
        !byte $2c
op_pfalse
        lda #0
        sta lo,x
        lda #0
        sta hi,x
        lda #TY_BOOL
        sta typ,x
        inx
        jmp next
op_pnone
        lda (ip),y
        eor #OP_ret
        ora hsp
        bne pnone1
        jmp retn
pnone1  lda #TY_NONE
        sta typ,x
        lda #0
        sta lo,x
        sta hi,x
        inx
        jmp next

!zone
op_stl
        dex
        +fetch
        sty ys
        clc
        adc fp
        tay
stly    lda typ,x
        sta typ,y
        lda lo,x
        sta lo,y
        lda hi,x
        sta hi,y
        ldy ys
        jmp next

; variable of an outer function: operands slot and (start of the outer - own start). The outer one is always running, and its latest
; call is the right one, because an inner function can only be called by name (see emitvar)
!zone outer
op_ldo  jsr outer
        jmp ldly
op_sto  dex
        jsr outer
        jmp stly
outer   stx xs
        jsr fetchb
        sta t2
        ldx fp                  ; own function is in slot fp-1
        jsr fetchb
        clc
        adc lo-1,x
        sta t0
        jsr fetchb
        adc hi-1,x
        sta t1
        sty ys
        ldy csp
.l      dey
        ldx fr_fp,y
        beq .l                  ; program text
        lda lo-1,x
        cmp t0
        bne .l
        lda hi-1,x
        cmp t1
        bne .l
        txa
        clc
        adc t2
        tay
        ldx xs
        rts

!zone
op_pop3 dex
        dex
!zone
op_pop  dex
        jmp next

; The values of the other types are chosen so that a sum never looks
; like an integer: one test of the result is enough.
!zone
op_add
        clc
        lda lo-2,x
        adc lo-1,x
        sta t0
        lda hi-2,x
        adc hi-1,x
        sta t1
        lda typ-2,x
        adc typ-1,x
        beq .ok
        cmp #$ff
        bne .odd
addok
.ok     dex
        sta typ-1,x
        lda t1
        sta hi-1,x
        lda t0
        sta lo-1,x
        jmp next
.odd    cmp #$01
        beq ovf
        cmp #$fe
        beq ovf
        lda typ-2,x
        and #$f0
        cmp #$30
        bne .flt
        jmp concat
.flt    lda #<$b86a             ; ROM: ARG + FAC
        sty ysf
        ldy #>$b86a
        jmp (vadd)
; A,t1,t0 = 24-bit result that does not fit in 17 bits
!zone
ovf     dex
ovf1    sta t2
        sty ys
        dex
        stx xs
        jsr wide2fac
        jmp storebig

!zone
op_sub
        lda typ-1,x
        +isint .slow
        sec
        lda lo-2,x
        sbc lo-1,x
        sta t0
        lda hi-2,x
        sbc hi-1,x
        sta t1
        lda typ-2,x
        sbc typ-1,x
        beq addok
        cmp #$ff
        beq addok
        cmp #$01
        beq ovf
        cmp #$fe
        beq ovf
.slow   lda #<$b853             ; ROM: ARG - FAC
        sty ysf
        ldy #>$b853
        jmp (vsub)

!zone
op_addk                         ; + small constant (-128...127) in place
        +fetch
        sty ys
        sta t0
        ldy typ-1,x
        bne .slow
        clc
        ora #0
        bmi .neg
        adc lo-1,x
        bcc .st
        inc hi-1,x
        bne .st
        dec hi-1,x
        bcs .slow
.neg    adc lo-1,x
        bcs .st
        ldy hi-1,x
        beq .slow
        dec hi-1,x
.st     sta lo-1,x
        ldy ys
        jmp next
.slow   ldy ys
        lda t0
        jsr pushk1a
        jmp op_add

; ---- jumps ----
!zone
op_jmp
dojump  tya                     ; distance from the start of the operand
        clc
        adc (ip),y
        sta t0
        iny
        beq .cross
        lda (ip),y
        bmi .back
.go     adc ip+1
        sta ip+1
        ldy t0
        jmp next
.cross  inc ip+1
        lda (ip),y
        dec ip+1
        ora #0
        bmi .back
        bpl .go
.back   bit $91                 ; loop. RUN/STOP? (updated by the Kernal IRQ)
        bmi .go
op_jback                        ; short jump backward: distance from the operand
        bit $91
        bpl stopkey
        tya
        sec
        sbc (ip),y
        tay
        bcs .jn
        dec ip+1
.jn     jmp next
stopkey bit $91                 ; wait for release: otherwise the handler would be interrupted too
        bpl stopkey
        lda #E_STOP
        jmp error

!zone
op_jf
        dex
        lda typ,x
        +isint .slow
        ora lo,x
        ora hi,x
        beq dojump
nojump  +skip
        +skip
        jmp next
.slow   jsr truth
        beq .j
        bne nojump
.j      jmp dojump

!zone
op_jt
        dex
        jsr truth
        beq nojump
        bne dojump

!zone
op_jfk                          ; and: false stays on the stack and the jump is taken
        dex
        jsr truth
        bne nojump
.keep   inx
        jmp dojump
op_jtk  dex
        jsr truth
        beq nojump
        bne .keep

; truth value of stack slot X: Z=1 if false. Preserves X and Y.
!zone
truth   lda typ,x
        beq .int
        cmp #$ff
        beq .r                  ; negative: not zero -> Z=0 below
        cmp #TY_BOOL
        beq .bool
        bcs .obj
        sty ys                  ; float: exponent 0 = zero
        jsr ldp
        ldy #0
        lda (p),y
        php
        ldy ys
        plp
        rts
.int    lda lo,x
        ora hi,x
        rts
.bool   lda lo,x
        rts
.obj    cmp #TY_NONE
        beq .none
        cmp #TY_STR
        bcc .r                  ; function: true
        sty ys                  ; the length is 16-bit
        php
        jsr ldp
        ldy #0
        plp
        beq .len
        ldy #4
.len    lda (p),y
        iny
        ora (p),y
        sta t0
        ldy ys
        lda t0
        rts
.none   lda #0
        rts
.r      lda #1
        rts

; ---- for i in range(): on the stack current, end, step ----
!zone
op_forr
        bit $91
        bpl .stop
        lda typ-1,x
        bmi .down
        bne .seq
        lda lo-3,x
        cmp lo-2,x
        lda hi-3,x
        sbc hi-2,x
        lda typ-3,x
        sbc typ-2,x
        bmi .go
.exit
forexit dex
        dex
        dex
        jmp dojump
.stop   jmp stopkey
.seq    cmp #1
        bne .fs
        dec typ-1,x             ; continue or a long body: normal step
        beq op_forr
.fs     jmp forseq
.down   lda lo-2,x
        cmp lo-3,x
        lda hi-2,x
        sbc hi-3,x
        lda typ-2,x
        sbc typ-3,x
        bpl .exit
.go     lda lo-3,x
        sta lo,x
        clc
        adc lo-1,x
        sta lo-3,x
        lda hi-3,x
        sta hi,x
        adc hi-1,x
        sta hi-3,x
        lda typ-3,x
        sta typ,x
        adc typ-1,x
        sta typ-3,x
        ora typ-1,x
        ora typ-2,x
        bne .big
        inc typ-1,x             ; all nonnegative: the loop opcode (src/fast2.asm) is enough from here on
.big    inx
fornext +skip
        +skip
        jmp next

; ---- functions: object = nparams, nextra, code ----
!zone
op_exec                         ; load(...)(...): the text is temporary
        lda #$80
        !byte $2c
op_callm                        ; object.name(...): the 1st argument is the object
        lda #1
        !byte $2c
op_call lda #0
        sta mself
        +fetch
        sta t0
        txa
        clc
        sbc t0
        sty ys
        tay                     ; slot of the function on the stack
        lda typ,y
        cmp #TY_FUN
        bne .mc
        lda lo,y
        sta p
        lda hi,y
        sta p+1
        iny
        sty t1
        ldy csp
        lda ys
        sta fr_y,y
        lda ip+1
        sta fr_h,y
        lda fp
        sta fr_fp,y
        iny
        cpy #NFRAMES
        beq .recur
        sty csp
        lda t1
        sta fp
        ldy #0
        lda (p),y
        cmp t0
        bne .args
        iny
        lda (p),y
        beq .nolocals
        tay
.undef  lda #TY_UNDEF
.l      sta typ,x
        inx
        beq .recur              ; 64 locals can wrap the stack around
        dey
        bne .l
.nolocals
        cpx #STACKMAX
        bcs .recur
        lda p+1
        sta ip+1
        lda p
        clc
        adc #2
        tay
        bcc .go
        inc ip+1
.go     jmp next
.mc     jmp mccall
.args   tay                     ; bit 7: default arguments, 3rd byte = required ones
        bpl .bad
        and #$7f
        sec
        sbc t0
        bcc .bad                ; too many
        sta t1
        lda t0
        ldy #2
        cmp (p),y
        bcc .bad
        dey
        lda (p),y
        clc
        adc t1
        inc p                   ; the code starts one byte later
        bne .a1
        inc p+1
.a1     tay
        beq .nolocals
        bne .undef
.recur  lda #E_RECUR
        !byte $2c
.bad    lda #E_ARGS
        jmp error

!zone
op_dflt jsr fetchb              ; local, jump: skip the default value if the argument was given
        sty ys
        clc
        adc fp
        tay
        lda typ,y
        ldy ys
        cmp #TY_UNDEF
        beq .n
        jmp dojump
.n      jmp nojump

!zone
op_ret
        ldy fp
        lda typ-1,x
        sta typ-1,y
        lda lo-1,x
        sta lo-1,y
        lda hi-1,x
        sta hi-1,y
        dec csp
        lda hsp
        beq .nb
        jsr dropblk
.nb     ldx fp
        ldy csp
        lda fr_fp,y
        sta fp
        lda fr_h,y
        sta ip+1
        lda fr_y,y
        tay
        jmp next

; ---- peek/poke ----
!zone
op_peek
        lda typ-1,x
        +isint .bad
        lda lo-1,x
        sta p
        lda hi-1,x
        sta p+1
        sty ys
        ldy #RAMIO
        sty $01
        ldy #0
        lda (p),y
        sta lo-1,x
        lda #NORM
        sta $01
        tya
        sta hi-1,x
        sta typ-1,x
        ldy ys
        jmp next
.bad    jmp typeerr
!zone
op_poke
        dex
        dex
        lda typ,x
        +isint .bad
        lda typ+1,x
        +isint .bad
        lda lo,x                ; not ldp: the address may be in the zero page
        sta p
        lda hi,x
        sta p+1
        sty ys
        ldy #RAMIO
        sty $01
        ldy #0
        lda lo+1,x
        sta (p),y
        lda #NORM
        sta $01
        ldy ys
        jmp next
.bad    jmp pokeb

; ================= floats (BASIC ROM) =================
!zone
op_div  lda #<$bb12             ; ROM: ARG / FAC
        sty ysf
        ldy #>$bb12
        sty t0
        ldy #TY_FLT              ; / always gives a float
        bne farith2
; Top two of the stack -> result. A/Y = ROM routine, ip offset in ysf.
!zone
farith  sty t0
        ldy #TY_BIG
farith2 sty kind
        sta fvec
        lda t0
        sta fvec+1
        ldy ysf
        jsr setkind
        jsr loadargs
        jsr callrom
arithend
        lda kind
        cmp #TY_BIG
        beq storebig
!zone
storeflt
        lda #TY_FLT
        bne storenum
; integer: back to 17 bits if it fits
!zone
storebig
        lda facx
        beq .zero
        cmp #$91
        beq .m65536
        bcs .big
        sec
        lda #$90
        sbc facx
        tax                     ; X bits to shift right
        lda facx+1
        cpx #8
        bcc .sh
        sta facx+2
        lda #0
        pha
        txa
        sbc #8
        tax
        pla
.sh     cpx #0
        beq .shd
.shl    lsr
        ror facx+2
        dex
        bne .shl
.shd    sta t1
        lda facx+2
        sta t0
        bit facx+5
        bpl .pos
        jsr negt
        lda #$ff
        bne .put
.zero   sta t0
        sta t1
.pos    lda #0
.put
        jmp putt01
.m65536 bit facx+5
        bpl .big
        lda facx+1
        cmp #$80
        bne .big
        lda facx+2
        ora facx+3
        ora facx+4
        bne .big
        sta t0
        sta t1
        lda #$ff
        bne .put
.big    lda #TY_BIG
; FAC -> new 5-byte object on the heap, reference to stack slot xs
!zone
storenum
        pha
        lda hp
        sec
        sbc #10                 ; header 4 + 5 bytes, even
        tax
        lda hp+1
        sbc #0
        cmp hlim
        bcc .full
!if STRESS {
        jmp .full
}
        stx hp
        sta hp+1
        ldx xs
        pla
        sta typ,x
        ldy #0
        lda #10
        sta (hp),y
        tya
        iny
        sta (hp),y
        iny
        sta (hp),y
        iny
        sta (hp),y
        clc
        lda hp
        adc #4
        sta p
        sta lo,x
        lda hp+1
        adc #0
        sta p+1
sttail  sta hi,x
        ldy #0
        jsr packfac
        inx
        ldy ys
        jmp next
.full   lda xs                  ; FAC survives the collection
        sta gcsp
        lda #5
        sta asz
        lda #0
        sta asz+1
        jsr alloc
        ldx xs
        pla
        sta typ,x
        lda p
        sta lo,x
        lda p+1
        jmp sttail

; FAC -> (p),y packed into 5 bytes
packfac lda facx
        sta (p),y
        iny
        lda facx+5
        and #$80
        sta t0
        lda facx+1
        and #$7f
        ora t0
        sta (p),y
        iny
        lda facx+2
        sta (p),y
        iny
        lda facx+3
        sta (p),y
        iny
        lda facx+4
        sta (p),y
        iny
        rts

; xs = slot of the result; the result is a float if either operand is
!zone setkind
setkind sty ys
        dex
        dex
        stx xs
        lda typ,x
        cmp #TY_FLT
        beq .f
        lda typ+1,x
        cmp #TY_FLT
        bne .r
.f      lda #TY_FLT
        sta kind
.r      rts

; stack slots xs, xs+1 -> ARG, FAC ready for a ROM routine
!zone
loadargs
        ldy xs
        ldx #8
        jsr ldnum
        ldy xs
        iny
        ldx #0
ldsgn   jsr ldnum
        lda facx+5
        eor facx+13
        sta $6f
        lda #0
        sta $70
        rts

!zone
callrom lda #ROMS
        sta $01
        lda facx                ; the ROM expects the exponent and flags in A
        jsr .j
        jsr $bc1b               ; rounding
        lda #NORM
        sta $01
        rts
.j      jmp (fvec)

; stack slot Y -> FAC (X=0) or ARG (X=8)
!zone
ldnum   lda typ,y
        beq .int
        cmp #$ff
        beq .int
        cmp #TY_FLT
        beq .flt
        cmp #TY_BIG
        beq .flt
        cmp #TY_BOOL
        bne typeerr
        lda #0
        beq .int
typeerr lda #E_TYPE
        jmp error
.flt    lda lo,y
        sta p
        lda hi,y
        sta p+1
        ldy #0
        lda (p),y
        sta facx,x
        iny
        lda (p),y
        sta facx+5,x
        ora #$80
        sta facx+1,x
        iny
        lda (p),y
        sta facx+2,x
        iny
        lda (p),y
        sta facx+3,x
        iny
        lda (p),y
        sta facx+4,x
        rts
.int    sta facx+5,x
        sta t2
        lda lo,y
        sta t0
        lda hi,y
        sta t1
        lda t2
        bne wide1
        sta facx+3,x            ; 0-65535: at most 15 shifts
        sta facx+4,x
        ldy #$90
        lda t1
        bne .sh
        ldy #$88
        lda t0
        beq .zero
        sta t1
        lda #0
        sta t0
        lda t1
.sh     bmi .shd
.shl    dey
        asl t0
        rol
        bpl .shl
.shd    sta facx+1,x
        lda t0
        sta facx+2,x
        sty facx,x
        rts
.zero   sta facx,x
        sta facx+1,x
        sta facx+2,x
        rts
; t2:t1:t0 (signed 24 bits) -> FAC
!zone
wide2fac
        ldx #0
        lda t2
        sta facx+5
!zone
wide1   lda t2
        bpl .pos
        jsr negt
        lda #0
        sbc t2
        sta t2
.pos    lda #0
        sta facx+4,x
        lda t0
        sta facx+3,x
        lda t1
        sta facx+2,x
        lda t2
        sta facx+1,x
        lda #$98
        sta facx,x
; mantissa left until the top bit is 1
!zone
normal  lda facx+1,x
        bne .bits
        ldy #4
.bytes  lda facx+2,x
        sta facx+1,x
        pha
        lda facx+3,x
        sta facx+2,x
        lda facx+4,x
        sta facx+3,x
        lda #0
        sta facx+4,x
        lda facx,x
        sec
        sbc #8
        sta facx,x
        pla
        bne .bits
        dey
        bne .bytes
        sty facx,x              ; all zeros
        rts
.bits   bmi .done
.b      dec facx,x
        asl facx+4,x
        rol facx+3,x
        rol facx+2,x
        rol facx+1,x
        bpl .b
.done   rts

; float comparison of slots X, X+1: A = $ff / 0 / 1
!zone
fcmp    stx xs
        sty ys
        lda typ,x
        cmp #TY_STR
        bne .num
        cmp typ+1,x
        bne .num
        jsr strcmp
        ldx xs
        ldy ys
        cmp #0
        rts
.num
        jsr loadargs
        lda #<$b853
        sta fvec
        lda #>$b853
        sta fvec+1
        jsr callrom
        ldx xs
        ldy ys
        lda facx
        beq .e
        lda facx+5
        bmi .m
        lda #1
.e      rts
.m      lda #$ff
        rts

; stack slots X and X+1 equal? Z=1 if they are
!zone
eqslow  lda typ,x
        jsr isnum
        bcs .obj
        lda typ+1,x
        jsr isnum
        bcs .ne
        jsr fcmp
        cmp #0
        rts
.ne     lda #1
        rts
.obj    lda typ,x
        cmp typ+1,x
        bne .r
        lda lo,x
        cmp lo+1,x
        bne .r
        lda hi,x
        cmp hi+1,x
.r      rts
isnum   cmp #$ff
        beq .y
        cmp #TY_BOOL+1           ; C=1: not a number
        rts
.y      clc
        rts

; ================= Kernal, interrupts, errors =================
; character A to the Kernal from any bank; preserves A, X, Y
!zone
cout    bit capt                ; N = capture is on
        bmi .cap
        sta .a+1
        lda $01
        pha
        lda #KERN
        sta $01
.a      lda #0
        jsr $ffd2
        pla
        sta $01
        lda .a+1
        rts
.cap    jmp capput
chrin   lda #KERN
        sta $01
        jsr $ffcf
chrin2  pha
        lda #NORM
        sta $01
        pla
        rts
; FAC -> text at $0100, zero-terminated
fout    lda #ROMS
        sta $01
        jsr $bddd
        lda #NORM
        sta $01
        rts
; text at $0100 -> FAC (called from the compiler)
fin     lda $01
        pha
        lda #ROMS
        sta $01
        lda ip+1
        sta finip
        ldx #CHRGET-1
.f      lda $e3a2,x
        sta VMLOOP,x
        dex
        bpl .f
        lda #0
        sta $7a
        lda #1
        sta $7b
        jsr $79
        jsr $bcf3
        jsr $bc1b
        ldy $7a
        pla
        sta $01
        lda $0100,y
        pha
        jsr vminit
        pla                     ; A = character after the number, Z=1: end
        rts
lastvoid !word 0

; From the RAM vector when the Kernal is not visible
!zone
irqstub pha
        lda $01
        pha
        lda #KERN
        sta $01
        lda #>.back
        pha
        lda #<.back
        pha
        lda #$04                ; status register, B=0
        pha
        jmp $ff48
.back   pla
        sta $01
        pla
!zone
nmistub rti

; BASIC ROM error: X = code
!zone
romerr  lda finip               ; FIN was interrupted
        beq .rx
        txa
        pha
        jsr vminit
        pla
        tax
.rx     txa
error   ldx #NORM
        stx $01
        cli
        cld
        jmp errmain

op_halt rts

; n1 characters of string ls from index idx to slot xs, if n1 < 2: does not allocate from the heap. C=1: not done
!zone shortstr
shortstr
        lda n1
        cmp #2
        lda n1+1
        sbc #0
        bcs .r
        ldx ls
        jsr loadany
        jsr byptr
        ldx xs
        ldy n1
        beq .e
        dey
        lda (p),y
        jsr mkchr
        clc
.r      rts
.e      jmp mkempty             ; C=0
linebeg ldx $c9
        ldy $ca
        clc
        jmp $fff0

; operand of the current opcode; stack slot X = None?
fetchb  +fetch
        rts
isnone  lda typ,x
        cmp #TY_NONE
        rts
ateof   !byte 0
lstart  !word 0

!source "src/disk.asm"
!source "src/files.asm"
!source "src/module.asm"
!source "src/image.asm"
!source "src/gfx.asm"
!source "src/mc.asm"
!source "src/romfn.asm"
!source "src/fast.asm"
!source "src/lexer.asm"
!source "src/names.asm"
!source "build/uptab.inc"
!if TEST {
!source "src/testio.asm"
}
core_end
LB                              ; input line
}
        !fill 256, 0
!source "src/intro.asm"
!if LB+LBMAX+2 > USER { !error "low area does not fit: ", LB+LBMAX+2-USER }
!if mid_end > $e000 { !error "area D000 does not fit: ", mid_end-$e000 }
!if lib_end > $fffa { !error "area E000 does not fit: ", lib_end-$fffa }
!warn "low ", core_end-CORE, " d000 ", mid_end-$d000, " e000 ", lib_end-$e000, " compiler ", m1_end-M1BASE, " heap ", HEAPTOP-USER

; ================= fast math module: tools/build.py takes it from here into its own file (lib/qmath.asm) =================
m3_src
!pseudopc M3BASE {
!source "src/qmath.asm"
!source "src/qmath2.asm"
}
