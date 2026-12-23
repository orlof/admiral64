// -----------------------------------------------------------------------------
// dict.asm — TYPE_DICT primitives. Mirrors Admiral's dict2.dasm16.
//
// A dict is a SORTED ARRAY of (key, value) 2-tuples — payload layout
// identical to TYPE_LIST. Type tag is what distinguishes lookup semantics:
//
//   payload[i] = handle to a 2-tuple [key_handle, value_handle]
//
// Lookup is **binary search** by key (`dict_find`: str_cmp for string keys,
// val_cmp for the rest). Insertion: binary search to find insert position,
// then `array_insert` shifts subsequent entries up. Update of an existing
// key: the pair object is rewritten in place. Deletion: binary search, then `array_del` shifts
// down. Mutation cost is O(n); lookup is O(log n).
//
// Supported key types: anything val_cmp orders consistently — int, bool,
// str, tuple-of-orderable. Heterogeneous keys are tolerated (val_cmp falls
// back to type-tag order for cross-type compares).
//
// The dict reuses array.asm's `_array_alloc_init`, `array_insert`, `array_del`,
// `array_set_leaf` — no new payload layout, no new GC tracer, no new val_eq
// dispatch. `gc_mark` and `val_eq` already include TYPE_DICT in their
// container-recursion dispatchers.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "array.asm"

// -----------------------------------------------------------------------------
// dict_alloc   — allocate an empty dict with room for DICT_CAP0 entries: what
//                the first insert used to grow it to (the array floor, 4
//                slots / 8 bytes), so the first entries cost no heap_realloc.
// dict_alloc_a — the same with room for A entries (1..127): a call's scope
//                asks for more (scope_push_child).
//   out: RV = new dict handle, O_LEN = 0.
// -----------------------------------------------------------------------------
.const DICT_CAP0  = 4
.const SCOPE_CAP0 = 8
dict_alloc:
    lda #DICT_CAP0
dict_alloc_a:
    preamble_args(0, 0)
    ldx #TYPE_DICT
    jsr _array_alloc_init        // A slots, zeroed, O_LEN = A
    jsr rv_to_w0
    jsr block_w0_to_w2           // W2 = the block, Y = 0
    tya
    sta (W2),y                   // O_LEN = 0: the slots are capacity
    jmp postamble

// -----------------------------------------------------------------------------
// dict_search — binary search of a dict for a key object.
//   in:  W0 = dict handle, W1 = key handle (any type)
//   out: A = 1 (Z clear) on a hit, 0 (Z set) on a miss;
//        RV = the entry's index, or the index the key would be inserted at.
//        W1 = the dict's block (dict_pair / dict_pair_val take it there).
//   clobbers: X, Y, W0..W3, B0..B6.
//
// dict_find — the search itself.
//   in:  W0 = dict handle
//        B6 = 0:  W2 = the key's bytes, B0:B1 = their length. A string key
//                 that need not be an object: a name still in the source text.
//        B6 != 0: W2 = key handle, any type.
//   out: as dict_search. clobbers: X, Y, W0, W1, W3, B2..B5. W2, B0, B1,
//        B6 and B7 come back unchanged.
//
// Neither builds a frame: they work in the register file of the V4' body
// that calls them (nud_name runs in expr_a's, whose only live register
// is B7), and RS and FS are left alone. Nothing allocates, so every pointer
// stays valid.
//
// The order is val_cmp's. A string key against a stored string or name is
// str_cmp — ~300 cycles per probe instead of a val_cmp frame — and against
// any other stored type the type tags decide, as they do in val_cmp. A
// non-string key goes through val_cmp itself.
//
//   lo = 0; hi = O_LEN
//   while lo < hi:
//     mid = (lo + hi) / 2;  c = cmp(key, entry[mid].key)
//     c == 0: hit at mid;  c < 0: hi = mid;  c > 0: lo = mid + 1
//   miss: insert at lo
// -----------------------------------------------------------------------------
dict_search:
    jsr dict_key
    jmp dict_find

