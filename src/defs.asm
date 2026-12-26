// -----------------------------------------------------------------------------
// Shared constants — ZP pseudo-register file, handle struct, heap layout.
// Pure definitions; emits no code.
// -----------------------------------------------------------------------------

#importonce

// --- Zero-page partition -----------------------------------------------------
// Steady-state runtime config: $01 = $34 (BASIC, KERNAL and I/O all banked
// out; see "$01 banking modes" below). BASIC ROM is flipped in only around
// calls to its FP routines, so we split ZP along the boundary where BASIC's
// FP workspace begins:
//
//   $00-$01   CPU port / bank config — never used for data.
//   $02-$56   OURS (all in use). Register file, allocator and GC state,
//             lexer, scopes, consoles, task and plugin scratch.
//   $57-$8F   RESERVED for BASIC FP workspace + CHRGET routine at $73-$8A.
//             BASIC's FP routines (FAC1 @ $61-$66, FAC2 @ $69-$6E, temporaries
//             @ $57-$60) write here when BASIC is switched on. The ROM also
//             scribbles below it ($22-$2F in FIN, $4E-$52 in FPWRT), so
//             float.asm saves and restores $02-$47 around every ROM call.
//   $90-$FA   KERNAL ZP — keyboard, screen editor, IEC. Untouched.
//   $FB-$FE   Spare (always free on stock C64). Reserved for future use.
//   $FF       BASIC's float-to-ASCII scratch — leave alone.
//
// --- Calling convention (V4') ------------------------------------------------
//   - All W and B registers are PRESERVED across calls via preamble/postamble.
//   - RV (return value) is volatile — callee writes, caller reads.
//   - A is volatile byte-return / byte-arg slot.
//   - Handle args are passed on RS, popped by callee before returning.

.const FSP  = $02      // frame stack pointer (top of FS — moves on fs_push/fs_pop)
.const RSP  = $04      // root stack pointer  (top of RS — moves on rs_push/rs_pop)
.const FP   = $06      // frame base pointer  (stable within a routine; set by preamble)

.const RV   = $0E      // 16-bit volatile return value
.const GC_END = $0A    // word: the end of the RS range gc_mark_rs_range walks
                       // (task_gc_mark_all sets it per task; nothing else)

// LH — library handle: address of the running plugin's TYPE_CODE handle
// (set by the dispatcher, saved/restored by it around nested calls, per-task
// via the $02-$1F ZP save block). Plugins reach their own bytes only through
// it: the pic.inc trampolines deref (LH)->H_PTR on every use, so the payload
// may move under GC compaction while the plugin is executing — nothing is
// ever pinned. Kernel code never touches it. $0C/$0D.
.const LH   = $0C
// SB — state base: the running plugin's FS-resident locals block (pic.inc
// locals_alloc). Same lifecycle as LH. task.asm's ZP save must therefore not
// use $08/$09 as its own scratch pointer (it uses TB_PTR, $4D/$4E). $08/$09.
.const SB   = $08
.const RV2  = $31      // secondary 16-bit volatile return (dual-return routines)

// W0..W3: general-purpose 16-bit registers. Preserved by callee.
.const W0   = $10
.const W1   = $12
.const W2   = $14
.const W3   = $16

// B0..B7: general-purpose 8-bit registers. Preserved by callee.
.const B0   = $18
.const B1   = $19
.const B2   = $1A
.const B3   = $1B
.const B4   = $1C
.const B5   = $1D
.const B6   = $1E
.const B7   = $1F

// --- Allocator state (ZP) ----------------------------------------------------
.const NEXT_HANDLE = $20   // word: address of next free handle slot (grows DOWN)
.const NEXT_DATA   = $22   // word: address of next free data byte  (grows UP)
.const ALLOC_SIZE  = $24   // word: caller-preset payload size (0..$FFFF bytes)
.const ALLOC_TYPE  = $26   // byte: caller-preset type tag
.const ERROR_CODE  = $27   // byte: set before jumping to error_handler. $00 = none.
.const FREE_HEAD   = $28   // word: head of free-handle list (0 = empty)
                           //       chained via H_NEXT, LIFO (most recently freed first)
.const ALLOC_GC_TRIED = $2A // byte: alloc-internal. Set on first OOM within a
                           //       call to trigger gc_collect retry exactly once.
.const RESERVED_HEAD = $2B // word: head of live-handle list (0 = empty).
                           //       Chained via H_NEXT. Alloc appends to tail so
                           //       the list is in H_PTR ascending order, which
                           //       lets gc_compact walk it in O(N).
.const RESERVED_TAIL = $2D // word: tail of live-handle list; RES_ANCHOR (below,
                           //       with the handle layout) when the list is empty
.const GC_DEST     = $2F   // word: gc_compact's current destination walker
                           //       (also reused as dst ptr by screen_scroll_up's
                           //       call to mem_copy_down — safe because GC re-inits
                           //       GC_DEST at the start of every gc_compact)
                           // $30: free

// --- Screen cursor state (ZP) -----------------------------------------------
// Note: RV2 above is a WORD at $31-$32, so cursor bytes start at $33.
.const SCREEN_ROW = $33    // byte: current row 0..24
.const SCREEN_COL = $34    // byte: current column 0..39

