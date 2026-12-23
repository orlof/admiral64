// -----------------------------------------------------------------------------
// array.asm — generic resizable handle-array container.
//
// Three types share this substrate:
//   TYPE_TUPLE — immutable, no growth, no public mutators
//   TYPE_LIST  — mutable, grows on overflow
//   TYPE_DICT  — sorted array of (key, value) 2-tuples; binary-searched
//
// All three have the same payload layout:
//   - O_LEN        = element count (NOT byte count)
//   - payload      = N consecutive 16-bit handle pointers
//   - capacity     = (H_SIZE - O_HEADER) / 2 elements ≥ O_LEN
//
// For mutable types, capacity ≥ O_LEN provides slack so append doesn't
// reallocate every call. Growth strategy: double, with a floor of 4 elements
// (8 bytes of payload).
//
// Co-located labels alias each operation under per-type names so callers can
// use whichever name reads best, with zero indirection cost:
//
//     array_get:
//     tuple_get:
//     list_get:
//         ... one body ...
//
// Type-specific allocators (`tuple_alloc`, `list_alloc`, `dict_alloc`) all
// call `_array_alloc_init` for the shared "alloc + zero + fix O_LEN" path.
//
// GC tracing of children lives in `_gc_trace_array` in gc.asm — also generic.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// _array_alloc_init / _array_alloc_init_w — internal: allocate a container
// handle with N null slots. One body, two entries.
//
// Must be called from a V4'-wrapped body — caller's preamble has saved W/B.
//
//   _array_alloc_init:   in: A = N (0..255), X = type tag. Leaves B0 = N.
//   _array_alloc_init_w: in: B0:B1 = N (0..32767), X = type tag.
//   _aai_ay:             in: A:Y = N (lo:hi), X = type tag. No B register
//                        (builtin_range); ALLOC_SIZE is left = 2 * N.
//   out: RV = new handle. Object's O_LEN = N. Payload zeroed.
//   clobbers: A, X, Y, W2. (B1..B7 and W0, W1, W3 are untouched.)
//
// Caller MUST rs_push(RV) before any further allocating jsr.
// -----------------------------------------------------------------------------
_array_alloc_init:
    sta B0                       // callers read N back from B0
    ldy #0
    beq _aai_ay                  // always
_array_alloc_init_w:
    lda B0
    ldy B1
_aai_ay:                         // A:Y = N
    stx ALLOC_TYPE
    asl                          // 2*N = payload bytes
    sta ALLOC_SIZE
    tya
    rol
    sta ALLOC_SIZE+1
    jsr alloc                    // → handle in RV; ALLOC_SIZE is left as set

    ldy #H_PTR
    lda (RV),y
    sta W2
    iny
    lda (RV),y
    sta W2+1                     // W2 = object header address

    // alloc wrote O_LEN = ALLOC_SIZE (byte count). Containers want O_LEN as
    // element count — halve it in place.
    ldy #O_LEN+1
    lda (W2),y
    lsr
    sta (W2),y
    dey
    lda (W2),y
    ror
    sta (W2),y

    // Advance W2 past the header and zero the payload.
    clc
    lda W2
    adc #O_HEADER
    sta W2
    bcc !+
    inc W2+1
!:
// mem_zero_w2 — zero ALLOC_SIZE bytes at (W2): whole pages first, then the
// tail. clobbers: A, X, Y, W2+1.
mem_zero_w2:
    lda #0
    tay
    ldx ALLOC_SIZE+1
    beq _aai_tail
_aai_page:
    sta (W2),y
    iny
    bne _aai_page
    inc W2+1
    dex
    bne _aai_page
_aai_tail:
    ldy ALLOC_SIZE
    beq _aai_done
_aai_tail_loop:
    dey
    sta (W2),y
    bne _aai_tail_loop
_aai_done:
    rts

// -----------------------------------------------------------------------------
// array_get / tuple_get / list_get — fetch handle at slot i.
//   in:  RS top: container handle. FS top: index (word).
//   out: RV = child handle (0 if slot unset). Args consumed.
//   panics: ERR_INDEX unless 0 <= index < O_LEN.
// -----------------------------------------------------------------------------
array_get:
tuple_get:
list_get:
    preamble_args(1, 1)

    rs_peek_at(W0, 0)
    fs_peek_arg(B5, 0)           // B5:B6 = index word
    jsr deref_W0_to_W2           // A:X = O_LEN
    jsr _aidx_unsigned           // ERR_INDEX unless index < O_LEN
    jsr array_at_w
    sta RV
    stx RV+1

    jmp postamble

