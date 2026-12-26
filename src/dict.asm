// -----------------------------------------------------------------------------
// dict.asm — TYPE_DICT primitives. Mirrors Admiral's dict2.dasm16.
//
// A dict is a SORTED ARRAY of entries, flat in its own block — two slots an
// entry, the key and then the value:
//
//   payload = key 0, value 0, key 1, value 1, ...       (handles, as a list's)
//   O_LEN   = the slots in use: 2 * the number of entries
//
// To everything that treats a container as a row of handles a dict is a
// list with an even length: the collector's marker, val_cmp / val_eq (key,
// value, key ... is the order of the (key, value) pairs), SAVE / LOAD, the
// allocator and _array_grow. Only what shows an *entry* to the user knows
// the two-slot layout: this file, LEN, KEYS / VALUES, the renderer
// (print.asm), `FOR ... IN` and `DEL` (parser.asm). An entry is no object:
// 4 bytes of the dict's block, nothing allocated per insert, nothing a
// program can hold on to (`FOR P IN D` gets a fresh tuple).
//
// Lookup is **binary search** by key (`dict_find`: str_cmp for string keys,
// val_cmp for the rest), in byte offsets — an entry's place is its offset
// from the first one, a multiple of 4. Insertion: the search leaves the
// place, `_ains_n` (array.asm: the list insert, with two slots) opens it.
// Update of an existing key: the value slot is rewritten. Deletion:
// `array_del_n` closes both slots in one move. Mutation cost is O(n);
// lookup is O(log n).
//
// A miss is a flag, never a value: dict_search / dict_find / dict_chain
// answer in Z, and whoever reads a value for user code turns a miss into
// NONE itself (sub_read, led_dot). There is no "missing" object.
//
// Supported key types: anything val_cmp orders consistently — int, bool,
// float, str, tuple-of-orderable. Heterogeneous keys are tolerated (val_cmp
// orders different type classes: numbers, strings, the rest).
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
//   out: RV = new dict handle, O_LEN = 0; H_SIZE = O_HEADER + 4 * entries.
//   clobbers: A, X, Y, GC_DEST. No frame, no W/B register (array_new_cap).
// -----------------------------------------------------------------------------
.const DICT_CAP0  = 4
.const SCOPE_CAP0 = 8
dict_alloc:
    lda #DICT_CAP0
dict_alloc_a:
    asl                          // two slots an entry
    ldx #TYPE_DICT
    jmp array_new_cap            // O_LEN = 0: the slots are capacity

// -----------------------------------------------------------------------------
// dict_search — binary search of a dict for a key object.
//   in:  W0 = dict handle, W1 = key handle (any type)
//   out: A = 1 (Z clear) on a hit, 0 (Z set) on a miss;
//        RV = the entry's place, or the place the key would be inserted at:
//        a byte offset from the first entry, 4 an entry (entry i is 4 * i).
//        W1 = the dict's block (dict_slot / dict_val / dict_put_rs take the
//        two from there).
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
// A miss leaves the place in RV for dict_ins_x: whoever has searched need
// not search again to insert.
//
// Neither builds a frame: they work in the register file of the V4' body
// that calls them (nud_name runs in expr_a's, whose only live register
// is B7), and RS and FS are left alone. Nothing allocates, so every pointer
// stays valid.
//
// The order is val_cmp's. A string key against a stored string is
// str_cmp — ~300 cycles per probe instead of a val_cmp frame — and against
// any other stored type the type classes decide, as they do in val_cmp:
// every number (INT, BOOL, FLOAT — one class, whatever the tag) sorts before
// every string, everything else after. A non-string key goes through val_cmp
// itself.
//
//   lo = 0; hi = 2 * O_LEN                (byte offsets, multiples of 4)
//   while lo < hi:
//     mid = ((lo + hi) / 2) & ~3;  c = cmp(key, the key at mid)
//     c == 0: hit at mid;  c < 0: hi = mid;  c > 0: lo = mid + 4
//   miss: insert at lo
// -----------------------------------------------------------------------------
dict_search:
    jsr dict_key
    jmp dict_find

// dict_key — a key object as dict_find's key.
//   in:  W1 = key handle
//   out: W2 / B0:B1 / B6 set (a string — or a TYPE_NAME, DEL's target — by
//        its bytes, B6 = 0; any other type as its handle, B6 != 0).
//        clobbers: A, X, Y, W3.
dict_key:
    jsr w1_type                  // (a small INT is a key like any number)
    cmp #TYPE_STR
    beq _dk_str
    cmp #TYPE_NAME
    beq _dk_str
    lda W1
    ldx W1+1                     // Y = H_TYPE != 0: val_cmp decides
_dk_set:
    sta W2
    stx W2+1
    sty B6
    rts
_dk_str:
    jsr deref_W1_to_W3           // W3 = the key's bytes, A:X = their length
    sta B0
    stx B1
    lda W3
    ldx W3+1
    ldy #0
    beq _dk_set                  // always

_df_miss:                        // (here: within a branch of the loop's top)
    lda W0
    sta RV
    lda W0+1
    sta RV+1
    lda #0
    rts

