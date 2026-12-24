// -----------------------------------------------------------------------------
// print.asm — the text of a value: one renderer, three places to put it.
//
// `render` walks a value and hands its text, byte by byte, to `out_char`,
// which jumps to the current sink:
//
//   screen_put_char — PRINT (print_value): nothing is allocated, a container
//                     is written as it is walked.
//   _out_count      — STR / REPR / HEX, first run: counts the bytes and keeps
//                     the first OUT_SMALL of them in OUT_BUF.
//   _out_store      — second run, only for a text longer than OUT_SMALL: into
//                     the string out_str allocated at its exact size.
//
// So a string is built with one allocation and no intermediate strings, and
// a short one (a number, a small list) with one walk:
//
//       jsr out_begin
//       jsr produce               // out_char for every byte
//       jsr out_str               // RV = the string
//       bcc done
//       jsr produce               // C = 1: once more, into the string
//   done:
//
// Nothing between out_begin and the end may allocate, yield or print: the
// sink is one global vector, the count lives in ALLOC_SIZE and the second
// run writes through a raw pointer into the heap. `render` allocates nothing
// (an INT's digits wait on the HW stack, a FLOAT's text is FOUT's at $0100).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "int_util.asm"
#import "float.asm"

// OUT_BUF ($02A8) and OUT_SMALL (32) are in defs.asm.

// -----------------------------------------------------------------------------
// out_char — one byte of text to the current sink.
//   in:  A = the byte
//   clobbers: A, X, Y, W2 (W3 / GC_DEST too when the screen scrolls).
//             W0, W1, B0..B7 are kept by every sink; the two that collect a
//             string keep W2, W3 and Y as well (A and X only).
// -----------------------------------------------------------------------------
out_char:
.label out_vec = * + 1
    jmp screen_put_char

// out_begin — start collecting a string: what out_char gets is counted, the
// head of it kept. out_screen — send it to the screen.
out_begin:
    lda #0
    sta ALLOC_SIZE
    sta ALLOC_SIZE+1
    lda #<_out_count
    ldx #>_out_count
    bne _out_set                     // always: no code in page 0
out_screen:
    lda #<screen_put_char
    ldx #>screen_put_char
_out_set:
    sta out_vec
    stx out_vec+1
    rts

_out_count:
    ldx ALLOC_SIZE+1
    bne _oc_count
    ldx ALLOC_SIZE
    cpx #OUT_SMALL
    bcs _oc_count
    sta OUT_BUF,x
_oc_count:
    inc ALLOC_SIZE
    bne _oc_rts
    inc ALLOC_SIZE+1
    bne _oc_rts
    jmp panic_oom                    // 64 KB of text
_oc_rts:
    rts

_out_store:
.label out_ptr = * + 1
    sta $FFFF
    inc out_ptr
    bne !+
    inc out_ptr+1
!:
    rts

// -----------------------------------------------------------------------------
// out_str — the text collected since out_begin as a new TYPE_STR.
//   out: RV = the string.
//        C = 0: it is complete.
//        C = 1: it is longer than OUT_SMALL and still empty; out_char now
//               writes into it — produce the same text once more.
//   May collect: every handle the producer needs is rooted by its caller.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
out_str:
    jsr alloc_str                    // ALLOC_SIZE bytes
    jsr deref_RV_to_W2               // W2 = the bytes, A:X = their count
    cpx #0
    bne _os_long
    cmp #OUT_SMALL + 1
    bcs _os_long
    tay
    beq _os_done
!:
    dey
    lda OUT_BUF,y
    sta (W2),y
    tya
    bne !-
_os_done:
    clc
    rts
_os_long:
    lda W2
    sta out_ptr
    lda W2+1
    sta out_ptr+1
    lda #<_out_store
    ldx #>_out_store
    jsr _out_set
    sec
    rts

