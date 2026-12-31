/* Windowless PAL C64 for tests: 6510, banking, raster, the timer of CIA1 and virtual disk drives
   8 and 9 (at the level of the Kernal serial bus routines, files in a directory of the host).
   Not modeled: the processor of the 1541 and bus timing, SID sound, the cycles taken by sprites.
   An undocumented opcode stops the run, so a program that has gone astray is noticed at once. */
#include <dirent.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef uint8_t u8; typedef uint16_t u16; typedef uint64_t u64;

static u8 ram[65536], basic[8192], kernal[8192], chargen[4096], color[1024], vic[64], sid[32], cia1[16], cia2[16];
static u8 A, X, Y, S = 0xff, P = 0x24; static u16 PC;
static u64 cyc, limit = 300000000;
static int line_, linecyc, ta = 0xffff, talatch = 0xffff, icr, icrmask;
static int cfg = 7;
enum { C = 1, Z = 2, I = 4, D = 8, B = 16, V = 64, N = 128 };

static void quit(int code, const char *why);

/* ---- disk drives ---- */
typedef struct { int mode; u8 *b; int n, cap, pos; char file[64]; } Chan;          /* mode 1 = read, 2 = write */
static const char *sysdisk;                           /* system modules that are not on drive 8: start of the path */
typedef struct { const char *dir; Chan ch[16]; u8 name[256]; int nname, opening, cur; u8 cmd[256]; int ncmd; char st[64]; int stp; } Drive;
static Drive drv[2]; static Drive *lis, *tlk;