// -----------------------------------------------------------------------------
// array_index — turn a subscript handle into a checked element index.
//   in:  W0 = container (TUPLE / LIST / STR), W1 = index handle.
//   out: A:X = B5:B6 = the index, with a negative one counted from the end
//        (-1 = last), guaranteed 0 <= index < O_LEN. W2 = payload pointer.
//   panics: ERR_TYPE when the index is not a TYPE_INT, ERR_INDEX when it is
//           out of range. (The HW stack is reset by error_handler.)
//   clobbers: A, X, Y, W2, B5, B6. Leaf.
// -----------------------------------------------------------------------------
array_index:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_INT
    beq !+
    jmp panic_type
!:
    jsr int_index_w1_b5b6        // B5:B6 = low 16 bits of the index
    jsr deref_W0_to_W2           // A:X = O_LEN
    pha
    ldy #2                       // the high 16 bits must be all 0 or all 1
    lda (W1),y
    iny
    cmp (W1),y
    bne _aidx_bad
    tay
    pla                          // A = O_LEN low
    cpy #0
    beq _aidx_unsigned
    iny
    bne _aidx_bad                // high word neither 0 nor $FFFF
    clc                          // negative: index += O_LEN
    adc B5
    sta B5
    txa
    adc B6
    sta B6
    bcs _aidx_ok                 // carried out of 16 bits: index + len >= 0
_aidx_bad:
    jmp panic_index
// _aidx_unsigned — in: A:X = O_LEN, B5:B6 = index. ERR_INDEX unless
// index < O_LEN (unsigned). out: A:X = index.
_aidx_unsigned:
    cpx B6
    bcc _aidx_bad
    bne _aidx_ok
    cmp B5
    bcc _aidx_bad
    beq _aidx_bad
_aidx_ok:
    lda B5
    ldx B6
    rts

// -----------------------------------------------------------------------------
// array_slice — `a[start:stop]` for STR / LIST / TUPLE.
//   in:  RS: container (deepest), start, stop (top) — evaluated values.
//   out: RV = a new object of the container's type holding the elements
//        (bytes for STR) start..stop-1. Args consumed.
//   start / stop must be TYPE_INT (ERR_TYPE otherwise, as for any other
//   container type). A negative bound counts from the end; both are clamped
//   to 0..len, and start >= stop gives an empty result — Python's rules.
//   All arithmetic is 16-bit.
// V4'.
// -----------------------------------------------------------------------------
array_slice:
    preamble_args(3, 0)

    rs_peek_at(W0, 2)
    ldy #H_TYPE
    lda (W0),y
    sta B7                       // B7 = container type
    cmp #TYPE_STR
    beq _asl_type_ok
    cmp #TYPE_LIST
    beq _asl_type_ok
    cmp #TYPE_TUPLE
    beq _asl_type_ok
_asl_type_err:
    jmp panic_type
_asl_type_ok:
    jsr deref_W0_len_b0                       // B0:B1 = len

    rs_peek_at(W1, 1)
    jsr _asl_bound
    lda B5
    sta B2
    lda B6
    sta B3                       // B2:B3 = start (0..len)
    rs_peek_at(W1, 0)
    jsr _asl_bound               // B5:B6 = stop (0..len)

    sec                          // B0:B1 = count = stop - start, floor 0
    lda B5
    sbc B2
    sta B0
    lda B6
    sbc B3
    sta B1
    bcs !+
    lda #0
    sta B0
    sta B1
!:
    lda B7
    cmp #TYPE_STR
    beq _asl_str
    tax                          // LIST/TUPLE: count zeroed handle slots
    jsr _array_alloc_init_w      // RV = new container
    asl B2                       // elements → bytes
    rol B3
    asl B0
    rol B1
    jmp _asl_copy
_asl_str:
    jsr str_part                 // RV = the bytes B2:B3 .. of W0, B0:B1 of them
    jmp postamble
_asl_copy:
    jsr slice_fill
    jmp postamble

