// -----------------------------------------------------------------------------
// Bump-and-free allocator with live + free handle lists.
//
// Handle table grows DOWN from HEAP_HANDLE_START.
// Data heap   grows UP   from HEAP_BASE (kernel_end: the first byte above the kernel).
//
// Each allocated handle is on exactly one list:
//   - RESERVED list (live) — chained via H_NEXT, head RESERVED_HEAD, tail
//     RESERVED_TAIL. Alloc appends new/reused handles at the tail, so the
//     list is always in H_PTR-ascending order (data grows up monotonically).
//     gc_sweep and gc_compact both walk this list in O(N). An empty list is
//     head 0, tail RES_ANCHOR (defs.asm): every link is written through
//     "the handle before", and the anchor is the one before the first.
//   - FREE_HEAD list — chained via H_NEXT, LIFO. Unallocated handles.
//
// Calling convention:
//   - Caller presets ALLOC_SIZE (word) and ALLOC_TYPE (byte) in ZP, then JSRs
//     alloc. No register args. Write ALLOC_SIZE/ALLOC_TYPE immediately before
//     the JSR — an intervening JSR could overwrite them via its own alloc.
//   - Returns new handle address in RV. ALWAYS a valid handle — OOM is a
//     fatal panic, not a soft failure, so callers can assume success.
//   - No V4' frame: alloc, alloc_str and the INT allocators work in A, X, Y,
//     RV and the allocator's own zero page, so the caller's W0..W3 / B0..B7
//     come back untouched. Only the two paths that run the collector, which
//     uses the W/B file, build one: the periodic mark + sweep (_alloc_tick)
//     and the out-of-memory retry (_alloc_retry).
//
// The handle table never shrinks (a handle's address is the object's
// identity: it cannot move), so dead handles must come back to the free list
// before the table grows over the data heap's room for good. That is what
// the periodic mark + sweep is for — see _alloc_tick for when it runs.
//
// OOM policy: before advancing any state, verify that the heap can fit the
// requested payload, plus a handle slot if one must be carved:
//     need_data   = ALLOC_SIZE + O_HEADER
//     need_handle = SIZEOF_HANDLE if FREE_HEAD == 0 else 0
//     need        = need_data + need_handle
//     NEXT_HANDLE - NEXT_DATA  >=  need
// If the 16-bit addition carries out, the request is wider than the address
// space. A request that does not fit runs gc_collect once and is checked
// again; if it still does not fit, panic_oom — alloc never returns on OOM.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// alloc_init — reset allocator pointers, free list, and reserved list.
// -----------------------------------------------------------------------------
alloc_init:
    jsr tok_cache_clear                // PROTOTYPE: a new heap has no streams
    lda HEAP_BASE                      // data floor (admiral.asm _heap_apply)
    sta NEXT_DATA
    lda HEAP_BASE+1
    sta NEXT_DATA+1
    // Handle ceiling is config-dependent: boot's _heap_apply set HEAP_TOP to
    // HEAP_HANDLE_START ($FFF8, text) or HEAP_HANDLE_START_GFX ($DC00, graphics).
    lda HEAP_TOP
    sta NEXT_HANDLE
    lda HEAP_TOP+1
    sta NEXT_HANDLE+1
    lda #0
    sta FREE_HEAD
    sta FREE_HEAD+1
    sta RESERVED_HEAD
    sta RESERVED_HEAD+1
    sta RESERVED_TAIL+1
    sta GC_COUNTER
    lda #RES_ANCHOR                    // an empty list: the tail is the anchor
    sta RESERVED_TAIL
    rts
.errorif RES_ANCHOR > $FF, "RES_ANCHOR is a zero-page address"

// -----------------------------------------------------------------------------
// alloc_str — alloc with ALLOC_TYPE = TYPE_STR (ALLOC_SIZE preset).
// -----------------------------------------------------------------------------
alloc_str:
    lda #TYPE_STR
    sta ALLOC_TYPE
    // fall through

// -----------------------------------------------------------------------------
// alloc — allocate a heap object + handle.
//   in:  ALLOC_SIZE (word), ALLOC_TYPE (byte) — preset in ZP by caller
//   out: RV = handle address. OOM is a fatal panic, not a return value.
//   clobbers: A, X, Y. No frame (see the top of the file).
// -----------------------------------------------------------------------------
alloc:
    jsr _alloc_tick