static void put(Chan *c, int v) { if (c->n == c->cap) c->b = realloc(c->b, c->cap = c->cap * 2 + 256); c->b[c->n++] = v; }
static void status(Drive *d, const char *s) { snprintf(d->st, sizeof d->st, "%s\r", s); d->stp = 0; }
static void host(char *o, const u8 *s, int n) {      /* PETSCII -> file name */
    for (int i = 0; i < n; i++) {
        int c = s[i];
        if (c >= 0x41 && c <= 0x5a) *o++ = c + 32; else if (c >= 0xc1 && c <= 0xda) *o++ = c - 128;
        else if (c >= 0x20 && c < 0x41 && c != '/' && c != '%') *o++ = c; else o += sprintf(o, "%%%02x", c);
    }
    *o = 0;
}
static int match(const char *pat, const char *s) {
    for (; *pat; pat++, s++) { if (*pat == '*') return 1; if (!*s || (*pat != '?' && *pat != *s)) return 0; }
    return !*s;
}
/* find the file "name.s" or "name.p"; type 0 = either */
static int cmpname(const void *a, const void *b) { return strcmp(*(char **)a, *(char **)b); }
static int list(Drive *d, char *out[], int max) {
    DIR *h = opendir(d->dir); struct dirent *e; int n = 0;
    while (h && (e = readdir(h))) { int l = strlen(e->d_name); if (l > 2 && e->d_name[l - 2] == '.' && n < max) out[n++] = strdup(e->d_name); }
    if (h) closedir(h);
    qsort(out, n, sizeof *out, cmpname); return n;
}
static int find(Drive *d, const char *pat, char *file) {
    char *f[200], s[300]; int n = list(d, f, 200), r = 0;
    for (int i = 0; i < n; i++) { strcpy(s, f[i]); s[strlen(s) - 2] = 0; if (!r && match(pat, s)) { r = 1; snprintf(file, 64, "%s", f[i]); } free(f[i]); }
    return r;
}
static long fsize_(Drive *d, const char *f) { char p[1200]; snprintf(p, sizeof p, "%s/%s", d->dir, f); FILE *h = fopen(p, "rb"); if (!h) return 0; fseek(h, 0, SEEK_END); long n = ftell(h); fclose(h); return n; }
static void closech(Drive *d, int c) {
    Chan *k = &d->ch[c];
    if (k->mode == 2) { char p[1200]; snprintf(p, sizeof p, "%s/%s", d->dir, k->file); FILE *h = fopen(p, "wb"); if (h) { fwrite(k->b, 1, k->n, h); fclose(h); } }
    k->mode = k->n = k->pos = 0;
}
static void command(Drive *d, const u8 *s, int n) {
    while (n && s[n - 1] == 13) n--;
    if (!n) return;
    if (s[0] == 'I' || s[0] == 'U') { status(d, "00, OK,00,00"); return; }
    if (s[0] == 'S') {
        const u8 *q = memchr(s, ':', n); char pat[800], f[64], p[1200], m[40]; int k = 0;
        if (!q || q + 1 == s + n) { status(d, "34, SYNTAX ERROR,00,00"); return; }
        host(pat, q + 1, s + n - q - 1);
        while (find(d, pat, f)) { snprintf(p, sizeof p, "%s/%s", d->dir, f); if (unlink(p)) break; k++; }
        snprintf(m, sizeof m, "01, FILES SCRATCHED,%02d,00", k); status(d, m); return;
    }
    if (s[0] == 'R') {                                  /* r0:new=old */
        const u8 *q = memchr(s, ':', n), *w = q ? memchr(q, '=', s + n - q) : 0; char a[800], b[800], f[64], g[64], p[1200], r[1200];
        if (!w) { status(d, "30, SYNTAX ERROR,00,00"); return; }
        host(a, q + 1, w - q - 1); host(b, w + 1, s + n - w - 1);
        if (find(d, a, f)) { status(d, "63, FILE EXISTS,00,00"); return; }
        if (!find(d, b, g)) { status(d, "62, FILE NOT FOUND,00,00"); return; }
        snprintf(p, sizeof p, "%s/%s", d->dir, g); snprintf(r, sizeof r, "%s/%s%s", d->dir, a, g + strlen(g) - 2); rename(p, r);
        status(d, "00, OK,00,00"); return;
    }
    status(d, "31, SYNTAX ERROR,00,00");
}
static void text(Chan *c, const char *s) { while (*s) put(c, *s++); }
static void directory(Drive *d, Chan *c) {
    char *f[200], b[80]; int n = list(d, f, 200), used = 0;
    c->mode = 1; put(c, 1); put(c, 4);
    put(c, 1); put(c, 1); put(c, 0); put(c, 0); text(c, "\x12\"TEST            \" 01 2A"); put(c, 0);
    for (int i = 0; i < n; i++) {
        int bl = (fsize_(d, f[i]) + 253) / 254, l = strlen(f[i]) - 2, sp = bl < 10 ? 3 : bl < 100 ? 2 : 1; if (!bl) bl = 1; used += bl;
        put(c, 1); put(c, 1); put(c, bl & 255); put(c, bl >> 8); while (sp--) put(c, ' ');
        put(c, '"'); for (int j = 0; j < l; j++) { int q = f[i][j]; put(c, q >= 'a' && q <= 'z' ? q - 32 : q >= 'A' && q <= 'Z' ? q + 128 : q); }
        put(c, '"'); for (int j = l; j < 17; j++) put(c, ' ');
        snprintf(b, sizeof b, "%s", f[i][l + 1] == 's' ? "SEQ" : "PRG"); text(c, b); put(c, 0); free(f[i]);
    }
    put(c, 1); put(c, 1); put(c, (664 - used) & 255); put(c, (664 - used) >> 8); text(c, "BLOCKS FREE."); put(c, 0); put(c, 0); put(c, 0);
}
static void openfile(Drive *d) {
    int c = d->cur; Chan *k = &d->ch[c]; u8 *s = d->name; int n = d->nname, repl = 0, type = 0, wr = c == 1;
    if (c == 15) { command(d, s, n); return; }
    closech(d, c);
    if (!n) return;
    if (s[0] == '$') { directory(d, k); status(d, "00, OK,00,00"); return; }
    if (s[0] == '@') repl = 1;
    u8 *e = memchr(s, ',', n), *q = memchr(s, ':', e ? e - s : n); u8 *a = q ? q + 1 : s; int l = (e ? e : s + n) - a;
    for (u8 *p = e; p && p + 1 < s + n; p = memchr(p + 1, ',', s + n - p - 1)) { if (p[1] == 'S') type = 's'; if (p[1] == 'P') type = 'p'; if (p[1] == 'W') wr = 1; if (p[1] == 'R') wr = 0; }
    char pat[800], f[64]; host(pat, a, l);
    if (!l || l > 16) { status(d, "33, SYNTAX ERROR,00,00"); return; }
    int have = find(d, pat, f);
    if (wr) {
        if (have && !repl) { status(d, "63, FILE EXISTS,00,00"); return; }
        snprintf(k->file, sizeof k->file, "%.50s.%c", pat, type ? type : 'p'); k->mode = 2;
    } else {
        char p[1200]; snprintf(p, sizeof p, "%s/%s", d->dir, f);
        if (!have && sysdisk && d == &drv[0] && !type) { snprintf(p, sizeof p, "%s%s", sysdisk, pat); have = !access(p, R_OK); strcpy(f, ".p"); }
        if (!have) { status(d, "62, FILE NOT FOUND,00,00"); return; }
        if (type && f[strlen(f) - 1] != type) { status(d, "64, FILE TYPE MISMATCH,00,00"); return; }
        FILE *h = fopen(p, "rb"); int v; while ((v = fgetc(h)) != EOF) put(k, v); fclose(h); k->mode = 1;
    }
    status(d, "00, OK,00,00");
}
static Drive *dev(int a) { a &= 31; return (a == 8 || a == 9) && drv[a - 8].dir ? &drv[a - 8] : 0; }
static int iec(void) {                                /* 1 = PC was a serial bus routine */
    Drive *d;
    switch (PC) {
    case 0xed09: tlk = dev(A); if (!tlk) ram[0x90] |= 0x80; cyc += 1500; break;
    case 0xed0c: lis = dev(A); if (!lis) ram[0x90] |= 0x80; cyc += 1500; break;
    case 0xedb9:
        if (!(d = lis)) { ram[0x90] |= 0x80; break; }
        d->cur = A & 15; d->opening = 0;
        if ((A & 0xf0) == 0xf0) { d->opening = 1; d->nname = 0; }
        else if ((A & 0xf0) == 0xe0) { if (d->cur == 15) for (int i = 0; i < 15; i++) closech(d, i); else closech(d, d->cur); }
        break;
    case 0xedc7: if (tlk) tlk->cur = A & 15; break;
    case 0xedbe: case 0xedcc: break;
    case 0xeddd:
        cyc += 2400;
        if (!(d = lis)) { ram[0x90] |= 0x83; break; }
        if (d->opening) { if (d->nname < 255) d->name[d->nname++] = A; }
        else if (d->cur == 15) { if (d->ncmd < 255) d->cmd[d->ncmd++] = A; }
        else if (d->ch[d->cur].mode == 2) put(&d->ch[d->cur], A); else ram[0x90] |= 0x03;
        break;
    case 0xedef: tlk = 0; break;
    case 0xedfe:
        if ((d = lis)) { if (d->opening) { openfile(d); d->opening = 0; cyc += 200000; } else if (d->cur == 15 && d->ncmd) command(d, d->cmd, d->ncmd); d->ncmd = 0; }
        lis = 0; break;
    case 0xee13:
        cyc += 2400;
        if (!(d = tlk)) { ram[0x90] |= 0x82; A = 0; break; }
        if (d->cur == 15) { A = d->st[d->stp++]; if (!d->st[d->stp]) { ram[0x90] |= 0x40; status(d, "00, OK,00,00"); } }
        else { Chan *k = &d->ch[d->cur]; if (k->mode != 1 || k->pos >= k->n) { ram[0x90] |= 0x42; A = 13; } else { A = k->b[k->pos++]; if (k->pos == k->n) ram[0x90] |= 0x40; } }
        break;
    default: return 0;
    }
    P &= ~(C | I);
    PC = (ram[0x100 + (u8)(S + 1)] | ram[0x100 + (u8)(S + 2)] << 8) + 1; S += 2; cyc += 6;
    return 1;
}

