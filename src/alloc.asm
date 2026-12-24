// -----------------------------------------------------------------------------
// Bump-and-free allocator with live + free handle lists.
//
// Handle table grows DOWN from HEAP_HANDLE_START.
// Data heap   grows UP   from HEAP_BASE (first page above the kernel).
//
// Each allocated handle is on exactly one list:
//   - RESERVED list (live) — chained via H_NEXT, head RESERVED_HEAD, tail
//     RESERVED_TAIL. Alloc appends new/reused handles at the tail, so the
//     list is always in H_PTR-ascending order (data grows up monotonically).
//     gc_sweep and gc_compact both walk this list in O(N).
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
//     come back untouched — as they did when every allocation built a frame
//     (760 cycles of the ~1 000 an allocation cost). Only the two paths that
//     run the collector, which uses the W/B file, build one: the periodic
//     mark + sweep (_alloc_tick) and the out-of-memory retry (_alloc_retry).
//
// OOM-triggered GC retry: on the first failed OOM check within a single alloc
// call, we invoke gc_collect once and re-run the check. If the second check
// also fails, we store ERR_OOM in ERROR_CODE and jump to error_handler —
// alloc never returns on OOM.
//
// OOM policy: before advancing any state, verify that the heap can fit the
// requested payload, plus a handle slot if one must be carved:
//     need_data   = ALLOC_SIZE + O_HEADER
//     need_handle = SIZEOF_HANDLE if FREE_HEAD == 0 else 0
//     need        = need_data + need_handle
//     NEXT_HANDLE - NEXT_DATA  >=  need
// If any of the 16-bit additions carry out, the request is already wider than
// the address space and we trap without computing the gap.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// alloc_init — reset allocator pointers, free list, and reserved list.
// -----------------------------------------------------------------------------
alloc_init:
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
    sta RESERVED_TAIL
    sta RESERVED_TAIL+1
    sta GC_COUNTER
    rts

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
//   clobbers: A, X, Y.
//
// No frame: the allocators work in A/X/Y, RV and the allocator's own cells,
// so W0..W3 / B0..B7 come back untouched, as they did when a V4' frame saved
// them. The collector does use the register file; its two calls — the
// periodic mark+sweep and the gc_collect of an OOM retry — are the only
// frames (_alloc_tick, _alloc_retry), once in 256 allocations.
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
// alloc_inline_int — allocate a TYPE_INT handle whose 32-bit value lives INLINE
// in H_PTR (low 16 bits) + H_SIZE (high 16 bits). No data-heap payload is
// carved and no O_LEN header is written, so NEXT_DATA is untouched.
//
//   in:  W2 = value low 16 bits, W3 = value high 16 bits (alloc_inline_int)
//        B0..B3 = the value, little-endian                (alloc_int_b0)
//        X = the ZP address of the four value bytes       (alloc_int_x)
//   out: RV = new handle. OOM is a fatal panic, not a return value.
//   clobbers: A, X, Y. No frame (see alloc): the value stays where it is.
//
// Only a handle slot is needed: reuse from FREE_HEAD, or carve SIZEOF_HANDLE
// from NEXT_HANDLE if the free list is empty. gc_sweep reclaims it like any
// handle (H_NEXT/H_FLAGS only); gc_compact skips TYPE_INT (no payload to move).
// -----------------------------------------------------------------------------
// alloc_int_a / alloc_int_ax — RV = a new INT 0..255 from A / 0..65535 from
// A:X (lo:hi): a length, a count, a byte read. clobbers: A, X, Y, W2, W3.
// alloc_int_sa — the same from a signed byte in A (-128..127).
alloc_int_sa:
    ldx #0
    cmp #$80
    bcc alloc_int_ax
    dex                           // $FF: the sign, all the way up
    sta W2
    stx W2+1
    stx W3
    stx W3+1
    bne alloc_inline_int          // always
alloc_int_a:
    ldx #0
alloc_int_ax:
    sta W2
    stx W2+1
    lda #0
    sta W3
    sta W3+1
    beq alloc_inline_int          // always
alloc_int_b0:
    ldx #B0
    .byte $2C                     // BIT abs: skip the ldx
alloc_inline_int:
    ldx #W2
