// -----------------------------------------------------------------------------
// gc.asm — mark-sweep-compact garbage collector.
//
// Root set (task.asm task_gc_mark_all): the RS of every active task, each
// task's wait channel, result channel and console buffer, and the KROOTS
// slots. RS is the only GC-visible stack.
//
// Live handles live on the RESERVED list (appended at tail by alloc, in
// H_PTR-ascending order). Both sweep and compact walk this list in O(N).
// Dead handles live on FREE_HEAD. gc_sweep moves unmarked handles from
// RESERVED to FREE in a single pass.
//
// Marking is a depth-first walk from each root with POINTER REVERSAL
// (Deutsch-Schorr-Waite): no stack, no worklist, no extra byte per object.
// Every live container is entered once and every slot read once, so a run
// costs O(live slots) whatever the shape or the allocation order of the
// graph — garbage is never looked at.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"

// -----------------------------------------------------------------------------
// gc_mark — set FLAG_MARKED on every handle reachable from the roots.
//
// The walk (gc_mark_w3). A container is TUPLE / LIST / DICT / REF / SUB: a
// block of O_LEN, then O_LEN two-byte handle slots (0 = empty). The slots of
// the current container CUR are read from the last one down. A leaf child is
// just marked. An unmarked container child is marked and becomes CUR; the
// way back is kept inside the container we leave:
//
//   the slot we leave through  <- PREV, the handle of CUR's own parent
//   CUR's O_LEN                <- OFF, the byte offset of that slot
//   CUR's length               -> the block's last two bytes, when the block
//                                 has slack (H_SIZE > 2 + 2*O_LEN); bit 0 of
//                                 the saved OFF is set then (offsets are even)
//                              -> nowhere when the block is full: the length
//                                 is (H_SIZE - 2) / 2
//
// (Three words a level, and only two of them are the container's own to
// lend — the slot, whose content is in a register, and O_LEN. The third
// comes from the capacity that H_SIZE records.) When CUR's slots run out,
// the parent's O_LEN and slot get their values back and its scan goes on
// one slot lower.
//
// While a root's walk runs, the containers on the path from the root to CUR
// have a wrong O_LEN and one wrong slot: nothing else may read a container
// during gc_mark (no interrupt handler does). An unused capacity slot can be
// left holding a stale length — the bytes past O_LEN mean nothing.
//
// Statics are never on RESERVED; their FLAG_MARKED stays set from the first
// run on, which is harmless (and no static is a container).
//
//   in:  the roots (task_gc_mark_all).
//   out: FLAG_MARKED on every reachable handle; every block as it was.
//   clobbers: A, X, Y, W0-W3, B0-B7, $0A/$0B, TB_PTR. No allocation, no
//             frame; the HW stack it uses does not depend on the graph.
// -----------------------------------------------------------------------------
gc_mark:
    jmp task_gc_mark_all

// gc_mark_rs_range — mark from every handle in the RS slots [W0 .. ($0A:$0B)).
// (task.asm sets W0 / $0A:$0B per task; gc_mark_w3 leaves them alone.)
gc_mark_rs_range:
_gmrr_loop:
    sec
    lda W0
    sbc $0A
    lda W0+1
    sbc $0B
    bcs _gm_rts                      // W0 >= end
    ldy #0
    lda (W0),y
    sta W3
    iny
    lda (W0),y
    sta W3+1
    jsr gc_mark_w3                   // (0 = an empty root slot)
    clc
    lda W0
    adc #2
    sta W0
    bcc _gmrr_loop
    inc W0+1
    bne _gmrr_loop                   // (always: RS is not in page 0)

// _gm_visit — mark the handle in W3 (0 = none; no handle lives in page 0).
//   out: C clear = it was unmarked and is a container; C set = nothing more
//        to do (none, marked before, or a leaf).
//   clobbers: A, Y.
_gm_visit:
    lda W3+1
    beq _gv_no
    ldy #H_FLAGS
    lda (W3),y
    bmi _gv_no                       // marked: seen before (also ends cycles)
    ora #FLAG_MARKED
    sta (W3),y
    dey                              // H_TYPE
    lda (W3),y
    sec
    sbc #TYPE_TUPLE
    cmp #3
    bcc _gv_rts                      // TUPLE, LIST, DICT
    sbc #TYPE_REF - TYPE_TUPLE
    cmp #2                           // REF, SUB: C clear
    rts