dict_find:
    .errorif H_TYPE == 0, "dict_key: B6 = H_TYPE must be non-zero"
    // W1 = the dict's block; hi (B4:B5) = the bytes in use; lo (W0) = 0.
    ldy #H_PTR
    lda (W0),y
    sta W1
    iny
    lda (W0),y
    sta W1+1
    ldy #O_LEN
    lda (W1),y
    asl
    sta B4
    iny
    lda (W1),y
    rol
    sta B5                       // hi = 2 * O_LEN: the payload bytes in use
    lda #0
    sta W0
    sta W0+1
    lda W2+1
    sta _df_keyhi + 1            // str_cmp steps W2+1 on a 256-byte key
    // DF_KEY = the key's first two characters as a short string's word:
    // against a stored short string that word decides — a longer key with
    // the same two is the greater. 0: a character no short string has.
    lda B6
    bne _df_loop
    lda B1
    bne _dfk_two
    ldx B0
    beq _dfk_empty
    dex
    beq _dfk_one                 // (A = 0)
_dfk_two:
    ldy #1
    lda (W2),y
    beq _dfk_none
    bmi _dfk_none
_dfk_one:
    asl
    sec
    rol
    sta DF_KEY
    ldy #0
    lda (W2),y
    beq _dfk_none
    bmi _dfk_none
    rol
    sta DF_KEY+1
    jmp _df_loop
_dfk_empty:
    sta DF_KEY+1
    lda #1
    .byte $2C
_dfk_none:
    lda #0
    sta DF_KEY
_df_loop:
    lda W0
    cmp B4
    lda W0+1
    sbc B5
    bcc !+
    jmp _df_miss                 // lo >= hi
!:
    // RV = mid = (lo + hi) / 2 — the carry of the sum is its 17th bit.
    clc
    lda W0
    adc B4
    tax
    lda W0+1
    adc B5
    ror
    sta RV+1
    txa
    ror
    and #$FC                     // a whole entry: 4 bytes
    sta RV
    clc
    adc W1
    sta W3
    lda RV+1
    adc W1+1
    sta W3+1                     // W3 = the entry (less O_HEADER)
    ldy #O_HEADER
    lda (W3),y
    tax
    iny
    lda (W3),y
    sta W3+1
    stx W3                       // W3 = the stored key
    lda B6
    beq _df_strkey
    jmp _df_generic              // (out of a branch's reach)
_df_strkey:
    txa
    lsr
    bcs _df_odd
    ldy #H_TYPE
    lda (W3),y
    cmp #TYPE_STR                // (a stored key is never a TYPE_NAME: assign)
    beq _df_str
    // Not a string: the classes decide (type_class). A number is below
    // every string — by its class, not its tag: TYPE_BOOL and TYPE_FLOAT
    // are numbered above TYPE_STR — and every other type is above them.
    .errorif TYPE_STR != TYPE_INT + 1, "dict_find: only a number's tag may be below TYPE_STR"
    jsr is_num_type              // (keeps A, X, Y)
    beq _df_upper                // a number: the key is larger
    bne _df_lower                // always: the key is smaller
_df_odd:
    lsr
    bcs _df_upper                // a small INT: a number, below the key
    lda DF_KEY
    beq _df_unpack
    lda DF_KEY+1
    cmp W3+1
    bne !+
    lda DF_KEY
    cmp W3
    bne !+
    lda B1                       // the same two characters
    bne _df_upper
    lda B0
    cmp #3
    bcs _df_upper
    bcc _df_hit                  // (always)
!:
    bcs _df_upper
    bcc _df_lower                // (always)
_df_unpack:
    ldy W3
    lda W3+1
    ldx #W3
    jsr short_unpack
    sta B2
    stx B3
    jmp _df_cmp
_df_str:
    ldy #H_PTR
    lda (W3),y
    tax
    iny
    lda (W3),y
    sta W3+1
    stx W3                       // W3 = the stored key's block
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
_df_cmp:
    jsr str_cmp                  // A = cmp(key, stored)
_df_keyhi:
    ldx #$00                     // (patched) the key pointer's high byte back
    stx W2+1
    tay                          // N, Z from the result again
_df_step:
    beq _df_hit
    bmi _df_lower
_df_upper:
    // lo = mid + 4
    clc
    lda RV
    adc #4
    sta W0
    lda RV+1
    adc #0
    sta W0+1
    jmp _df_loop
_df_lower:
    // hi = mid
    lda RV
    sta B4
    lda RV+1
    sta B5
    jmp _df_loop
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
// dict_slot — W3 = the entry at offset RV of the dict whose block is in W1
// (as dict_find leaves the two), less O_HEADER: the key is the word at
// (W3), O_HEADER, the value the one at O_HEADER + 2. clobbers: A.
// dict_val — RV = the value of that entry. clobbers: A, Y, W3.
// -----------------------------------------------------------------------------
dict_val:
    jsr dict_slot
    ldy #O_HEADER + 2
    lda (W3),y
    sta RV
    iny
    lda (W3),y
    sta RV+1
    rts