// --- Lexer state (ZP) -------------------------------------------------------
// Single-token pull model: one current token in ZP, parser drives via
// `lexer_advance`. Token spans use absolute pointers into the source-string
// payload, not indices — saves a 16-bit add per byte access. Source handle
// is held by the caller (e.g. parser) on RS so GC can't reclaim it; if a GC
// compact moves the payload mid-lex, we re-deref via _lexer_rebase
// (lexer.asm) which converts saved offsets back to absolute pointers.
// The HW stack ($0100-$01FF). The expression parser nests on it (expr_a), so
// it has two limits: expr_a panics with ERR_STACK below HW_STACK_MIN — what
// is left belongs to the deepest leaf chain (a builtin, the KERNAL, an IRQ) —
// and a function call moves the stack to FS when S is below HW_SPILL
// (_llp_str_call), so a recursion never gets near the first limit.
.const HW_STACK_MIN     = $40
.const HW_SPILL         = $C0

.const LEX_SRC_HANDLE   = $35   // word: source TYPE_STR handle (kept on RS as a GC root)
.const LEX_PTR          = $37   // word: current scan cursor (absolute ptr into payload)
.const LEX_END          = $39   // word: one-past-last absolute ptr (LEX_PTR == LEX_END → EOF)
.const LEX_TOKEN_START  = $3B   // word: absolute ptr to first byte of current token
.const LEX_TOKEN_END    = $3D   // word: absolute ptr to one-past-last byte of current token
.const LEX_TOKEN_KIND   = $3F   // byte: TK_* kind of current token
.const LEX_INDENT_TARGET  = $40 // byte: indent the lexer wants to emit toward (set on newline)
.const LEX_INDENT_CURRENT = $41 // byte: indent already emitted (drives INDENT/DEDENT bursts)

// --- Runtime scope (Stage 9) ------------------------------------------------
// Two scope pointers:
//   CURRENT_SCOPE  — the *current* scope (changes on function entry/exit).
//                   Reads/writes by scope_find/scope_set_x/assign go through here.
//   ROOT_SCOPE    — the task's top-level scope (set by scope_new_root, never
//                   changes while the program runs). Used as the parent-link target
//                   when a function call allocates a new local scope, so
//                   functions see globals + their own kwargs but NOT the
//                   caller's locals (Python lexical scoping). Mirrors
//                   Admiral's parser.dasm16:2024 invariant.
.const CURRENT_SCOPE = $42       // word: current scope (a TYPE_DICT handle)
.const ROOT_SCOPE   = $44       // word: program-level scope (immutable)
.const METHOD_RECEIVER = $46    // word: side-channel set by `led_dot` when
                                // a method-call follows (`obj.method(`).
                                // Read+cleared by led_lparen at call time.
                                // 0 = not a method call.

// --- Builtin call arguments (preamble.asm) -----------------------------------
// A builtin's arguments stay where the call evaluated them: on RS, the first
// one deepest — no tuple. _preamble_call leaves W3 = (address of argument 0)
// - ARGV_Y0, so argument i is the word at (W3), ARGV_Y0 - 2*i: a constant Y
// for every i, whatever the count (`arg_get(i, dest)`). W3 points into RS,
// not into the heap: no allocation and no GC can stale it, and the arguments
// are rooted there for the whole call.
.const ARGV_Y0 = $FE

// --- Control flow (parser.asm) ----------------------------------------------
// FLOW is what the statement that just ran asks of the code around it:
// 0 = nothing; BREAK / CONTINUE stop the enclosing suites up to the loop,
// which clears it (_loop_flow); RETURN — its value is in RV — stops everything
// up to run_stmts, which clears it. It is 0 wherever a task can be switched out
// (a statement boundary; a blocking call inside an expression — RETURN sets
// it after its expression), so one byte serves all tasks. In the
// datasette buffer; cleared by task_init and task_ground (shell.asm).
.const FLOW          = $03DB

// The line editor (lineedit.asm): a line is LEDIT_CAP bytes at most, and the
// editor works in LEDIT_ROOM bytes of its caller's FS — the line, and the
// line that was being typed while the history is shown.
.const LEDIT_CAP  = 64
.const LEDIT_ROOM = 2 * LEDIT_CAP

// OUT_BUF — 32 bytes of unused KERNAL workspace ($02A8-$02C7), scratch with
// no owner across a statement: the first OUT_SMALL bytes of the string a
// builder is producing (print.asm, between out_begin and out_str), and
// int_pow's running power and exponent (int_pow.asm). Neither user yields
// or calls the other.
.const OUT_BUF   = $02A8
.const OUT_SMALL = 32

// DISK_BUF — BASIC's input buffer ($0200-$0258; BASIC never runs): the file
// name or DOS command a disk operation hands to the KERNAL, which reads it
// with its ROM banked in — so not from the heap. Scratch between a disk
// routine's entry and its OPEN (disk.asm); DIR collects a file's name in it.
.const DISK_BUF     = $0200
.const DISK_BUF_END = $0259

// FIN_BUF — the datasette buffer's free start ($033C-$0376; tape is never
// used, the task tables follow at $0377): the text of a number while the
// BASIC ROM's FIN reads it, right-aligned against a 0 at FIN_END
// (str_to_float.asm). Scratch inside that one routine.
.const FIN_MAX = 58                 // the longest text FLOAT() and a literal take
.const FIN_END = $0376
.const FIN_BUF = FIN_END - FIN_MAX
.const FLOW_CONTINUE = $01
.const FLOW_BREAK    = $02
.const FLOW_RETURN   = $80