_gv_no:
    sec
_gv_rts:
    rts
.errorif FLAG_MARKED != $80 || H_TYPE != H_FLAGS - 1, "_gm_visit: bmi tests FLAG_MARKED, dey goes from H_FLAGS to H_TYPE"
.errorif TYPE_LIST != TYPE_TUPLE + 1 || TYPE_DICT != TYPE_TUPLE + 2 || TYPE_SUB != TYPE_REF + 1 || TYPE_REF < TYPE_TUPLE + 3, "_gm_visit: the container types are two ranges"

// The walk's registers:
//   W1      CUR   the container being scanned (handle)
//   B6:B7   its block
//   B2:B3   OFF   byte offset in the block of the slot being read (hi:lo);
//                 slots are at 2, 4, .. 2*O_LEN, so 0 = all of them read
//   W2      the block, its high byte raised by B2: (W2),y with Y = B3 is
//           the slot (also _gm_tailp's pointer)
//   W3      the child / the handle being visited
//   B0:B1   PREV  CUR's parent (B1 = 0: CUR is the root)
//   B4:B5   scratch: capacity and length

// _gm_base — B6:B7 = CUR's block. Out: Y = 0.
_gm_base:
    ldy #H_PTR+1
    lda (W1),y
    sta B7
    dey
    lda (W1),y
    sta B6
    rts
.errorif H_PTR != 0, "_gm_base leaves Y = 0"

// _gm_ptr — W2 for the slot at OFF.
_gm_ptr:
    lda B6
    sta W2
    clc
    lda B7
    adc B2
    sta W2+1
_gm_rts:
    rts

// _gm_cap — B4:B5 = (H_SIZE - 2) / 2: the slots CUR's block has room for.
// Out: Y = 0.
_gm_cap:
    ldy #H_SIZE
    clc
    lda (W1),y
    sbc #O_HEADER - 1
    sta B4
    iny
    lda (W1),y
    sbc #0
    lsr
    sta B5
    ror B4
    ldy #0
    rts

// _gm_tailp — W2 = block + 2 * B4:B5: the last slot the block has room for
// (not one of CUR's when there is slack). Out: Y = 0.
_gm_tailp:
    lda B4
    asl
    sta W2
    lda B5
    rol
    sta W2+1
    clc
    lda W2
    adc B6
    sta W2
    lda W2+1
    adc B7
    sta W2+1
    ldy #0
    rts
.errorif O_HEADER != 2 || O_LEN != 0, "gc_mark: slot n is at offset 2n + 2, the capacity slot at 2 * capacity"

// -----------------------------------------------------------------------------
// gc_mark_w3 — mark everything reachable from the handle in W3 (0 = none).
//   clobbers: A, Y, W1-W3, B0-B7. Preserves X, W0, $0A/$0B.
// -----------------------------------------------------------------------------
gc_mark_w3:
    lda #0
    sta B1                           // the root has no parent
    jsr _gm_visit
    bcs _gm_rts

_gm_enter:                           // W3 = a container, just marked
    lda W3
    sta W1
    lda W3+1
    sta W1+1
    jsr _gm_base
    lda (B6),y
    asl
    sta B3
    iny
    lda (B6),y
    rol
    sta B2                           // OFF = 2 * O_LEN: the last slot
    jsr _gm_ptr

_gm_scan:
    ldy B3
    bne _gm_slot
    lda B2
    beq _gm_up                       // OFF = 0: CUR is done
_gm_slot:
    lda (W2),y
    sta W3
    iny
    lda (W2),y
    sta W3+1
    jsr _gm_visit
    bcc _gm_down
_gm_step:                            // OFF -= 2
    lda B3
    bne !+
    dec B2
    dec W2+1
!:
    dec B3
    dec B3
    jmp _gm_scan

    // --- Down: into the container in W3. --------------------------------
_gm_down:
    ldy B3
    lda B0
    sta (W2),y
    iny
    lda B1
    sta (W2),y                       // the slot keeps PREV
    jsr _gm_cap                      // Y = 0
    lda (B6),y
    cmp B4
    bne _gm_park
    iny
    lda (B6),y
    dey
    cmp B5
    beq _gm_full                     // no slack: the length is the capacity