// -----------------------------------------------------------------------------
// val_str  — RV = STR(RS top):  a string is its own text (the same handle).
// val_repr — RV = REPR(RS top): a string is quoted, as inside a container.
//   in:  RS top = the value; it stays there (the root while out_str
//        allocates) — the caller drops it.
//   clobbers: A, X, Y, W0..W3, B0..B3. B4..B7 are kept.
// -----------------------------------------------------------------------------
val_str:
    jsr rs_peek_w0_type
    cmp #TYPE_STR
    beq _vs_same
    cmp #TYPE_NAME
    bne val_repr
_vs_same:
    jmp rv_w0
val_repr:
    jsr out_begin
    jsr _vr_render
    jsr out_str
    bcc _oc_rts
_vr_render:
    jsr rs_peek_w0
    jmp render

// -----------------------------------------------------------------------------
// Numbers that are no objects, through out_char: what the kernel itself has
// to say (the boot banner's free bytes, the line of an error, HEX's digits).
// Nothing is allocated — the error handler runs after ERR_OOM too.
//
// out_hex_a   — A as two hex digits, upper case. clobbers: A, and what the
//               sink does (out_char).
// out_dec_ax  — A:X (0..65535) in decimal.
// out_dec_b0  — B0..B3, unsigned, in decimal.
//               Both clobber A, X, Y, B0..B3 and what the sink does.
// -----------------------------------------------------------------------------
out_hex_a:
    pha
    lsr
    lsr
    lsr
    lsr
    jsr _oh_digit
    pla
    and #$0F
_oh_digit:
    cmp #10
    bcc !+
    adc #($41 - $30 - 10 - 1)        // C = 1: 10..15 → 'A'..'F' below
!:
    adc #$30                         // 0..9 → '0'..'9'
    jmp out_char

out_dec_ax:
    sta B0
    stx B1
    lda #0
    sta B2
    sta B3
    beq out_dec_b0                   // always

// render's INT and FLOAT (here, within a branch of its type test).
//
// An INT: the sign, then the digits — the lowest comes first, so they wait
// on the HW stack above a 0 (at most 10 of them).
_r_int:
    jsr int_load_a                   // B0..B3 = the value
    lda B3
    bpl out_dec_b0
    lda #'-'
    jsr out_char
    jsr neg_b0                       // (INT_MIN stays $80000000: unsigned below)
out_dec_b0:
    lda #0
    pha
_ri_digit:
    jsr div10_b0                     // A = B0..B3 % 10, B0..B3 /= 10
    ora #'0'
    pha
    lda B0
    ora B1
    ora B2
    ora B3
    bne _ri_digit
_ri_out:
    pla
    beq _r_rts
    jsr out_char
    jmp _ri_out

// A FLOAT: FOUT's text at $0100, NUL-terminated, without the space it puts
// where a sign would be — and with ".0" after a text that has neither a '.'
// nor an exponent, so a FLOAT never reads as an INT: 3.0, not 3.
_r_float:
    jsr deref_W0_to_W2
    jsr _fp_unpack_to_fac1
    basic_op(BASIC_FOUT)
    ldx #$FF
    stx B1                           // bit 7: no '.' and no 'E' so far
_rf_next:
    inx
    stx B0
    lda $0100,x
    beq _rf_end
    cmp #' '
    beq _rf_next
    cmp #'.'
    beq _rf_frac
    cmp #$45                         // 'E'
    bne _rf_put
_rf_frac:
    lsr B1
_rf_put:
    jsr out_char
    ldx B0
    bpl _rf_next                     // always: the text is 16 bytes at most
_rf_end:
    bit B1
    bpl _r_rts
    lda #'.'                         // a whole number: 3 is written 3.0,
    jsr out_char                     // so a FLOAT never reads as an INT
    lda #'0'
    jmp out_char
_r_rts:
    rts

