// -----------------------------------------------------------------------------
// disk.asm — KERNAL/IEC wrappers for device 8 (one-drive 1541).
//
// Steady state runtime has $01 = MEM_NORMAL ($34): KERNAL banked OUT. Every
// JSR into KERNAL ROM brackets the call with `lda #MEM_KERNAL; sta $01`
// before and `lda #MEM_NORMAL; sta $01` after. The IRQ handler's own
// $01-save/restore (admiral.asm:220) makes the bracket interrupt-safe — no
// SEI/CLI needed.
//
// Filename construction lives in disk_filename_buf (24 bytes after code).
// KERNAL's IEC engine reads from this buffer during OPEN's LISTEN/NAME
// session, so the buffer must stay stable between SETNAM and the matching
// OPEN+CHKIN/CHKOUT — caller must not call disk_open_* concurrently.
//
// Channels:
//   lfn 2, sec 2 — SEQ read   (0:NAME,S,R)
//   lfn 2, sec 3 — SEQ write  (@0:NAME,S,W — always overwrite)
//   lfn 15       — command/error channel (used by Phase 2+)
//
// Phase 1 surface area:
//   disk_open_seq_w(W0=name_ptr, B0=name_len)   // open + CHKOUT lfn 2
//   disk_open_seq_r(W0=name_ptr, B0=name_len)   // open + CHKIN  lfn 2
//   disk_byte_w(A=byte)                         // CHROUT one byte
//   disk_byte_r → A=byte, C=EOF                 // CHRIN  one byte
//   disk_close_data()                           // CLOSE 2 + CLRCHN
//
// Higher-level helpers (status check, command channel, dir listing) come in
// later phases.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "array.asm"
#import "list.asm"
#import "dict.asm"

.const KERNAL_SETLFS = $FFBA
.const KERNAL_SETNAM = $FFBD
.const KERNAL_OPEN   = $FFC0
.const KERNAL_CLOSE  = $FFC3
.const KERNAL_CHKIN  = $FFC6
.const KERNAL_CHKOUT = $FFC9
.const KERNAL_CLRCHN = $FFCC
.const KERNAL_CHRIN  = $FFCF
.const KERNAL_CHROUT = $FFD2

.const DISK_LFN_DATA = 2
.const DISK_LFN_CMD  = 15
.const DISK_DEV      = 8

// -----------------------------------------------------------------------------
// disk_open_seq_w — open SEQ file for write, route output to it.
//   in:  W0 = pointer to filename bytes (PETSCII)
//        B0 = filename length (1..12)
//   clobbers: A, X, Y. W0/B0 not preserved (this is a leaf helper, no preamble).
//
// Builds "@0:NAME,S,W" in disk_filename_buf — `@` forces overwrite of any
// existing file with the same name (matches Admiral semantics: save replaces).
// After OPEN+CHKOUT, every subsequent disk_byte_w writes to this file until
// disk_close_data.
// -----------------------------------------------------------------------------
disk_open_seq_w:
    // Prefix: "@0:" — 3 bytes
    lda #$40                          // '@'
    sta disk_filename_buf
    lda #$30                          // '0'
    sta disk_filename_buf + 1
    lda #$3A                          // ':'
    sta disk_filename_buf + 2

    // Copy filename body. Y indexes both source (via (W0),y) and dest.
    ldy #0
!loop:
    cpy B0
    beq !done+
    lda (W0),y
    sta disk_filename_buf + 3,y
    iny
    bne !loop-                        // unconditional after the cpy guard
!done:
    // Suffix: ",S,W" — 4 bytes
    lda #$2C                          // ','
    sta disk_filename_buf + 3,y
    lda #$53                          // 'S'
    sta disk_filename_buf + 4,y
    lda #$2C                          // ','
    sta disk_filename_buf + 5,y
    lda #$57                          // 'W'
    sta disk_filename_buf + 6,y

    // Total length = 3 (prefix) + B0 + 4 (suffix) = B0 + 7
    lda B0
    clc
    adc #7
    pha                               // stash for SETNAM call

    // SETLFS A=lfn=2, X=dev=8, Y=sec=3
    lda #DISK_LFN_DATA
    ldx #DISK_DEV
    ldy #3
    jsr _disk_kjsr_setlfs

    // SETNAM A=length, X=ptr_lo, Y=ptr_hi
    pla                               // length
    ldx #<disk_filename_buf
    ldy #>disk_filename_buf
    jsr _disk_kjsr_setnam

    jsr _disk_kjsr_open

    // CHKOUT routes subsequent CHROUT to lfn 2.
    ldx #DISK_LFN_DATA
    jmp _disk_kjsr_chkout