// dict_key — a key object as dict_find's key.
//   in:  W1 = key handle
//   out: W2 / B0:B1 / B6 set (a string or name by its bytes, B6 = 0; any
//        other type as its handle, B6 != 0). clobbers: A, X, Y, W3.
dict_key:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_STR
    beq _dk_str
    cmp #TYPE_NAME
    beq _dk_str
    lda W1
    ldx W1+1
    bne _dk_set                  // always; Y = H_TYPE != 0: val_cmp decides
_dk_str:
    jsr deref_W1_to_W3           // W3 = the key's bytes, A:X = their length
    sta B0
    stx B1
    lda W3
    ldx W3+1
    ldy #0
_dk_set:
    sta W2
    stx W2+1
    sty B6
    rts

dict_find:
    .errorif H_TYPE == 0, "dict_key: B6 = H_TYPE must be non-zero"
    // W1 = the dict's block; hi (B4:B5) = entry count; lo (W0) = 0.
    ldy #H_PTR
    lda (W0),y
    sta W1
    iny
    lda (W0),y
    sta W1+1
    ldy #O_LEN
    lda (W1),y
    sta B4
    iny
    lda (W1),y
    sta B5
    lda #0
    sta W0
    sta W0+1
    lda W2+1
    sta _df_keyhi + 1            // str_cmp steps W2+1 on a 256-byte key
_df_loop:
    lda W0
    cmp B4
    lda W0+1
    sbc B5
    bcs _df_miss                 // lo >= hi
    // RV = mid = (lo + hi) / 2 — the carry of the sum is its 17th bit.
    clc
    lda W0
    adc B4
    sta RV
    lda W0+1
    adc B5
    ror
    sta RV+1
    ror RV
    jsr dict_pair                // W3 = the entry's pair object
    ldy #O_HEADER + 2*DICT_KEY
    jsr _df_w3_ind               // W3 = the stored key
    lda B6
    bne _df_generic
    ldy #H_TYPE
    lda (W3),y
    cmp #TYPE_NAME
    beq _df_str
    cmp #TYPE_STR
    beq _df_str
    bcs _df_lower                // a type above TYPE_STR: the key is smaller
    bcc _df_upper                // TYPE_INT: the key is larger
_df_str:
    ldy #H_PTR
    jsr _df_w3_ind               // W3 = the stored key's block
    ldy #O_LEN
    lda (W3),y
    sta B2
    iny
    lda (W3),y
    sta B3
    clc
    lda W3
    adc #O_HEADER
    sta W3
    bcc !+
    inc W3+1
!:
    jsr str_cmp                  // A = cmp(key, stored)
_df_keyhi:
    ldx #$00                     // (patched) the key pointer's high byte back
    stx W2+1
    tay                          // N, Z from the result again
_df_step:
    beq _df_hit
    bmi _df_lower
_df_upper:
    // lo = mid + 1
    ldx RV
    ldy RV+1
    inx
    bne !+
    iny
!:
    stx W0
    sty W0+1
    jmp _df_loop
_df_lower:
    // hi = mid
    lda RV
    sta B4
    lda RV+1
    sta B5
    jmp _df_loop
_df_miss:
    lda W0
    sta RV
    lda W0+1
    sta RV+1
    lda #0
    rts
_df_hit:
    lda #1
    rts
_df_generic:
    // val_cmp(key, stored). A V4' routine: W/B come back, RV (mid) does not.
    lda RV
    pha
    lda RV+1
    pha
    rs_push(W2)
    rs_push(W3)
    jsr val_cmp                  // A = $FF / $00 / $01; consumes both
    tax
    pla
    sta RV+1
    pla
    sta RV
    txa
    jmp _df_step

// -----------------------------------------------------------------------------
// dict_pair — W3 = the pair object (its O_LEN word) of entry RV of the dict
// whose block is in W1 (as dict_find leaves it). clobbers: A, X, Y.
// dict_pair_val — RV = the value of entry RV. clobbers: A, X, Y, W3.
// -----------------------------------------------------------------------------
dict_pair_val:
    jsr dict_pair
    ldy #O_HEADER + 2*DICT_VAL
    lda (W3),y
    sta RV
    iny
    lda (W3),y
    sta RV+1
    rts