_gm_park:
    jsr _gm_tailp                    // Y = 0
    lda (B6),y
    sta (W2),y
    iny
    lda (B6),y
    sta (W2),y                       // the unused last slot keeps the length
    inc B3                           // … and bit 0 of the saved OFF says so
_gm_full:
    ldy #0
    lda B3
    sta (B6),y
    iny
    lda B2
    sta (B6),y                       // O_LEN keeps OFF
    lda W1
    sta B0
    lda W1+1
    sta B1                           // PREV = CUR
    bne _gm_enter                    // (always)

    // --- Up: CUR is done; back to its parent, if it has one. -------------
_gm_up:
    lda B1
    bne !+
    rts
!:
    lda W1
    sta W3
    lda W1+1
    sta W3+1                         // W3 = the child we come back from
    lda B0
    sta W1
    lda B1
    sta W1+1                         // CUR = the parent
    jsr _gm_base                     // Y = 0
    lda (B6),y
    sta B3
    iny
    lda (B6),y
    sta B2                           // OFF, bit 0 = the length was parked
    jsr _gm_cap                      // B4:B5 = the length of a full block; Y = 0
    lsr B3
    bcc !+
    jsr _gm_tailp
    lda (W2),y
    sta B4
    iny
    lda (W2),y
    sta B5
    dey
!:
    asl B3                           // OFF without the bit
    lda B4
    sta (B6),y
    iny
    lda B5
    sta (B6),y                       // O_LEN is the length again
    jsr _gm_ptr
    ldy B3
    lda (W2),y
    sta B0
    lda W3
    sta (W2),y
    iny
    lda (W2),y
    sta B1                           // PREV = what the slot kept
    lda W3+1
    sta (W2),y                       // the slot is the child again
    jmp _gm_step

// -----------------------------------------------------------------------------
// gc_sweep — walk the reserved list once, splitting into survivors and garbage.
//
// For each handle:
//   - FLAG_MARKED set → clear the mark bit, keep in reserved list.
//   - FLAG_MARKED clear → prepend onto FREE_HEAD.
//
// The reserved list is rebuilt in place via a "previous survivor" pointer
// (W1). Garbage handles are unlinked by simply not being linked from the
// previous survivor. After the walk, the last survivor (W1) gets H_NEXT=0
// as the new tail terminator.
//
// Data payloads are NOT reclaimed here — compact does that.
//
// Leaf helper contract:
//   in:  RESERVED_HEAD, handle mark bits.
//   out: RESERVED_HEAD/TAIL point to the survivor list (or 0/0 if none).
//        FREE_HEAD has unmarked handles prepended.
//        Survivors' FLAG_MARKED cleared; other flag bits preserved.
//   clobbers: A, Y, W0-W3. No allocation, no V4' sub-calls.
// -----------------------------------------------------------------------------
gc_sweep:
    // W0 = iterator, starts at RESERVED_HEAD.
    // W1 = previous survivor (0 means "no survivor yet").
    // W2 = first survivor (buffered for RESERVED_HEAD write at end).
    lda RESERVED_HEAD
    sta W0
    lda RESERVED_HEAD+1
    sta W0+1
    lda #0
    sta W1
    sta W1+1
    sta W2
    sta W2+1

gc_sweep_loop:
    // If iterator is null → done.
    lda W0
    ora W0+1
    beq gc_sweep_done

    // Save next = W0.H_NEXT into W3 before we possibly mutate it.
    ldy #H_NEXT
    lda (W0),y
    sta W3
    iny
    lda (W0),y
    sta W3+1

    // Inspect FLAG_MARKED.
    ldy #H_FLAGS
    lda (W0),y
    bpl gc_sweep_free            // bit 7 clear → unmarked → free it

    // Survivor: clear mark bit, preserve others.
    and #FLAG_MARKED ^ $FF       // ≡ #$7F
    sta (W0),y

    // Link into rebuilt reserved list.
    lda W1
    ora W1+1
    bne gc_sweep_have_prev
    // First survivor — remember for RESERVED_HEAD.
    lda W0
    sta W2
    lda W0+1
    sta W2+1
    jmp gc_sweep_set_prev
gc_sweep_have_prev:
    // W1.H_NEXT = W0
    ldy #H_NEXT
    lda W0
    sta (W1),y
    iny
    lda W0+1
    sta (W1),y