// slice_fill — fill the new object RV from a part of W0's payload.
//   in:  W0 = the source, B2:B3 = the byte offset, B0:B1 = the byte count
//   clobbers: A, X, Y, W2, W3, GC_DEST.
slice_fill:
    // (W2) = source + start → (GC_DEST) = new payload, W3 = byte count.
    jsr deref_W0_to_W2
    clc
    lda W2
    adc B2
    sta W2
    lda W2+1
    adc B3
    sta W2+1
    ldy #H_PTR
    clc
    lda (RV),y
    adc #O_HEADER
    sta GC_DEST
    iny
    lda (RV),y
    adc #0
    sta GC_DEST+1
    lda B0
    sta W3
    lda B1
    sta W3+1
    jmp mem_copy_down

// _asl_bound — W1 = a slice bound (handle), B0:B1 = container length.
//   out: B5:B6 = the bound as an element position 0..len.
//   clobbers: A, Y.
_asl_bound:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_INT
    beq !+
    jmp panic_type
!:
    jsr int_index_w1_b5b6        // B5:B6 = low 16 bits
    ldy #3
    lda (W1),y                   // top byte of the 32-bit value
    bmi _aslb_neg
    dey
    ora (W1),y                   // high word != 0 → far beyond the end
    bne _aslb_len
    lda B5
    cmp B0
    lda B6
    sbc B1
    bcc _aslb_done               // bound < len: keep
_aslb_len:
    lda B0
    sta B5
    lda B1
    sta B6
_aslb_done:
    rts
_aslb_neg:
    dey
    and (W1),y
    cmp #$FF                     // high word must be $FFFF, else far below 0
    bne _aslb_zero
    clc                          // bound += len
    lda B5
    adc B0
    sta B5
    lda B6
    adc B1
    sta B6
    bcs _aslb_done               // carried: bound + len >= 0
_aslb_zero:
    lda #0
    sta B5
    sta B6
    rts

// -----------------------------------------------------------------------------
// array_len / tuple_len / list_len / dict_len — element count.
//   in:  RS top: container handle.
//   out: A = O_LEN low byte. Args consumed.
// -----------------------------------------------------------------------------
array_len:
tuple_len:
list_len:
dict_len:
    preamble_args(1, 0)

    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2           // A = O_LEN low byte

    jmp postamble

// -----------------------------------------------------------------------------
// array_set / list_set — replace child handle at slot i.
//   in:  RS: container (deeper), child (top). FS: index (word).
//   out: container[index] = child. Args consumed.
//   panics: ERR_INDEX unless 0 <= index < O_LEN.
// -----------------------------------------------------------------------------
array_set:
list_set:
    preamble_args(2, 1)

    jsr rs_peek2_w0_w1
    fs_peek_arg(B5, 0)           // B5:B6 = index word
    jsr deref_W0_to_W2           // A:X = O_LEN
    jsr _aidx_unsigned           // ERR_INDEX unless index < O_LEN; A:X = index
    jsr array_set_leaf_w

    jmp postamble

// -----------------------------------------------------------------------------
// array_set_leaf / tuple_set_leaf — write a child handle into a slot.
//
// Leaf-helper contract — caller's V4' body owns its W regs as scratch.
//   array_set_leaf / tuple_set_leaf:    W0=container, W1=child, A=index (0..127)
//   array_set_leaf_w / tuple_set_leaf_w: W0=container, W1=child, A:X = index word
//
//   out: container payload at the given index holds W1
//   clobbers: A, X, Y, W2, W3 (W0 / W1 preserved)
// -----------------------------------------------------------------------------
array_set_leaf:
tuple_set_leaf:
    ldx #0                       // X = high byte of index = 0 for byte caller
    // fall through
array_set_leaf_w:
tuple_set_leaf_w:
    jsr array_slot_w             // W3 = payload + 2*index
    ldy #0
    lda W1
    sta (W3),y
    iny
    lda W1+1
    sta (W3),y
    rts

// array_at_w — element by index, unchecked. Leaf.
//   in:  W0 = container, A:X = index word
//   out: A:X = the element (handle lo:hi), W3 = its slot's address, Y = 0
//   clobbers: W2
array_at_w:
    jsr array_slot_w
    ldy #1
    lda (W3),y
    tax
    dey
    lda (W3),y
    rts

// array_slot_w — address of a slot. Leaf.
//   in:  W0 = container, A:X = index word
//   out: W3 = payload + 2*index, W2 = payload base
//   clobbers: A, X, Y
array_slot_w:
    pha
    txa
    pha
    jsr deref_W0_to_W2           // W2 = payload base; A:X clobbered (length)
    pla
    tax
    pla
    // fall through