// -----------------------------------------------------------------------------
// disk_open_seq_r — open SEQ file for read, route input from it.
//   in:  W0 = pointer to filename bytes (PETSCII)
//        B0 = filename length (1..12)
//   clobbers: A, X, Y.
//
// Builds "0:NAME,S,R". Drive prefix "0:" disambiguates against potential
// dual-drive units; harmless on stock 1541.
// -----------------------------------------------------------------------------
disk_open_seq_r:
    // Prefix: "0:" — 2 bytes
    lda #$30                          // '0'
    sta disk_filename_buf
    lda #$3A                          // ':'
    sta disk_filename_buf + 1

    ldy #0
!loop:
    cpy B0
    beq !done+
    lda (W0),y
    sta disk_filename_buf + 2,y
    iny
    bne !loop-
!done:
    // Suffix: ",S,R"
    lda #$2C
    sta disk_filename_buf + 2,y
    lda #$53
    sta disk_filename_buf + 3,y
    lda #$2C
    sta disk_filename_buf + 4,y
    lda #$52                          // 'R'
    sta disk_filename_buf + 5,y

    lda B0
    clc
    adc #6
    pha

    lda #DISK_LFN_DATA
    ldx #DISK_DEV
    ldy #2
    jsr _disk_kjsr_setlfs

    pla
    ldx #<disk_filename_buf
    ldy #>disk_filename_buf
    jsr _disk_kjsr_setnam

    jsr _disk_kjsr_open

    ldx #DISK_LFN_DATA
    jmp _disk_kjsr_chkin

// -----------------------------------------------------------------------------
// disk_open_dir — open the disk directory ("$") for read on lfn 2.
//   clobbers: A, X, Y.
//
// The 1541 returns the directory as a fake BASIC program. Caller is expected
// to skip the 2-byte load address and parse line records.
// -----------------------------------------------------------------------------
disk_open_dir:
    lda #$24                          // '$'
    sta disk_filename_buf

    lda #DISK_LFN_DATA
    ldx #DISK_DEV
    ldy #0                            // sec 0 = LOAD-style read
    jsr _disk_kjsr_setlfs

    lda #1                            // filename length
    ldx #<disk_filename_buf
    ldy #>disk_filename_buf
    jsr _disk_kjsr_setnam

    jsr _disk_kjsr_open

    ldx #DISK_LFN_DATA
    jmp _disk_kjsr_chkin

// -----------------------------------------------------------------------------
// disk_byte_w — write one byte to the active output (lfn 2 after open_seq_w).
//   in:  A = byte to write
//   clobbers: A. X/Y preserved through KERNAL CHROUT (KERNAL contract).
// -----------------------------------------------------------------------------
disk_byte_w:
    pha
    lda #MEM_KERNAL
    sta $01
    pla
    jsr KERNAL_CHROUT
    pha
    lda #MEM_NORMAL
    sta $01
    pla
    rts

// -----------------------------------------------------------------------------
// disk_byte_r — read one byte from the active input (lfn 2 after open_seq_r).
//   out: A = byte read
//        C = EOF flag (1 if this byte was the last in the file)
//   clobbers: A. X/Y preserved.
//
// Sets carry from ST.bit6 ($90) AFTER the read, so callers can do
//   jsr disk_byte_r
//   bcs done            ; this was the last byte; still process A then exit
//   sta buf,x
//   inx
//   bne loop
// -----------------------------------------------------------------------------
disk_byte_r:
    lda #MEM_KERNAL
    sta $01
    jsr KERNAL_CHRIN
    pha                               // stash byte on HW stack across bank-out
    lda $90                           // ST byte (KERNAL writes here)
    and #$40                          // EOF bit
    cmp #$01                          // C = (ST.bit6 != 0)
    php                               // save C across bank-out
    lda #MEM_NORMAL
    sta $01
    plp                               // restore C
    pla                               // recover byte; PLA preserves C
    rts

// -----------------------------------------------------------------------------
// disk_close_data — close lfn 2 and restore default I/O.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
disk_close_data:
    lda #DISK_LFN_DATA
    jsr _disk_kjsr_close
    jmp _disk_kjsr_clrchn

// -----------------------------------------------------------------------------
// Internal: bank-toggled JSR helpers. Each one banks KERNAL in, calls the
// KERNAL routine with original A/X/Y, banks back to MEM_NORMAL, and RTS.
// A is preserved across the bracket where it is the input or output of the
// underlying KERNAL routine; status flags from the KERNAL call are NOT
// preserved (the bank-out STA $01 clobbers Z/N). For the routines that
// indicate failure via C (OPEN, CHKIN, CHKOUT), the underlying contract is
// already squishy and we lean on the cmd-channel error read (Phase 2+).
// -----------------------------------------------------------------------------
_disk_kjsr_setlfs:
    pha
    lda #MEM_KERNAL
    sta $01
    pla
    jsr KERNAL_SETLFS
    lda #MEM_NORMAL
    sta $01
    rts