alloc_int_x:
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
// and on every 256th call a mark+sweep (no compact — that is for OOM and
// `MEM()`), which keeps the handle peak close to the live set. The collector
// clobbers W0..W3 and B0..B7, hence the frame around it.
// _alloc_retry — an allocation did not fit: gc_collect and return for one
// more try, or ERR_OOM if this call has collected already.
// -----------------------------------------------------------------------------
_alloc_tick:
    lda #0
    sta ALLOC_GC_TRIED
    dec GC_COUNTER
    bne _at_rts
    preamble_args(0, 0)
    jsr gc_mark
    jsr gc_sweep
    jmp postamble

_alloc_retry:
    lda ALLOC_GC_TRIED
    beq !+
    jmp panic_oom
!:
    inc ALLOC_GC_TRIED
    preamble_args(0, 0)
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
_at_rts:
    rts

// -----------------------------------------------------------------------------
// _handle_take — a handle for a new object: the head of the free list, or a
// slot carved from NEXT_HANDLE when the list is empty (the caller has checked
// the room). It is appended to the RESERVED list — whose order is the order
// of allocation, i.e. H_PTR ascending — with H_NEXT = 0 and H_FLAGS = 0.
//   out: RV = the handle. H_PTR / H_SIZE / H_TYPE are the caller's to fill.
//   clobbers: A, Y.
// The list cells are zero-page words, so the links go through them directly.
// -----------------------------------------------------------------------------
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
    jmp _ht_init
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
_ht_init:
    lda #0
    ldy #H_FLAGS
    sta (RV),y
    ldy #H_NEXT
    sta (RV),y
    iny
    sta (RV),y
    lda RESERVED_TAIL+1
    bne _ht_link
    lda RV                        // an empty list: this is its head too
    sta RESERVED_HEAD
    lda RV+1
    sta RESERVED_HEAD+1
    bne _ht_tail                  // always
_ht_link:
    dey                           // Y = H_NEXT: old tail → the new handle
    lda RV
    sta (RESERVED_TAIL),y
    iny
    lda RV+1
    sta (RESERVED_TAIL),y
_ht_tail:
    lda RV
    sta RESERVED_TAIL
    lda RV+1
    sta RESERVED_TAIL+1
    rts

// -----------------------------------------------------------------------------
// _heap_carve_try — try to bump NEXT_DATA by ALLOC_SIZE + O_HEADER without
// carving a handle. Shared by heap_carve_payload (which panics on OOM) and
// heap_realloc (which reports it).
//
//   in:  ALLOC_SIZE (word)
//   out: C=1: RV = new object base, O_LEN = ALLOC_SIZE written there,
//             NEXT_DATA bumped past it.
//        C=0: not enough room (or the request overflows 16 bits); nothing
//             changed.
//   clobbers: A, Y, W0, W1. W2/W3 preserved — heap_realloc relies on it.
// -----------------------------------------------------------------------------
_heap_carve_try:
    // W1 = need = ALLOC_SIZE + O_HEADER (16-bit)
    clc
    lda ALLOC_SIZE
    adc #O_HEADER
    sta W1
    lda ALLOC_SIZE+1
    adc #0
    sta W1+1
    bcs _hct_fail

    // W0 = gap = NEXT_HANDLE - NEXT_DATA
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    sta W0
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    sta W0+1

    // fail if gap < need
    sec
    lda W0
    sbc W1
    lda W0+1
    sbc W1+1
    bcc _hct_fail

    // RV = NEXT_DATA (object header address).
    lda NEXT_DATA
    sta RV
    lda NEXT_DATA+1
    sta RV+1

    // Write O_LEN = ALLOC_SIZE at NEXT_DATA. Callers may overwrite.
    ldy #O_LEN
    lda ALLOC_SIZE
    sta (NEXT_DATA),y
    iny
    lda ALLOC_SIZE+1
    sta (NEXT_DATA),y

    // NEXT_DATA += need.
    clc
    lda NEXT_DATA
    adc W1
    sta NEXT_DATA
    lda NEXT_DATA+1
    adc W1+1
    sta NEXT_DATA+1
    sec
    rts
_hct_fail:
    clc
    rts