// slot_w2 — W3 = W2 + 2 * (A:X): the address of slot A:X of the payload at W2.
//   clobbers: A. X, Y preserved.
slot_w2:
    asl
    sta W3
    txa
    rol
    sta W3+1
    clc
    lda W3
    adc W2
    sta W3
    lda W3+1
    adc W2+1
    sta W3+1
    rts

// -----------------------------------------------------------------------------
// array_append / list_append — add child at slot O_LEN; grow if needed.
//   in:  RS: container (deeper), child (top).
//   out: O_LEN += 1; payload[O_LEN-1] = child. Args consumed.
// -----------------------------------------------------------------------------
// -----------------------------------------------------------------------------
// array_insert / list_insert — insert child at slot `index`, shifting
// elements [index..O_LEN-1] up by one. Grows if needed.
//   in:  RS: container (deeper), child (top). FS: index (word; low byte used).
//   out: payload[index] = child; subsequent elements shifted up; O_LEN += 1.
//        Args consumed.
//
// If `index > O_LEN`, behavior is clipped to O_LEN (i.e., append).
// -----------------------------------------------------------------------------
//
// array_append / list_append (above) enters here with the index $FFFF.
// -----------------------------------------------------------------------------
array_append:
list_append:
    // = insert at an index past any length, which array_insert clips to the
    // end. The index goes on FS before the frame, as from any other caller.
    lda #$FF
    tax
    jsr _fs_push_ax
    // fall through
array_insert:
list_insert:
    preamble_args(2, 1)
    fs_peek_arg(B6, 0)           // B6:B7 = the index
    jsr _ains_core
    jmp postamble

// _ains_core — the insert itself, in the caller's frame (dict_set comes
// straight here).
//   in:  RS: container (1), element (0); B6:B7 = index (clipped to O_LEN).
//   out: RS as it was. clobbers: W0..W3, B0..B7.
_ains_core:
ains_retry:
    rs_peek_at(W0, 1)
    jsr deref_W0_len_b0          // B0:B1 = O_LEN (= A:X)
    // need = 2*(O_LEN+1) + O_HEADER = 2*O_LEN + 4, compared against H_SIZE.
    asl
    sta B2
    txa
    rol
    sta B3
    .errorif O_HEADER != 2, "array_insert: need = 2*O_LEN + 4"
    ldy #H_SIZE
    sec
    lda (W0),y
    sbc B2
    sta B2
    iny
    lda (W0),y
    sbc B3
    bcc ains_grow                // H_SIZE < 2*O_LEN
    bne ains_have_room           // ≥ 256 bytes to spare
    lda B2
    cmp #4
    bcs ains_have_room
ains_grow:
    jsr _array_grow
    jmp ains_retry
ains_have_room:
    // B6:B7 = the index, clipped to O_LEN (kept in the B file: the shift
    // call clobbers B0..B5, and _array_grow is V4').
    sec
    lda B6
    sbc B0
    lda B7
    sbc B1
    bcc ains_do_shift            // index < O_LEN: open a gap
    lda B0                       // index ≥ O_LEN: append
    sta B6
    lda B1
    sta B7
    bcs ains_no_shift            // (always)
ains_do_shift:
    lda B6
    ldx B7
    jsr _array_shift_up_leaf_w   // W0 = container
ains_no_shift:
    jsr rs_peek2_w0_w1
    lda B6
    ldx B7
    jsr array_set_leaf_w
    // fall into _array_inc_o_len_at_rs1

_array_inc_o_len_at_rs1:
    rs_peek_at(W0, 1)
    jsr block_w0_to_w2           // W2 = block; A = O_LEN low, Y = 0
    clc
    adc #1
    sta (W2),y
    iny
    lda (W2),y
    adc #0
    sta (W2),y
    rts

// -----------------------------------------------------------------------------
// array_del / list_del — remove element at slot `index`, shifting subsequent
// elements down. O_LEN -= 1. If index ≥ O_LEN, no-op.
//   in:  RS: container. FS: index (word).
// -----------------------------------------------------------------------------
array_del:
list_del:
    preamble_args(1, 1)

    rs_peek_at(W0, 0)
    fs_peek_arg(W1, 0)           // W1 = index word (already 16-bit)

    jsr block_w0_to_w2           // W2 = block; A = O_LEN low, Y = 0
    sta B0
    iny
    lda (W2),y
    sta B1                       // B0:B1 = O_LEN word

    // 16-bit unsigned compare: index >= O_LEN → no-op.
    lda W1+1
    cmp B1
    bcc _adel_in_range
    bne adel_done
    lda W1
    cmp B0
    bcs adel_done