_disk_kjsr_setnam:
    pha
    lda #MEM_KERNAL
    sta $01
    pla
    jsr KERNAL_SETNAM
    lda #MEM_NORMAL
    sta $01
    rts

_disk_kjsr_open:
    lda #MEM_KERNAL
    sta $01
    jsr KERNAL_OPEN
    pha
    lda #MEM_NORMAL
    sta $01
    pla
    rts

_disk_kjsr_close:
    pha
    lda #MEM_KERNAL
    sta $01
    pla
    jsr KERNAL_CLOSE
    lda #MEM_NORMAL
    sta $01
    rts

_disk_kjsr_chkin:
    lda #MEM_KERNAL
    sta $01
    jsr KERNAL_CHKIN
    pha
    lda #MEM_NORMAL
    sta $01
    pla
    rts

_disk_kjsr_chkout:
    lda #MEM_KERNAL
    sta $01
    jsr KERNAL_CHKOUT
    pha
    lda #MEM_NORMAL
    sta $01
    pla
    rts

_disk_kjsr_clrchn:
    lda #MEM_KERNAL
    sta $01
    jsr KERNAL_CLRCHN
    lda #MEM_NORMAL
    sta $01
    rts

// -----------------------------------------------------------------------------
// disk_dos_cmd — send a DOS command via the command channel (lfn 15).
//   in:  W0 = pointer to command bytes, B0 = length
//   clobbers: A, X, Y.
//
// Opens lfn 15 sec 15 with the command string as filename — DOS executes
// the command on the LISTEN/OPEN sequence. Then CHKIN's lfn 15 so the
// caller can read the resulting status via disk_check_status. Caller must
// follow up with disk_close_cmd to release the channel.
// -----------------------------------------------------------------------------
disk_dos_cmd:
    lda #DISK_LFN_CMD
    ldx #DISK_DEV
    ldy #DISK_LFN_CMD                 // sec 15 = command channel
    jsr _disk_kjsr_setlfs

    lda B0
    ldx W0
    ldy W0+1
    jsr _disk_kjsr_setnam

    jsr _disk_kjsr_open

    ldx #DISK_LFN_CMD
    jmp _disk_kjsr_chkin

// -----------------------------------------------------------------------------
// disk_close_cmd — close lfn 15 + restore default I/O.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
disk_close_cmd:
    lda #DISK_LFN_CMD
    jsr _disk_kjsr_close
    jmp _disk_kjsr_clrchn

// -----------------------------------------------------------------------------
// disk_check_status — read the DOS error channel (lfn 15 must be open and
// CHKIN'd) and return the decoded 2-digit error code in A.
//   out: A = 0..99 (00 = OK)
//   clobbers: A, X, Y, B5, B6, B7. Drains the channel through CR or EOF.
//
// Status reply format: "<CC>,<MSG>,<TT>,<SS>\r" — first two bytes are the
// error code in ASCII decimal. We decode those, then drain the rest until
// ST.bit6 (EOF) is set so the channel is left at a clean position before
// disk_close_cmd.
// -----------------------------------------------------------------------------
disk_check_status:
    jsr disk_byte_r                   // A = tens digit (ASCII)
    sec
    sbc #$30                          // → 0..9
    sta B5                            // stash tens
    asl                               // *2
    sta B6
    asl                               // *4
    asl                               // *8
    clc
    adc B6                            // *8 + *2 = *10
    sta B6                            // B6 = tens * 10

    jsr disk_byte_r                   // A = ones digit
    sec
    sbc #$30                          // → 0..9
    clc
    adc B6
    sta B6                            // B6 = decoded code

_dcs_drain:
    // ST is in $90, written by KERNAL CHRIN; bit 6 = EOF.
    lda $90
    and #$40
    bne _dcs_done
    jsr disk_byte_r
    jmp _dcs_drain
_dcs_done:
    lda B6
    rts

// -----------------------------------------------------------------------------
// disk_dos_cmd_check — send a DOS command and return status.
//   in:  W0 = ptr, B0 = length
//   out: A = DOS status code (0 = OK)
//   clobbers: A, X, Y, B5, B6, B7.
//
// Convenience wrapper: disk_dos_cmd → disk_check_status → disk_close_cmd.
// -----------------------------------------------------------------------------
disk_dos_cmd_check:
    jsr disk_dos_cmd
    jsr disk_check_status
    pha                               // preserve status across close
    jsr disk_close_cmd
    pla
    rts

