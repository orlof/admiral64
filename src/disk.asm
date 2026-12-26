// -----------------------------------------------------------------------------
// disk.asm — the 1541: KERNAL channels, the DOS command channel, the
// directory (DIR) and object-graph serialization (SAVE / LOAD).
//
// Steady state is $01 = MEM_NORMAL: the KERNAL is banked out, so every call
// into it is bracketed with MEM_KERNAL here. The IRQ handler saves and
// restores $01 itself, so a bracket needs no SEI.
//
// One device (disk_dev: the drive the program came from, 8 otherwise) and
// one channel open at a time:
//   lfn 2,  sec 2  — a SEQ file, read      "0:NAME,S,R"
//   lfn 2,  sec 3  — a SEQ file, written   "@0:NAME,S,W" (save and replace)
//   lfn 2,  sec 0  — the directory         "$"
//   lfn 15, sec 15 — the command channel: a DOS command, the drive's status
// disk_open is the only code that opens a channel and disk_close_* the only
// code that closes one; PAUSE_BLOCKED (no RESTORE pause in mid-transfer) is
// theirs, so every disk operation has it.
//
// The name the KERNAL is given must be RAM it can read with its ROM banked
// in, so it is built in DISK_BUF ($0200) and never read from the heap.
//
// Errors:
//   - OPEN / CHKIN / CHKOUT report "device not present" in C (the KERNAL
//     would go on reading the keyboard and writing the screen): ERR_DISK,
//     disk_status = DISK_NO_DRIVE.
//   - A read past the end of what the drive sends (ST != 0: a missing file,
//     a stream cut short, no disk in the drive) is ERR_DISK through
//     disk_fail, which fetches the drive's status first. disk_rd is the
//     reader that checks; nothing loops on disk_byte_r without a look at ST.
//   - After a transfer disk_end reads the drive's status: 20 or more (CBM:
//     00-19 are not errors — 01,FILES SCRATCHED) is ERR_DISK.
//   The status code read last stays in disk_status (`DOS()`).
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
.const KERNAL_ST     = $90      // the I/O status byte: bit 6 = EOI (the last
                                // byte was read), bit 1 = timeout. OPEN,
                                // CHKIN and CHKOUT clear it ($F30F); once it
                                // is set a serial CHRIN returns $0D without
                                // going to the bus ($F1AD).
.const KERNAL_FA     = $BA      // the device the KERNAL used last

.const DISK_LFN_DATA  = 2
.const DISK_LFN_CMD   = 15
.const DISK_SEC_DIR   = 0
.const DISK_SEC_READ  = 2
.const DISK_SEC_WRITE = 3
.const DISK_SEC_CMD   = 15
.const DISK_NAME_MAX  = 16      // a CBM file name
.const DISK_CMD_MAX   = 40      // a DOS command (the drive's input buffer)
.const DISK_TEXT      = DISK_BUF + 3   // where a name or a command is copied
.const DISK_NO_DRIVE  = 255     // disk_status: the device did not answer

.errorif (DISK_BUF & $FF) != 0, "disk_open: an offset in DISK_BUF is the low byte of its address"
.errorif DISK_TEXT + DISK_CMD_MAX > DISK_BUF_END, "DISK_BUF: no room for a DOS command"

// -----------------------------------------------------------------------------
// disk_init — the device: the one the KERNAL used last (the drive the
// program was loaded from) when that is a disk drive, else it stays 8.
// -----------------------------------------------------------------------------
disk_init:
    lda KERNAL_FA
    cmp #8
    bcc !+
    sta disk_dev
!:
    rts