_adel_in_range:
    lda W1
    sta B6
    lda W1+1
    sta B7                       // B6:B7 = index word (survives shift call)

    rs_peek_at(W0, 0)
    lda B6
    ldx B7
    jsr _array_shift_down_leaf_w

    rs_peek_at(W0, 0)
    jsr block_w0_to_w2           // A = O_LEN low, Y = 0
    sec
    sbc #1
    sta (W2),y
    iny
    lda (W2),y
    sbc #0
    sta (W2),y

adel_done:
    jmp postamble

// -----------------------------------------------------------------------------
// _array_inc_o_len_at_rs1 — leaf: ++O_LEN of the container at RS offset 1.
//   in: container at RS[1]
//   clobbers: A, Y, W0, W2
// -----------------------------------------------------------------------------
// -----------------------------------------------------------------------------
// _array_shift_up_leaf — make room at slot `index` by sliding elements
// [index..O_LEN-1] to [index+1..O_LEN]. Backward byte copy.
//
//   _array_shift_up_leaf_w:  W0=container, A:X=index word.
//   Slot at O_LEN must be reserved (capacity ≥ O_LEN+1 — caller verified).
//   clobbers: A, X, Y, W2, W3, B0:B5 (W0, W1, B6, B7 preserved)
// -----------------------------------------------------------------------------
_array_shift_up_leaf_w:
    sta B0
    stx B1                       // B0:B1 = index word
    jsr deref_W0_to_W2           // W2 = payload base, A:X = O_LEN word
    sta B2
    stx B3                       // B2:B3 = O_LEN word

    // count_elements = O_LEN - index. If 0 → done.
    sec
    lda B2
    sbc B0
    sta B4
    lda B3
    sbc B1
    sta B5
    lda B4
    ora B5
    beq _asu_done

    // count_bytes = 2 * count_elements (16-bit shift left).
    asl B4
    rol B5

    // W2 = src_end = payload + 2*O_LEN. Use W3 as scratch for 2*O_LEN.
    lda B2
    asl
    sta W3
    lda B3
    rol
    sta W3+1
    clc
    lda W2
    adc W3
    sta W2
    lda W2+1
    adc W3+1
    sta W2+1                     // W2 = payload + 2*O_LEN

    // W3 = dst_end = W2 + 2.
    clc
    lda W2
    adc #2
    sta W3
    lda W2+1
    adc #0
    sta W3+1

_asu_loop:
    lda B4
    ora B5
    beq _asu_done
    // dec W2 (src), then dec W3 (dst), then copy.
    lda W2
    bne !+
    dec W2+1
!:
    dec W2
    lda W3
    bne !+
    dec W3+1
!:
    dec W3
    ldy #0
    lda (W2),y
    sta (W3),y
    lda B4
    bne !+
    dec B5
!:
    dec B4
    jmp _asu_loop
_asu_done:
    rts

// -----------------------------------------------------------------------------
// _array_shift_down_leaf — close the gap left by deleting slot `index` by
// sliding elements [index+1..O_LEN-1] down to [index..O_LEN-2]. Forward
// byte copy.
//
//   _array_shift_down_leaf_w:  W0=container, A:X=index word.
//   clobbers: A, X, Y, W2, W3, B0:B5 (W0, W1, B6, B7 preserved)
// -----------------------------------------------------------------------------
_array_shift_down_leaf_w:
    sta B0
    stx B1                       // B0:B1 = index word
    jsr deref_W0_to_W2           // W2 = payload, A:X = O_LEN word
    sta B2
    stx B3                       // B2:B3 = O_LEN word

    // count_elements = O_LEN - 1 - index. If ≤0 → done.
    sec
    lda B2
    sbc #1
    sta B4
    lda B3
    sbc #0
    sta B5                       // B4:B5 = O_LEN - 1
    sec
    lda B4
    sbc B0
    sta B4
    lda B5
    sbc B1
    sta B5
    bcc _asd_done                // (O_LEN-1) - index < 0
    lda B4
    ora B5
    beq _asd_done                // count == 0

    // count_bytes = 2 * count_elements.
    asl B4
    rol B5

    // W3 = dst_ptr = payload + 2*index.
    lda B0
    ldx B1
    jsr slot_w2                  // W3 = W2 + 2*index

    // W2 = src_ptr = W3 + 2.
    clc
    lda W3
    adc #2
    sta W2
    lda W3+1
    adc #0
    sta W2+1

