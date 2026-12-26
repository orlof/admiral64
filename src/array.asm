// -----------------------------------------------------------------------------
// array.asm — the handle-array container, and the sequence operations that
// lists, tuples and strings share.
//
// Five types have one layout:
//   TYPE_TUPLE          immutable once built (tuple_from_rs)
//   TYPE_LIST           mutable, grows when full
//   TYPE_DICT           sorted entries, two slots each: key, value (dict.asm)
//   TYPE_REF, TYPE_SUB  the two-slot lazy targets (assign.asm)
//
//   O_LEN      the item count (not a byte count; a dict's is its slots)
//   payload    O_LEN two-byte handles
//   capacity   (H_SIZE - O_HEADER) / 2 slots, >= O_LEN
//
// **What lies past O_LEN means nothing**: it is never read, never traced by
// the collector (gc_mark walks O_LEN slots) and never initialised. A new
// container's slots are not initialised either — every routine here fills
// them before anything else can allocate.
//
// Growth: a full container doubles (`_array_grow`, at least ARRAY_CAP0
// slots). An empty list and an empty dict start with room for a few items
// (`list_new`, `dict_alloc`), so their first items cost no heap_realloc.
//
// Element access is the leaf helpers (`array_at_w`, `array_set_leaf_w`,
// `array_slot_w` — straight from the handle, no deref) behind a checked index
// (`array_index`); the length is `deref_W0_to_W2`'s A:X. There are no framed get / set / len routines.
//
// Frames. Only `array_insert` and `array_del` / `array_del_n` build one (and
// `list_append` when the list is full, through `array_insert`). `list_append` with room
// touches no W/B register at all; the sequence operations — `array_slice`,
// `array_merge`, `array_repeat`, `array_find` — run in the expression
// context of their one caller (W0..W3 / B0..B7 are scratch there) and take
// their operands off RS themselves.
//
// Memory moves are `mem_copy_down` / `mem_copy_up` (gc.asm).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

.const ARRAY_CAP0 = 4            // slots: an empty list's room, and the least
                                 // a full container grows to

// -----------------------------------------------------------------------------
// The allocator of this file. One body, four entries:
//
//   _array_alloc_init    A = N slots (0..255), X = the type
//   _array_alloc_init_w  B0:B1 = N slots (0..32767), X = the type
//   _aai_ay              A:Y = N slots (lo:hi), X = the type
//   seq_new              ALLOC_SIZE = payload BYTES, X = the type — TYPE_STR
//                        too: the one entry of slice / merge / repeat
//
//   out: RV = the new object. O_LEN = the item count (slots; bytes for a
//        string). GC_DEST = its payload. ALLOC_SIZE = the payload bytes.
//   clobbers: A, X, Y, GC_DEST. No frame, no W/B register.
//
// **The payload is not initialised.** The caller fills every slot before the
// next allocation (a collection would walk them), or sets O_LEN to what it
// has filled (array_new_cap). Whoever needs null slots zeroes them
// (list_alloc).
// -----------------------------------------------------------------------------
_array_alloc_init_w:
    lda B0
    ldy B1
    .byte $2C                    // BIT abs: skip the ldy
_array_alloc_init:
    ldy #0
_aai_ay:
    asl                          // 2 * N payload bytes
    sta ALLOC_SIZE
    tya
    rol
    sta ALLOC_SIZE+1
    // fall through
seq_new:
    stx ALLOC_TYPE
    jsr alloc                    // RV; O_LEN = ALLOC_SIZE, which stays as set
    ldy #H_PTR
    lda (RV),y
    sta GC_DEST
    iny
    lda (RV),y
    sta GC_DEST+1                // GC_DEST = the block
    lda ALLOC_TYPE
    cmp #TYPE_STR
    beq !+
    ldy #O_LEN+1                 // a container counts slots: O_LEN /= 2
    lda (GC_DEST),y
    lsr
    sta (GC_DEST),y
    dey
    lda (GC_DEST),y
    ror
    sta (GC_DEST),y
!:
    clc
    lda GC_DEST
    adc #O_HEADER
    sta GC_DEST
    bcc !+
    inc GC_DEST+1
!:
    rts