// -----------------------------------------------------------------------------
// print_value — PRINT's output of one value: a string as it is, anything
// else as REPR writes it. Straight to the screen: no string is built.
//   in:  RS top = the value (consumed).
//   clobbers: A, X, Y, W0..W3, B0..B3. B4..B7 are kept.
// -----------------------------------------------------------------------------
print_value:
    jsr out_screen
    jsr rs_pop_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq out_bytes
    // fall through

// -----------------------------------------------------------------------------
// render — the text of a value through out_char, as REPR writes it:
//   INT 12  FLOAT 1.5 / 3.0 / 1E+10  BOOL TRUE  NONE  STR 'AB'  CODE <CODE>
//   LIST [1,2]  TUPLE (1,2) / (1,)  DICT ['A':1] / [:]
// A container met again inside itself, or nested deeper than the HW stack
// has room for, is written as [...] / (...).
//
//   in:  W0 = the value. Allocates nothing.
//   clobbers: A, X, Y, W0..W3, B0..B3. B4..B7 are kept (a container saves
//             the enclosing one's place on the HW stack: 6 bytes a level).
//   ERR_TYPE for a type that has no text (the lazy and internal ones).
// -----------------------------------------------------------------------------
render:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _r_int
    cmp #TYPE_STR
    beq _r_quoted
    cmp #TYPE_NAME                   // a scope's keys: GLOBALS()
    beq out_bytes
    cmp #TYPE_BOOL
    beq _r_bool
    cmp #TYPE_NONE
    beq _r_none
    cmp #TYPE_FLOAT
    beq _r_float
    cmp #TYPE_CODE
    beq _r_code
    .errorif TYPE_LIST != TYPE_TUPLE + 1 || TYPE_DICT != TYPE_TUPLE + 2, "render takes TUPLE..DICT as one range"
    cmp #TYPE_TUPLE
    bcc _r_type
    cmp #TYPE_DICT + 1
    bcs _r_type
    jmp _r_cont
_r_type:
    jmp panic_type

_r_bool:
    jsr deref_W0_to_W2
    ldy #0
    lda (W2),y
    beq _r_false
    lda #<STR_TRUE
    ldx #>STR_TRUE
    bne _r_static                    // always: a static's high byte
_r_false:
    lda #<STR_FALSE
    ldx #>STR_FALSE
    bne _r_static
_r_code:
    lda #<STR_CODE
    ldx #>STR_CODE
    bne _r_static
_r_none:
    lda #<STR_NONE
    ldx #>STR_NONE
_r_static:
    sta W0
    stx W0+1
    // fall through

// -----------------------------------------------------------------------------
// out_bytes — the bytes of a string through out_char.
//   in:  W0 = the string
//   clobbers: A, X, Y, W1, W2, B0, B1.
// out_mem — B0:B1 bytes from (W1), the same way (W1 is left past them).
// -----------------------------------------------------------------------------
out_bytes:
    jsr deref_W0_len_b0              // W2 = the bytes, B0:B1 = their count
    lda W2
    sta W1
    lda W2+1
    sta W1+1
out_mem:
_ob_loop:
    lda B0
    ora B1
    beq _ob_rts
    ldy #0
    lda (W1),y
    jsr out_char
    inc W1
    bne !+
    inc W1+1
!:
    jsr dec_b01_w
    jmp _ob_loop
_ob_rts:
    rts

_r_quoted:
    jsr _r_quote                     // (out_char keeps W0)
    jsr out_bytes
_r_quote:
    lda #$27                         // '
    jmp out_char

// A LIST, TUPLE or DICT. B6:B7 = the container, B4:B5 = the items started;
// the enclosing container's B4..B7 wait on the HW stack. Every item is
// fetched through the handle again: nothing here holds a heap pointer
// across an item.
_r_cont:
    ldx #3