// -----------------------------------------------------------------------------
// disk_text — a string's bytes to DISK_TEXT.
//   in:  W0 = handle, A = the length it must stay below
//   out: A = X = its length (Z from it). ERR_TYPE: not a string, too long.
//   clobbers: Y, W2, B0.
// disk_name — a file name: "<A>0:NAME" in DISK_BUF ('@' save and replace,
//   'S' scratch). in: W0 = handle, A = the first byte. out: A = X = the
//   name's length. ERR_TYPE unless it is a string of 1..16 bytes.
// disk_file — "@0:NAME,S,<A>" (A = 'R' / 'W'). out: A = its length.
// -----------------------------------------------------------------------------
disk_file:
    pha
    lda #$40                          // '@'
    jsr disk_name                     // X = the name's length
    lda #$2C                          // ','
    sta DISK_TEXT,x
    sta DISK_TEXT + 2,x
    lda #$53                          // 'S'
    sta DISK_TEXT + 1,x
    pla
    sta DISK_TEXT + 3,x
    txa
    clc
    adc #7
    rts

disk_name:
    sta DISK_BUF
    lda #$30                          // '0'
    sta DISK_BUF + 1
    lda #$3A                          // ':'
    sta DISK_BUF + 2
    lda #DISK_NAME_MAX + 1
    jsr disk_text
    bne _dtx_rts
_dtx_bad:
    jmp panic_type

disk_text:
    sta B0
    jsr need_str_w0
    jsr deref_W0_to_W2                // W2 = the bytes, A:X = their count
    cpx #0
    bne _dtx_bad
    cmp B0
    bcs _dtx_bad
    tax
    tay
    beq _dtx_done
!:
    dey
    lda (W2),y
    sta DISK_TEXT,y
    tya
    bne !-
_dtx_done:
    txa
_dtx_rts:
    rts

// -----------------------------------------------------------------------------
// disk_open — open a channel on the drive and make it the current input
// (output, for DISK_SEC_WRITE).
//   in:  A = the length of the name / command (0: none)
//        X = where it starts in DISK_BUF
//        Y = the secondary address (DISK_SEC_*): 15 is lfn 15, any other
//            lfn 2
//   ERR_DISK when the device does not answer (disk_status = DISK_NO_DRIVE).
//   clobbers: A, X, Y.
//
// The four KERNAL calls run in one MEM_KERNAL bracket: all they read is
// zero page and DISK_BUF.
// -----------------------------------------------------------------------------
disk_open:
    inc PAUSE_BLOCKED
    sty _dop_sec + 1
    ldy #MEM_KERNAL
    sty $01
    ldy #>DISK_BUF
    jsr KERNAL_SETNAM                 // A = length, X/Y = address
_dop_sec:
    ldy #0                            // (patched) the secondary address
    lda #DISK_LFN_DATA
    cpy #DISK_SEC_CMD
    bne !+
    tya                               // DISK_LFN_CMD == DISK_SEC_CMD
!:
    pha
    ldx disk_dev
    jsr KERNAL_SETLFS                 // A = lfn, X = device, Y = secondary
    jsr KERNAL_OPEN
    pla
    tax                               // X = the lfn; C is still OPEN's
    bcs _dop_done
    lda _dop_sec + 1
    cmp #DISK_SEC_WRITE
    beq _dop_out
    jsr KERNAL_CHKIN
    jmp _dop_done
_dop_out:
    jsr KERNAL_CHKOUT
_dop_done:
    lda #MEM_NORMAL                   // (C kept)
    sta $01
    bcs _dop_fail
    rts
_dop_fail:
    lda #DISK_NO_DRIVE
    sta disk_status
    jmp panic_disk
.errorif DISK_LFN_CMD != DISK_SEC_CMD, "disk_open: the command channel's lfn is its secondary address"

// -----------------------------------------------------------------------------
// disk_close_data / disk_close_cmd — close lfn 2 / lfn 15 and go back to the
// default input and output. Closing a channel that is not open does nothing
// (error_handler closes both after every panic).
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
disk_close_cmd:
    lda #DISK_LFN_CMD
    .byte $2C                         // BIT abs: skip the lda