// --- GC throttle --------------------------------------------------------------
// Decremented once per allocation (_alloc_tick, alloc.asm). At zero a mark +
// sweep (no compaction) is DUE: it runs at the first allocation that finds
// the free list empty, so dead handles come back before NEXT_HANDLE has to
// carve more — and not while handles freed earlier are still there to take.
// Until then the counter is held at 1. After a run it is 0: the next is due
// 256 allocations later.
.const GC_COUNTER = $48         // byte: alloc → mark+sweep throttle

// --- NMI / Run-Stop pause infrastructure ------------------------------------
// PAUSE_BLOCKED is non-zero while a disk channel is open: disk_open sets it,
// disk_close_* clears it (disk.asm — every disk operation goes through the
// two). The NMI handler then dismisses RESTORE silently: a pause in
// mid-transfer would time the bus out, and $01 may be MEM_KERNAL.
// task_init clears it; after a panic error_handler closes both channels.
.const PAUSE_BLOCKED = $49      // byte: NMI pause inhibit (0 = pause allowed)

// NMI re-entry flag. RESTORE on the C64 is wired directly to /NMI through a
// 555 monostable, NOT through CIA2 — there is no CIA flag bit that latches
// "RESTORE was pressed". Detection of the second press is therefore purely
// software: first NMI entry sets NMI_PAUSED=1 and busy-waits for it to flip;
// second NMI entry sees NMI_PAUSED!=0, clears it, RTIs, and the first
// instance's wait loop exits and restores the border.
.const NMI_PAUSED = $4A         // byte: 0 = idle, !0 = paused (red border)

// --- Consoles (console.asm) -------------------------------------------------
// Console N is task N's. CON_VIS = the console the user wants shown; its
// task is the only one that reads keys. F7 flips it (the IRQ: con_next). CON_ON = the console whose cells are in $0400 right now.
// CON_VIS != CON_ON means a switch is pending: con_service, at the next
// task_switch, swaps $0400 with the hidden console's cells. In the graphics
// configuration the VIC may show the bitmap instead of $0400 (GFX_VIS /
// VIC_ON, sys.inc): CON_VIS is then the console under it — still the one
// with the keyboard. Both zeroed by
// task_init (py65 RAM default 0 = console 0, so tests never see a pending
// switch). $4D-$50: task.asm's pointers (transient; outside the saved ZP
// file, trampoline-safe since preemption only fires at parser_stmt
// boundaries). $51/$52 and $57-$5B: PIC scratch.
//
// BASIC ROM scratch reaches down to $4E: FPWRT (`**`, and SQR through it)
// parks its exponent at $4E-$52 (TEMPF3). Nothing that must survive a
// float call may live at $4E or above — only the transient pointers do.
// The persistent bytes ($48-$4C) are NOT in the range float.asm saves and
// restores: the IRQ writes CON_VIS, and a restore would undo that.
.const CON_VIS    = $4B   // byte: console to show (= the keyboard owner)
.const CON_ON     = $4C   // byte: console whose cells are in $0400
.const TB_PTR     = $4D   // word: task.asm's pointer (rest image; con_service: $0400)
.const TB_PTR2    = $4F   // word: con_service's second pointer (the hidden cells)

// PIC trampoline scratch (plugin_rt.asm): PIC_TGT points at the inline
// operand; the caller's A, X, Y and P wait in PIC_A.. while a trampoline
// rewrites the return address on the HW stack, and PIC_LO holds a low byte
// until its high byte is pushed. Not per-task and not saved by anybody: a
// trampoline is straight-line code with no yield point, and a task switch
// only happens at one. $57-$5B are BASIC's FP work area too — as free as
// $4E-$52 for a cell that lives a few instructions. $53/$54 are free.
.const PIC_TGT    = $51   // word
.const PIC_A      = $57   // byte
.const PIC_X      = $58   // byte
.const PIC_Y      = $59   // byte
.const PIC_P      = $5A   // byte
.const PIC_LO     = $5B   // byte

// name_scan's table cursor (builtins.asm): the record being compared. Transient
// like the pointers above — the scan has no yield point — and outside the
// W/B file, so the lexer's keyword lookup may use it.
.const NAME_TAB   = $55   // word

// val_cmp's cell for a small INT it compares with an INT handle: the four
// value bytes, read through RV / GC_DEST as if they were a handle's. Lives
// for a few instructions (the PIC cells are dead outside a trampoline).
.const VC_TMP     = PIC_A // 4 bytes: $57-$5A

// $02D0-$02D7 (unused KERNAL workspace) hold the kernel root slots KROOTS
// (sys.inc, ABI): 4 handle words the GC marks; slot 0 = SYS.

// --- Panic error codes -------------------------------------------------------
// Written to ERROR_CODE immediately before jmp error_handler.
.const ERR_OOM      = $01  // Out of memory — alloc could not satisfy a request
.const ERR_DIV_ZERO = $02  // Division by zero — divisor is exactly zero
.const ERR_OVERFLOW = $03  // Numeric overflow (e.g., float→int out of int32 range)
.const ERR_LEX      = $04  // Lexer panic — illegal char, unterminated string, malformed number
                           // (what the tokens then fail to form is ERR_SYNTAX)