// -----------------------------------------------------------------------------
// list_new      — an empty list with room for ARRAY_CAP0 items: what the
//                 first append would grow it to.
// array_new_cap — an empty container of type X with room for A items
//                 (1..127): dict_alloc's body too.
//   out: RV = the container, O_LEN = 0.
//   clobbers: A, X, Y, GC_DEST. No frame, no W/B register.
// -----------------------------------------------------------------------------
list_new:
    lda #ARRAY_CAP0
    ldx #TYPE_LIST
array_new_cap:
    jsr _array_alloc_init        // O_LEN = A
    ldy #H_PTR + 1
    lda (RV),y
    sta GC_DEST+1
    dey
    lda (RV),y
    sta GC_DEST                  // the block; Y = 0
    .errorif H_PTR != 0 || O_LEN != 0, "array_new_cap relies on Y = 0 = O_LEN"
    tya
    sta (GC_DEST),y              // O_LEN = 0 (its high byte is: A < 128)
    rts

// _is_seq_type — Z = 1 if the type tag in A is a sequence's: STR / LIST /
// TUPLE. Keeps A, X, Y.
_is_seq_type:
    cmp #TYPE_STR
    beq !+
    cmp #TYPE_LIST
    beq !+
    cmp #TYPE_TUPLE
!:
    rts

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
    jsr int_index_w1_b5b6        // B5:B6 = its low 16 bits; ERR_TYPE unless an INT
    sty W2                       // the high 16 bits must be all 0 or all 1:
    cmp W2                       // its two bytes are the same ...
    bne _aidx_bad
    pha
    jsr deref_W0_to_W2           // A:X = O_LEN
    tay                          // Y = O_LEN low
    pla
    beq _aidx_unsigned
    cmp #$FF                     // ... and 0 or $FF
    bne _aidx_bad
    tya
    clc                          // negative: index += O_LEN
    adc B5
    sta B5
    txa
    adc B6
    sta B6
    bcs _aidx_ok                 // carried out of 16 bits: index + len >= 0
_aidx_bad:
    jmp panic_index
_aidx_unsigned:
    tya
    clc                          // O_LEN - 1 - index borrows when index >= O_LEN
    sbc B5
    txa
    sbc B6
    bcc _aidx_bad
_aidx_ok:
    lda B5
    ldx B6
    rts

// -----------------------------------------------------------------------------
// array_slice — `a[start:stop]` for STR / LIST / TUPLE.
//   in:  RS: the sequence (deepest), start, stop (top) — evaluated values.
//   out: RV = a new object of the sequence's type holding the items (bytes
//        for STR) start..stop-1. The three are off RS.
//   start / stop must be TYPE_INT (ERR_TYPE otherwise, as for any other
//   container type). A negative bound counts from the end; both are clamped
//   to 0..len, and start >= stop gives an empty result — Python's rules.
//   All arithmetic is 16-bit.
// No frame: expression context (led_lbrack). clobbers: W0..W3, B0..B7.
// -----------------------------------------------------------------------------
array_slice:
    ldy #4
    jsr rs_peek_at_w0            // W0 = the sequence
    jsr w0_type
    jsr _is_seq_type
    bne _asl_type
    sta B7                       // its type
    jsr deref_W0_len_b0          // B0:B1 = its length

    ldy #2
    jsr rs_peek_at_w1
    jsr _asl_bound
    lda B5
    sta B2
    lda B6
    sta B3                       // B2:B3 = start, 0..length
    jsr rs_peek_w1
    jsr _asl_bound               // B5:B6 = stop, 0..length

    sec                          // B0:B1 = stop - start ...
    lda B5
    sbc B2
    sta B0
    lda B6
    sbc B3
    sta B1
    bcs !+
    lda #0                       // ... or nothing
    sta B0
    sta B1
!:
    ldx B7
    cpx #TYPE_STR
    beq !+
    asl B2                       // slots → bytes
    rol B3
    asl B0
    rol B1
!:
    jsr _part_x                 // RV = the part
    jsr _rs_inc_rsp
    jmp rs_drop2
_asl_type:
    jmp panic_type