disk_close_data:
    lda #DISK_LFN_DATA
    ldx #MEM_KERNAL
    stx $01
    jsr KERNAL_CLOSE
    jsr KERNAL_CLRCHN
    lda #MEM_NORMAL
    sta $01
    lsr PAUSE_BLOCKED                 // 1 -> 0, and 0 stays 0
    rts

// -----------------------------------------------------------------------------
// disk_rd_word — B0:B1 = the next two bytes of the stream (A = the second).
// disk_rd      — A = the next byte of the stream (Z from it). A stream that
//                has ended — ST != 0: its last byte has been read, or the
//                drive sent nothing — is ERR_DISK through disk_fail.
// disk_byte_r  — A = CHRIN, unchecked. The caller looks at KERNAL_ST.
// disk_byte_w  — CHROUT A.
//   All four keep X and Y (the KERNAL's serial CHRIN / CHROUT use A only).
// -----------------------------------------------------------------------------
disk_rd_word:
    jsr disk_rd
    sta B0
    jsr disk_rd
    sta B1
    rts

disk_rd:
    lda KERNAL_ST
    bne disk_fail
disk_byte_r:
    pha                               // (the pla below)
    lda #<KERNAL_CHRIN
    bne _dby                          // (always)
disk_byte_w:
    pha
    lda #<KERNAL_CHROUT
_dby:
    sta _dby_jsr + 1
    lda #MEM_KERNAL
    sta $01
    pla
_dby_jsr:
    jsr KERNAL_CHROUT                 // (patched) CHRIN / CHROUT
    pha
    lda #MEM_NORMAL
    sta $01
    pla                               // Z / N from the byte
    rts
.errorif (KERNAL_CHRIN >> 8) != (KERNAL_CHROUT >> 8), "disk_byte_*: one patched low byte"

// -----------------------------------------------------------------------------
// disk_fail — a transfer that cannot go on: close, fetch the drive's status
//             (disk_status says why: 62 FILE NOT FOUND, 74 DRIVE NOT READY,
//             0 for a stream that is simply wrong), ERR_DISK.
// disk_end  — the end of a transfer: close the data channel and read the
//             drive's status.
// disk_ok   — ERR_DISK unless the status code in A is below 20.
// disk_cmd  — send a DOS command and read the drive's answer.
//   in:  A = the command's length (0: none, just the status), X = where it
//        starts in DISK_BUF.
//   out: A = disk_status = the status code, 0..99. The channel is closed.
//   The answer is "CC,TEXT,TT,SS" + CR: two digits, the rest is read up to
//   the end and dropped.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
disk_fail:
    jsr disk_end
_dok_bad:
    jmp panic_disk

disk_end:
    jsr disk_close_data
    lda #0
    jsr disk_cmd
disk_ok:
    cmp #20
    bcs _dok_bad
    rts

disk_cmd:
    ldy #DISK_SEC_CMD
    jsr disk_open
    jsr disk_byte_r                   // the tens
    and #$0F
    sta disk_status
    asl
    asl
    adc disk_status                   // (C = 0)
    asl
    sta disk_status
    jsr disk_byte_r                   // the ones
    and #$0F
    clc
    adc disk_status
    sta disk_status
!:
    jsr disk_byte_r
    lda KERNAL_ST
    beq !-
    jsr disk_close_cmd
    lda disk_status
    rts

