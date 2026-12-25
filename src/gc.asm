// -----------------------------------------------------------------------------
// gc.asm — mark-sweep-compact garbage collector.
//
// Root set (task.asm task_gc_mark_all, which is gc_mark): the RS of both
// tasks — the running one's live, the resting one's through the RSP in the
// rest image — and the KROOTS slots. RS is the only GC-visible stack.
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
#import "mem.asm"

// -----------------------------------------------------------------------------
// gc_mark (= task_gc_mark_all, task.asm) — set FLAG_MARKED on every handle
// reachable from the roots.
//
// The walk (gc_mark_w3). A container is TUPLE / LIST / DICT / REF / SUB: a
// block of O_LEN, then O_LEN two-byte value words (0 = empty, odd = a small
// INT, which is skipped: defs.asm, "Value words"). The slots of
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
//   clobbers: A, X, Y, W0-W3, B0-B7, GC_END, TB_PTR. No allocation, no
//             frame; the HW stack it uses does not depend on the graph.
// -----------------------------------------------------------------------------

// gc_mark_rs_range — mark from every handle in the RS slots [W0 .. GC_END).
// (task.asm sets W0 / GC_END per task; gc_mark_w3 leaves them alone.)
gc_mark_rs_range:
_gmrr_loop:
    sec
    lda W0
    sbc GC_END
    lda W0+1
    sbc GC_END+1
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

// _gm_visit — mark the root in W3: a handle, 0 (none; no handle lives in
// page 0) or a small INT (an odd word: nothing to mark). The slots of a container are visited by the same steps written out in
// the scan loop (_gm_slot), where a call per slot would cost a fifth of the
// walk.
//   out: C clear = it was unmarked and is a container; C set = nothing more
//        to do (none, marked before, or a leaf).
//   clobbers: A, Y.
_gm_visit:
    lda W3
    lsr
    bcs _gv_rts                      // a small INT: no object (C is set)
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
.errorif FLAG_MARKED != $80 || H_TYPE != H_FLAGS - 1, "gc_mark: bmi tests FLAG_MARKED, dey goes from H_FLAGS to H_TYPE"
.errorif TYPE_LIST != TYPE_TUPLE + 1 || TYPE_DICT != TYPE_TUPLE + 2 || TYPE_SUB != TYPE_REF + 1 || TYPE_REF < TYPE_TUPLE + 3, "gc_mark: the container types are two ranges"
.errorif TYPE_INT > TYPE_TUPLE || TYPE_STR > TYPE_TUPLE, "_gm_slot: the common leaves are below the containers"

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
//   clobbers: A, Y, W1-W3, B0-B7. Preserves X, W0, GC_END.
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
    ldy B3
    jmp _gm_test

_gm_step:                            // OFF -= 2
    ldy B3
    bne !+
    dec B2
    dec W2+1
!:
    dey
    dey
    sty B3
_gm_test:                            // Y = B3, Z from it
    bne _gm_slot
    lda B2
    beq _gm_up                       // OFF = 0: CUR is done
_gm_slot:
    lda (W2),y
    sta W3
    lsr
    bcs _gm_step                     // a small INT (an odd word): no object
    iny
    lda (W2),y
    beq _gm_step                     // an empty slot
    sta W3+1
    ldy #H_FLAGS
    lda (W3),y
    bmi _gm_step                     // marked: seen before (also ends cycles)
    ora #FLAG_MARKED
    sta (W3),y
    dey                              // H_TYPE
    lda (W3),y
    cmp #TYPE_TUPLE
    bcc _gm_step                     // INT, STR, BOOL, NONE: a leaf
    cmp #TYPE_DICT + 1
    bcc _gm_down                     // TUPLE, LIST, DICT
    sbc #TYPE_REF
    cmp #2
    bcs _gm_step                     // not REF or SUB: a leaf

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
    jmp _gm_enter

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
// gc_sweep — walk the reserved list once, splitting it into survivors and
// garbage.
//
//   FLAG_MARKED set   → the mark is cleared (the other flag bits stay) and
//                       the handle stays on RESERVED.
//   FLAG_MARKED clear → the handle is prepended to FREE_HEAD.
//
// The list is rebuilt in place. W1 is the last survivor so far — at first
// RES_ANCHOR, the stand-in whose H_NEXT is RESERVED_HEAD, so the first
// survivor is linked like any other. A survivor that follows a survivor is
// linked to it already: the link is written only after garbage (W2 ≠ 0).
// Data blocks are not reclaimed here — gc_compact does that.
//
//   in:  RESERVED_HEAD, the mark bits.
//   out: RESERVED_HEAD / RESERVED_TAIL = the survivors (0 / RES_ANCHOR when
//        there are none), in their old order; the rest on FREE_HEAD.
//   clobbers: A, X, Y, W0, W1, W2. No allocation, no frame.
// -----------------------------------------------------------------------------
gc_sweep:
    lda #RES_ANCHOR
    sta W1
    lda #0
    sta W1+1
    sta W2                           // the head link is as it should be
    lda RESERVED_HEAD
    ldx RESERVED_HEAD+1