_asd_loop:
    lda B4
    ora B5
    beq _asd_done
    ldy #0
    lda (W2),y
    sta (W3),y
    jsr inc_w2_w
    jsr inc_w3_w
    lda B4
    bne !+
    dec B5
!:
    dec B4
    jmp _asd_loop
_asd_done:
    rts

// -----------------------------------------------------------------------------
// _array_grow — double the container's payload capacity (min 8 bytes
// = 4 elements). Preserves O_LEN and existing element values.
//
//   pre: container rooted on RS at offset 1.
//   post: container.H_SIZE doubled; H_PTR unchanged when the container was
//         the topmost heap block (heap_realloc grew it in place), else it
//         points at a fresh, larger payload area and the old one is an
//         orphan until the next gc_compact.
//
// OOM is fatal here, as for every other list allocation.
// -----------------------------------------------------------------------------
_array_grow:
    preamble_args(0, 0)

    rs_peek_at(W0, 1)            // container

    // new_payload_bytes = max(2 * old_payload_bytes, 8)
    ldy #H_SIZE
    sec
    lda (W0),y
    sbc #O_HEADER
    sta B0
    iny
    lda (W0),y
    sbc #0
    sta B1
    asl B0
    rol B1
    lda B1
    bne _ag_size_ok
    lda B0
    cmp #8
    bcs _ag_size_ok
    lda #8
    sta B0
    lda #0
    sta B1
_ag_size_ok:

    jsr rs_push_w0               // heap_realloc consumes the handle
    lda B0
    sta ALLOC_SIZE
    lda B1
    sta ALLOC_SIZE+1
    jsr heap_realloc             // may trigger GC; A = 0 → heap exhausted
    tax
    bne _ag_done
    jmp panic_oom
_ag_done:
    jmp postamble

// -----------------------------------------------------------------------------
// array_merge — concatenate two same-type containers (STR / LIST / TUPLE)
// into a fresh container of the same type.
//
//   in:  RS [a, b] — a is deeper, b is top.
//   out: RV = new container with payload = a.payload ++ b.payload.
//        Args consumed.
//
// Type rules:
//   - Both operands MUST have the same H_TYPE; mismatched types panic
//     ERR_TYPE. (Admiral matches Python here — no implicit list↔tuple
//     promotion across `+`.)
//   - Lengths are 16-bit; a result that does not fit the heap is ERR_OOM.
// V4'.
// -----------------------------------------------------------------------------
array_merge:
    preamble_args(2, 0)               // RS: [a, b]

    // Validate types and stash the (output) type in B6. TYPE_NAME and
    // TYPE_STR share their payload layout, so we normalize NAME→STR for
    // the type-equality check; the resulting handle is always TYPE_STR
    // when either input is string-shaped.
    rs_peek_at(W0, 1)
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_NAME
    bne !s+
    lda #TYPE_STR
!s:
    sta B6                            // B6 = a.type (normalized; output type)
    rs_peek_at(W1, 0)
    ldy #H_TYPE                       // rs_peek_at clobbered Y — restore.
    lda (W1),y
    cmp #TYPE_NAME
    bne !s+
    lda #TYPE_STR
!s:
    cmp B6
    beq !ok+
    jmp _amrg_type_err
!ok:

    lda B6
    cmp #TYPE_STR
    beq _amrg_type_ok
    cmp #TYPE_LIST
    beq _amrg_type_ok
    cmp #TYPE_TUPLE
    beq _amrg_type_ok
    jmp _amrg_type_err
_amrg_type_ok:

    // Read both element counts as 16-bit words.
    //   B4:B7 = a count
    //   B5:B3 = b count
    jsr rs1_deref_w2  // A:X = a.O_LEN word
    sta B4
    stx B7
    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2                // A:X = b.O_LEN word
    sta B5
    stx B3

    // Dispatch on type for the alloc.
    lda B6
    cmp #TYPE_STR
    beq _amrg_alloc_str

    // LIST/TUPLE: total = a + b. Each element is a 2-byte handle, so payload
    // bytes = 2 * total. Total must fit in 15 bits so 2*total fits a word.
    clc
    lda B4
    adc B5
    sta B0                            // B0:B1 = total elements (16-bit)
    lda B7
    adc B3
    sta B1
    bcc !ok+
    jmp _amrg_overflow                // 17-bit sum