dict_pair:
    lda RV
    asl
    sta W3
    lda RV+1
    rol
    sta W3+1
    clc
    lda W3
    adc W1
    sta W3
    lda W3+1
    adc W1+1
    sta W3+1                     // W3 = block + 2 * index
    ldy #O_HEADER
    jsr _df_w3_ind               // W3 = the pair's handle
    ldy #H_PTR
// _df_w3_ind — W3 = the word at (W3),Y. clobbers: A, X, Y.
_df_w3_ind:
    lda (W3),y
    tax
    iny
    lda (W3),y
    sta W3+1
    stx W3
    rts

// -----------------------------------------------------------------------------
// dict_get — look up `key`, return value handle or MISSING.
//   in:  RS: dict (deeper), key (top).
//   out: RV = value handle, or MISSING if key not present (a NONE value is a
//        hit). Args consumed. Plugins get NONE for a miss (dict_get_none).
// -----------------------------------------------------------------------------
dict_get:
    preamble_args(2, 0)
    jsr rs_peek2_w0_w1            // W0 = dict, W1 = key
    jsr dict_search

    beq _dg_miss                 // MISSING, never NONE: a NONE value is a hit
    jsr dict_pair_val
    jmp postamble
_dg_miss:
    jmp postamble_return_missing

// -----------------------------------------------------------------------------
// dict_attr  — the value of a name along the prototype chain: `O.A`.
//   in:  W0 = dict, W2 = the name's bytes (the source text will do),
//        B0:B1 = their length.
// A dict storing `^` → other_dict makes that other dict its prototype: a
// miss looks the key up there, and so on along the chain. A NONE value stops
// the walk like any hit. Used by attribute access and method dispatch on
// TYPE_DICT; a subscript (sub_read) reads the dict's own entries.
// It is the link a call's scope has to the root scope, and the same walk:
// an object's prototype and a scope's parent are one thing. "^" is no
// identifier, so no assignment to a name makes a link by accident (the
// link used to be "_", which the shell also binds its last result to).
// dict_proto — the same for a key set up by dict_key (W2 / B0:B1 / B6).
//   out: Z clear and RV = the value on a hit; Z set on a miss.
//   clobbers: as dict_chain. No frame, no allocation.
// -----------------------------------------------------------------------------
dict_attr:
    lda #0
    sta B6
dict_proto:
    lda W0
    ldx W0+1
    jsr dict_chain
    beq !+
    jmp dict_pair_val            // RV = the value; Z clear (a handle's high
!:                               // byte is never 0)
    rts

// -----------------------------------------------------------------------------
// dict_chain — dict_find in the dict A:X and then in every dict linked from
// it: the value of the key "^" (a scope's parent, an object's prototype),
// followed while it is a dict.
//   in:  A:X = dict handle; the key as for dict_find (W2, B0:B1, B6).
//   out: Z clear on a hit — W1 / RV as dict_find leaves them, so
//        dict_pair_val gives the value — or Z set at the end of the chain.
//   clobbers: A, X, Y, W0, W1, W3, B2..B5, RV, RV2. The key is kept.
// No frame (see dict_find). A link that leads back into the chain loops, as
// it always did.
// -----------------------------------------------------------------------------
dict_chain:
    sta RV2
    stx RV2+1                    // RV2 = the dict being searched
    jsr _dc_find
    bne _dc_rts
    // Not here: the link — same dict, the one-byte string key "^" (the
    // bytes of the static STR_PARENT).
    // The caller's key waits on the HW stack meanwhile.
    lda W2
    pha
    lda W2+1
    pha
    lda B0
    pha
    lda B1
    pha
    lda B6
    pha
    lda #<(STR_PARENT_OBJ + O_HEADER)
    sta W2
    lda #>(STR_PARENT_OBJ + O_HEADER)
    sta W2+1
    ldx #1
    stx B0
    dex
    stx B1
    stx B6
    jsr _dc_find
    tay                          // Y = found
    pla
    sta B6
    pla
    sta B1
    pla
    sta B0
    pla
    sta W2+1
    pla
    sta W2
    tya
    beq _dc_rts
    jsr dict_pair_val            // RV = the linked value
    // Only a dict is a link (`LOCALS()["^"] = 5` is none).
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_DICT
    bne _dc_end
    lda RV
    ldx RV+1
    bne dict_chain               // always: no handle lives in page 0
