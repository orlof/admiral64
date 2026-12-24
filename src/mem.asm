// -----------------------------------------------------------------------------
// mem.asm — the block primitives: copy towards lower addresses, copy towards
// higher addresses, zero. One copy of each for the whole kernel (the
// compactor, heap_realloc, the array inserts and deletes, the screen scroll,
// the console swap).
//
// Operands: W2 = source (or the block to zero), GC_DEST = destination, W3 =
// the count for the copies, ALLOC_SIZE for mem_zero_w2 (what a fresh
// allocation has at hand). No frame; A, X, Y and the pointers named below.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// -----------------------------------------------------------------------------
// mem_copy_down — W3 bytes from (W2) to (GC_DEST), the first byte first:
// the copy for a destination BELOW its source (gc_compact closing a gap, a
// delete, the screen scrolling up) or for ranges that do not overlap.
//
// Y indexes within the current 256-byte page; X counts whole pages (W3+1),
// then the remainder (W3). Only the high bytes of the pointers are bumped,
// once a page.
//   out: GC_DEST = destination + W3 (the next block's place for a caller
//        that packs). W2+1 is advanced by W3+1, W2's low byte and W3 are
//        kept.
//   clobbers: A, X, Y.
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