dict_slot:
    clc
    lda RV
    adc W1
    sta W3
    lda RV+1
    adc W1+1
    sta W3+1
    rts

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
    jsr dict_val                 // RV = the value — any word: a small INT's
    lda #1                       // high byte may be 0, so Z is cleared here
!:
    rts

// -----------------------------------------------------------------------------
// dict_chain — dict_find in the dict A:X and then in every dict linked from
// it: the value of the key "^" (a scope's parent, an object's prototype),
// followed while it is a dict.
//   in:  A:X = dict handle; the key as for dict_find (W2, B0:B1, B6).
//   out: Z clear on a hit — W1 / RV as dict_find leaves them, so
//        dict_val gives the value — or Z set at the end of the chain.
//   clobbers: A, X, Y, W0, W1, W3, B2..B5, RV, RV2. The key is kept.
// No frame (see dict_find).
//
// A chain is followed for 255 links and no further: one that leads back
// into itself (`O["^"] = O`) is ERR_STACK instead of a loop nothing can
// break (no yield point in here, so RUN/STOP is not seen). The count is a
// byte of this routine — nothing in here yields, so the tasks cannot collide.
// -----------------------------------------------------------------------------
dict_chain:
    ldy #0
    sty _dc_links                // 255 links to go
_dc_dict:
    sta RV2
    stx RV2+1                    // RV2 = the dict being searched
    jsr _dc_find
    bne _dc_rts
    // Not here: the link — same dict, the one-byte string key "^" (the
    // bytes of STR_PARENT).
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
    lda #<_dc_link
    sta W2
    lda #>_dc_link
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
    jsr dict_val            // RV = the linked value
    // Only a dict is a link (`LOCALS()["^"] = 5` is none).
    jsr rv_type
    cmp #TYPE_DICT
    bne _dc_end
    dec _dc_links
    beq _dc_loop
    lda RV
    ldx RV+1
    bne _dc_dict                 // always: no handle lives in page 0
_dc_end:
    lda #0
_dc_rts:
    rts
_dc_loop:
    jmp panic_stack
_dc_links:
    .byte 0
_dc_link:
    .byte $5E                    // "^": the bytes of STR_PARENT

_dc_find:
    lda RV2
    sta W0
    lda RV2+1
    sta W0+1
    jmp dict_find

// -----------------------------------------------------------------------------
// dict_set   — insert or update (key → value).
//   in:  RS bottom→top: dict, key, value.
//   out: dict[key] = value. All three args consumed.
//   V4': the caller's W0..W3 / B0..B7 come back. The entry of a plugin
//   (SYS_DICT_SET) and of the callers that keep registers across it
//   (the cold ones).
//
// dict_set_x — the same with no frame, in the caller's register file.
//   out: the three are off RS; W0 = the value.
//   clobbers: A, X, Y, W0..W3, B0..B6, RV, GC_DEST. B7 is kept (an rbp, a
//   counter). The hot callers: a call's keyword arguments (scope_set_x), a
//   dict literal, `c[k] = v`.
//
// dict_ins_x — the insert alone, for a caller that has searched already.
//   in:  RS as dict_set's; A:X = the place the key belongs at — what
//        dict_find / dict_search left in RV on a miss (0 for an empty dict,
//        and for a key that goes before every other).
//        The key must not be in the dict.
//   out / clobbers: as dict_set_x. Allocates nothing while the dict has
//   room; a full one grows (_array_grow: may collect).
//
// 1. Binary-search the dict for `key` (dict_search).
// 2. Hit: the entry's value slot gets the new value.
// 3. Miss: key and value go into two new slots at the place (_ains_n).
// -----------------------------------------------------------------------------
dict_set:
    preamble_args(3)
    jsr dict_set_x               // (takes the three off RS, as the frame would)
    jmp postamble

dict_set_x:
    ldy #4
    jsr rs_peek_at_w0            // the dict
    ldy #2
    jsr rs_peek_at_w1            // the key
    jsr dict_search              // A = hit; RV = the place; W1 = the dict's block
    beq _ds_miss
    jsr dict_put_rs              // W0 = the value, off RS
    jmp rs_drop2                 // the key, the dict
_ds_miss:
    lda RV
    ldx RV+1
    // fall through

dict_ins_x:
    sta B6
    lda B7
    pha                          // the caller's B7 waits
    txa
    lsr
    sta B7
    ror B6                       // B6:B7 = the entry's first slot: offset / 2
    lda #4
    jsr _ains_n                  // RS: dict, key, value — two slots, in that order
    pla
    sta B7
    jsr rs_pop_w0                // W0 = the value
    jmp rs_drop2                 // the key, the dict

// dict_put_rs — the value on RS top (taken off) into the entry that
// dict_find / dict_search just found (W1 = the dict's block, RV = its
// place): what an update of a bound name or an existing key comes to.
//   out: W0 = the value. clobbers: A, X, Y, W3.
dict_put_rs:
    jsr dict_slot                // W3 = the entry
    jsr rs_pop_w0                // the value
    ldy #O_HEADER + 2
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y
    rts