/* ---- memory ---- */
static u8 ioread(u16 a) {
    if (a < 0xd400) {
        int r = a & 63;
        if (r == 0x11) return (vic[r] & 0x7f) | (line_ >> 8) << 7;
        if (r == 0x12) return line_;
        if (r == 0x16) return vic[r] | 0xc0; if (r == 0x18) return vic[r] | 1; if (r == 0x19) return vic[r] | 0x70;
        if (r >= 0x20) return r < 0x2f ? vic[r] | 0xf0 : 0xff; if (r == 0x1e || r == 0x1f) return 0;
        return vic[r];
    }
    if (a < 0xd800) return 0;
    if (a < 0xdc00) return color[a & 1023] | 0xf0;
    if (a < 0xdd00) switch (a & 15) {
        case 0: return cia1[0] | ~cia1[2]; case 1: return 0xff; case 4: return ta; case 5: return ta >> 8;
        case 13: { int v = icr | (icr & icrmask ? 0x80 : 0); icr = 0; return v; } default: return cia1[a & 15]; }
    if (a < 0xde00) { if ((a & 15) == 0) return cia2[0] | ~cia2[2]; if ((a & 15) == 13) return 0; return cia2[a & 15]; }
    return 0xff;
}
static void iowrite(u16 a, u8 v) {
    if (a == 0xd7ff) quit(v, 0);
    if (a < 0xd400) { if ((a & 63) == 0x19) vic[0x19] &= ~v; else vic[a & 63] = v; }
    else if (a < 0xd800) sid[a & 31] = v;
    else if (a < 0xdc00) color[a & 1023] = v & 15;
    else if (a < 0xdd00) { int r = a & 15;
        if (r == 4) talatch = (talatch & 0xff00) | v; else if (r == 5) { talatch = (talatch & 255) | v << 8; if (!(cia1[14] & 1)) ta = talatch; }
        else if (r == 13) { if (v & 0x80) icrmask |= v & 31; else icrmask &= ~v; }
        else { cia1[r] = v; if (r == 14 && v & 16) { ta = talatch; cia1[14] &= ~16; } } }
    else if (a < 0xde00) cia2[a & 15] = v;
}
static inline u8 rd(u16 a) {
    if (a < 0xa000) return a == 1 ? (ram[1] & ram[0]) | (0x17 & ~ram[0]) : ram[a];
    if (a < 0xc000) return (cfg & 3) == 3 ? basic[a - 0xa000] : ram[a];
    if (a < 0xd000) return ram[a];
    if (a < 0xe000) return !(cfg & 3) ? ram[a] : cfg & 4 ? ioread(a) : chargen[a - 0xd000];
    return cfg & 2 ? kernal[a - 0xe000] : ram[a];
}
static inline void wr(u16 a, u8 v) {
    if (a >= 0xd000 && a < 0xe000 && (cfg & 3) && (cfg & 4)) { iowrite(a, v); return; }
    ram[a] = v;
    if (a < 2) cfg = (ram[1] | ~ram[0]) & 7;
}