// -----------------------------------------------------------------------------
// Object-graph serialization — SAVE / LOAD.
//
// A stream:
//   REF                  the object saved
//   records, in order    one per object that is not NONE, FALSE or TRUE
//   0                    the end
// A record:
//   TYPE                 H_TYPE
//   INT:                 its 4 value bytes
//   FLOAT:               its 5 bytes
//   STR, CODE:           LEN (2 bytes), then LEN bytes
//   TUPLE, LIST, DICT:   LEN (2 bytes), then LEN REFs — the children, LAST
//                        to FIRST. A dict's children are its slots (LEN =
//                        2 * entries): value, key, value, key … from the
//                        last entry down; an entry has no record of its own
// A REF (2 bytes, as every word here: low byte first):
//   0        the object of the next record nothing has referred to yet
//   odd      a small INT: the value word itself, 2n + 1 (defs.asm) — it has
//            no record
//   2, 4, 6  NONE, FALSE, TRUE
//   2n       the object of record n - 3 (the first record is 8), which a 0
//            has referred to before
// So a record carries no number, an object met twice is one record and two
// REFs (shared references and cycles come back as they were), the three
// singletons are the statics again after LOAD, and an INT record is an
// integer outside -16384..16383 (LOAD takes any: the handle it fills in was
// referred to before its value was known).
//
// Both sides keep the same list — NONE, FALSE, TRUE, then the objects in
// the order their first REF comes — and a REF 2n is entry n - 1 of it. LOAD
// indexes it. SAVE has to find an object in it by its handle (_dk_find, a
// linear search: N objects cost O(N^2) compares, as on the DCPU) — once per
// child while the list is built; while the stream is written only for a
// second or later REF to an object, a first REF being the list's next entry.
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

// _dk_class — what the record of an object of type A holds.
//   out: C = 0 and X = 0  INT: 4 bytes (the head of the handle)
//                      1  FLOAT: 5 bytes
//                      2  STR / CODE: LEN, bytes
//                      3  TUPLE / LIST / DICT: LEN, REFs
//        C = 1: no record has that type (NONE and the BOOLs are REFs 1..3,
//        the other types never get into a value).
//   clobbers: A.
_dk_class:
    ldx #0
    cmp #TYPE_INT
    beq _dkc_ok
    inx
    cmp #TYPE_FLOAT
    beq _dkc_ok
    inx
    cmp #TYPE_STR
    beq _dkc_ok
    cmp #TYPE_CODE
    beq _dkc_ok
    inx
    sec
    sbc #TYPE_TUPLE
    cmp #3                            // TUPLE, LIST, DICT: C = 0
    rts
_dkc_ok:
    clc
    rts
.errorif TYPE_LIST != TYPE_TUPLE + 1 || TYPE_DICT != TYPE_TUPLE + 2, "_dk_class: the three handle arrays are consecutive tags"

// _dk_next — one more of the B2:B3 bytes / children to do?
//   out: Z = 1: none left. Z = 0: B2:B3 is one less — the bytes left, or the
//        index of the child to do (they go last to first).
//   clobbers: A. X and Y are kept.
_dk_next:
    lda B2
    bne !+
    lda B3
    beq _dkn_rts
    dec B3
!:
    dec B2
    lda #1
_dkn_rts:
    rts

// _dk_seed  — RS: [list] = [NONE, FALSE, TRUE], the entries of REFs 1..3.
// _dk_add   — append the word A:X to the list on RS top.
// _dk_queue — append the word B0:B1 to it.
// _dk_visit — the object B0:B1 joins the list unless it is in it (a small
//             INT is no object).
//   May collect. clobbers: A, X, Y, W1 (_dk_visit: W1..W3); _dk_seed and
//   _dk_add also B0:B1.
_dk_seed:
    jsr list_new
    jsr rs_push_rv
    lda #<NONE
    ldx #>NONE
    jsr _dk_add
    lda #<FALSE
    ldx #>FALSE
    jsr _dk_add
    lda #<TRUE
    ldx #>TRUE
_dk_add:
    sta B0
    stx B1
_dk_queue:
    jsr rs_peek_w1
    jsr rs_push_w1
    ldy #B0
    jsr rs_push_zy
    jmp list_append

_dk_visit:
    lda B0
    lsr
    bcs !+
    jsr rs_peek_w1
    jsr _dk_find
    bcc _dk_queue
!:
    rts