!:
    lda B4,x
    pha
    dex
    bpl !-
    lda W0
    sta B6
    lda W0+1
    sta B7
    lda #0
    sta B4
    sta B5
    tax                              // X = 0: the opener
    jsr _r_bracket
    jsr _r_flag                      // set FLAG_RENDERING ...
    beq _r_dots                      // ... it was set: we are inside this one
    tsx
    cpx #HW_STACK_MIN + 16
    bcs _r_next
_r_dots:
    lda #3
    sta B5                           // (not 0: no (x,) comma below)
!:
    lda #'.'
    jsr out_char
    dec B5
    bne !-
    dec B5                           // $FF
    bne _r_closer                    // always

_r_next:
    lda B6
    sta W0
    lda B7
    sta W0+1
    jsr deref_W0_to_W2               // A:X = the item count
    cmp B4
    bne _r_item
    cpx B5
    beq _r_close
_r_item:
    lda B4
    ldx B5
    jsr array_at_w                   // A:X = item B4:B5
    sta W0
    stx W0+1
    lda B4
    ora B5
    beq !none+
    ldx #','
    lda B4
    lsr                              // an odd item of a dict is a value
    bcc !sep+
    ldy #H_TYPE
    lda (B6),y
    cmp #TYPE_DICT
    bne !sep+
    ldx #':'
!sep:
    txa
    jsr out_char
!none:
    inc B4
    bne !+
    inc B5
!:
_r_value:
    jsr render
    jmp _r_next

_r_close:
    // (x,): without the comma a tuple of one item would read back as x.
    // [:]: without the colon an empty dict would read back as a list.
    .errorif TYPE_TUPLE >= TYPE_LIST || TYPE_LIST >= TYPE_DICT, "render: tuple < list < dict"
    lda B5
    bne _r_closer                    // 256 items or more (or the "..." mark)
    ldy #H_TYPE
    lda (B6),y
    cmp #TYPE_LIST
    beq _r_closer
    ldx B4                           // C = 1: a dict, marked when it has no item
    bcs !+
    dex                              // C = 0: a tuple, marked when it has one
!:
    bne _r_closer
    lda #':'
    bcs !+
    lda #','
!:
    jsr out_char
_r_closer:
    ldx #3
    jsr _r_bracket
    jsr _r_flag                      // FLAG_RENDERING back as it was
    ldx #0
!:
    pla
    sta B4,x
    inx
    cpx #4
    bne !-
    rts

// The container's bracket: X = 0 the opener, 3 the closer.
_r_bracket:
    ldy #H_TYPE
    txa
    clc
    adc (B6),y
    tax
    lda _r_brackets - TYPE_TUPLE,x
    jmp out_char
_r_brackets:
    .byte $28, $5B, $5B              // ( [ [    tuple, list, dict
    .byte $29, $5D, $5D              // ) ] ]

// Toggle FLAG_RENDERING of the container; Z = 1 if that cleared it.
_r_flag:
    ldy #H_FLAGS
    lda (B6),y
    eor #FLAG_RENDERING
    sta (B6),y
    and #FLAG_RENDERING
    rts

// -----------------------------------------------------------------------------
// render_unflag_all — clear FLAG_RENDERING on every live handle.
// A panic inside STR / PRINT of a container (out of memory, typically)
// leaves the flag — the cycle guard — set on every container the render was
// inside, and each would print as "..." from then on. error_handler calls
// this: no render is in progress anywhere at that point (rendering never
// yields). clobbers: A, X, Y, W0.
// -----------------------------------------------------------------------------
render_unflag_all:
    lda RESERVED_HEAD
    ldx RESERVED_HEAD+1
_rua_loop:
    sta W0
    stx W0+1
    txa
    beq _rua_done                    // end of the list (no handle in page 0)
    ldy #H_FLAGS
    lda (W0),y
    and #$FF - FLAG_RENDERING
    sta (W0),y
    ldy #H_NEXT + 1
    lda (W0),y
    tax
    dey
    lda (W0),y
    jmp _rua_loop
_rua_done:
    rts