// -----------------------------------------------------------------------------
// str_part — a new string from a part of one.
// seq_part — the same for any sequence: X = the type of the new object.
//   in:  W0 = the source (rooted by the caller), B2:B3 = the first byte's
//        offset in its payload, B0:B1 = the byte count
//   out: RV = the new object.
//   clobbers: A, X, Y, W2, W3, GC_DEST. W0, W1, B0..B7 are kept.
// -----------------------------------------------------------------------------
str_part:
    ldx #TYPE_STR
_part_x:
    cpx #TYPE_STR
    bne seq_part
    lda B1
    bne seq_part
    lda B0
    cmp #3
    bcs seq_part
    jsr deref_W0_to_W2           // maybe a short string: no object then
    clc
    lda W2
    adc B2
    sta GC_DEST
    lda W2+1
    adc B3
    sta GC_DEST+1
    lda B0
    jsr str_short
    bcs _part_rts
    ldx #TYPE_STR
seq_part:
    lda B0
    sta ALLOC_SIZE
    lda B1
    sta ALLOC_SIZE+1
    jsr seq_new                  // RV; GC_DEST = its payload. (W0 is a
    jsr deref_W0_to_W2           // handle: derefed after the allocation)
    clc
    lda W2
    adc B2
    sta W2
    lda W2+1
    adc B3
    sta W2+1
    lda B0
    sta W3
    lda B1
    sta W3+1
    jmp mem_copy_down
_part_rts:
    rts

// _asl_bound — W1 = a slice bound (handle), B0:B1 = container length.
//   out: B5:B6 = the bound as an element position 0..len.
//   clobbers: A, Y. (X is kept: builtin_str_find.)
_asl_bound:
    jsr int_index_w1_b5b6        // B5:B6 = low 16 bits, Y / A = bytes 2 / 3;
    bmi _aslb_neg                // ERR_TYPE unless an INT
    bne _aslb_len                // high word != 0 → far beyond the end
    cpy #0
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
    iny                          // high word must be $FFFF, else far below 0
    bne _aslb_zero
    cmp #$FF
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
// Element access: the leaves, unchecked (array_index is the check).
//
// array_slot_w — where a slot is.
//   in:  W0 = container, A:X = index word
//   out: W3 = the block + 2 * index: the slot is the word at (W3), O_HEADER.
//   clobbers: A, Y. X and W2 are kept.
// Straight from H_PTR: no deref, the length is not read.
//
// array_at_w — the element.
//   in:  W0 = container, A:X = index word
//   out: A:X = the element (handle lo:hi). clobbers: Y, W3.
//
// array_set_leaf_w — store W1 in a slot: W0 = container, A:X = index word.
// array_set_leaf / tuple_set_leaf — the same with A = index (0..255).
//   clobbers: A, X, Y, W3. W0 / W1 / W2 are kept.
// -----------------------------------------------------------------------------
array_set_leaf:
tuple_set_leaf:
    ldx #0
    // fall through
array_set_leaf_w:
    jsr array_slot_w
    ldy #O_HEADER
    lda W1
    sta (W3),y
    iny
    lda W1+1
    sta (W3),y
    rts

array_at_w:
    jsr array_slot_w
    ldy #O_HEADER + 1
    lda (W3),y
    tax
    dey
    lda (W3),y
    rts