// -----------------------------------------------------------------------------
// disk_save — SAVE: the object on RS top (it stays there) and everything it
// refers to, into the file named by the string W0, replacing a file of that
// name.
//   Runs in its caller's frame: W0..W3, B0..B7 and RV are scratch, and RS
//   is left one deeper (the work list) for the caller's postamble.
//   ERR_TYPE: a bad name, or an object that cannot be saved. ERR_DISK.
//
// Two passes, so that nothing is on the disk before all the memory is had:
// the file is opened as "save and replace", and a panic in mid-stream would
// leave half a file in the place of the old one.
//   1. _dsv_collect builds the work list (the only allocation).
//   2. _dsv_emit writes the stream. It allocates nothing, so it holds raw
//      pointers into the list.
// -----------------------------------------------------------------------------
disk_save:
    lda #$57                          // 'W'
    jsr disk_file                     // A = the length of "@0:NAME,S,W"
    pha
    jsr _dsv_collect                  // RS: [obj, work]
    pla
    ldx #0
    ldy #DISK_SEC_WRITE
    jsr disk_open
    jsr _dsv_emit
    jmp disk_end

// _dsv_root — B0:B1 = the object being saved: RS[1], under the work list.
_dsv_root:
    ldy #2
    lda (RSP),y
    sta B0
    iny
    lda (RSP),y
    sta B1
    rts

// _dsv_collect — the work list: NONE, FALSE, TRUE, then every object in the
// order of its first REF. Walked by index: the appends move it.
//   B6:B7 = the entry being looked at, B2:B3 = its children still to visit,
//   W0 = the object.
_dsv_collect:
    jsr _dk_seed
    jsr _dsv_root
    jsr _dk_visit
    lda #3
    sta B6
    lda #0
    sta B7
_dsc_loop:
    jsr rs0_deref_w2                  // W0 = the list, A:X = entries
    cmp B6
    bne !+
    cpx B7
    beq _dsc_done
!:
    lda B6
    ldx B7
    jsr array_at_w
    sta W0
    stx W0+1
    inc B6
    bne !+
    inc B7
!:
    ldy #H_TYPE
    lda (W0),y
    jsr _dk_class
    bcs _dsc_bad
    cpx #3
    bne _dsc_loop
    jsr deref_W0_to_W2
    sta B2
    stx B3
_dsc_kid:
    jsr _dk_next
    beq _dsc_loop
    lda B2
    ldx B3
    jsr array_at_w                    // derived afresh: the append may move
    sta B0                            // the payload
    stx B1
    jsr _dk_visit                     // W0 and the B file are kept
    jmp _dsc_kid
_dsc_bad:
    jmp panic_type
_dsc_done:
    rts

// _dsv_emit — the stream, to the open file.
//   B6:B7 = the slot of the next record's object, B4:B5 = the slot of the
//   next object nothing has referred to yet, RV = the end of the slots;
//   W0 = the object, W2 / B2:B3 = its bytes or children still to write.
_dsv_emit:
    jsr rs0_deref_w2                  // W2 = the slots, A:X = entries
    jsr slot_w2                       // W3 = their end
    lda W3
    sta RV
    lda W3+1
    sta RV+1
    clc
    lda W2
    adc #6                            // past NONE, FALSE, TRUE
    sta B4
    sta B6
    lda W2+1
    adc #0
    sta B5
    sta B7
    jsr _dsv_root
    jsr _dsv_ref                      // the object saved
_dse_loop:
    lda B6
    cmp RV
    bne !+
    lda B7
    cmp RV+1
    beq _dse_done
!:
    ldy #0
    lda (B6),y
    sta W0
    iny
    lda (B6),y
    sta W0+1
    clc
    lda B6
    adc #2
    sta B6
    bcc !+
    inc B7
!:
    jsr deref_W0_to_W2                // W2 = the payload, A:X = O_LEN (an INT
    sta B2                            // has no block: what this read is
    stx B3                            // replaced below)
    ldy #H_TYPE
    lda (W0),y
    pha
    jsr disk_byte_w                   // TYPE
    pla
    jsr _dk_class                     // X = what follows
    cpx #1
    beq _dse_bytes                    // FLOAT: its 5 bytes
    bcs _dse_len
    lda W0                            // INT: the value is the head of the
    sta W2                            // handle
    lda W0+1
    sta W2+1
    lda #4
    sta B2
    lda #0
    sta B3
    beq _dse_bytes                    // (always)