_al_check:
    // need = ALLOC_SIZE + O_HEADER, plus a handle slot if none is free.
    ldx #O_HEADER
    lda FREE_HEAD+1               // (no handle lives in page 0)
    bne !+
    ldx #O_HEADER + SIZEOF_HANDLE
!:
    txa
    clc
    adc ALLOC_SIZE
    tax
    lda ALLOC_SIZE+1
    adc #0
    bcs _al_oom                   // wider than the address space
    tay
    jsr _heap_gap_ge              // C = 1: NEXT_HANDLE - NEXT_DATA >= Y:X
    bcs _al_ok
_al_oom:
    jsr _alloc_retry              // gc_collect, once per call; then ERR_OOM
    jmp _al_check

_al_ok:
    jsr _handle_take              // RV = the handle: on RESERVED, H_NEXT = H_FLAGS = 0
    ldy #O_LEN+1                  // the object's O_LEN word
    lda ALLOC_SIZE+1
    sta (NEXT_DATA),y
    dey
    lda ALLOC_SIZE
    sta (NEXT_DATA),y
    .errorif H_PTR != 0 || O_LEN != 0, "alloc: H_PTR and O_LEN are both expected at offset 0"
    lda NEXT_DATA                 // H_PTR = NEXT_DATA
    sta (RV),y
    iny
    lda NEXT_DATA+1
    sta (RV),y
    ldy #H_TYPE
    lda ALLOC_TYPE
    sta (RV),y
    ldy #H_SIZE                   // H_SIZE = ALLOC_SIZE + O_HEADER
    clc
    lda ALLOC_SIZE
    adc #O_HEADER
    sta (RV),y
    tax
    iny
    lda ALLOC_SIZE+1
    adc #0                        // (no carry out: _al_check added more)
    sta (RV),y
    tay
    txa                           // NEXT_DATA += ALLOC_SIZE + O_HEADER
    adc NEXT_DATA
    sta NEXT_DATA
    tya
    adc NEXT_DATA+1
    sta NEXT_DATA+1
    rts

// -----------------------------------------------------------------------------
// The INT makers. RV = the value word of a 32-bit integer (defs.asm, "Value
// words"): a small INT — the word 4n + 3, for -8192 <= n <= 8191 —
// which is no object, costs nothing and is made right here; or the handle of
// a new TYPE_INT whose value lies INLINE in H_PTR (low 16 bits) + H_SIZE
// (high 16 bits), with no payload. Every maker but the last two picks the
// form by the value — the small one whenever it fits — so equal integers
// are equal words in that range (`5 IS 5`).
//
//   alloc_inline_int   W2 = the low 16 bits, W3 = the high 16
//   alloc_int_b0       B0..B3 = the value, little-endian
//   alloc_int_x        X = the ZP address of the four value bytes
//   alloc_int_a        A = 0..255
//   alloc_int_ax       A:X = 0..65535 (lo:hi): a length, a count
//   alloc_int_sa       A = a signed byte, -128..127
//   alloc_int_box      as alloc_int_x, but always a handle
//   alloc_int_zbox     a handle holding 0: LOAD's placeholder, which a
//                      record later fills in or retypes (disk.asm)
//
//   out: RV. OOM is a fatal panic, not a return value.
//   clobbers: A, X, Y; alloc_int_ax (a value past 8191) and alloc_int_zbox
//   also W2, W3. No frame (see alloc): the value stays where it is.
//
// A handle needs only its slot: reuse from FREE_HEAD, or carve SIZEOF_HANDLE
// from NEXT_HANDLE if the free list is empty. gc_sweep reclaims it like any
// handle (H_NEXT/H_FLAGS only); gc_compact skips TYPE_INT (no payload to
// move). A small INT is not an allocation: no tick, no collection.
// -----------------------------------------------------------------------------
alloc_int_sa:
    ldx #0
    cmp #$80
    bcc _aii_small_ax
    dex                           // $FF: the sign, all the way up
    bcs _aii_small_ax             // (always)
alloc_int_a:
    ldx #0
alloc_int_ax:
    cpx #$20
    bcs _aii_wide                 // 8192..65535: a handle
_aii_small_ax:
    sec                           // the word 4n + 3
    rol
    sta RV
    txa
    rol
    sta RV+1
_aii_shl:
    sec
    rol RV
    rol RV+1
    rts
alloc_int_zbox:
    lda #0
    tax