/* ---- 6510 ---- */
static const u8 CY[257] = /* 0 = undocumented */
    "\7\6\0\0\0\3\5\0\3\2\2\0\0\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0" "\6\6\0\0\3\3\5\0\4\2\2\0\4\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0"
    "\6\6\0\0\0\3\5\0\3\2\2\0\3\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0" "\6\6\0\0\0\3\5\0\4\2\2\0\5\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0"
    "\0\6\0\0\3\3\3\0\2\0\2\0\4\4\4\0" "\2\6\0\0\4\4\4\0\2\5\2\0\0\5\0\0" "\2\6\2\0\3\3\3\0\2\2\2\0\4\4\4\0" "\2\5\0\0\4\4\4\0\2\4\2\0\4\4\4\0"
    "\2\6\0\0\3\3\5\0\2\2\2\0\4\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0" "\2\6\0\0\3\3\5\0\2\2\2\0\4\4\6\0" "\2\5\0\0\0\4\6\0\2\4\0\0\0\4\7\0";
static void push(u8 v) { ram[0x100 + S--] = v; }
static u8 pull(void) { return ram[0x100 + ++S]; }
static u8 nz(u8 v) { P = (P & ~(N | Z)) | (v & N) | (v ? 0 : Z); return v; }
static void irq(int brk) { push(PC >> 8); push(PC); push((P & ~B) | 0x20 | (brk ? B : 0)); P |= I; PC = rd(0xfffe) | rd(0xffff) << 8; }
static void adc(u8 v) { if (P & D) quit(4, "decimal mode"); int r = A + v + (P & C); P = (P & ~(C | V)) | (r > 255) | (~(A ^ v) & (A ^ r) & 0x80 ? V : 0); A = nz(r); }
static void cmp(u8 r, u8 v) { P = (P & ~C) | (r >= v); nz(r - v); }
static u8 shift(int op, u8 v) {                       /* 0 asl 1 rol 2 lsr 3 ror */
    int c = P & C, o; if (op < 2) { o = v >> 7; v = v << 1 | (op == 1 ? c : 0); } else { o = v & 1; v = v >> 1 | (op == 3 ? c << 7 : 0); }
    P = (P & ~C) | o; return nz(v);
}
static void step(void) {
    u16 pc0 = PC; u8 op = rd(PC++), t; int n = CY[op]; u16 a = 0, b;
    if (!n) { char m[60]; snprintf(m, sizeof m, "undocumented opcode $%02x at $%04x", op, pc0); quit(3, m); }
#define F1 rd(PC++)
    int lowop = op & 31, wrt = (op & 0xe0) == 0x80 || (op & 3) == 2;
    switch (lowop) {                                  /* addressing modes */
    case 0x01: t = F1 + X; a = ram[t] | ram[(u8)(t + 1)] << 8; break;
    case 0x04: case 0x05: case 0x06: a = F1; break;
    case 0x09: a = PC++; break;
    case 0x0c: case 0x0d: case 0x0e: a = F1; a |= F1 << 8; break;
    case 0x11: t = F1; b = ram[t] | ram[(u8)(t + 1)] << 8; a = b + Y; if (!wrt && (a ^ b) >> 8) n++; break;
    case 0x14: case 0x15: case 0x16: t = F1; a = (u8)(t + ((op & 0xdf) == 0x96 ? Y : X)); break;
    case 0x19: b = F1; b |= F1 << 8; a = b + Y; if (!wrt && (a ^ b) >> 8) n++; break;
    case 0x1c: case 0x1d: case 0x1e: b = F1; b |= F1 << 8; a = b + (op == 0xbe ? Y : X); if ((!wrt || op == 0xbe) && (a ^ b) >> 8) n++; break;
    case 0x00: case 0x02: if (op >= 0xa0) a = PC++; break;
    case 0x10: { int8_t r = F1; static const u8 fl[4] = {N, V, C, Z}; if (!!(P & fl[op >> 6]) == (op >> 5 & 1)) { n++; if ((PC ^ (u16)(PC + r)) >> 8) n++; PC += r; } cyc += n; return; }
    }
    cyc += n;
    if ((op & 3) == 1) {
        switch (op >> 5) {
        case 0: nz(A |= rd(a)); break; case 1: nz(A &= rd(a)); break; case 2: nz(A ^= rd(a)); break; case 3: adc(rd(a)); break;
        case 4: wr(a, A); break; case 5: A = nz(rd(a)); break; case 6: cmp(A, rd(a)); break; case 7: adc(~rd(a)); break;
        } return;
    }
    switch (op) {
    case 0x00: PC++; irq(1); break;
    case 0x20: a = F1; push(PC >> 8); push(PC); a |= rd(PC) << 8; PC = a; break;
    case 0x40: P = pull() | 0x20; PC = pull(); PC |= pull() << 8; break;
    case 0x60: PC = pull(); PC |= pull() << 8; PC++; break;
    case 0x4c: PC = a; break;
    case 0x6c: PC = rd(a) | rd((a & 0xff00) | (u8)(a + 1)) << 8; break;
    case 0x08: push(P | 0x30); break; case 0x28: P = pull() | 0x20; break; case 0x48: push(A); break; case 0x68: A = nz(pull()); break;
    case 0x18: P &= ~C; break; case 0x38: P |= C; break; case 0x58: P &= ~I; break; case 0x78: P |= I; break;
    case 0xb8: P &= ~V; break; case 0xd8: P &= ~D; break; case 0xf8: P |= D; break;
    case 0x88: nz(--Y); break; case 0xc8: nz(++Y); break; case 0xca: nz(--X); break; case 0xe8: nz(++X); break;
    case 0x8a: A = nz(X); break; case 0x98: A = nz(Y); break; case 0xaa: X = nz(A); break; case 0xa8: Y = nz(A); break;
    case 0xba: X = nz(S); break; case 0x9a: S = X; break; case 0xea: break;
    case 0x24: case 0x2c: t = rd(a); P = (P & ~(N | V | Z)) | (t & 0xc0) | (t & A ? 0 : Z); break;
    case 0xa0: case 0xa4: case 0xac: case 0xb4: case 0xbc: Y = nz(rd(a)); break;
    case 0xa2: case 0xa6: case 0xae: case 0xb6: case 0xbe: X = nz(rd(a)); break;
    case 0x84: case 0x8c: case 0x94: wr(a, Y); break; case 0x86: case 0x8e: case 0x96: wr(a, X); break;
    case 0xc0: case 0xc4: case 0xcc: cmp(Y, rd(a)); break; case 0xe0: case 0xe4: case 0xec: cmp(X, rd(a)); break;
    case 0xc6: case 0xce: case 0xd6: case 0xde: wr(a, nz(rd(a) - 1)); break;
    case 0xe6: case 0xee: case 0xf6: case 0xfe: wr(a, nz(rd(a) + 1)); break;
    case 0x0a: case 0x2a: case 0x4a: case 0x6a: A = shift(op >> 5, A); break;
    default: wr(a, shift(op >> 5, rd(a)));            /* asl rol lsr ror to memory */
    }
}