_dse_len:
    lda B2
    jsr disk_byte_w                   // LEN (disk_byte_w keeps X and Y)
    lda B3
    jsr disk_byte_w
    cpx #3
    beq _dse_kid
_dse_bytes:
    ldy #0
!:
    jsr _dk_next
    beq _dse_loop
    lda (W2),y
    jsr disk_byte_w
    iny
    bne !-
    inc W2+1
    bne !-                            // (always)
_dse_kid:
    jsr _dk_next
    beq _dse_loop
    lda B2
    ldx B3
    jsr array_at_w
    sta B0
    stx B1
    jsr _dsv_ref
    jmp _dse_kid
_dse_done:
    lda #0                            // the end of the stream
    jmp disk_byte_w

// _dsv_ref — write the REF of the value word B0:B1: the word itself for a
// small INT; 0 when it is the next entry nothing has referred to (first REFs
// come in list order — that is how the list was built), else twice its
// index + 1.
//   clobbers: A, X, Y, W1..W3.
_dsv_ref:
    lda B0
    ldx B1
    lsr
    lda B0
    bcs _dsr_out
    lda B4
    cmp RV
    bne !+
    lda B5
    cmp RV+1
    beq _dsr_find                     // every object has had its first REF
!:
    ldy #0
    lda (B4),y
    cmp B0
    bne _dsr_find
    iny
    lda (B4),y
    cmp B1
    bne _dsr_find
    clc
    lda B4
    adc #2
    sta B4
    bcc !+
    inc B5
!:
    lda #0
    tax
    beq _dsr_out                      // (always)
_dsr_find:
    jsr rs_peek_w1
    jsr _dk_find                      // W1 = its index (it is in the list)
    inc W1
    bne !+
    inc W1+1
!:
    lda W1+1
    asl W1
    rol
    tax
    lda W1
_dsr_out:
    jsr disk_byte_w
    txa
    jmp disk_byte_w

// -----------------------------------------------------------------------------
// disk_load — LOAD: RV = the object saved in the file named by the string W0.
//   Runs in its caller's frame (clobbers A, X, Y, W0, W2, B0); the stream is
//   read in a frame of its own. May collect.
//   ERR_TYPE: a bad name. ERR_DISK: no such file, a stream that is cut short
//   or wrong — never a half-built object.
// -----------------------------------------------------------------------------
disk_load:
    lda #$52                          // 'R'
    jsr disk_file                     // "@0:NAME,S,R"
    sec
    sbc #1
    ldx #1                            // without the '@'
    ldy #DISK_SEC_READ
    jsr disk_open
    jsr disk_deserialize
    jmp disk_end                      // (allocates nothing: RV stays)

// -----------------------------------------------------------------------------
// disk_deserialize — read a stream from the open channel: RV = its object.
//
// `handles` (RS top) is the list of the format: NONE, FALSE, TRUE, then one
// handle per object in the order of its first REF. A REF 0 enters an
// inline-INT placeholder (a handle with no payload: alloc_int_zbox); the
// object's record then makes that same handle what it says — an INT gets
// its value, anything else a payload and its type — so the references made
// before the record hold. The list is also what keeps everything loaded so
// far alive.
//
//   B6:B7 = the index of the next record's handle, B5 = TYPE, B2:B3 = bytes
//   / children still to read, W0 = the handle of the record. The stream's
//   object — its value word — waits on the HW stack.
// -----------------------------------------------------------------------------
disk_deserialize:
    preamble_args(0)
    jsr _dk_seed                      // RS: [handles]
    jsr _dld_ref                      // W1 = the object
    lda W1
    pha
    lda W1+1
    pha
    lda #3
    sta B6
    lda #0
    sta B7
