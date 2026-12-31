/* The calculations of the fast math module (src/qmath.asm) and the same routines of the BASIC ROM side by side, see tests/qmath.py.
   qmath ROMS MODULE TABLES ERROR COEFFICIENTS COUNT NAME MODULE-ROUTINE ROM-ROUTINE KIND EXP-START EXP-END
   Kind: 2 = two numbers, 1 = one number, p = one non-negative, i = integer part,
   s = square root, compared with the correctly rounded root and not with the ROM. Addresses in hex. */
#define main emu_main
#include "../tools/emu.c"
#undef main
typedef unsigned u32;
static int err; static u16 errat; static u32 seed = 12345;
static u32 rnd(void) { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static long call(u16 at, int bank, u8 exp) {
    u64 c = cyc; ram[0] = 0x2f; wr(1, bank); S = 0xf0; push(0x02); push(0xff); PC = at; A = exp; Y = 0; P = exp ? 0x24 : 0x26; err = 0;
    while (PC != 0x300) {
        if (PC == 0xa437 && cfg == 7) { err = X; break; }       /* error in the ROM */
        if (PC == errat && cfg != 7) { err = A; break; }
        if (cyc - c > 3000000) { err = -1; break; }
        step();
    }
    return cyc - c;
}
/* random FAC or ARG: sometimes zero bytes in the mantissa, small integers and zeros */
static void number(u8 *f, int lo, int hi) {
    u32 m = rnd(); f[0] = lo + rnd() % (hi - lo + 1);
    switch (rnd() % 6) {
    case 1: m &= 0xffff0000; break;
    case 2: m &= 0xff0000ff; break;
    case 3: m &= 0xffff00ff; break;
    case 4: m = rnd() % 300; while (m && !(m >> 31)) m <<= 1; break;
    case 5: m &= 0xff000000; if (rnd() & 1) m |= rnd() & 0xff;
    }
    m |= 0x80000000; f[1] = m >> 24; f[2] = m >> 16; f[3] = m >> 8; f[4] = m; f[5] = rnd() & 1 ? 0xff : 0;
    if (rnd() % 60 == 0) f[0] = 0;
}
/* correctly rounded square root of f to r, rounding byte 0 */
static void root(const u8 *f, u8 *r) {
    unsigned __int128 d = (unsigned __int128)((u32)f[1] << 24 | f[2] << 16 | f[3] << 8 | f[4]) << (f[0] & 1 ? 33 : 34);
    u64 lo = 1ull << 32, hi = (1ull << 33) - 1; int e = 64 + ((f[0] + 1) >> 1);
    while (lo < hi) { u64 k = (lo + hi + 1) / 2; if ((unsigned __int128)k * k <= d) lo = k; else hi = k - 1; }
    lo = (lo + 1) >> 1; if (lo >> 32) { lo >>= 1; e++; }
    r[0] = e; r[1] = lo >> 24; r[2] = lo >> 16; r[3] = lo >> 8; r[4] = lo; r[5] = r[15] = 0;
}
int main(int c, char **v) {
    static u8 mod[65538]; char p[1200]; if (c != 13) return 2;
    snprintf(p, sizeof p, "%s/kernal-901227-03.bin", v[1]); load(p, kernal, 8192);
    snprintf(p, sizeof p, "%s/basic-901226-01.bin", v[1]); load(p, basic, 8192);
    int n = load(v[2], mod, sizeof mod), tab = strtol(v[3], 0, 16), count = atoi(v[6]), at[2] = {strtol(v[9], 0, 16), strtol(v[8], 0, 16)}, lo = atoi(v[11]), hi = atoi(v[12]);
    char kind = *v[10]; u64 used[2] = {0}; int bad = 0;
    memcpy(ram + (mod[0] | mod[1] << 8), mod + 2, n - 2); errat = strtol(v[4], 0, 16);
    for (int x = 0; x < 511; x++) {                             /* tables and coefficients as in lib/qmath.asm; tests/qmath.py compares them on the machine */
        int f = x * x / 4, g = 65535 - (x - 255) * (x - 255) / 4;
        ram[tab + x] = f; ram[tab + 512 + x] = f >> 8; ram[tab + 1024 + x] = g; ram[tab + 1536 + x] = g >> 8;
    }
    u8 *k = ram + strtol(v[5], 0, 16); memcpy(k, basic + 0x1fbf, 46); memcpy(k + 46, kernal + 0x2e0, 46); memcpy(k + 92, basic + 0x19bc, 46); memcpy(k + 138, kernal + 0x33e, 61);
    for (char *s = v[7]; *s; s++) seed = seed * 31 + *s;
    for (int j = 0; j < count; j++) {
        u8 f[16] = {0}, r[2][16]; int e[2];
        number(f, lo, hi); number(f + 8, lo, hi);
        if (kind == '2') { if (rnd() % 3 == 0) f[15] = rnd(); if (rnd() % 40 == 0) { memcpy(f + 9, f + 1, 4); if (rnd() & 1) f[8] = f[0]; } }
        if (kind == 'p' || kind == 's') { f[5] = 0; if (!f[0]) f[0] = 129; }
        if (kind == 's' && j % 3 == 0) { u32 q = 1 + rnd() % (j & 1 ? 255 : 65535); q *= q; f[0] = 160; while (!(q >> 31)) { q <<= 1; f[0]--; } f[1] = q >> 24; f[2] = q >> 16; f[3] = q >> 8; f[4] = q; }     /* perfect square */
        f[14] = f[5] ^ f[13];
        for (int m = 0; m < 2; m++) {
            memcpy(ram + 0x61, f, 16); ram[0x68] = 0; used[m] += call(at[m], m ? 0x34 : 0x37, f[0]); e[m] = err; memcpy(r[m], ram + 0x61, 16);
            if (!r[m][0]) { memset(r[m] + 1, 0, 5); r[m][15] = 0; }     /* zero: only the exponent matters */
            r[m][5] &= 0x80;
        }
        if (kind == 's') {
            u8 *q = r[1]; if (q[15] & 0x80) for (int i = 4; i && !++q[i]; i--) if (i == 1) { q[1] = 0x80; q[0]++; }
            q[15] = 0; root(f, r[0]); e[0] = 0;
        }
        if (ram[0x68]) { printf("$68 is not zero\n"); return 1; }
        if (e[0] != e[1] || (!e[0] && (memcmp(r[0], r[1], 6) || (kind != 'i' && r[0][15] != r[1][15])))) if (bad++ < 2) {
            for (int q = 0; q < 16; q++) printf("%02x", f[q]);
            for (int m = 0; m < 2; m++) { printf(m ? " module " : kind == 's' ? " correct " : " ROM "); if (e[m]) printf("error %d", e[m]); else for (int q = 0; q < 6; q++) printf("%02x", r[m][q]); }
            printf("; ");
        }
    }
    printf("%d %llu %llu\n", bad, (unsigned long long)used[0] / count, (unsigned long long)used[1] / count);
    return bad != 0;
}