_aii_wide:
    ldy #0
    sta W2
    stx W2+1
    sty W3
    sty W3+1
    ldx #W2
    bne alloc_int_box             // (always)
alloc_inline_int:
    ldx #W2
    .byte $2C                     // BIT abs: skip the ldx
alloc_int_b0:
    ldx #B0
alloc_int_x:
    // Small — -8192 <= n <= 8191 — is n + $2000 in 0..$3FFF.
    clc
    lda $01,x
    adc #$20
    and #$C0                      // (keeps C)
    bne alloc_int_box
    lda $02,x
    adc #0
    bne alloc_int_box
    lda $03,x
    adc #0
    bne alloc_int_box
    lda $00,x
    sec
    rol
    sta RV
    lda $01,x
    rol
    sta RV+1
    jmp _aii_shl
alloc_int_box:
    stx _aii_src+1                // where the four value bytes are
    jsr _alloc_tick
_aii_check:
    lda FREE_HEAD+1
    bne _aii_ok                   // a free handle: nothing to carve
    ldx #SIZEOF_HANDLE
    ldy #0
    jsr _heap_gap_ge
    bcs _aii_ok
    jsr _alloc_retry
    jmp _aii_check
_aii_ok:
    jsr _handle_take              // RV = the handle
    .errorif H_PTR != 0 || H_SIZE != 2, "alloc_inline_int: the value is H_PTR + H_SIZE"
    ldy #3
_aii_src:
    lda $0014,y                   // (patched: W2 or B0)
    sta (RV),y
    dey
    bpl _aii_src
    lda #TYPE_INT
    ldy #H_TYPE
    sta (RV),y
    rts

// -----------------------------------------------------------------------------
// _alloc_tick — what every allocation starts with: the retry marker cleared,
// and the periodic mark + sweep (no compaction — that is for OOM and `MEM()`)
// when one is due AND the free list is empty.
//
// A collection becomes due 256 allocations after the last one, but it is not
// run while a free handle is left: its only purpose is to give dead handles
// back before the table has to grow, and until the list runs out there is
// nothing to grow for. The counter is held at 1 meanwhile. So the period is
// max(256, handles in the table - live handles): a table that has been
// bigger than the live set (a structure that died) pays for itself in
// collections not run, and the table grows exactly as it did when every
// 256th allocation collected — a handle is carved only with the free list
// empty and less than 256 allocations since the last collection.
//
// The collector clobbers W0..W3 and B0..B7, hence the frame around it.
// _alloc_retry — an allocation did not fit: gc_collect and return for one
// more try, or ERR_OOM if this call has collected already.
// -----------------------------------------------------------------------------
_alloc_tick:
    lda #0
    sta ALLOC_GC_TRIED
    dec GC_COUNTER
    bne _at_rts
    lda FREE_HEAD+1               // (no handle lives in page 0)
    beq _at_collect
    inc GC_COUNTER                // due, but there are handles to take: ask
_at_rts:                          // again at the next allocation
    rts
_at_collect:
    preamble_args(0)
    jsr gc_mark
    jsr gc_sweep
    jmp postamble

_alloc_retry:
    lda ALLOC_GC_TRIED
    beq !+
    jmp panic_oom
!:
    inc ALLOC_GC_TRIED
    preamble_args(0)
    jsr gc_collect
    jmp postamble

// -----------------------------------------------------------------------------
// _heap_gap_ge — is the free gap NEXT_HANDLE - NEXT_DATA at least X (lo) : Y
// (hi) bytes?  out: C = 1 yes, C = 0 no.  clobbers: A, X, Y, RV.
// -----------------------------------------------------------------------------
_heap_gap_ge:
    stx RV
    sty RV+1
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    tax
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    cpx RV
    sbc RV+1
    rts

// -----------------------------------------------------------------------------
// _handle_take — a handle for a new object: the head of the free list, or a
// slot carved from NEXT_HANDLE when the list is empty (the caller has checked
// the room). It is appended to the RESERVED list — whose order is the order
// of allocation, i.e. H_PTR ascending — with H_NEXT = 0 and H_FLAGS = 0.
//   out: RV = the handle. H_PTR / H_SIZE / H_TYPE are the caller's to fill.
//   clobbers: A, Y.
// The list cells are zero-page words, so the links go through them directly;
// the tail of an empty list is RES_ANCHOR, whose H_NEXT is RESERVED_HEAD.
//
// _ht_append (A = 0, RV = a handle that is on neither list): H_NEXT = 0 and
// onto the tail — _relink_to_tail's second half.
// -----------------------------------------------------------------------------
_ht_carve:
    sec
    lda NEXT_HANDLE
    sbc #SIZEOF_HANDLE
    sta NEXT_HANDLE
    sta RV
    lda NEXT_HANDLE+1
    sbc #0
    sta NEXT_HANDLE+1
    sta RV+1
    bne _ht_init                  // (always: no handle lives in page 0)