// -----------------------------------------------------------------------------
// disk_status_check — open ch15 (no name), read DOS status, close.
//   out: A = DOS status code (00 = OK)
//   clobbers: A, X, Y, B5, B6, B7.
//
// Use after a SEQ-write/read sequence to surface any disk error (write
// protect, disk full, FILE NOT FOUND, etc.) — DOS accumulates the most
// recent status in the error channel and returns it on the next read.
// -----------------------------------------------------------------------------
disk_status_check:
    lda #DISK_LFN_CMD
    ldx #DISK_DEV
    ldy #DISK_LFN_CMD
    jsr _disk_kjsr_setlfs

    lda #0                            // empty name → just open for status
    ldx #0
    ldy #0
    jsr _disk_kjsr_setnam

    jsr _disk_kjsr_open

    ldx #DISK_LFN_CMD
    jsr _disk_kjsr_chkin

    jsr disk_check_status
    pha
    jsr disk_close_cmd
    pla
    rts

// -----------------------------------------------------------------------------
// Object-graph serialization — SAVE / LOAD.
//
// Stream format: per object, {ID, TYPE, SIZE, DATA[SIZE]}, terminated by a
// final ID = 0x0000.
//   ID    — 2 bytes LE = original handle pointer (stable identity in the dump)
//   TYPE  — 1 byte = H_TYPE
//   SIZE  — 2 bytes LE = byte count of DATA (NOT element count)
//   DATA  — for containers (LIST/TUPLE/DICT): SIZE/2 16-bit child IDs;
//           for an INT: its 4 value bytes; otherwise the raw payload bytes
// The first record is the root. Everything is 16-bit: the number of objects,
// container lengths and payload sizes are bounded only by the heap.
//
// Both directions keep a word list that maps position ↔ object and search it
// linearly (_dk_find), so a graph of N objects costs O(N²) compares — the
// same trade as the DCPU implementation.
// -----------------------------------------------------------------------------

// _dk_find — look a word up in a word list (a list payload: 2 bytes a slot).
//   in:  W1 = the list's handle, B0:B1 = the word
//   out: C=1 found, W1 = its index; C=0 not found.
//   clobbers: A, X, Y, W1, W2, W3
_dk_find:
    jsr deref_W1_to_W3                // A:X = entries, W3 = first slot
    sta W1
    stx W1+1                          // W1 = entries
    stx W2+1                          // W2+1 : X = entries not yet looked at
    tax
    ldy #0
_dkf_loop:
    txa
    bne !+
    lda W2+1
    beq _dkf_miss                     // (C is whatever the last cmp left)
    dec W2+1
!:
    dex
    lda (W3),y
    iny
    cmp B0
    bne _dkf_next
    lda (W3),y
    cmp B1
    beq _dkf_hit
_dkf_next:
    iny
    bne _dkf_loop
    inc W3+1
    bne _dkf_loop                     // always
_dkf_miss:
    clc
    rts
_dkf_hit:
    // index = entries - 1 - (entries after this one)
    stx W2
    clc                               // borrow: the "- 1"
    lda W1
    sbc W2
    sta W1
    lda W1+1
    sbc W2+1
    sta W1+1
    sec
    rts

// _dk_is_container — Z... A = a type tag. out: C=0 for TUPLE / LIST / DICT
// (the three handle-array types, consecutive tags), C=1 otherwise. A clobbered.
_dk_is_container:
    sec
    sbc #TYPE_TUPLE
    cmp #TYPE_DICT - TYPE_TUPLE + 1
    rts

// -----------------------------------------------------------------------------
// disk_serialize_w0 — emit the record stream for the object graph rooted at
// the handle in W0. Caller has already opened the SEQ-write channel via
// disk_open_seq_w. We emit raw bytes via disk_byte_w; caller closes after.
//
// BFS over the graph: a TYPE_LIST work list rooted on RS, walked by index.
// Each iteration emits one record; every child of a container record is
// appended to the work list unless it is already there.
//
//   in:  W0 = root handle to serialize
//   clobbers: standard V4' (caller's W/B preserved by frame).
// -----------------------------------------------------------------------------
disk_serialize_w0:
    preamble_args(0, 0)

    rs_push(W0)                       // RS: [root] — keep root rooted
    lda #0
    jsr list_alloc
    rs_push(RV)                       // RS: [root, work]
    rs_push(RV)
    rs_peek_at(W0, 2)
    rs_push(W0)
    jsr list_append                   // work = [root]

    lda #0
    sta B6
    sta B7                            // B6:B7 = i, index of the next record

