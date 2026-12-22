// -----------------------------------------------------------------------------
// AX+ Tinyrand8 — fast 8-bit PRNG with 16-bit internal state.
//
// Algorithm by Wil. Period 59748. The state is held in two immediate-operand
// bytes inside `rand8` itself — classic self-modifying-code trick. Total cost
// is 15 bytes for `rand8`, ~17 bytes for `set_seed`.
//
// `set_seed` distributes the 8-bit input across both state bytes via a fixed
// mask + offset that has been proven (by exhaustion, per the original
// commentary) to land on a maximum-period cycle for any seed value.
//
// `rnd_init` seeds from $A2 (jiffy clock low) at boot.
// -----------------------------------------------------------------------------

#importonce

// -----------------------------------------------------------------------------
// rand8 — return next 8-bit pseudo-random in A.
//   in:  (none)
//   out: A = next byte
//   clobbers: A, P. X/Y preserved.
// -----------------------------------------------------------------------------
rand8:
.label _r8_b1 = * + 1
    lda #$00                   // operand at _r8_b1 (state byte 1)
    asl
.label _r8_a1 = * + 1
    eor #$00                   // operand at _r8_a1 (state byte 2)
    sta _r8_b1
    adc _r8_a1
    sta _r8_a1
    rts

// -----------------------------------------------------------------------------
// rnd_set_seed — seed the PRNG from A. Picks a maximum-period cycle for
// any 8-bit input via a fixed mask + offset (constants from the original
// AX+ commentary, derived by simulation).
//   in:  A = seed byte
//   clobbers: A, P. X/Y preserved.
// -----------------------------------------------------------------------------
rnd_set_seed:
    pha
    and #217
    clc
    adc #<21263
    sta _r8_a1
    pla
    and #255 - 217
    adc #>21263
    sta _r8_b1
    rts

// -----------------------------------------------------------------------------
// rnd_init — boot-time PRNG initialisation. Seeds from the jiffy clock the
// KERNAL kept until we took the IRQ over, so RND differs from one session
// to the next. The py65 tests have no clock ($A2 = 0): a repeatable sequence.
// -----------------------------------------------------------------------------
rnd_init:
    lda $A2                    // KERNAL jiffy clock, low byte: how long the
    jmp rnd_set_seed           // machine was on before RUN. (0 in the tests.)