// -----------------------------------------------------------------------------
// heap_carve_payload — bump NEXT_DATA by ALLOC_SIZE + O_HEADER without carving
// a handle. Used by disk_morph_w0 to give an existing handle a fresh payload
// area of a new type/size. The old payload bytes become orphaned and are
// squeezed out by the next gc_compact.
//
//   in:  ALLOC_SIZE (word) preset by caller
//   out: RV = new object base address (where O_LEN is written; payload starts
//        at RV + O_HEADER). On OOM: gc_collect retry once, then panic.
//
// Side effects:
//   - Writes O_LEN = ALLOC_SIZE at the new object base (caller may overwrite).
//   - Bumps NEXT_DATA by ALLOC_SIZE + O_HEADER.
//   - Does NOT touch the reserved or free handle lists.
//
// Note: callers that root a handle that points at the current heap data must
// re-read its H_PTR after this call — gc_collect during the retry path may
// have moved live payloads via compact.
// -----------------------------------------------------------------------------
heap_carve_payload:
    preamble_args(0, 0)
    lda #0
    sta ALLOC_GC_TRIED
hcp_try:
    jsr _heap_carve_try
    bcs hcp_done
    lda ALLOC_GC_TRIED
    bne hcp_really_oom
    inc ALLOC_GC_TRIED
    jsr gc_collect
    jmp hcp_try
hcp_really_oom:
    jmp panic_oom
hcp_done:
    jmp postamble

// -----------------------------------------------------------------------------
// heap_realloc — resize a boxed object's payload to ALLOC_SIZE bytes, keeping
// the handle address, O_LEN and the payload bytes that still fit.
//
//   in:  RS top    = handle (rooted here; consumed by postamble)
//        ALLOC_SIZE = new payload byte count. A smaller one cuts the block
//                     where it is (H_SIZE only: the tail is free at the next
//                     gc_compact; O_LEN is the caller's to set) and cannot
//                     fail — EDIT returns its buffer as the text that way.
//   out: A = 1: H_PTR / H_SIZE updated, payload[0..old) and O_LEN preserved.
//        A = 0: the heap cannot supply the bytes — nothing changed, no panic.
//               Callers that treat OOM as fatal (lists) jump to panic_oom
//               themselves; EDIT just refuses the keystroke instead of
//               panicking the user's text away.
//
// Two paths:
//   fast — the object is the topmost data block (H_PTR + H_SIZE == NEXT_DATA):
//          bump NEXT_DATA by the difference. No copy, no GC, the payload does
//          not move. The common case for a buffer or list growing in a loop
//          with nothing allocated above it.
//   slow — carve a fresh area at NEXT_DATA, copy header + payload across,
//          repoint the handle and move it to the RESERVED tail (ascending
//          H_PTR invariant). The old bytes are orphaned until gc_compact.
// If neither fits, gc_collect once and try both again: compaction may have
// made the object topmost, so the retry can succeed on the fast path with
// only the delta's worth of room.
//
// May run the GC → GATE slot (SYS_HEAP_REALLOC): plugins call it via scall()
// and must re-derive every payload pointer afterwards.
// -----------------------------------------------------------------------------
heap_realloc:
    preamble_args(1, 0)
    lda #0
    sta ALLOC_GC_TRIED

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
    bcc !+
    jmp hr_fail                   // wider than the address space: GC can't help
!:

    // B2:B3 = delta = new total - old total
    sec
    lda B0
    sbc W3
    sta B2
    lda B1
    sbc W3+1
    sta B3
    bcc hr_set_size               // new < old: cut (W0 = the handle)
    ora B2
    beq hr_ok                     // new == old

    // ---- fast path: topmost block? H_PTR + H_SIZE == NEXT_DATA ----
    clc
    lda W2
    adc W3
    sta W1
    lda W2+1
    adc W3+1
    sta W1+1
    lda W1
    cmp NEXT_DATA
    bne hr_slow
    lda W1+1
    cmp NEXT_DATA+1
    bne hr_slow
    // gap = NEXT_HANDLE - NEXT_DATA >= delta?
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    sta W1
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    sta W1+1
    sec
    lda W1
    sbc B2
    lda W1+1
    sbc B3
    bcc hr_slow                   // no headroom in place; carving fails too → GC retry
    // NEXT_DATA += delta; the payload stays where it is.
    clc
    lda NEXT_DATA
    adc B2
    sta NEXT_DATA
    lda NEXT_DATA+1
    adc B3
    sta NEXT_DATA+1
    jmp hr_set_size