_dser_outer:
    // Re-fetch the work list each iteration: list_append may have grown it
    // (and GC compaction may have moved its data).
    jsr rs0_deref_w2  // A:X = entries
    cmp B6
    bne !+
    cpx B7
    bne !+
    jmp _dser_outer_done
!:
    lda B6
    ldx B7
    jsr array_at_w                    // A:X = work[i]
    sta W0
    stx W0+1                          // W0 = the object of this record

    // ---- ID ----
    jsr disk_byte_w
    lda W0+1
    jsr disk_byte_w

    // ---- TYPE (kept in B5) ----
    ldy #H_TYPE
    lda (W0),y
    sta B5
    jsr disk_byte_w

    // ---- SIZE (B2:B3) and the address of the data (W2) ----
    // INT: the 4 value bytes at the start of the handle. Otherwise the
    // payload: O_LEN bytes of a scalar (H_SIZE is the allocator's block size
    // and can exceed it — the lexer over-allocates STR literals), 2 * O_LEN
    // bytes of a container, whose slots are its children's handles = IDs.
    cmp #TYPE_INT
    bne !+
    lda W0
    sta W2
    lda W0+1
    sta W2+1
    lda #4
    ldx #0
    beq _dser_size                    // always
!:
    jsr deref_W0_to_W2                // A:X = O_LEN, W2 = payload
    tay
    lda B5
    jsr _dk_is_container
    tya
    bcs _dser_size
    asl
    tay
    txa
    rol
    tax
    tya
_dser_size:
    sta B2
    stx B3
    jsr disk_byte_w
    txa
    jsr disk_byte_w

    // ---- DATA: B2:B3 bytes from (W2). disk_byte_w keeps X and Y. ----
    ldy #0
_dser_data:
    lda B2
    ora B3
    beq _dser_children
    lda (W2),y
    jsr disk_byte_w
    lda B2
    bne !+
    dec B3
!:
    dec B2
    iny
    bne _dser_data
    inc W2+1
    bne _dser_data                    // always

_dser_children:
    // A container's children join the work list (once each).
    lda B5
    jsr _dk_is_container
    bcs _dser_record_done
    jsr deref_W0_to_W2
    sta B2
    stx B3                            // B2:B3 = children
    lda #0
    sta B4
    sta B5                            // B4:B5 = j (the type is done with)
_dser_child:
    lda B4
    cmp B2
    bne !+
    lda B5
    cmp B3
    beq _dser_record_done
!:
    lda B4
    ldx B5
    jsr array_at_w                    // re-derived every time: the append
    sta B0                            // below may move the payload
    stx B1                            // B0:B1 = child
    rs_peek(W1)
    jsr _dk_find
    bcs !+                            // already queued
    rs_peek(W1)
    rs_push(W1)
    rs_push(B0)
    jsr list_append                   // W0 and the B file survive (V4')
!:
    inc B4
    bne _dser_child
    inc B5
    bne _dser_child                   // always

_dser_record_done:
    inc B6
    bne !+
    inc B7
!:
    jmp _dser_outer

_dser_outer_done:
    // ---- Terminator: ID = 0x0000 ----
    lda #0
    jsr disk_byte_w
    jsr disk_byte_w                   // (A kept)
    jmp postamble                     // drops work and root

// -----------------------------------------------------------------------------
// disk_deserialize — read records from the open SEQ-read channel and rebuild
// the object graph. PRECONDITION: caller has already opened the channel via
// disk_open_seq_r. The first record's handle is the graph's root.
//
//   out: RV = root handle; 0 when the stream holds no record at all (the one
//        EOI-flagged byte a 1541 answers with for a missing file): LOAD
//        reads the DOS status next and reports.
//   panics: ERR_DISK for a stream that ends before its terminator or holds a
//        type that SAVE never writes — never a half-built object.
//
// id-map: two parallel lists rooted on RS, indexed alike.
//   ids:     the old IDs as raw words. Built and grown like a list but TYPED
//            STR, so the GC never takes the words for handles.
//   handles: the live handle standing for each ID (a real TYPE_LIST: this is
//            what keeps everything loaded so far reachable).
// An ID is entered the first time it is met — as a record or as a child of
// one — with an inline-INT placeholder handle (no payload to discard); its
// record then retypes that same handle, so references made earlier hold.
//
// Finally every loaded NONE / TRUE / FALSE is replaced by the static
// singleton (containers' slots and the root), so `X IS NONE` works on
// loaded data.
//
//   clobbers: standard V4' (caller's W/B preserved).
//   registers: B0:B1 = ID in hand, B2:B3 = SIZE / bytes or children left,
//              B4 = EOI seen, B5 = TYPE, B6:B7 = index.
// -----------------------------------------------------------------------------
disk_deserialize:
    preamble_args(0, 0)

    lda #0
    sta B4
    jsr list_alloc
    ldy #H_TYPE
    lda #TYPE_STR                     // raw words: must not be traced
    sta (RV),y
    rs_push(RV)                       // RS: [ids]
    lda #0
    jsr list_alloc
    rs_push(RV)                       // RS: [ids, handles]

    jsr _dds_rd                       // first byte
    ldx B4
    beq _dds_have_lo
    lda #0                            // one flagged byte: no stream. RV = 0.
    tax
    jmp _dds_return