/* ---- main program ---- */
static const char *dump, *prof; static u64 pcyc[2][65536];          /* cycles by address: RAM, ROM */ static u8 keys[8192]; static u64 stop; static int nkeys, kpos, sound;
static void quit(int code, const char *why) {
    if (dump) { FILE *f = fopen(dump, "wb"); fwrite(ram, 1, 65536, f); fwrite(color, 1, 1024, f); fwrite(vic, 1, 64, f); fwrite(sid, 1, 32, f); fclose(f); }
    if (prof) { FILE *f = fopen(prof, "wb"); fwrite(pcyc, 1, sizeof pcyc, f); fclose(f); }
    fprintf(stderr, "%s%spc $%04x, %llu cycles\n", why ? why : "", why ? ", " : "", PC, (unsigned long long)cyc); exit(code);
}
static int load(const char *f, u8 *to, int max) { FILE *h = fopen(f, "rb"); if (!h) { perror(f); exit(2); } int n = fread(to, 1, max, h); fclose(h); return n; }
int main(int c, char **v) {
    static u8 prg[65538]; int np = 0, booted = 0; u64 idle = 0, next = 0; char p[1200];
    for (int i = 1; i + 1 < c; i += 2) {
        char *a = v[i + 1];
        if (!strcmp(v[i], "-roms")) { snprintf(p, sizeof p, "%s/kernal-901227-03.bin", a); load(p, kernal, 8192); snprintf(p, sizeof p, "%s/basic-901226-01.bin", a); load(p, basic, 8192); snprintf(p, sizeof p, "%s/chargen-901225-01.bin", a); load(p, chargen, 4096); }
        else if (!strcmp(v[i], "-prg")) np = load(a, prg, sizeof prg); else if (!strcmp(v[i], "-8")) drv[0].dir = a; else if (!strcmp(v[i], "-9")) drv[1].dir = a; else if (!strcmp(v[i], "-sys")) sysdisk = a;
        else if (!strcmp(v[i], "-cycles")) limit = strtoull(a, 0, 10); else if (!strcmp(v[i], "-keys")) nkeys = load(a, keys, sizeof keys); else if (!strcmp(v[i], "-dump")) dump = a; else if (!strcmp(v[i], "-prof")) prof = a;
        else { fprintf(stderr, "unknown option %s\n", v[i]); return 2; }
    }
    (void)sound; status(&drv[0], "73, CBM DOS V2.6 1541,00,00"); status(&drv[1], "73, CBM DOS V2.6 1541,00,00");
    for (int i = 0; i < 65536; i++) ram[i] = i & 64 ? 0xff : 0;        /* power-up pattern of RAM */
    ram[0] = ram[1] = 0; PC = kernal[0x1ffc] | kernal[0x1ffd] << 8;
    for (;;) {
        u64 c0 = cyc; u16 p0 = PC; int rom = PC >= 0xe000 ? cfg >> 1 & 1 : PC >= 0xa000 && PC < 0xc000 && (cfg & 3) == 3;
        if (PC >= 0xed09 && PC <= 0xee13 && cfg & 2 && iec()) ; else step();
        int d = cyc - c0; pcyc[rom][p0] += d;
        for (linecyc += d; linecyc >= 63; linecyc -= 63) {
            line_ = (line_ + 1) % 312;
            if (line_ == (vic[0x12] | (vic[0x11] & 0x80) << 1)) vic[0x19] |= 1;
            if (line_ >= 0x30 && line_ <= 0xf7 && vic[0x11] & 16 && (line_ & 7) == (vic[0x11] & 7)) { cyc += 43; linecyc += 43; d += 43; }
        }
        if (cia1[14] & 1) { ta -= d; while (ta < 0) { icr |= 1; if (cia1[14] & 8) { cia1[14] &= ~1; ta = talatch; break; } ta += talatch + 1; } }
        if (icr & icrmask && !(P & I)) { irq(0); cyc += 7; }
        if (cyc > limit) quit(1, "cycle limit");
        /* waiting for a key: the Kernal loop, or the cursor is blinking (linein, src/gfx.asm) */
        if ((PC >= 0xe5ca && PC <= 0xe5d4 && cfg & 2 && !ram[0xc6]) || (booted && !ram[0xc6] && !ram[0xcc])) {
            if (!idle) idle = cyc;
            if (cyc - idle > 60000 && !booted) {
                booted = 1; idle = 0; int at = prg[0] | prg[1] << 8, e = at + np - 2; memcpy(ram + at, prg + 2, np - 2);
                for (int z = 0x2d; z < 0x33; z += 2) ram[z] = e, ram[z + 1] = e >> 8;
                ram[0xae] = e; ram[0xaf] = e >> 8; ram[0xba] = 8; memcpy(ram + 0x277, "RUN\r", 4); ram[0xc6] = 4; next = cyc + 500000;
            } else if (cyc - idle > 400000 && booted && kpos == nkeys && PC >= 0x400) quit(0, "done");    /* not in the middle of an interrupt routine */
        } else if (PC < 0xe000 && PC >= 0x400) idle = 0;     /* below $0400: a custom interrupt routine */
        if (booted && kpos < nkeys && !ram[0xc6] && cyc > next) {
            ram[0x277] = keys[kpos++]; ram[0xc6] = 1; next = cyc + 20000;
            if (ram[0x277] == 3) next = stop = cyc + 150000;                 /* RUN/STOP is held down for 0.15 s */
        }
        if (cyc < stop) ram[0x91] = 0x7f;
    }
}