hr_slow:
    jsr _heap_carve_try           // RV = new base (clobbers W0/W1, keeps W2/W3)
    bcc hr_oom
    // Copy old header + payload (W3 bytes) from W2 to RV. Regions are
    // disjoint (new area is above NEXT_DATA), so the forward copy is safe.
    // Copying the header carries O_LEN over unchanged.
    lda RV
    sta GC_DEST
    lda RV+1
    sta GC_DEST+1
    jsr mem_copy_down
    rs_peek(W0)
    ldy #H_PTR
    lda RV
    sta (W0),y
    iny
    lda RV+1
    sta (W0),y
    // Highest H_PTR now → tail of RESERVED (gc_compact walks it in order).
    jsr _relink_to_tail           // keeps W0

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

hr_oom:
    lda ALLOC_GC_TRIED
    bne hr_fail
    inc ALLOC_GC_TRIED
    jsr gc_collect
    jmp hr_try
hr_fail:
    lda #0
    jmp postamble

// -----------------------------------------------------------------------------
// _relink_to_tail — move handle at W0 to the tail of RESERVED.
//
// Used by `heap_realloc` (slow path) and `disk_morph_w0` after a fresh
// carve reassigns a handle's H_PTR to a higher address: gc_compact walks
// RESERVED in list order and relies on H_PTR being ascending. A carve always
// lands at NEXT_DATA (the highest address), so the regrown handle belongs at
// the tail to keep the invariant intact.
//
// Without this relink, compact would copy a handle's payload over data
// belonging to handles that haven't been processed yet — silently corrupting
// the heap.
//
// Leaf-helper contract:
//   in:  W0 = handle to relink. Must already be on RESERVED.
//   out: handle is at RESERVED_TAIL; HEAD/TAIL/H_NEXT links updated.
//   clobbers: A, Y, W2, W3 (W0 / W1 preserved)
// -----------------------------------------------------------------------------
_relink_to_tail:
    // Already tail? No-op.
    lda W0
    cmp RESERVED_TAIL
    bne _rtt_unlink
    lda W0+1
    cmp RESERVED_TAIL+1
    beq _rtt_done

_rtt_unlink:
    // Is W0 the HEAD?
    lda W0
    cmp RESERVED_HEAD
    bne _rtt_walk_setup
    lda W0+1
    cmp RESERVED_HEAD+1
    bne _rtt_walk_setup

    // HEAD: RESERVED_HEAD = W0.H_NEXT
    ldy #H_NEXT
    lda (W0),y
    sta RESERVED_HEAD
    iny
    lda (W0),y
    sta RESERVED_HEAD+1
    jmp _rtt_append

_rtt_walk_setup:
    lda RESERVED_HEAD
    sta W2
    lda RESERVED_HEAD+1
    sta W2+1

_rtt_walk:
    // W3 = W2.H_NEXT
    ldy #H_NEXT
    lda (W2),y
    sta W3
    iny
    lda (W2),y
    sta W3+1

    // W3 == W0? Found predecessor.
    lda W3
    cmp W0
    bne _rtt_advance
    lda W3+1
    cmp W0+1
    bne _rtt_advance

    // Unlink: W2.H_NEXT = W0.H_NEXT
    ldy #H_NEXT
    lda (W0),y
    sta (W2),y
    iny
    lda (W0),y
    sta (W2),y
    jmp _rtt_append

_rtt_advance:
    lda W3
    sta W2
    lda W3+1
    sta W2+1
    jmp _rtt_walk

_rtt_append:
    // RESERVED_TAIL.H_NEXT = W0
    lda RESERVED_TAIL
    sta W2
    lda RESERVED_TAIL+1
    sta W2+1
    ldy #H_NEXT
    lda W0
    sta (W2),y
    iny
    lda W0+1
    sta (W2),y

    // W0.H_NEXT = 0
    lda #0
    ldy #H_NEXT
    sta (W0),y
    iny
    sta (W0),y

    // RESERVED_TAIL = W0
    lda W0
    sta RESERVED_TAIL
    lda W0+1
    sta RESERVED_TAIL+1

_rtt_done:
    rts