_dds_bad:
    jmp panic_disk

_dds_loop:
    jsr _dds_rd
_dds_have_lo:
    sta B0
    jsr _dds_rd
    sta B1                            // B0:B1 = ID
    ora B0
    bne !+
    jmp _dds_done                     // terminator
!:
    jsr _dds_rd
    sta B5                            // TYPE: only what SAVE writes
    cmp #TYPE_INT
    bcc _dds_bad
    cmp #TYPE_FLOAT + 1
    bcc !+
    cmp #TYPE_CODE
    bne _dds_bad
!:
    jsr _dds_rd
    sta B2
    jsr _dds_rd
    sta B3                            // B2:B3 = SIZE

    jsr _dds_resolve                  // W1 = the handle bound to this ID
    lda W1
    sta W0
    lda W1+1
    sta W0+1

    lda B5
    cmp #TYPE_INT
    bne _dds_boxed
    // INT: no payload — the 4 value bytes are H_PTR + H_SIZE of the handle.
    ldy #H_TYPE
    sta (W0),y
    ldy #0
!:
    jsr _dds_rd                       // keeps Y
    sta (W0),y
    iny
    cpy #4
    bne !-
    beq _dds_loop                     // always

_dds_boxed:
    // Give the handle a fresh payload of SIZE bytes at NEXT_DATA and its
    // type. heap_carve_payload may collect; the handle is reachable through
    // `handles`. A handle whose payload is the topmost block belongs at the
    // RESERVED tail (ascending-H_PTR invariant of gc_compact).
    lda B2
    sta ALLOC_SIZE
    lda B3
    sta ALLOC_SIZE+1
    jsr heap_carve_payload            // RV = object base, O_LEN = SIZE written
    ldy #H_PTR
    lda RV
    sta (W0),y
    iny
    lda RV+1
    sta (W0),y
    iny                               // H_SIZE = SIZE + O_HEADER
    clc
    lda B2
    adc #O_HEADER
    sta (W0),y
    iny
    lda B3
    adc #0
    sta (W0),y
    ldy #H_TYPE
    lda B5
    sta (W0),y
    jsr _relink_to_tail               // W0 kept
    jsr deref_W0_to_W2                // W2 = payload

    lda B5
    jsr _dk_is_container
    bcc _dds_container

    // Scalar: SIZE raw bytes.
    ldy #0
_dds_scalar:
    lda B2
    ora B3
    beq _dds_next
    jsr _dds_rd
    sta (W2),y
    lda B2
    bne !+
    dec B3
!:
    dec B2
    iny
    bne _dds_scalar
    inc W2+1
    bne _dds_scalar                   // always
_dds_next:
    jmp _dds_loop

_dds_container:
    // SIZE/2 children. Resolving one may allocate — and collect — so the
    // slots are nulled first (the GC traces this container from now on) and
    // each slot address is derived afresh.
    jsr mem_zero_w2                   // ALLOC_SIZE bytes at (W2)
    lsr B3
    ror B2                            // B2:B3 = children
    ldy #O_LEN
    lda B2
    sta (RV),y                        // O_LEN counts elements, not bytes
    iny
    lda B3
    sta (RV),y
    lda #0
    sta B6
    sta B7                            // B6:B7 = j
_dds_child:
    lda B6
    cmp B2
    bne !+
    lda B7
    cmp B3
    beq _dds_next
!:
    jsr _dds_rd
    sta B0
    jsr _dds_rd
    sta B1                            // B0:B1 = child ID
    jsr _dds_resolve                  // W1 = its handle; W0 kept
    lda B6
    ldx B7
    jsr array_set_leaf_w              // container[j] = W1
    inc B6
    bne _dds_child
    inc B7
    bne _dds_child                    // always

_dds_done:
    // Singletons: every slot of every loaded container, then the root.
    lda #0
    sta B6
    sta B7                            // B6:B7 = i over `handles`
_ddc_outer:
    jsr rs0_deref_w2  // A:X = entries
    cmp B6
    bne !+
    cpx B7
    beq _ddc_root