_dc_end:
    lda #0
_dc_rts:
    rts

_dc_find:
    lda RV2
    sta W0
    lda RV2+1
    sta W0+1
    jmp dict_find

// -----------------------------------------------------------------------------
// dict_get_none — dict_get with NONE for a miss: the plugin ABI (SYS_DICT_GET)
// and every path that hands a lookup result to user code (`D[K]`, `O.A`).
// rv_missing_to_none — leaf: RV = NONE if RV is MISSING. Clobbers A.
// -----------------------------------------------------------------------------
dict_get_none:
    jsr dict_get
rv_missing_to_none:
    lda RV
    cmp #<MISSING
    bne !+
    lda RV+1
    cmp #>MISSING
    bne !+
    lda #<NONE
    sta RV
    lda #>NONE
    sta RV+1
!:
    rts

// -----------------------------------------------------------------------------
// dict_set — insert or update (key → value).
//   in:  RS bottom→top: dict, key, value.
//   out: dict[key] = value. All three args consumed.
//
// 1. Binary-search the dict for `key` (dict_search).
// 2. Hit: the entry's pair object gets the new key and value. No allocation.
// 3. Miss: a fresh 2-tuple [key, value], array_insert at the insertion index.
// -----------------------------------------------------------------------------
dict_set:
    preamble_args(3, 0)
    // RS from the top: value (0), key (1), dict (2).
    rs_peek_at(W0, 2)            // dict
    rs_peek_at(W1, 1)            // key
    jsr dict_search              // A = hit; RV = index; W1 = the dict's block
    beq _ds_new
    // Hit: the entry keeps its pair object and its key — `D[TRUE] = X` on a
    // dict that has the key 1 changes the value of 1, as nud_name's own
    // store does — and only the value is replaced (so an assignment to a
    // bound name allocates nothing).
    jsr dict_pair                // W3 = the pair object
    rs_peek(W0)                  // value
    ldy #O_HEADER + 2*DICT_VAL
    jsr _ds_put
    jmp postamble
_ds_put:
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y
    rts

_ds_new:
    lda RV
    sta B6
    lda RV+1
    sta B7                       // B6:B7 = insertion index (RV is about to go)
    lda #2
    ldx #TYPE_TUPLE
    jsr _array_alloc_init        // RV = the pair (leaves B1..B7 alone)
    rs_push(RV)
    // RS: pair (off 0), value (off 1), key (off 2), dict (off 3).
    rs_peek_at(W0, 0)            // pair
    rs_peek_at(W1, 2)            // key
    lda #DICT_KEY
    jsr array_set_leaf
    rs_peek_at(W0, 0)
    rs_peek_at(W1, 1)            // value
    lda #DICT_VAL
    jsr array_set_leaf

    // Insert the pair at the index: the tail shifts up. In this frame — no
    // second one for array_insert.
    rs_peek_at(W0, 3)            // dict
    rs_push(W0)                   // RS off 0
    jsr rs_over                  // the pair again
    jsr _ains_core
    // postamble pops the two, the pair and the caller's three args.
    jmp postamble

// -----------------------------------------------------------------------------
// dict_del — remove the entry for `key`. No-op if key not present.
//   in:  RS: dict (deeper), key (top).
//   out: Args consumed.
// -----------------------------------------------------------------------------
dict_del:
    preamble_args(2, 0)
    // RS: key (off 0), dict (off 1).

    jsr rs_peek2_w0_w1            // dict
    jsr dict_search               // A = match flag; RV = index (word)
    beq _dd_done                 // miss → no-op

    // Stash word index, then stage RS + FS for array_del.
    lda RV
    sta B0
    lda RV+1
    sta B1

    jsr rs_over  // dict
    lda B0
    sta W0
    lda B1
    sta W0+1
    fs_push(W0)
    jsr array_del

_dd_done:
    jmp postamble