_handle_take:
    lda FREE_HEAD+1
    beq _ht_carve
    sta RV+1
    lda FREE_HEAD
    sta RV
    ldy #H_NEXT                   // FREE_HEAD = its H_NEXT
    lda (RV),y
    sta FREE_HEAD
    iny
    lda (RV),y
    sta FREE_HEAD+1
_ht_init:
    lda #0
    ldy #H_FLAGS
    sta (RV),y
_ht_append:
    ldy #H_NEXT+1
    sta (RV),y
    dey
    sta (RV),y                    // H_NEXT = 0: it is the last
    lda RV
    sta (RESERVED_TAIL),y         // the old tail (or the anchor) → this one
    iny
    lda RV+1
    sta (RESERVED_TAIL),y
    sta RESERVED_TAIL+1
    lda RV
    sta RESERVED_TAIL
_ht_rts:
    rts

// -----------------------------------------------------------------------------
// _relink_to_tail — move the handle in W0 to the tail of RESERVED.
//
// heap_realloc's slow path: a fresh carve gave the handle the highest H_PTR,
// and gc_compact walks RESERVED in list order relying on H_PTR ascending —
// out of place, the handle's payload would be copied over blocks not yet
// moved.
//
// The list is singly linked, so the handle before W0 is found by a walk from
// the anchor: O(handles before it). Growth is geometric, so this is rare.
//   in:  W0 = the handle. Must be on RESERVED.
//   out: W0 kept, at RESERVED_TAIL.  clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
_relink_to_tail:
    lda W0
    cmp RESERVED_TAIL
    bne !+
    lda W0+1
    cmp RESERVED_TAIL+1
    beq _ht_rts                   // the tail already
!:
    lda #RES_ANCHOR
    ldx #0
_rtt_walk:                        // A:X = a handle (or the anchor) before W0
    sta W2
    stx W2+1
    ldy #H_NEXT+1
    lda (W2),y
    tax
    dey
    lda (W2),y
    cmp W0
    bne _rtt_walk
    cpx W0+1
    bne _rtt_walk
    lda (W0),y                    // (Y = H_NEXT) W2 is the one before: it
    sta (W2),y                    // skips W0 from now on
    iny
    lda (W0),y
    sta (W2),y
    lda W0
    sta RV
    lda W0+1
    sta RV+1
    lda #0
    beq _ht_append                // (always)

// -----------------------------------------------------------------------------
// heap_realloc — resize a boxed object's payload to ALLOC_SIZE bytes, keeping
// the handle address, O_LEN and the payload bytes that still fit.
//
//   in:  RS top    = handle (rooted here; consumed by postamble)
//        ALLOC_SIZE = new payload byte count.
//   out: A = 1: H_PTR / H_SIZE updated, payload[0..old) and O_LEN preserved.
//        A = 0: the heap cannot supply the bytes — nothing changed, no panic.
//               Callers that treat OOM as fatal (lists) jump to panic_oom
//               themselves; EDIT just refuses the keystroke instead of
//               panicking the user's text away.
//
// Smaller: the block is cut where it is (H_SIZE; O_LEN is the caller's to
// set) and that cannot fail — EDIT returns its buffer as the text that way.
// The tail of the topmost block is free at once (NEXT_DATA comes down with
// it, and the block is still the topmost for its next growth); the tail of
// a buried one at the next gc_compact.
//
// Larger, two paths:
//   fast — the object is the topmost data block (H_PTR + H_SIZE == NEXT_DATA):
//          bump NEXT_DATA by the difference. No copy, no GC, the payload does
//          not move. The common case for a buffer or list growing in a loop
//          with nothing allocated above it.
//   slow — a fresh block at NEXT_DATA, header + payload copied across, the
//          handle repointed and moved to the RESERVED tail (ascending H_PTR
//          invariant). The old bytes are orphaned until gc_compact.
// If the one that applies does not fit, gc_collect once and start over:
// compaction may have made the object topmost, so the retry can succeed on
// the fast path with only the delta's worth of room.
//
// An inline INT 0 is a legal "object" here: its H_PTR / H_SIZE read as an
// empty block at address 0, so it takes the slow path, nothing is copied and
// the handle comes back pointing at a fresh block whose O_LEN is ALLOC_SIZE
// (written before the copy, which for any real block puts the old header
// over it) — LOAD turns its placeholders into objects that way (_dld_morph,
// disk.asm) and sets H_TYPE itself.
//
// May run the GC → GATE slot (SYS_HEAP_REALLOC): plugins call it via scall()
// and must re-derive every payload pointer afterwards.
// -----------------------------------------------------------------------------
heap_realloc:
    preamble_args(1)
    lda #0
    sta ALLOC_GC_TRIED
    beq hr_try                    // (always)