!ok:
    lda B1
    bpl !ok+
    jmp _amrg_overflow                // high bit set → 2*total overflows
!ok:
    ldx #TYPE_LIST
    jsr _array_alloc_init_w           // B0:B1=N word, X=type. RV = new list.

    // If a was a TUPLE, mutate H_TYPE of the new handle to TYPE_TUPLE.
    lda B6
    cmp #TYPE_TUPLE
    bne _amrg_to_bytes
    ldy #H_TYPE
    sta (RV),y
_amrg_to_bytes:
    // Convert per-input element counts to byte counts (×2) — 16-bit shift.
    asl B4
    rol B7
    asl B5
    rol B3
    jmp _amrg_do_copy

_amrg_alloc_str:
    // STR: ALLOC_SIZE = a.len + b.len (16-bit add).
    clc
    lda B4
    adc B5
    sta ALLOC_SIZE
    lda B7
    adc B3
    sta ALLOC_SIZE+1
    bcs _amrg_overflow
!ok:
    jsr alloc_str                          // RV = new TYPE_STR; O_LEN already = total.

_amrg_do_copy:
    jsr deref_RV_to_W2                // dst = RV's payload base

    // Phase 1: copy B4:B7 bytes from a's payload to W2 (16-bit count).
    rs_peek_at(W0, 1)
    jsr deref_W0_to_W3                // src = a's payload base
_amrg_loop_a:
    lda B4
    ora B7
    beq _amrg_a_done
    ldy #0
    lda (W3),y
    sta (W2),y
    jsr inc_w2_w
    jsr inc_w3_w
    lda B4
    bne !+
    dec B7
!:
    dec B4
    jmp _amrg_loop_a
_amrg_a_done:

    // Phase 2: copy B5:B3 bytes from b's payload.
    rs_peek_at(W0, 0)
    jsr deref_W0_to_W3                // src = b's payload base
_amrg_loop_b:
    lda B5
    ora B3
    beq _amrg_b_done
    ldy #0
    lda (W3),y
    sta (W2),y
    jsr inc_w2_w
    jsr inc_w3_w
    lda B5
    bne !+
    dec B3
!:
    dec B5
    jmp _amrg_loop_b
_amrg_b_done:
    jmp postamble

_amrg_overflow:
    jmp panic_oom
_amrg_type_err:
    jmp panic_type

// -----------------------------------------------------------------------------
// array_repeat — repeat a container's payload N times.
//
//   in:  RS [container, n_int] — container is deeper, INT count is top.
//   out: RV = new container; payload = container.payload concatenated N times.
//        Args consumed.
//
// Negative N yields an empty container of the same type. N is read as a
// 16-bit unsigned magnitude (0..32767); larger or negative ints panic
// ERR_OOM. LIST/TUPLE total bytes (2*elements) must fit a word; STR total
// must too.
// V4'.
// -----------------------------------------------------------------------------
array_repeat:
    preamble_args(2, 0)               // RS: [container, n]

    // N: an INT (or BOOL = 0/1; anything else is ERR_TYPE in int_load_a) as a
    // 16-bit multiplier in B5 (low) : B3 (high). Negative → empty. 32768 and
    // up → overflow.
    rs_peek_at(W0, 0)
    jsr int_load_a                    // B0..B3 = n
    lda B3
    bmi _arep_n_zero                  // negative → empty
    ora B2
    beq !lo+                          // bytes 2 and 3 zero: < 65536
    jmp _arep_overflow
!lo:
    lda B1
    bpl !ok+
    jmp _arep_overflow                // bit 15 set → 2*N would not fit
!ok:
    sta B3                            // N high
    lda B0
    sta B5                            // N low
_arep_check_n:
    lda B5
    ora B3
    bne _arep_have_n

_arep_n_zero:
    lda #0
    sta B5
    sta B3
_arep_have_n:

    // Read container type (B6) and validate.
    rs_peek_at(W0, 1)
    ldy #H_TYPE
    lda (W0),y
    sta B6
    cmp #TYPE_STR
    beq _arep_type_ok
    cmp #TYPE_LIST
    beq _arep_type_ok
    cmp #TYPE_TUPLE
    beq _arep_type_ok
    jmp _arep_type_err