_gs_loop:                            // A:X = the next handle
    sta W0
_gs_hi:
    stx W0+1
    txa
    beq _gs_done                     // (no handle lives in page 0)
    ldy #H_FLAGS
    lda (W0),y
    bpl _gs_free
    and #FLAG_MARKED ^ $FF
    sta (W0),y
    ldy #H_NEXT+1
    lda W2
    beq _gs_linked                   // nothing freed since the last survivor
    txa                              // W1.H_NEXT = this handle
    sta (W1),y
    dey
    lda W0
    sta (W1),y
    iny
    lda #0
    sta W2
_gs_linked:
    stx W1+1
    lda W0
    sta W1
    lda (W0),y                       // on to its H_NEXT
    tax
    dey
    lda (W0),y
    jmp _gs_loop

_gs_free:
    stx W2                           // (non-zero) the next survivor needs its link
    ldy #H_NEXT+1
    lda (W0),y
    pha                              // its H_NEXT is where the walk goes on
    lda FREE_HEAD+1
    sta (W0),y
    stx FREE_HEAD+1
    dey
    lda (W0),y
    tax
    lda FREE_HEAD
    sta (W0),y
    lda W0
    sta FREE_HEAD
    stx W0
    pla
    tax
    jmp _gs_hi

_gs_done:                            // A = 0
    ldy #H_NEXT                      // the last survivor ends the list (the
    sta (W1),y                       // anchor: RESERVED_HEAD = 0)
    iny
    sta (W1),y
    lda W1
    sta RESERVED_TAIL
    lda W1+1
    sta RESERVED_TAIL+1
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
//   in:  RESERVED_HEAD.
//   out: Live handles' H_PTR points into packed region starting at
//        HEAP_BASE; NEXT_DATA = end of packed region.
//   clobbers: A, X, Y, W0, W2, W3, GC_DEST. No allocation, no frame.
// -----------------------------------------------------------------------------
gc_compact:
    lda HEAP_BASE                      // data floor (admiral.asm)
    sta GC_DEST
    lda HEAP_BASE+1
    sta GC_DEST+1
    lda RESERVED_HEAD
    ldx RESERVED_HEAD+1
_gcc_loop:                           // A:X = the next handle
    sta W0
    stx W0+1
    txa
    beq _gcc_done                    // (no handle lives in page 0)

    // Inline ints (TYPE_INT) carry their 32-bit value in H_PTR+H_SIZE and own
    // no heap payload — skip them entirely (no copy, no GC_DEST advance, no
    // H_PTR rewrite, which would corrupt the value).
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _gcc_next

    jsr hptr_size_w0_to_w2w3         // W2 = the block, W3 = its size
    lda W2
    cmp GC_DEST
    bne _gcc_move
    lda W2+1
    cmp GC_DEST+1
    bne _gcc_move
    // In place already (the packed bottom of the heap): only step over it.
    clc
    lda GC_DEST
    adc W3
    sta GC_DEST
    lda GC_DEST+1
    adc W3+1
    sta GC_DEST+1
    bcc _gcc_next                    // (always: the heap ends below $10000)
_gcc_move:
    ldy #H_PTR                       // H_PTR = the new place
    lda GC_DEST
    sta (W0),y
    iny
    lda GC_DEST+1
    sta (W0),y
    jsr mem_copy_down                // GC_DEST += W3
_gcc_next:
    ldy #H_NEXT+1
    lda (W0),y
    tax
    dey
    lda (W0),y
    jmp _gcc_loop

_gcc_done:
    lda GC_DEST
    sta NEXT_DATA
    lda GC_DEST+1
    sta NEXT_DATA+1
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
    jsr tok_cache_clear          // PROTOTYPE: streams that do not run are garbage
    jsr gc_mark
    jsr gc_sweep

    jsr _lex_to_offsets          // no-op without a source
    jsr gc_compact
    jmp _lex_from_offsets