gc_sweep_set_prev:
    lda W0
    sta W1
    lda W0+1
    sta W1+1
    jmp gc_sweep_advance

gc_sweep_free:
    // Garbage — prepend onto FREE_HEAD.
    // W0.H_NEXT = FREE_HEAD
    ldy #H_NEXT
    lda FREE_HEAD
    sta (W0),y
    iny
    lda FREE_HEAD+1
    sta (W0),y
    // FREE_HEAD = W0
    lda W0
    sta FREE_HEAD
    lda W0+1
    sta FREE_HEAD+1

gc_sweep_advance:
    lda W3
    sta W0
    lda W3+1
    sta W0+1
    jmp gc_sweep_loop

gc_sweep_done:
    // RESERVED_HEAD = first survivor (W2; 0 if no survivors).
    lda W2
    sta RESERVED_HEAD
    lda W2+1
    sta RESERVED_HEAD+1
    // RESERVED_TAIL = last survivor (W1; 0 if no survivors).
    lda W1
    sta RESERVED_TAIL
    lda W1+1
    sta RESERVED_TAIL+1
    // Terminate rebuilt list: W1.H_NEXT = 0 (only if we had at least one).
    lda W1
    ora W1+1
    beq !+
    lda #0
    ldy #H_NEXT
    sta (W1),y
    iny
    sta (W1),y
!:
    rts

// -----------------------------------------------------------------------------
// gc_compact — slide live heap data down to eliminate gaps from freed objects.
//
// Walks the reserved list (already in H_PTR-ascending order). For each handle:
// copy H_SIZE bytes from H_PTR down to GC_DEST, update H_PTR, advance GC_DEST.
// Finally NEXT_DATA = GC_DEST.
//
// O(N) — no sort, no find-min. Relies on the alloc-appends-to-tail invariant
// that keeps the list in H_PTR order.
//
// Leaf helper contract:
//   in:  RESERVED_HEAD.
//   out: Live handles' H_PTR points into packed region starting at
//        HEAP_BASE; NEXT_DATA = end of packed region.
//   clobbers: A, Y, W0-W3, GC_DEST. No alloc, no V4' sub-calls.
// -----------------------------------------------------------------------------
gc_compact:
    lda HEAP_BASE                      // data floor (admiral.asm)
    sta GC_DEST
    lda HEAP_BASE+1
    sta GC_DEST+1

    lda RESERVED_HEAD
    sta W0
    lda RESERVED_HEAD+1
    sta W0+1

gc_compact_loop:
    lda W0
    ora W0+1
    beq gc_compact_done

    // Inline ints (TYPE_INT) carry their 32-bit value in H_PTR+H_SIZE and own
    // no heap payload — skip them entirely (no copy, no GC_DEST advance, no
    // H_PTR rewrite, which would corrupt the value).
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq gc_compact_advance


    // W2 = source = W0.H_PTR
    jsr hptr_size_w0_to_w2w3     // … and W3 = size = W0.H_SIZE

    // W0.H_PTR = GC_DEST (new position)
    ldy #H_PTR
    lda GC_DEST
    sta (W0),y
    iny
    lda GC_DEST+1
    sta (W0),y

    // Shortcut: source == dest → no bytes to move, just bump GC_DEST.
    lda W2
    cmp GC_DEST
    bne gc_compact_do_move
    lda W2+1
    cmp GC_DEST+1
    bne gc_compact_do_move

    clc
    lda GC_DEST
    adc W3
    sta GC_DEST
    lda GC_DEST+1
    adc W3+1
    sta GC_DEST+1
    jmp gc_compact_advance

gc_compact_do_move:
    jsr mem_copy_down            // mutates W2, GC_DEST forward; W3 → 0

gc_compact_advance:
    // W0 = W0.H_NEXT (reuse W1 as scratch for the byte transpose).
    ldy #H_NEXT
    lda (W0),y
    sta W1
    iny
    lda (W0),y
    sta W0+1
    lda W1
    sta W0
    jmp gc_compact_loop

gc_compact_done:
    lda GC_DEST
    sta NEXT_DATA
    lda GC_DEST+1
    sta NEXT_DATA+1
    rts