.const ERR_TYPE     = $05  // Type mismatch — operator/builtin received an unsupported operand type
.const ERR_ARITY    = $06  // Wrong number of arguments to a builtin or user function
.const ERR_DISK     = $07  // 1541/IEC error — DOS error channel reported a non-zero code
.const ERR_BREAK    = $08  // User pressed Run/Stop — interpreter aborted at a parser_stmt boundary
.const ERR_BRK      = $09  // The CPU executed a BRK: it ran into data — a plugin or a CODE() blob
                           // gone wrong, a return address lost (irq_handler, keyboard.asm)
.const ERR_STACK    = $0A  // Frame stack overflow — FP ran below the task block's FS floor (preamble guard)
.const ERR_INDEX    = $0C  // Subscript out of range — L[i] / S[i] / DEL L[i] with i outside -len..len-1;
                           // POP from an empty list; DEL D[k] with no such key
.const ERR_NAME     = $0B  // Name not bound — scope_find miss, or DEL of an unbound name
.const ERR_SYNTAX   = $0D  // Syntax error — the tokens are fine but do not form a statement:
                           // an unexpected or missing token, junk after a statement,
                           // BREAK / CONTINUE outside a loop
// --- Multitasking ------------------------------------------------------------
// Preemption time slice in jiffy-IRQ ticks (~60 Hz): the IRQ requests a
// task switch every TASK_SLICE_TICKS ticks. A switch copies the ZP file, the
// lexer's indent state and the HW-stack image (a few thousand cycles, plus
// 1 KB of screen swap on a console switch), so switching on every tick would spend a large
// share of the CPU switching when both tasks are busy.
.const TASK_SLICE_TICKS = 6      // ~10 switches/s
.const MAX_TASKS = 2             // the two shell tasks = the two consoles

// --- Handle struct -----------------------------------------------------------
.const H_PTR         = 0   // 2 bytes — pointer to heap object (header + payload)
.const H_SIZE        = 2   // 2 bytes — total bytes reserved in heap (capacity)
.const H_NEXT        = 4   // 2 bytes — linked-list pointer (free / reserved list)
.const H_TYPE        = 6   // 1 byte  — pure type tag (no embedded bits)
.const H_FLAGS       = 7   // 1 byte  — GC state + future bits
.const SIZEOF_HANDLE = 8

// --- Value words ---------------------------------------------------------------
// Whatever holds a value — a container's slot, an RS word, RV, a W register —
// holds one 16-bit word:
//
//   0              nothing (an empty slot, an empty root)
//   even, not 0    a handle: the address of the 8-byte struct above
//   ..11           a small INT, the word itself: 4n + 3 for n = -8192..8191.
//   ..01           a short string: 0, 1 or 2 characters of code 1..127, the
//                  first in bits 9-15, the second in bits 2-8, 0 = none. As
//                  unsigned words they order as the strings do.
//                  Either: no handle, no allocation, nothing behind it.
//
// So every handle is at an even address (the task area's size, the statics'
// `.align 2`, the `.errorif`s in admiral.asm / statics.asm), and **nothing may
// read through a value word before it knows the word is a handle**: the type
// of a value is asked with w0_type / w1_type / rv_type (handle.asm), which
// answer TYPE_INT / TYPE_STR for an odd word. A string's bytes are reached
// through deref_W0_to_W2 / deref_W1_to_W3, which unpack a short one into
// SS_BUF: read-only. An INT that does not fit keeps its 32-bit
// value in a handle (H_PTR + H_SIZE), as before; every INT is produced by
// alloc_int_x (alloc.asm), which picks the form, and read by int_load_a / _b
// (int_util.asm), which take either — so a handle holding a small value is
// read like any other, but none is made (two equal small INTs are one word:
// `A IS B`).
//   pack:   sec / rol lo / rol hi, twice
//   unpack: lda hi / cmp #$80 / ror hi / ror lo, twice, then the sign
.const SMALL_INT_0 = $0003   // the word of 0
.const SMALL_INT_1 = $0007   // the word of 1
// A short string's word: its two 7-bit characters above the tag 01, the
// first one on top. 0 = no character there.
.function short_str(c1, c2) { .return (c1 << 9) | (c2 << 2) | 1 }
// SS_BUF — where a deref puts the bytes of a short string (handle.asm):
// eight places of 4 bytes (O_LEN word, two characters) used in turn, so the
// pointers of the last eight derefs stay good. SS_NEXT = the offset of the
// last one used. DF_KEY = dict_find's key as a word. Unused KERNAL
// workspace; nothing here lives across a yield.
.const SS_NEXT  = $02D8
.const DF_KEY   = $02DA      // word
.const SS_BUF   = $02E0      // ..$02FF
// RES_ANCHOR — the zero-page address that, read as a handle, has
// RESERVED_HEAD for its H_NEXT. The RESERVED list's links are all written
// through "the handle before": with the anchor standing in for the handle
// before the first, the head needs no case of its own (_handle_take,
// _relink_to_tail, gc_sweep). Only its H_NEXT is ever touched; its high byte
// is 0, which no real handle's is.
.const RES_ANCHOR = RESERVED_HEAD - H_NEXT