hr_fail:
    lda #0
    jmp postamble
hr_oom:
    lda ALLOC_GC_TRIED
    bne hr_fail
    inc ALLOC_GC_TRIED
    jsr gc_collect

hr_try:
    rs_peek(W0)                   // W0 = handle (stable across GC)
    // W2 = H_PTR, W3 = old total (H_SIZE, header included)
    jsr hptr_size_w0_to_w2w3

    // B0:B1 = new total = ALLOC_SIZE + O_HEADER
    clc
    lda ALLOC_SIZE
    adc #O_HEADER
    sta B0
    lda ALLOC_SIZE+1
    adc #0
    sta B1
    bcs hr_fail                   // wider than the address space: GC can't help

    // B2:B3 = delta = new total - old total (two's complement for a cut)
    sec
    lda B0
    sbc W3
    sta B2
    lda B1
    sbc W3+1
    sta B3
    bcs hr_grow
    jsr _hr_topmost               // a cut:
    bne hr_set_size               //   buried — H_SIZE alone
    beq hr_bump                   //   topmost — NEXT_DATA comes down as well
hr_grow:
    ora B2
    beq hr_ok                     // new == old
    jsr _hr_topmost
    bne hr_slow
    // ---- fast path: the gap takes the delta? ----
    ldx B2
    ldy B3
    jsr _heap_gap_ge
    bcc hr_oom                    // (a whole new block would not fit either)
    bcs hr_bump                   // the payload stays where it is

hr_slow:
    ldx B0
    ldy B1
    jsr _heap_gap_ge              // room for the whole new block?
    bcc hr_oom
    // The new block is at NEXT_DATA: O_LEN = ALLOC_SIZE (what an INT 0
    // placeholder, which has no header to bring, is left with), H_PTR, and
    // the destination of the copy.
    .errorif H_PTR != 0 || O_LEN != 0, "heap_realloc: H_PTR and O_LEN are both expected at offset 0"
    ldy #O_LEN+1
    lda ALLOC_SIZE+1
    sta (NEXT_DATA),y
    lda NEXT_DATA+1
    sta (W0),y
    sta GC_DEST+1
    dey
    lda ALLOC_SIZE
    sta (NEXT_DATA),y
    lda NEXT_DATA
    sta (W0),y
    sta GC_DEST
    // Old header + payload (W3 bytes at W2) across. The ranges are disjoint
    // (the new block is above everything), and the header brings O_LEN.
    jsr mem_copy_down             // GC_DEST = the new block + the old total
    // Highest H_PTR now → tail of RESERVED (gc_compact walks it in order).
    jsr _relink_to_tail           // keeps W0
    lda GC_DEST                   // NEXT_DATA = the new block + the old total
    sta NEXT_DATA                 //             (+ the delta, below)
    lda GC_DEST+1
    sta NEXT_DATA+1

hr_bump:                          // NEXT_DATA += delta
    clc
    lda NEXT_DATA
    adc B2
    sta NEXT_DATA
    lda NEXT_DATA+1
    adc B3
    sta NEXT_DATA+1
hr_set_size:
    ldy #H_SIZE
    lda B0
    sta (W0),y
    iny
    lda B1
    sta (W0),y
hr_ok:
    lda #1
    jmp postamble

// _hr_topmost — Z = 1: the block W2 / W3 (address, size) ends at NEXT_DATA,
// i.e. it is the topmost data block. clobbers: A, X.
_hr_topmost:
    clc
    lda W2
    adc W3
    tax
    lda W2+1
    adc W3+1
    cmp NEXT_DATA+1
    bne !+
    cpx NEXT_DATA
!:
    rts