// -----------------------------------------------------------------------------
// mem_copy_down — forward copy of W3 bytes from (W2) to (GC_DEST). Shared
// primitive: used by `gc_compact` (where it slides live data down to close
// gaps), by `screen_scroll_up` (where it slides 24 rows up by one row,
// also a downward-address copy) and by con_service (disjoint ranges).
//
// Page-loop pattern: Y indexes within the current 256-byte page; X counts
// whole pages (W3+1), then remainder (W3). Only the high bytes of the
// pointers get bumped (once per page).
//
// Forward copy is safe ONLY when source > dest or the ranges are disjoint
// (no aliasing of unread bytes). Every caller satisfies this — there is no
// general "memmove" here; the name reflects the direction.
//
// Side effects:
//   - GC_DEST is advanced to dest + W3 (caller's next-iteration anchor).
//   - W2's low byte is unchanged, W2+1 is advanced by (W3+1). Since compact
//     reloads W2 from the next handle, this is harmless.
//   - W3 is PRESERVED (read-only). Better register discipline than the
//     previous implementation.
// -----------------------------------------------------------------------------
mem_copy_down:
    ldy #0
    ldx W3+1                 // page count
    beq _gmm_tail
_gmm_page:
    lda (W2),y
    sta (GC_DEST),y
    iny
    bne _gmm_page            // Y wraps 0→0 exits the page
    inc W2+1
    inc GC_DEST+1
    dex
    bne _gmm_page
_gmm_tail:
    ldx W3                   // remainder (low byte)
    beq _gmm_fixup
_gmm_tail_loop:
    lda (W2),y
    sta (GC_DEST),y
    iny
    dex
    bne _gmm_tail_loop
_gmm_fixup:
    // Advance GC_DEST low byte by Y (the tail index). Pages already bumped
    // GC_DEST+1 one step per page, so we only add the in-page offset here.
    tya
    clc
    adc GC_DEST
    sta GC_DEST
    bcc !+
    inc GC_DEST+1
!:
    rts

// -----------------------------------------------------------------------------
// mem_copy_up — W3 bytes from (W2) to (GC_DEST), the last byte first: the
// copy for a destination above its source in the same block (array_insert
// opening a gap). The mirror of mem_copy_down: the partial page at the top
// first, then whole pages downwards.
//   out: W2+1 and GC_DEST+1 are one less than they were; the low bytes and
//        W3 are kept.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
mem_copy_up:
    clc
    lda W2+1
    adc W3+1
    sta W2+1
    clc
    lda GC_DEST+1
    adc W3+1
    sta GC_DEST+1                // both at the last, partial page
    ldx W3+1
    inx                          // pages to do, that one included
    ldy W3
    beq _mcu_page
_mcu_byte:
    dey
    lda (W2),y
    sta (GC_DEST),y
    tya
    bne _mcu_byte
_mcu_page:
    dec W2+1
    dec GC_DEST+1
    dex
    bne _mcu_byte                // a whole page: Y = 0 wraps to 255
    rts

// -----------------------------------------------------------------------------
// mem_zero_w2 — zero ALLOC_SIZE bytes at (W2): whole pages first, then the
// tail. clobbers: A, X, Y, W2+1.
// -----------------------------------------------------------------------------
mem_zero_w2:
    lda #0
    tay
    ldx ALLOC_SIZE+1
    beq _mz_tail
_mz_page:
    sta (W2),y
    iny
    bne _mz_page
    inc W2+1
    dex
    bne _mz_page
_mz_tail:
    ldy ALLOC_SIZE
    beq _mz_done
_mz_tail_loop:
    dey
    sta (W2),y
    bne _mz_tail_loop
_mz_done:
    rts

// -----------------------------------------------------------------------------
// gc_collect — full mark + sweep + compact cycle.
//
// Around `gc_compact` we bracket with `_lex_to_offsets` / `_lex_from_offsets`
// so the active lexer state survives a payload relocation. The pointer
// fields LEX_PTR / LEX_END / LEX_TOKEN_* are the only program state that
// holds raw addresses into a heap payload; every other pointer in the
// program is either a handle (which never moves) or accessed via H_PTR
// re-deref on demand. If LEX_SRC_HANDLE is null (no active lex, or the
// fixture-style place_str source not in the GC'd heap) we skip the rebase —
// it's a no-op.
// -----------------------------------------------------------------------------
gc_collect:
    jsr gc_mark
    jsr gc_sweep

    jsr _lex_to_offsets          // no-op without a source
    jsr gc_compact
    jmp _lex_from_offsets
