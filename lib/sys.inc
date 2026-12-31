; Interface for libraries (see src/mc.asm). tools/makelib.py checks that the addresses match the system.
ubase    = $1000                ; lower limit of the heap (page)
vmap     = $1001                ; page of the selected bitmap, 0 = none
vscr     = $1002                ; page of the bitmap colors or text screen, 0 = none
vchr     = $1003                ; page of the charset, 0 = ROM
SYS_TEXT = $1004                ; normal text mode
SYS_OUT  = $1007                ; print character A
SYS_GFX  = $100a                ; ValueError if no bitmap and screen are selected
SYS_ITEM = $100d                ; item idx of sequence ls to stack slot vs
SYS_SEQ  = $1010                ; sequence X: a1 = items, n2 = length
SYS_NONE = $1013                ; Z=1: argument X is missing
SYS_ARG  = $1016                ; argument X -> A, 0 <= A < Y (Y = 0: 256). Keeps X and Y, changes t0
SYS_ERR  = $1019                ; raise error A, does not return
gfx      = $101c                ; $80 = something other than the normal text mode is shown
gcol     = $101d                ; drawing color * 16 + background
; arguments: type, low and high byte, next argument X+1
typ      = $0808
lo       = $0908
hi       = $0a08
; vectors that a module can point to its own code (wiki/Modules.md)
optab    = $0f00                ; address of opcode OP_x: optab+OP_x
vload    = $0fd0                ; next block of the file
vlend    = $0fd2                ; loading ended or was interrupted
vadd     = $0fd4                ; floating point ARG + FAC
vsub     = $0fd6                ; ARG - FAC
vmul     = $0fd8                ; ARG * FAC
vdiv     = $0fda                ; integer division
; services that do not return: jmp from the top level of the library (only the return address of the call on the stack)
SYS_MOD  = $0fee                ; attach the module whose function is p to the vectors. Value of the call = the function
SYS_TOP  = $0ff1                ; upper limit of the heap to page A, collect and restart the call with the same arguments: the library may have moved.
                                ; If the heap does not fit or A = 0, the compiler is evicted. Finally MemoryError. htop shows the result
SYS_STR  = $0ff4                ; value of the call = string: g1 = length (2) and characters below the heap, g3 = total bytes
SYS_VAL  = $0ff7                ; value of the call = type A, address p
sysid    = $0ffa                ; id of the system build (2)
gtop     = $0ffc                ; htop after the next collection
errline  = $0ffd                ; line of the last error (2)
; status, read only (wiki/Machine-code.md)
hlim     = $0c                  ; lower limit of the heap (page)
htop     = $9e                  ; upper limit of the heap (page): can still grow up to $d0
hp       = $2b                  ; bottom of the heap (2): free space is between hlim and this
gcon     = $b2                  ; <>0: garbage collection running
live     = $b3                  ; page of hp after the last collection, 0 = none yet
phase    = $b6                  ; <>0: reading or compiling a line
perm     = $3e                  ; start of free memory (2): free space is between this and hp
; free areas for programs: not in the heap, always visible, not used or guarded by the system (wiki/Machine-code.md)
DATA     = $02a7                ; -$02ff, sprite shape 3 from $02c0
IRQCODE  = $0334                ; -$03ff, sprite shapes 0-2 from $0340
HEAPTOP  = $d000
RAMIO    = $35                  ; $01 during a library call
KERN     = $36                  ; and in Kernal calls
TY_FUN   = $20
TY_NONE  = $21
TY_STR   = $30
E_TYPE   = 41
E_VALUE  = 43
E_IO     = 50
; free zero page locations
p        = $08
g1       = $14
g2       = $16
g3       = $18
a1       = $1e
a2       = $20
t0       = $2d
t1       = $2e
t2       = $2f
t3       = $30
n1       = $3a
ls       = $40
vs       = $41
n2       = $42
b1       = $44
b2       = $45
idx      = $46

        * = BASE
        !byte 2                 ; header: id, address, relocation table
        !word BASE, libtab