_dld_loop:
    jsr disk_rd                       // TYPE; 0 ends the stream
    beq _dld_end
    sta B5
    lda B6
    ldx B7
    jsr _dld_at_ax                    // ERR_DISK: a record nothing refers to
    sta W0
    stx W0+1
    inc B6
    bne !+
    inc B7
!:
    lda B5
    jsr _dk_class
    bcs _dld_bad
    dex
    bpl _dld_boxed
    ldy #0                            // INT: the placeholder gets its value
!:
    jsr disk_rd
    sta (W0),y
    iny
    cpy #4
    bne !-
    beq _dld_loop                     // (always)
_dld_boxed:
    bne _dld_len                      // X = 0 FLOAT, 1 bytes, 2 children
    stx B1
    lda #5
    sta B0
    bne _dld_have                     // (always)
_dld_len:
    jsr disk_rd_word                  // LEN (X is kept)
_dld_have:
    lda B0
    sta B2
    sta ALLOC_SIZE
    lda B1
    sta B3
    sta ALLOC_SIZE+1
    cpx #2
    beq _dld_kids
    jsr _dld_morph                    // W2 = the payload
    ldy #0
!:
    jsr _dk_next
    beq _dld_loop
    jsr disk_rd
    sta (W2),y
    iny
    bne !-
    inc W2+1
    bne !-                            // (always)

_dld_end:
    jsr rs0_deref_w2                  // W0 = handles, A:X = entries
    cmp B6
    bne _dld_bad                      // a REF 0 whose record never came
    cpx B7
    bne _dld_bad
    pla
    sta RV+1
    pla
    sta RV
    jmp postamble
_dld_bad:
    jmp disk_fail

_dld_kids:
    // LEN children, 2 bytes a slot. Reading a REF may allocate — and
    // collect — so the slots are nulled first (the collector walks this
    // container from now on) and each slot's address is derived afresh.
    asl ALLOC_SIZE
    rol ALLOC_SIZE+1
    bcs _dld_bad
    jsr _dld_morph                    // W2 = the payload
    jsr mem_zero_w2                   // ALLOC_SIZE bytes
    jsr block_w0_to_w2                // W2 = the block, Y = 0
    lda B2
    sta (W2),y                        // O_LEN counts the children
    iny
    lda B3
    sta (W2),y
_dld_kid:
    jsr _dk_next
    bne !+
    jmp _dld_loop
!:
    jsr _dld_ref                      // W1 = the child's handle; W0 is kept
    lda B2
    ldx B3
    jsr array_set_leaf_w
    jmp _dld_kid

// _dld_morph — the placeholder W0 becomes an object of type B5 with
// ALLOC_SIZE bytes of payload.
//   out: W2 = the payload; O_LEN = ALLOC_SIZE.
// heap_realloc does it: an INT 0 reads as an empty block at address 0, so
// it takes the slow path — carve at NEXT_DATA (which writes O_LEN), copy
// nothing, repoint the handle and move it to the RESERVED tail. May collect;
// the handle is reachable through `handles`, as an INT until its type is
// set here.
_dld_morph:
    jsr rs_push_w0
    jsr heap_realloc
    tax
    bne !+
    jmp panic_oom
!:
    ldy #H_TYPE
    lda B5
    sta (W0),y
    jmp deref_W0_to_W2

// _dld_at — A:X = handles[B0:B1] (_dld_at_ax: handles[A:X]); ERR_DISK when
// the list has no such entry.
//   out: W0 = handles. clobbers: Y, W1..W3, B0:B1.
_dld_at_ax:
    sta B0
    stx B1
_dld_at:
    jsr rs0_deref_w2                  // W0 = handles, A:X = entries
    sta W1
    stx W1+1
    lda B0
    cmp W1
    lda B1
    sbc W1+1
    bcs _dld_bad
    lda B0
    ldx B1
    jmp array_at_w

