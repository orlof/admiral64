// -----------------------------------------------------------------------------
// list.asm — list_alloc, the list allocator of the plugin table. Everything
// else lives in array.asm: `list_new` (the kernel's empty list), `list_append`,
// `array_insert`, `list_del`.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "array.asm"

// -----------------------------------------------------------------------------
// list_alloc — a list of N null items (capacity = N): SYS_LIST_ALLOC.
//   in:  A = N (0..127)
//   out: RV = new list handle. Payload zeroed, O_LEN = N.
// V4' (the zero fill uses W2). The kernel's own empty lists are list_new's.
// -----------------------------------------------------------------------------
list_alloc:
    preamble_args(0, 0)
    ldx #TYPE_LIST
    jsr _array_alloc_init        // RV; ALLOC_SIZE = 2 * N; slots as they are
    jsr deref_RV_to_W2
    jsr mem_zero_w2
    jmp postamble