array_slot_w:
    asl
    sta W3
    txa
    rol
    sta W3+1                     // 2 * index; C = 0 (an index is below 32768)
    ldy #H_PTR
    lda (W0),y
    adc W3
    sta W3
    iny
    lda (W0),y
    adc W3+1
    sta W3+1
    rts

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
// list_append — add an item at the end of a list; the list grows if it is
// full.
//   in:  RS: the list (deeper), the item (top).
//   out: the two are off RS.
//   clobbers: A, X, Y, RV, GC_DEST, ALLOC_SIZE, ALLOC_TYPE — and nothing
//   else: with room in the list there is no frame and no W/B register, so
//   every caller, a plugin through its slot included, keeps its own. A full
//   list goes through array_insert (a frame, and heap_realloc's).
//
// The item's place is 2 * (O_LEN + 1) bytes into the block — the new length,
// doubled — and it is free when that offset, and the byte after it, are
// below H_SIZE.
// -----------------------------------------------------------------------------
list_append:
    ldy #3
    lda (RSP),y
    sta RV+1
    dey
    lda (RSP),y
    sta RV                       // RV = the list
    ldy #H_PTR + 1
    lda (RV),y
    sta GC_DEST+1
    dey
    lda (RV),y
    sta GC_DEST                  // GC_DEST = its block; Y = 0
    .errorif H_PTR != 0 || O_LEN != 0, "list_append relies on Y = 0 = O_LEN"
    clc
    lda (GC_DEST),y
    adc #1
    tax
    iny
    lda (GC_DEST),y
    adc #0
    sta ALLOC_TYPE               // X : ALLOC_TYPE = the new length
    txa
    asl
    sta ALLOC_SIZE
    lda ALLOC_TYPE
    rol
    sta ALLOC_SIZE+1             // ALLOC_SIZE = the item's offset in the block
    ldy #H_SIZE
    lda ALLOC_SIZE
    ora #1                       // (its second byte)
    cmp (RV),y
    iny
    lda ALLOC_SIZE+1
    sbc (RV),y
    bcs _lap_full
    ldy #O_LEN + 1
    lda ALLOC_TYPE
    sta (GC_DEST),y
    dey
    txa
    sta (GC_DEST),y              // the new length; Y = 0
    clc
    lda GC_DEST+1
    adc ALLOC_SIZE+1
    sta GC_DEST+1                // the item's page: the offset's low byte
    lda (RSP),y                  // is even, so Y + 1 stays in it
    tax
    iny
    lda (RSP),y                  // the item: X = lo, A = hi
    ldy ALLOC_SIZE
    iny
    sta (GC_DEST),y
    dey
    txa
    sta (GC_DEST),y
    jmp rs_drop2

_lap_full:
    // = an insert at an index past any length, which array_insert clips to
    // the end.
    lda #$FF
    sta RV
    sta RV+1
    // fall through

// -----------------------------------------------------------------------------
// array_insert — insert an item at slot `index`; the items from there on
// move one slot up. Grows if needed.
//   in:  RS: container (deeper), item (top). RV = the index (a plain word,
//        not a handle: preamble leaves RV alone).
//   out: payload[index] = item, O_LEN += 1. The RS args are consumed.
//
// An index past the end is the end (an append).
// V4'.
// -----------------------------------------------------------------------------
array_insert:
    preamble_args(2)
    lda RV
    sta B6
    lda RV+1
    sta B7                       // B6:B7 = the index
    jsr _ains_core
    jmp postamble

// _ains_core — the insert itself, in the caller's frame.
//   in:  RS: container (1), item (0); B6:B7 = index (clipped to O_LEN).
//   out: RS as it was. clobbers: W0..W3, B0..B7, GC_DEST.
// _ains_n — the same with A = the bytes to open: 2 (one slot, as above) or
// 4 — two slots, a dict's entry (dict_ins_x comes straight here): the items
// are the top two words of RS, the deeper one first, the container is the
// word under them; B6:B7 = the index of the first slot. One routine for
// both: the room check, the move and O_LEN are the same.
_ains_core:
    lda #2
_ains_n:
    sta B4
_ains_again:
    ldy B4
    jsr rs_peek_at_w0            // W0 = the container
    jsr deref_W0_len_b0          // W2 = payload, B0:B1 = A:X = O_LEN
    // Room for the slots? H_SIZE - 2*O_LEN - O_HEADER >= their bytes.
    asl
    sta B2
    txa
    rol
    sta B3
    ldy #H_SIZE
    sec
    lda (W0),y
    sbc B2
    tax
    iny
    lda (W0),y
    sbc B3
    bcc _ains_grow               // (H_SIZE < 2*O_LEN: never)
    bne _ains_room               // 256 bytes or more to spare
    txa
    sbc #O_HEADER                // (C = 1)
    cmp B4
    bcs _ains_room
_ains_grow:
    jsr _array_grow              // W0 = the container. May collect: again
    bne _ains_again              // from the top (always taken)
_ains_room:
    sec                          // the index, clipped to O_LEN
    lda B6
    sbc B0
    lda B7
    sbc B1
    bcc !+
    lda B0
    sta B6
    lda B1
    sta B7