// _dld_ref — read a REF.
//   out: W1 = the value word it stands for.
//   W0 and B2..B7 are kept. clobbers: A, X, Y, B0:B1, W2, W3. May collect.
_dld_ref:
    lda W0
    pha
    lda W0+1
    pha
    jsr disk_rd_word                  // A = the high byte
    ora B0
    bne _dlr_old
    jsr rs0_deref_w2                  // a new object: the next entry
    sta B0
    stx B1
    jsr alloc_int_zbox                // RV = the placeholder
    jsr rs_dup
    jsr rs_push_rv
    jsr list_append                   // (rooted now)
    jmp _dlr_get
_dlr_old:
    lda B0
    ldx B1
    lsr B1
    ror B0                            // REF / 2; C = 1: a small INT, the
    bcs _dlr_set                      //   word itself
    lda B0                            // entry REF / 2 - 1
    bne !+
    dec B1
!:
    dec B0
_dlr_get:
    jsr _dld_at
_dlr_set:
    sta W1
    stx W1+1
    pla
    sta W0+1
    pla
    sta W0
    rts

// -----------------------------------------------------------------------------
// disk_dir — DIR: the directory as a dict [name: blocks].
//   out: RS: [.., dict]; the channel is open (the caller's disk_end closes
//        it and reads the status).
//   Runs in its caller's frame (clobbers W0, W2, W3, B0, B1, B4).
//
// The drive sends the directory as a BASIC program: a load address, then
// lines of link (2 bytes; 0 ends the program), line number (2 bytes: the
// file's blocks), text, 0. A file's line holds its name in quotes. The
// first line — the disk's name, line number 0 — and the last, "BLOCKS
// FREE." with no quote in it, are not files.
// -----------------------------------------------------------------------------
disk_dir:
    jsr dict_alloc
    jsr rs_push_rv                    // RS: [dict]
    lda #$24                          // '$'
    sta DISK_BUF
    lda #1
    ldx #0
    ldy #DISK_SEC_DIR
    jsr disk_open
    jsr disk_rd_word                  // the load address
_ddir_line:
    jsr disk_rd_word                  // the link
    ora B0
    beq _ddir_done
    jsr disk_rd_word                  // B0:B1 = the blocks
    ldy #0                            // Y = the name's length
!:
    jsr disk_rd                       // up to the quote
    beq _ddir_eol
    cmp #$22
    bne !-
_ddir_name:
    jsr disk_rd                       // the name, up to the next one
    beq _ddir_eol
    cmp #$22
    beq _ddir_rest
    cpy #DISK_NAME_MAX
    bcs _ddir_name
    sta DISK_BUF,y
    iny
    bne _ddir_name                    // (always)
_ddir_rest:
    jsr disk_rd                       // the rest of the line
    bne _ddir_rest
_ddir_eol:
    tya
    beq _ddir_line                    // no name
    lda B0
    ora B1
    beq _ddir_line                    // no blocks: the disk's name
    sty B4
    sty ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr rs_dup                        // RS: [dict, dict]
    jsr alloc_str
    jsr deref_RV_to_W2
    ldy B4
!:
    dey
    lda DISK_BUF,y
    sta (W2),y
    tya
    bne !-
    jsr str_norm
    jsr rs_push_rv                    // RS: [dict, dict, name]
    lda B0
    ldx B1
    jsr alloc_int_ax
    jsr rs_push_rv                    // RS: [dict, dict, name, blocks]
    jsr dict_set                      // takes the three
    jmp _ddir_line
_ddir_done:
    rts

// -----------------------------------------------------------------------------
// Data.
// -----------------------------------------------------------------------------
DOS_CMD_FORMAT:
    .text "N0:ADMIRAL,01"
.const DOS_CMD_FORMAT_LEN = * - DOS_CMD_FORMAT

// disk_dev    — the drive's device number (disk_init).
// disk_status — the DOS status code read last; DISK_NO_DRIVE when the device
//               did not answer.
disk_dev:
    .byte 8
disk_status:
    .byte 0