// --- Handle flag bits --------------------------------------------------------
.const FLAG_MARKED = $80   // GC mark bit
                           // $40 is free (was FLAG_GRAY: gc_mark's walk
                           // reverses pointers and needs no worklist bit).
.const FLAG_RENDERING = $10   // currently inside a str-render call on this
                              // container — set by builtin_str on entry to
                              // _bstr_list / _bstr_tuple / _bstr_dict, cleared
                              // on exit. If set on entry the renderer emits
                              // the matching ellipsis (`[...]` etc.) and
                              // returns instead of recursing.
                              // Bits $0F are unused and free for future
                              // flags.
.const FLAG_LAZY = $20        // a TYPE_TUPLE whose items may still be lazy
                              // (NAME / REF / SUB): built by led_comma and
                              // nud_lparen, cleared by eval when it forces
                              // the items in place. A tuple without it is a
                              // value and needs no walk.

// --- Heap object header ------------------------------------------------------
.const O_LEN    = 0        // 2 bytes — type-specific used count
.const O_HEADER = 2        // bytes before payload

// --- Type tags ---------------------------------------------------------------
// Pure enumerated values for now. If/when we move to bitfield grouping
// (numeric vs container, etc.), these numbers will change.
.const TYPE_INT   = $20
.const TYPE_STR   = $21    // byte string; payload is raw bytes, O_LEN = byte count
.const TYPE_BOOL  = $22    // singleton: TRUE / FALSE statics. Payload byte 0/1.
.const TYPE_NONE  = $23    // singleton: NONE static. Empty payload.
.const TYPE_TUPLE = $24    // immutable handle sequence. O_LEN = element count;
                           // payload = N×2 bytes of child handle pointers.
                           // GC traces children transitively (see _gc_trace_seq).
.const TYPE_LIST  = $25    // mutable handle sequence. Same payload shape as
                           // tuple — capacity tracked via H_SIZE so the list
                           // can hold slack past O_LEN for cheap append.
.const TYPE_DICT  = $26    // sorted entries, two slots each (key, value). Same
                           // payload shape as list (O_LEN counts the slots:
                           // 2 an entry); lookup is binary search by key.
.const TYPE_FLOAT = $27    // 5-byte MS-Basic packed float. Heap object O_LEN=5;
                           // payload is BASIC ROM in-memory format. Leaf type
                           // (no GC tracing of children).
                           // ($28 is free: it was TYPE_CTRL, the control-flow
                           // sentinel — control flow is the byte FLOW now.)
.const TYPE_BUILTIN = $29  // built-in function. Payload = 2-byte impl address.
                           // led_lparen reads the impl pointer and SMC-JSRs.

// --- Lazy / target types (admiral-style deferred eval) ----------------------
// Stored as 2-handle arrays (same payload shape as a 2-tuple) for TYPE_REF
// and TYPE_SUB; GC traces them like tuples. eval() resolves these into a
// concrete value; assign() consumes them as targets.
.const TYPE_REF   = $2A    // `obj.attr` lazy: payload = (receiver, name_str).
                           // eval → the attribute along the prototype chain.
                           // assign → sub_write(receiver, name, value).
.const TYPE_SUB   = $2B    // `obj[i]` lazy: payload = (container, index).
                           // eval → sub_read; assign → sub_write.
.const TYPE_NAME  = $2C    // bare name reference. Same heap layout as TYPE_STR
                           // (raw byte payload). nud_name makes one only for
                           // a name that may be an assignment target; eval()
                           // reads the name through it, assign binds it —
                           // under a TYPE_STR key of its own: a lazy object
                           // is never stored anywhere (assign.asm).
.const TYPE_CODE  = $2D    // position-independent 6510 machine code, callable.
                           // Same heap layout as TYPE_STR (raw byte payload =
                           // opcodes); type tag distinguishes so `f(args)`
                           // dispatches to a JSR-into-payload instead of the
                           // string-lambda re-lex path. Created by CODE(str)
                           // and by asm.admiral's A.GO(); leaf type for GC.

// --- Token kinds (lexer output) ---------------------------------------------
// Dense numbering 0..N-1 so dispatch tables can be array-indexed. **Stays
// under 128** so a single byte holds the kind. Augmented-assigns are
// contiguous so the parser can detect "is augass?" with a range check.
.const TK_EOF           = $00
.const TK_NEWLINE       = $01
.const TK_INDENT        = $02
.const TK_DEDENT        = $03

// Literals
.const TK_INT           = $04
.const TK_HEX           = $05
.const TK_BIN           = $06
.const TK_FLOAT_LIT     = $07   // distinct from TYPE_FLOAT — this is the token kind
.const TK_STR           = $08
.const TK_NAME          = $09

// Punctuation (single-char)
.const TK_LPAREN        = $0A
.const TK_RPAREN        = $0B
.const TK_LBRACK        = $0C
.const TK_RBRACK        = $0D
.const TK_COMMA         = $0E
.const TK_COLON         = $0F
.const TK_SEMICOLON     = $10
.const TK_DOT           = $11