!:
    lda B6
    ldx B7
    jsr slot_w2                  // W3 = the slot
    // The slots from there on move up: 2 * (O_LEN - index) bytes, the last
    // one first.
    clc
    lda W3
    sta W2
    adc B4
    sta GC_DEST
    lda W3+1
    sta W2+1
    adc #0
    sta GC_DEST+1                // W2 = the slot, GC_DEST = past the new ones
    sec
    lda B0
    sbc B6
    sta W3
    lda B1
    sbc B7
    sta W3+1
    asl W3
    rol W3+1
    jsr mem_copy_up
    inc W2+1                     // (mem_copy_up leaves it one page down)
    // The items. Two of them (a dict's key and value): the deeper one, RS[1],
    // goes first, and the slot pointer steps on for the other.
    lda B4
    cmp #4
    bne !one+
    ldy #2
    lda (RSP),y
    ldy #0
    sta (W2),y
    ldy #3
    lda (RSP),y
    ldy #1
    sta (W2),y
    clc
    lda W2
    adc #2
    sta W2
    bcc !one+
    inc W2+1
!one:
    ldy #0
    lda (RSP),y                  // RS top
    sta (W2),y
    iny
    lda (RSP),y
    sta (W2),y
    lsr B4                       // the slots
    jsr block_w0_to_w2           // O_LEN += them: A = its low byte, Y = 0
    clc
    adc B4
    sta (W2),y
    bcc !+
    iny
    lda (W2),y
    adc #0
    sta (W2),y
!:
    rts

// -----------------------------------------------------------------------------
// _array_grow — double a full container's capacity (at least ARRAY_CAP0
// slots). O_LEN and the items stay.
//   in:  W0 = the container (rooted by the caller).
//   out: H_SIZE doubled; the payload has moved unless the container was the
//        topmost heap block (heap_realloc grew it in place). Z = 0.
//   clobbers: A, X, Y, ALLOC_SIZE, and what heap_realloc does outside the
//   W/B file (RV, GC_DEST). No frame of its own: heap_realloc's keeps the
//   caller's W0..W3 / B0..B7.
//
// Out of memory is ERR_OOM here, as for every other allocation — and so is
// a block that cannot be doubled within 64 KB (a carry lost there would ask
// heap_realloc for a few bytes, which cuts the block).
// -----------------------------------------------------------------------------
_array_grow:
    ldy #H_SIZE
    lda (W0),y
    asl
    sta ALLOC_SIZE
    iny
    lda (W0),y
    rol
    sta ALLOC_SIZE+1             // 2 * H_SIZE ...
    bcs _ag_oom
    sec
    lda ALLOC_SIZE
    sbc #2 * O_HEADER            // ... less two headers: twice the payload
    sta ALLOC_SIZE
    bcs !+
    dec ALLOC_SIZE+1
!:
    lda ALLOC_SIZE+1
    bne !+
    lda ALLOC_SIZE
    cmp #2 * ARRAY_CAP0
    bcs !+
    lda #2 * ARRAY_CAP0
    sta ALLOC_SIZE
!:
    jsr rs_push_w0               // heap_realloc takes the handle off RS
    jsr heap_realloc             // A = 0: the heap cannot supply it
    tax
    beq _ag_oom
    rts
_ag_oom:
    jmp panic_oom

// -----------------------------------------------------------------------------
// array_del / list_del — remove the item at slot `index`; the items after it
// move one slot down. O_LEN -= 1. An index past the end does nothing.
//   in:  RS: container (consumed). RV = the index (a plain word).
// array_del_n — the same for A slots from `index` on (1 or 2: a dict's entry
//   is two), in one move. Fewer than A slots from there to the end: nothing.
// V4'.
// -----------------------------------------------------------------------------
array_del:
list_del:
    lda #1