_arep_type_ok:

    jsr rs1_deref_w2  // A:X = container.O_LEN word
    sta B4                            // B4:B7 = per-iter element count
    stx B7

    // total_count = (B4:B7) * (B5:B3) → 16-bit B0:B1, repeated-add.
    // 16-bit multiplier: walk a copy in W3 down to zero (B5:B3 must survive
    // intact — outer copy loop iterates N times).
    lda #0
    sta B0
    sta B1
    lda B5
    sta W3
    lda B3
    sta W3+1
    ora W3
    beq _arep_alloc                   // N=0 → empty
_arep_mul_loop:
    clc
    lda B0
    adc B4
    sta B0
    lda B1
    adc B7
    sta B1
    bcc !+
    jmp _arep_overflow                // 17th-bit set
!:
    lda W3
    bne !+
    dec W3+1
!:
    dec W3
    lda W3
    ora W3+1
    bne _arep_mul_loop

_arep_alloc:
    lda B6
    cmp #TYPE_STR
    beq _arep_alloc_str

    // LIST/TUPLE: total fits 15 bits so 2*total fits a word.
    lda B1
    bmi _arep_overflow
!ok:
    ldx #TYPE_LIST
    jsr _array_alloc_init_w           // B0:B1 = N, X = type. RV = new list.

    lda B6
    cmp #TYPE_TUPLE
    bne _arep_to_bytes
    ldy #H_TYPE
    sta (RV),y
_arep_to_bytes:
    // Element counts → byte counts (×2) — 16-bit shifts on per-iter and total.
    asl B4
    rol B7
    asl B0
    rol B1
    jmp _arep_do_copy

_arep_alloc_str:
    lda B0
    sta ALLOC_SIZE
    lda B1
    sta ALLOC_SIZE+1
    jsr alloc_str

_arep_do_copy:
    jsr deref_RV_to_W2                // dst = RV's payload base

    // If N == 0, nothing to copy.
    lda B5
    ora B3
    beq _arep_done

_arep_outer:
    // src = container's payload (re-read each iter to handle GC relocation
    // during the str_alloc / _array_alloc_init_w above).
    rs_peek_at(W0, 1)
    jsr deref_W0_to_W3
    // Per-iter remaining count B2:B6 = copy of B4:B7 (decremented in inner).
    lda B4
    sta B2
    lda B7
    sta B6
_arep_inner:
    lda B2
    ora B6
    beq _arep_inner_done
    ldy #0
    lda (W3),y
    sta (W2),y
    jsr inc_w2_w
    jsr inc_w3_w
    lda B2
    bne !+
    dec B6
!:
    dec B2
    jmp _arep_inner
_arep_inner_done:
    lda B5
    bne !+
    dec B3
!:
    dec B5
    lda B5
    ora B3
    bne _arep_outer
_arep_done:
    jmp postamble

_arep_overflow:
    jmp panic_oom
_arep_type_err:
    jmp panic_type

// -----------------------------------------------------------------------------
// array_find — linear scan for an element by value (`needle in container`).
// Caller supplies a TYPE_LIST or TYPE_TUPLE on top of RS and the candidate
// element below it. Element comparison goes through `val_eq`, so it works
// across the value-equality groups (int↔bool, str↔str, container↔container).
//
// in:  RS — needle (deeper), container (top).
// out: A = 1 if any container[i] is val_eq-equal to needle, else 0.
//      Args consumed.
// V4'.
// -----------------------------------------------------------------------------
array_find:
    preamble_args(2, 0)

    rs_peek_at(W0, 0)                 // W0 = container
    jsr deref_W0_len_b0

_afind_loop:
    lda B0
    ora B1
    beq _afind_not_found

    // W3 = next container element (handle word at W2[0..1]).
    ldy #0
    lda (W2),y
    sta W3
    iny
    lda (W2),y
    sta W3+1

    // val_eq(needle, element). Push both; val_eq consumes them.
    jsr rs_over  // needle
    rs_push(W3)
    jsr val_eq                        // A = 1 if equal, else 0
    cmp #0
    bne _afind_found

    // val_eq doesn't allocate (no GC), so W2 is still valid. Step W2 by 2
    // and decrement the 16-bit counter.
    clc
    lda W2
    adc #2
    sta W2
    bcc !+
    inc W2+1
!:
    jsr dec_b01_w
    jmp _afind_loop

_afind_found:
    jmp postamble_a_one
_afind_not_found:
    jmp postamble_a_zero
