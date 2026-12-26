// -----------------------------------------------------------------------------
// plugins/sort.asm — SORT as a disk-loaded v3 PIC TYPE_CODE plugin.
//
// Usage from Admiral:   SORT = LOAD("SORT")
//                       SORT(lst)            in-place, returns the list
//                       SORT(str)            returns a sorted copy
//                       SORT(tup)            returns a sorted copy
//                       SORT(x, TRUE)        descending
//
// Called via the TYPE_CODE ABI (parser.asm _llp_code_call):
//   in:  W1 = arg1 handle, W2 = arg2 handle (if any), B6 = arg count,
//        LH = this code's handle (set by the dispatcher).
//        Nothing is pinned: the payload may move during an allocating call,
//        which is why array_repeat goes through scall(). Every arg sits
//        rooted on RS, so the allocs themselves are safe.
//   out: carry set, W0 = result handle.
//
// v3 PLUGIN RULES (position-independent, see PLANS/pic-libraries.md and
// src/pic.inc): the payload is read-only and shareable between tasks, so
//   - no absolute references to our own bytes: internal calls/jumps go via
//     lcall()/ljmp()/bra(), never bare jsr/jmp to a local label; allocating
//     kernel slots (GATE in sys.inc) via scall();
//   - no self-modifying code and no variables inside the payload — the
//     sort direction that v2 patched into opcodes is now the B5 flag;
//   - kernel calls ONLY through sys.inc SYS_* slots; kernel statics ONLY
//     through the SYSD_* directory.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()

* = pbase "Plugin"

lib_base:
    jsr SYS_LENTER                    // +0 signature (W0 := entry)

// --- entry (= base+3) --------------------------------------------------------
entry:
    lda B6                            // arity 1..2
    beq _arity_err
    cmp #3
    bcc _arity_ok
_arity_err:
    jmp SYS_PANIC_ARITY
_arity_ok:

    // B5 = direction: $00 ascending, $FE descending (see the comparators).
    lda #0
    sta B5
    lda B6
    cmp #2
    bne _dir_done
    lda W2
    sta W0
    lda W2+1
    sta W0+1
    jsr SYS_VAL_TRUTHY                // A = 0/1 (leaf)
    beq _dir_done
    lda #$FE
    sta B5
_dir_done:

    lda W1                            // W0 = arg1 handle
    sta W0
    lda W1+1
    sta W0+1
    lda W0                            // an argument is a value word: an odd
    lsr                               // one is a small INT, not a handle
    bcc !+
    lsr                               // odd: a short string (01) or an INT (11)
    bcc _sort_str
    bcs _sort_type
!:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq _sort_str
    cmp #TYPE_TUPLE
    beq _sort_tuple
    cmp #TYPE_LIST
    beq _sort_list
_sort_type:
    jmp SYS_PANIC_TYPE

_sort_str:
    // Clone via array_repeat(str, 1), sort the clone's bytes, return it.
    lcall(_push_arg1_and_one)
    scall(SYS_ARRAY_REPEAT)             // RV = clone (TYPE_STR)
    jsr SYS_RS_PUSH_RV                // root the clone; balanced by _pop_ret
    jsr SYS_RS_PEEK_W0
    jsr SYS_DEREF_W0_TO_W2            // W2 = clone payload, A = len
    sta B0
    lcall(_w2_to_w3)
    lcall(_bsort_bytes)
    ljmp(_pop_ret)

_sort_tuple:
    lcall(_push_arg1_and_one)
    scall(SYS_ARRAY_REPEAT)             // RV = clone (TYPE_TUPLE preserved)
    jsr SYS_RS_PUSH_RV
    jsr SYS_RS_PEEK_W0
    jsr SYS_DEREF_W0_TO_W2            // W2 = clone payload, A = element count
    sta B0
    lcall(_w2_to_w3)
    lcall(_bsort_handles)
    ljmp(_pop_ret)

_sort_list:
    // In place; returns the same handle. _bsort_handles clobbers W1, so
    // park the handle on RS and let _pop_ret recover it.
    jsr SYS_RS_PUSH_W0
    jsr SYS_DEREF_W0_TO_W2            // W2 = payload, A = element count
    sta B0
    lcall(_w2_to_w3)
    lcall(_bsort_handles)
    bra(_pop_ret)

// --- shared tails / helpers --------------------------------------------------

// Push args[0] handle and the value word of 1 onto RS (array_repeat's inputs).
_push_arg1_and_one:
    lda W1
    sta W0
    lda W1+1
    sta W0+1
    jsr SYS_RS_PUSH_W0
    lda SYSD_INT1
    ldx SYSD_INT1+1
    jmp SYS_RS_PUSH_CONST_AX

_w2_to_w3:
    lda W2
    sta W3
    lda W2+1
    sta W3+1
    rts

_pop_ret:
    jsr SYS_RS_POP_RV                 // RV = clone (pops our root)
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    sec                               // carry set → W0 is a handle
    rts

// --- insertion sort over bytes at (W3),y for y in 0..B0-1 --------------------
// B5 = direction ($00 asc / $FE desc). Clobbers: A, X, Y, B1..B4.
_bsort_bytes:
    lda #1
    sta B1                            // i
_bsb_o:
    lda B1
    cmp B0
    bcs _bsb_d
    sta B2                            // j = i
_bsb_in:
    lda B2
    beq _bsb_on
    ldy B2
    dey
    lda (W3),y
    sta B3                            // arr[j-1]
    iny
    lda (W3),y                        // arr[j]
    cmp B3                            // C = arr[j] >= arr[j-1]
    bcs _bsb_ge
    ldx B5                            // arr[j] < arr[j-1]:
    bne _bsb_on                       //   desc → in order
    beq _bsb_swap                     //   asc  → swap
_bsb_ge:
    ldx B5                            // arr[j] >= arr[j-1]:
    beq _bsb_on                       //   asc  → in order (desc → swap)
_bsb_swap:
    sta B4
    lda B3
    sta (W3),y                        // arr[j] = arr[j-1]
    dey
    lda B4
    sta (W3),y                        // arr[j-1] = old arr[j]
    dec B2
    bra(_bsb_in)
_bsb_on:
    inc B1
    bra(_bsb_o)
_bsb_d:
    rts

// --- insertion sort over handles at (W3),y (2 bytes/slot) --------------------
// Comparator: val_cmp (V4': preserves W0..W3, B0..B7). B5 = direction.
_bsort_handles:
    lda #1
    sta B1
_bsh_o:
    lda B1
    cmp B0
    bcs _bsh_d
    sta B2
_bsh_in:
    lda B2
    beq _bsh_on

    ldy B2
    dey
    tya
    asl
    tay                               // Y = 2*(j-1)
    lda (W3),y
    sta W0
    iny
    lda (W3),y
    sta W0+1
    iny
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1

    jsr SYS_RS_PUSH_W0
    jsr SYS_RS_PUSH_W1
    jsr SYS_VAL_CMP                   // A = -1/0/+1 = cmp(arr[j-1], arr[j])
    eor B5                            // asc: swap on +1; desc ($FE): on -1
    cmp #1
    bne _bsh_on

    ldy B2
    dey
    tya
    asl
    tay
    lda W1
    sta (W3),y
    iny
    lda W1+1
    sta (W3),y
    iny
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y

    dec B2
    bra(_bsh_in)
_bsh_on:
    inc B1
    bra(_bsh_o)
_bsh_d:
    rts