array_del_n:
    preamble_args(1)             // (keeps A)
    sta B4                       // the slots to go
    jsr rs_peek_w0               // W0 = the container
    lda RV
    sta B6
    lda RV+1
    sta B7                       // B6:B7 = the index
    jsr deref_W0_len_b0          // W2 = payload, B0:B1 = O_LEN
    sec                          // B2:B3 = O_LEN - n - index: the slots that
    lda B0                       // move ...
    sbc B4
    sta B2
    lda B1
    sbc #0
    sta B3
    bcc _adel_done
    sec
    lda B2
    sbc B6
    sta B2
    lda B3
    sbc B7
    sta B3
    bcc _adel_done               // ... borrows when index + n > O_LEN
    lda B6
    ldx B7
    jsr slot_w2                  // W3 = the slot
    lda B4
    asl                          // (C = 0)
    adc W3
    sta W2
    lda W3
    sta GC_DEST
    lda W3+1
    sta GC_DEST+1
    adc #0
    sta W2+1                     // from past the slots (W2) into the first
    lda B2
    asl
    sta W3
    lda B3
    rol
    sta W3+1                     // slots → bytes
    jsr mem_copy_down
    jsr block_w0_to_w2           // O_LEN -= n: A = its low byte, Y = 0
    sec
    sbc B4
    sta (W2),y
    bcs _adel_done
    iny
    lda (W2),y
    sbc #0
    sta (W2),y
_adel_done:
    jmp postamble

// -----------------------------------------------------------------------------
// array_merge — `a + b` for two sequences of one type (STR / LIST / TUPLE):
// a new object of that type with a's payload, then b's.
//   in:  RS [a, b] — a is deeper, b is top.
//   out: RV = the new object. The two are off RS.
//
// The two types must be the same (ERR_TYPE; Admiral matches Python here — no
// list ↔ tuple promotion across `+`). A result that does not fit a block is
// ERR_OOM.
// No frame: expression context (led_plus). clobbers: W0..W3, B2..B6.
// -----------------------------------------------------------------------------
array_merge:
    // The two types must be one, and a sequence's: B6 = it, the result's
    // type. (type_class: a number's class is no sequence.)
    jsr rs_peek2_w0_w1           // W0 = a, W1 = b
    jsr w0_type
    jsr type_class
    sta B6
    jsr w1_type
    jsr type_class
    cmp B6
    beq _amrg_same
    jmp _amrg_type               // (out of a branch's reach)
_amrg_same:
    jsr _is_seq_type
    bne _amrg_type

    jsr deref_W0_to_W2
    sta B2
    stx B3                       // B2:B3 = a's length
    jsr deref_W1_to_W3
    sta B4
    stx B5                       // B4:B5 = b's
    lda B6
    cmp #TYPE_STR
    beq !+
    asl B2                       // slots → bytes (a container has fewer
    rol B3                       // than 32768)
    asl B4
    rol B5
!:
    clc
    lda B2
    adc B4
    sta ALLOC_SIZE
    lda B3
    adc B5
    sta ALLOC_SIZE+1
    bcs _amrg_oom                // more than a block holds
    ldx B6
    cpx #TYPE_STR
    bne _amrg_alloc
    lda ALLOC_SIZE+1
    bne _amrg_alloc
    lda ALLOC_SIZE
    cmp #3
    bcs _amrg_alloc
    // Two characters at most: gathered in OUT_BUF, a short string.
    ldy #0
!:
    cpy B2
    beq !+
    lda (W2),y
    sta OUT_BUF,y
    iny
    bne !-                       // (always)
!:
    tya
    tax
    ldy #0
!:
    cpy B4
    beq !+
    lda (W3),y
    sta OUT_BUF,x
    inx
    iny
    bne !-                       // (always)
!:
    jsr str_short_buf
    bcc !+
    jmp rs_drop2
!:
    ldx #TYPE_STR
_amrg_alloc:
    jsr seq_new                  // RV; GC_DEST = its payload

    // Both sources are derefed here, after the allocation (a collection may
    // have moved them); mem_copy_down moves GC_DEST on by what it copied.
    lda B2
    ldx B3
    ldy #2                       // a
    jsr _amrg_copy
    lda B4
    ldx B5
    ldy #0                       // b
    jsr _amrg_copy
    jmp rs_drop2
_amrg_type:
    jmp panic_type
_amrg_oom:
    jmp panic_oom

// A:X bytes of the payload of the RS slot at Y (2 * its depth) to (GC_DEST).
//   clobbers: A, X, Y, W0, W2, W3.
_amrg_copy:
    sta W3
    stx W3+1
    jsr rs_peek_at_w0
    jsr deref_W0_to_W2
    jmp mem_copy_down