// Arithmetic / bitwise operator tokens
.const TK_PLUS          = $12
.const TK_MINUS         = $13
.const TK_STAR          = $14
.const TK_SLASH         = $15
.const TK_DSLASH        = $16   // //
.const TK_PERCENT       = $17
.const TK_POWER         = $18   // **
.const TK_LSHIFT        = $19   // <<
.const TK_RSHIFT        = $1A   // >>
.const TK_AMP           = $1B
.const TK_BANG          = $1C   // !   bitwise OR
.const TK_CARET         = $1D   // ^   XOR; where a value starts, bitwise NOT

// Comparison + assign
.const TK_LT            = $1E
.const TK_LE            = $1F
.const TK_GT            = $20
.const TK_GE            = $21
.const TK_EQ            = $22   // ==
.const TK_NEQ           = $23   // <>
.const TK_ASSIGN        = $24   // =

// Augmented-assign — kept contiguous so the parser can map any of these to
// a per-op trampoline by `kind - TK_AUGASS_BASE` indexing.
.const TK_AUGASS_BASE   = $25
.const TK_PLUSEQ        = $25
.const TK_MINUSEQ       = $26
.const TK_STAREQ        = $27
.const TK_SLASHEQ       = $28
.const TK_DSLASHEQ      = $29
.const TK_PERCENTEQ     = $2A
.const TK_POWEREQ       = $2B
.const TK_LSHIFTEQ      = $2C
.const TK_RSHIFTEQ      = $2D
.const TK_AMPEQ         = $2E
.const TK_BANGEQ        = $2F   // !=  OR-assign (not-equal is <>)
.const TK_CARETEQ       = $30
.const TK_AUGASS_LAST   = $30

// Keywords. The order carries the parser's tables (parser.asm):
//   TK_IN .. TK_NOT       the keyword operators: the LED tables end at TK_NOT
//   .. TK_NONE_KW         what an expression can start with: the NUD tables
//                         end here
//   TK_ELIF .. TK_STEP    no handler of their own (TRY .. RAISE are reserved,
//                         TO and STEP belong to FOR's header)
//   TK_IF .. TK_IMPORT    the statements (std table): the compound ones
//                         (IF WHILE FOR) first, then the simple ones
.const TK_IN            = $31
.const TK_AND           = $32
.const TK_OR            = $33
.const TK_IS            = $34
.const TK_NOT           = $35
.const TK_TRUE          = $36
.const TK_FALSE         = $37
.const TK_NONE_KW       = $38   // distinct name from TYPE_NONE
.const TK_ELIF          = $39
.const TK_ELSE          = $3A
.const TK_TRY           = $3B
.const TK_EXCEPT        = $3C
.const TK_FINALLY       = $3D
.const TK_RAISE         = $3E
.const TK_TO            = $3F   // `FOR T = A TO B STEP S`: only stmt_for reads them
.const TK_STEP          = $40
.const TK_IF            = $41
.const TK_WHILE         = $42
.const TK_FOR           = $43
.const TK_BREAK         = $44
.const TK_CONTINUE      = $45
.const TK_PASS          = $46
.const TK_RETURN        = $47
.const TK_DEL           = $48
.const TK_PRINT         = $49   // print statement
.const TK_CLS           = $4A   // cls statement — clears the screen
.const TK_IMPORT        = $4B   // import statement — load a library into SYS once
.const TK_TABLE_LAST = TK_IMPORT   // the last token kind: the size of a full table

// --- The task area -----------------------------------------------------------
// There are exactly two tasks, both shells, and everything they need outside
// the heap is one area carved from the handle end at boot (task_boot0:
// NEXT_HANDLE -= TASK_AREA_SIZE). The compactor never touches anything above
// NEXT_HANDLE, so the area is invisible to GC and needs no handle. From its
// base upwards:
//
//   TA_IMG   the rest image: HW stack and context of the task that is NOT
//            running. One is enough — of two tasks exactly one rests — so a
//            task switch SWAPS the live state with it (task.asm).
//   TA_CON   the cells of the console that is NOT on screen (25x40). Same
//            idea: a console switch swaps it with $0400 (console.asm).
//   TA_BLK1  task 1's stacks        TA_BLK0  task 0's stacks
//
// A stack block is FS (grows down towards the block base; fs_floor is
// FS_MARGIN above it) then RS.
.const IMG_HWBUF   = $000   // 256: HW-stack image (index = stack address lo)
// The context image is ONE contiguous area, swapped segment by segment in
// the order of `_ts_ctx_tab` (task.asm); the offsets below are where each
// segment lands and are checked against that table.
.const IMG_ZPSAVE  = $100   // 53: ZP register file $02-$1F, $31-$47
.const IMG_INDENT  = $135   // 18: lexer indent_stack, indent_depth, lex_pdepth
.const IMG_SIZE    = $147   // 327
// (A line being edited is not in the context: INPUT keeps the line on its
// task's FS and the editor's state in its own register file — lineedit.asm.)
.const CON_BUF_SIZE = 1000  // the hidden console's cells (25*40)
// Stack sizes, from measured use (2026-12-23, ADMIRAL_FS_PROFILE): the
// in-language assembler (examples/asm.admiral) peaks at 740 B of FS and 96 B
// of RS; a recursion takes 70-170 B of FS and 10-18 B of RS per level, so FS
// is what bounds it. Both stacks are guarded (ERR_STACK), each a margin
// before its end — the room of the pushes that are not checked one by one:
// FS wherever it gives out a block (fs_carve: a frame, a lexer snapshot, the
// HW-stack spill), FS_MARGIN above the block's base; RS where it can grow
// without bound (rs_check: a sequence being collected, a call), RS_MARGIN
// before its end. See the guards in preamble.asm.
.const TB_FS_SIZE  = $800   // 2 KB
.const TB_RS_SIZE  = $200   // 256 handles
.const RS_MARGIN   = $40
.const FS_MARGIN   = $40
.const TASK_BLOCK_SIZE = TB_FS_SIZE + TB_RS_SIZE                    // $A00
// The handle table grows down from the area's base, and every handle must be
// at an even address (an odd value word is a small INT — "Value words"
// below): the area's size is even. Its parts end at the handle ceiling; the
// byte that makes the size even (TA_IMG) is the lowest one.
.const TA_IMG      = (IMG_SIZE + CON_BUF_SIZE) & 1                   // 1
.const TA_CON      = TA_IMG + IMG_SIZE
.const TA_BLK1     = TA_CON + CON_BUF_SIZE
.const TA_BLK0     = TA_BLK1 + TASK_BLOCK_SIZE
.const TASK_AREA_SIZE = TA_BLK0 + TASK_BLOCK_SIZE                   // $1930 = 6448