!:
    lda B6
    ldx B7
    jsr array_at_w
    sta W0
    stx W0+1
    ldy #H_TYPE
    lda (W0),y
    jsr _dk_is_container
    bcs _ddc_next
    jsr deref_W0_to_W2                // nothing allocates below: W2 walks
    sta B2
    stx B3                            // B2:B3 = slots left
_ddc_slot:
    lda B2
    ora B3
    beq _ddc_next
    ldy #1
    lda (W2),y
    sta W1+1
    dey
    lda (W2),y
    sta W1
    jsr _dds_canon
    ldy #0
    lda W1
    sta (W2),y
    iny
    lda W1+1
    sta (W2),y
    jsr inc_w2_w
    jsr inc_w2_w
    lda B2
    bne !+
    dec B3
!:
    dec B2
    jmp _ddc_slot
_ddc_next:
    inc B6
    bne _ddc_outer
    inc B7
    bne _ddc_outer                    // always

_ddc_root:
    // Root = handles[0] (the first record). At least one record was read.
    rs_peek(W0)
    lda #0
    tax
    jsr array_at_w
    sta W1
    stx W1+1
    jsr _dds_canon
    lda W1
    ldx W1+1
_dds_return:
    sta RV
    stx RV+1
    jmp postamble                     // drops ids and handles

// _dds_rd — next byte of the stream in A. Reading on after the byte the
// drive flagged as the last one (EOI) means the stream is cut short:
// ERR_DISK. Keeps X and Y.
_dds_rd:
    lda B4
    bne _dds_rd_bad
    jsr disk_byte_r                   // C=1: this was the last byte
    bcc !+
    inc B4
!:
    rts
_dds_rd_bad:
    jmp panic_disk

// _dds_canon — W1 = a handle of the loaded graph. If it is a loaded copy of
// NONE / TRUE / FALSE, W1 becomes the static singleton. clobbers: A, X, Y, W3.
_dds_canon:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_NONE
    beq _ddn_none
    cmp #TYPE_BOOL
    bne _ddn_done
    jsr deref_W1_to_W3
    ldy #0
    lda (W3),y
    beq !+
    lda #<TRUE
    ldx #>TRUE
    bne _ddn_set                      // always
!:
    lda #<FALSE
    ldx #>FALSE
    bne _ddn_set                      // always
_ddn_none:
    lda #<NONE
    ldx #>NONE
_ddn_set:
    sta W1
    stx W1+1
_ddn_done:
    rts

// _dds_resolve — the live handle for the old ID in B0:B1; a new ID gets a
// placeholder and joins the id-map.
//   in:  B0:B1 = ID; RS: [ids, handles]
//   out: W1 = handle
//   clobbers: A, X, Y, W2, W3. W0 and the B file are kept. May collect.
_dds_resolve:
    lda W0
    pha
    lda W0+1
    pha
    rs_peek_at(W1, 1)                 // ids
    jsr _dk_find                      // C=1: W1 = index
    bcs _ddr_have

    lda #0
    sta W2
    sta W2+1
    sta W3
    sta W3+1
    jsr alloc_inline_int              // RV = placeholder (INT 0)
    jsr rs_dup
    rs_push(RV)
    jsr list_append                   // handles += placeholder (rooted now)
    // ids grows by one slot the same way; a real handle (NONE) travels on
    // RS, then the slot takes the raw ID.
    jsr rs_over
    rs_push_const(NONE)
    jsr list_append
    jsr rs1_deref_w2  // A:X = entries; index = entries - 1
    sec
    sbc #1
    sta W1
    bcs !+
    dex
!:
    stx W1+1
    jsr array_slot_w                  // W3 = &ids[index]
    ldy #0
    lda B0
    sta (W3),y
    iny
    lda B1
    sta (W3),y
_ddr_have:
    rs_peek(W0)                       // handles
    lda W1
    ldx W1+1
    jsr array_at_w
    sta W1
    stx W1+1
    pla
    sta W0+1
    pla
    sta W0
    rts

// -----------------------------------------------------------------------------
// disk_dir — read directory ("$") and return a TYPE_DICT { name → blocks }.
//   out: RV = dict handle. Caller closes via disk_close_data.
//
// The directory comes back as a fake BASIC program:
//   $0401 load address (2 bytes)
//   per line: link(2), line#(2), text..., 0
//   final 00 00 closes the program
//
// Each text line has the filename in double-quotes; the line number is the
// CBM block count (file size in 254-byte blocks). The line-0 header carries
// the disk name in quotes — we skip it. The "BLOCKS FREE." footer has no
// quoted name and is also skipped naturally.
//
//   clobbers: standard V4'.
// -----------------------------------------------------------------------------
disk_dir:
    preamble_args(0, 0)

    jsr disk_open_dir

    // Allocate empty dict, push as RS root for the duration.
    jsr dict_alloc                     // RV = empty dict
    rs_push(RV)                        // RS: [dict]

    // Skip 2-byte load address.
    jsr disk_byte_r
    jsr disk_byte_r