// -----------------------------------------------------------------------------
// array_repeat — `seq * n`: a sequence's payload n times over.
//   in:  RS [sequence, n] — the sequence is deeper, the count is top.
//   out: RV = a new object of the sequence's type. The two are off RS.
//
// n is an INT or a BOOL (ERR_TYPE otherwise); a negative n is 0. A result
// that does not fit a block is ERR_OOM, and so is an n of 65536 or more.
// No frame: expression context (led_star). clobbers: W0..W3, B0..B7.
// array_repeat_f is the framed entry, for a plugin (SYS_ARRAY_REPEAT).
// -----------------------------------------------------------------------------
// (A plugin gets an object whatever the length — SORT writes into its clone.)
array_repeat_f:
    preamble_args(2)
    jsr _array_repeat            // (takes the two off RS, as the frame would)
    jmp postamble

array_repeat:
    jsr _array_repeat
    jsr rv_type
    cmp #TYPE_STR
    bne !+
    jmp str_norm
!:
    rts
_array_repeat:
    jsr rs_peek2_w0_w1           // W0 = the sequence, W1 = n
    jsr int_load_b               // B4..B7 = n
    jsr w0_type
    jsr _is_seq_type
    bne _amrg_type
    pha
    jsr deref_W0_to_W2           // A:X = the length
    sta B0
    stx B1
    lda #0
    sta B2
    sta B3
    pla
    tax                          // X = the type: mul32 keeps it
    cpx #TYPE_STR
    beq !+
    asl B0                       // slots → bytes
    rol B1
!:                               // B0..B3 = the bytes of one copy
    lda B7
    bpl !+
    lda #0                       // a negative count is none
    sta B4
    sta B5
    sta B6
    sta B7
!:
    lda B6
    ora B7
    bne _amrg_oom
    lda B0
    sta W3
    lda B1
    sta W3+1                     // W3 = the same: mem_copy_down's count
    jsr mul32                    // W0:W1 = all the bytes (keeps X, W3)
    lda W1
    ora W1+1
    bne _amrg_oom
    lda W0
    sta ALLOC_SIZE
    lda W0+1
    sta ALLOC_SIZE+1
    jsr seq_new                  // RV; GC_DEST = its payload

    // Nothing allocates from here on: the source is derefed once.
    // mem_copy_down moves GC_DEST on and keeps W3 and W2's low byte; the
    // rounds are counted in the bytes still to write.
    jsr rs1_deref_w2             // W2 = the sequence's payload
    lda W2+1
    sta B0
_arep_loop:
    lda ALLOC_SIZE
    ora ALLOC_SIZE+1
    beq _arep_done
    lda B0
    sta W2+1
    jsr mem_copy_down
    sec
    lda ALLOC_SIZE
    sbc W3
    sta ALLOC_SIZE
    lda ALLOC_SIZE+1
    sbc W3+1
    sta ALLOC_SIZE+1
    bcs _arep_loop               // always: a whole number of copies
_arep_done:
    jmp rs_drop2

// -----------------------------------------------------------------------------
// array_find — `needle in container` for a LIST / TUPLE: a linear scan, the
// items compared with val_eq (numbers by value, strings by their bytes,
// containers item by item).
//   in:  RS — needle (deeper), container (top).
//   out: A = 1 if an item is equal to the needle, else 0. The two are off RS.
// No frame: expression context (led_in). clobbers: X, Y, W0, W2, B0, B1.
// val_eq allocates nothing and keeps the W/B file, so the slot pointer and
// the count live through it.
// -----------------------------------------------------------------------------
array_find:
    jsr rs0_deref_w2             // W2 = the slots, A:X = their count
    sta B0
    stx B1
_afind_loop:
    lda B0
    ora B1
    beq _afind_end               // A = 0: not there
    jsr rs_over                  // the needle
    ldy #1
    lda (W2),y
    tax
    dey
    lda (W2),y
    jsr rs_push_const_ax         // the item
    jsr val_eq                   // A = 1 / 0; takes both
    tay
    bne _afind_end
    jsr inc_w2_w
    jsr inc_w2_w
    jsr dec_b01_w
    jmp _afind_loop
_afind_end:
    tax
    jsr rs_drop2
    txa
    rts