// --- Heap region layout (bump allocator) -------------------------------------
// With MEM_NORMAL ($34) the entire upper RAM is ours: $A000-$BFFF (under
// BASIC ROM), $C000-$CFFF (always-RAM gap), $D000-$DFFF (under I/O), and
// $E000-$FFF8 (under KERNAL ROM, minus the IRQ/NMI/RESET vectors at the top).
// Data grows UP from HEAP_BASE — the first byte above the kernel
// (`kernel_end`, admiral.asm; _heap_apply sets it, so every byte saved
// in the kernel is a byte of heap in the next build). Handles grow DOWN from $FFF8 —
// one byte below the NMI vector at $FFFA — less the task area (above)
// carved from the same end. What is left for handles + data must be at least
// 32 KB in the text config (the .errorif in admiral.asm).
// alloc_init and gc_compact read the data base from the HEAP_BASE static so
// the test harness can relocate it.
.const HEAP_HANDLE_START = $FFF8   // text-config handle ceiling: grows DOWN
                                   // from here (just below the IRQ/NMI/RESET
                                   // vectors at $FFFA-$FFFF — RAM with $01=$34)

// Graphics-config handle ceiling. BITMAP(TRUE) reserves $DC00-$FFFF (~9KB) for
// a VIC bank-3 hi-res bitmap + color matrix; the handle table then grows down
// from $DC00 instead of $FFF8. Showing the bitmap is the kernel's (the view:
// sys.inc, console.asm); drawing is done by the user-space graphics libraries (plugins/gfx/*.asm, assembled into dicts by
// examples/{text,hires,mc}.admiral). Layout (for those extensions /
// EXTENSIONS.md — not used by core):
//   GFX_MATRIX_BASE  $DC00  color matrix (1000 B, $DC00-$DFE7)
//   GFX_BITMAP_BASE  $E000  bitmap       (8000 B, $E000-$FF3F)
//   GFX_YTBL         $FF40  free scratch ($FF40-$FFF9, ~186 B): row-addr table
//                           + bit masks (below the vectors at $FFFA).
.const HEAP_HANDLE_START_GFX = $DC00
.const GFX_MATRIX_BASE       = $DC00
.const GFX_BITMAP_BASE       = $E000
.const GFX_YTBL              = $FF40

// --- VIC-II / screen layout (bank 0 default) ---------------------------------
// Text mode in VIC-II bank 0. See ARCHITECTURE.md for future bank-3 migration.
.const SCREEN_BASE = $0400         // VIC text screen RAM (screen codes)
.const COLOR_BASE  = $D800         // color RAM (4-bit per cell, dual-ported)
.const VIC_BORDER  = $D020         // border color register
.const VIC_BG      = $D021         // screen background color register
.const VIC_MEMPTR  = $D018         // screen-mem + char-gen pointers
                                   // $15 = unshifted (uppercase + graphics)
                                   // $17 = shifted   (lowercase + uppercase)
.const SCREEN_COLS = 40
.const SCREEN_ROWS = 25

// The text view's colours, one pair per console (view_apply, screen.asm):
// the background, and the text colour, which is the border's too — so the
// screen says which console it is. Console 0: light green on dark green
// ($05 is the C64 palette's only mid/dark green). Console 1: the C64's own
// light blue on blue.
.const COLOR_BG     = $05          // console 0: dark (mid) green
.const COLOR_FG     = $0D          //            light green
.const COLOR1_BG    = $06          // console 1: blue
.const COLOR1_FG    = $0E          //            light blue