_ddir_line_loop:
    // Read link (2 bytes). 00 00 = end of program.
    jsr disk_byte_r
    sta B0
    jsr disk_byte_r
    ora B0
    bne !+
    jmp _ddir_done
!:
    // Read line number (= block count) into B2:B3.
    jsr disk_byte_r
    sta B2
    jsr disk_byte_r
    sta B3

    // Walk the line text, extract first quoted token into disk_filename_buf.
    // B4 = name length so far. B5 = parser state: 0 pre-quote, 1 in-name,
    // 2 post-name (drain remaining bytes until terminator).
    lda #0
    sta B4
    sta B5

_ddir_char_loop:
    jsr disk_byte_r
    cmp #0
    beq _ddir_line_done                // end-of-line terminator

    ldx B5
    bne _ddir_state_nonzero            // state 1 or 2

    // State 0: pre-quote — look for opening "
    cmp #$22                           // '"'
    bne _ddir_char_loop
    inc B5                             // → state 1
    jmp _ddir_char_loop

_ddir_state_nonzero:
    cpx #1
    bne _ddir_char_loop                // state 2: drain to terminator

    // State 1: in-name — '"' closes, otherwise append (cap at 16)
    cmp #$22
    bne _ddir_in_name_byte
    inc B5                             // → state 2
    jmp _ddir_char_loop

_ddir_in_name_byte:
    ldx B4
    cpx #16
    bcs _ddir_char_loop                // truncate beyond 16
    sta disk_filename_buf,x
    inc B4
    jmp _ddir_char_loop

_ddir_line_done:
    // Skip line if no quoted name was found, or if the line number is 0
    // (header line — disk name, not a file).
    lda B4
    beq _ddir_line_loop_jump
    lda B2
    ora B3
    beq _ddir_line_loop_jump

    // Allocate STR(name).
    lda B4
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr alloc_str                          // RV = name string handle
    rs_push(RV)                        // RS: [dict, name_str]

    // Copy name bytes into payload.
    jsr deref_RV_to_W2                 // W2 = payload start
    ldy #0
_ddir_copy:
    cpy B4
    beq _ddir_copy_done
    lda disk_filename_buf,y
    sta (W2),y
    iny
    bne _ddir_copy
_ddir_copy_done:

    // Inline int holding block count (16-bit; hi16 = 0).
    lda B2
    sta W2
    lda B3
    sta W2+1
    lda #0
    sta W3
    sta W3+1
    jsr alloc_inline_int               // RV = int handle
    rs_push(RV)                        // RS: [dict, name_str, int_blocks]

    // dict_set(dict, name_str, int_blocks). Push duplicates so the rooted
    // copies remain after dict_set's 3-arg pop.
    rs_peek_at(W0, 2)                  // dict
    rs_push(W0)
    rs_peek_at(W0, 2)                  // name_str (after the push above)
    rs_push(W0)
    rs_peek_at(W0, 2)                  // int_blocks
    rs_push(W0)
    jsr dict_set                       // pops 3

    // Drop the locally-rooted name_str and int_blocks — they live in the
    // dict now (rooted via the dict's payload).
    rs_pop(W0)                         // int_blocks
    rs_pop(W0)                         // name_str

_ddir_line_loop_jump:
    jmp _ddir_line_loop

_ddir_done:
    // RV = dict; pop our root.
    rs_peek(W0)
    lda W0
    sta RV
    lda W0+1
    sta RV+1
    rs_pop(W0)

    jsr disk_close_data
    jmp postamble

// -----------------------------------------------------------------------------
// Static DOS command strings.
// -----------------------------------------------------------------------------
DOS_CMD_FORMAT:
    .text "N0:ADMIRAL,01"
.const DOS_CMD_FORMAT_LEN = * - DOS_CMD_FORMAT

// -----------------------------------------------------------------------------
// disk_filename_buf — 24-byte scratch for the SETNAM string.
//   Layout examples:
//     "@0:NAME,S,W"  → 11 bytes for a 4-char name; max 19 for 12-char name
//     "0:NAME,S,R"   → 10 bytes for a 4-char name; max 18 for 12-char name
//     "@0:" + 12-char + ",S,W" = 19. 24-byte buffer leaves 5 bytes slack.
// -----------------------------------------------------------------------------
disk_filename_buf:
    .fill 24, 0