// --- $01 banking modes -------------------------------------------------------
// Steady state is MEM_NORMAL ($34) — BASIC + KERNAL + I/O all banked OUT.
// $D000-$DFFF and $E000-$FFFF are plain RAM, available for the heap.
// Tight bracketed sections temporarily flip to:
//   MEM_IO  ($35) — I/O on (VIC, color RAM, CIA1) for screen and keyboard
//                   matrix access.
//   MEM_KERNAL ($36) — KERNAL+I/O on for KERNAL_GETIN (kbd_getchar) and
//                      KERNAL_SCNKEY (irq_handler).
//   MEM_FP  ($37) — BASIC+KERNAL+I/O on across each BASIC ROM FP JSR.
//   $34: LORAM=0 HIRAM=0 CHAREN=0 — full RAM at $A000+$D000+$E000
//   $35: LORAM=1 HIRAM=0 CHAREN=1 — RAM @ $A000+$E000, I/O @ $D000
//   $36: LORAM=0 HIRAM=1 CHAREN=1 — RAM @ $A000, KERNAL @ $E000, I/O @ $D000
//   $37: LORAM=1 HIRAM=1 CHAREN=1 — BASIC+KERNAL+I/O all in
.const MEM_NORMAL = $34
.const MEM_IO     = $35
.const MEM_KERNAL = $36
.const MEM_FP     = $37

// --- KERNAL entry points we use ----------------------------------------------
.const KERNAL_GETIN = $FFE4        // read one key from buffer; A=0 if empty
.const KERNAL_SCNKEY = $EA87       // scan keyboard matrix → $0277 ringbuf

// The KERNAL's key buffer: SCNKEY appends the key it found, GETIN takes the
// oldest. KBD_XMAX is the size SCNKEY goes by: ours is one more than the
// KERNAL's ten (task_init) — the eleventh place, $0281 (the KERNAL's
// bottom-of-memory pointer, which nothing of ours reads), is where a system
// key lands when a program has left ten keys unread. The IRQ empties that
// place after every scan (keyboard.asm), so GETIN never sees more than ten.
.const KBD_BUF  = $0277
.const KBD_N    = $C6              // keys waiting in it
.const KBD_XMAX = $0289
.const KBD_ROOM = 10               // keys a program may have waiting

// The system's keys (PETSCII). The IRQ takes them out of the key buffer: no
// program ever gets one. Every other function key is a program's to read.
.const KEY_F5 = $87                // the bitmap view on / off
.const KEY_F7 = $88                // the other console

// --- BASIC ROM entry points (FP routines) ------------------------------------
// All addresses verified against the standard C64 BASIC ROM (basic-901226-01).
//
// Register-form binary-op entries (FADDT/FMULTT/FDIVT) require the caller to
// preload A = FAC1 exponent ($61) before JSR — they begin with a BNE/BEQ on
// A that mirrors what a fresh CONUPK would have produced. FSUBT loads its
// own A and additionally manipulates signs.
.const BASIC_FADDT  = $B86A        // FAC1 = FAC2 + FAC1   (caller preloads A=FAC1 exp)
.const BASIC_FSUBT  = $B853        // FAC1 = FAC2 - FAC1   (self-contained; sign flip + JMP FADDT)
.const BASIC_FMULTT = $BA2B        // FAC1 = FAC2 * FAC1   (caller preloads A=FAC1 exp, $6F=combined sign)
.const BASIC_FDIVT  = $BB12        // FAC1 = FAC2 / FAC1   (caller preloads A=FAC1 exp, $6F=combined sign)
.const BASIC_FOUT   = $BDDD        // FAC1 → ASCII at $0100 (null-terminated)
.const BASIC_FIN    = $BCF3        // FAC1 = the number in the text at TXTPTR (A / C = its first byte, as CHRGOT leaves them)
.const BASIC_INT    = $BCCC        // FAC1 = floor(FAC1)  (toward -inf)
.const BASIC_FPWRT  = $BF7B        // FAC1 = FAC2 ^ FAC1  (caller preloads A=FAC1 exp, $6F=combined sign)
.const BASIC_EXP    = $BFED        // FAC1 = exp(FAC1)
.const BASIC_LOG    = $B9EA        // FAC1 = ln(FAC1)   (panics on FAC1 <= 0)
.const BASIC_SQR    = $BF71        // FAC1 = sqrt(FAC1) (computes as exp(0.5*log(FAC1)) → panics on FAC1 < 0)
.const BASIC_SIN    = $E26B        // FAC1 = sin(FAC1)  (radians; in KERNAL bank)
.const BASIC_COS    = $E264        // FAC1 = cos(FAC1)  (adds π/2 then falls into SIN)
.const BASIC_TAN    = $E2B4        // FAC1 = tan(FAC1)
.const BASIC_ATN    = $E30E        // FAC1 = atan(FAC1)

// FAC ZP base addresses (BASIC's workspace; preserved by our ZP partition).
// Layout per FAC: [exp, m_hi, m_mh, m_ml, m_lo, sign].
.const FAC1 = $61                  // primary float accumulator (6 bytes incl sign)
.const FAC2 = $69                  // secondary FP register (6 bytes incl sign)
.const ARISGN = $6F                // combined sign for arithmetic (FAC1.sign XOR FAC2.sign)
.const FACOV  = $70                // FAC1's rounding byte: the bits below its mantissa
// CHRGET ($0073-$008A) is BASIC's fetch routine in zero page, copied there by
// its cold start; FIN reads its text through it.
.const CHRGOT = $0079              // A = the byte at TXTPTR (blanks skipped), C clear for a digit
.const TXTPTR = $7A                // ... the operand of CHRGET's LDA
