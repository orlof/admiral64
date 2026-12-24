# Paikkariippumattomat kirjastot (PIC-pluginit)

Tila 2026-11-01: **valmis**. Kernel-tuki, `pic.inc`, build-työkalun
todentaja, SORT ja EDIT ovat PIC-muodossa, `CODE()` käyttää samaa kehystä
ja v2-relokaatio (`SYS_RELOC`, fixup-taulut) on poistettu. Yksi ABI.
Riippuu `PLANS/multitasking.md` (luku 5, pluginien uudelleentulo).

## 1. Ongelma

v2-pluginit relokoitiin *kutsuhetkellä*: payloadissa oli `linked_base` ja
fixup-taulu, ja `SYS_RELOC` kirjoitti kaikki absoluuttiset sanat uusiksi
aina kun GC oli siirtänyt lohkoa. Multitasking teki tästä kolme ongelmaa:

- Payload oli kirjoitettava ja itseään muokkaava, joten kahden taskin oli
  pakko ladata omat kopionsa (`LOAD("EDIT")` per task).
- Pluginin tila asui koodin sisällä (EDITissä ~20 tavua muuttujia ja 80
  tavun leikepöytä), mikä esti jakamisen vaikka koodi olisi puhdasta.
- Jokainen siirto maksoi fixup-ajon ja koodi oli käyttökelvoton siirron ja
  seuraavan kutsun välissä.

Tavoite: payload on **vain luettava** ja ajettavissa mistä tahansa
osoitteesta ilman korjauksia. Yksi kopio palvelee kaikkia taskeja.

## 2. Periaate

6502:lla on yksi paikkariippumaton siirtymä: ehdolliset branchit. Kaikki
muu kirjaston omiin osoitteisiin viittaava reititetään ZP-rekisterien
kautta, ja **mitään ei pinnata**: payload saa liikkua GC-kompaktoinnissa
myös kesken ajon.

- **`LH` ($0C/$0D)** — library handle, pluginin TYPE_CODE-*handlen* osoite.
  Dispatcher asettaa sen ennen kutsua. Handle ei liiku koskaan, joten
  jokainen trampoliini laskee payloadin alun `(LH)->H_PTR + O_HEADER` joka
  kerta uudelleen (`H_PTR` luetaan suoraan). Kuuluu taskin ZP-tallennusalueeseen
  ($02-$1F), joten se on taskikohtainen ilman erillistä tukea. Kernel ei
  koske siihen; dispatcher tallentaa kutsujan `LH`:n FS:ään ja palauttaa
  sen, joten sisäkkäiset CODE-kutsut toimivat.
- **`SB` ($08/$09)** — state base, pluginin FS-locals-lohkon alku (luku 5).
  Sama elinkaari kuin `LH`:lla. (`task.asm`:n ZP-tallennus käytti $08/$09:ää
  omana osoittimenaan; se käyttää nyt $4C/$4D:tä kuten palautus.)
- **`PIC_TGT` ($51/$52), `PIC_A` / `PIC_X` / `PIC_Y` / `PIC_P` / `PIC_LO`
  ($57-$5B)** — trampoliinien väliaikaiset: osoitin inline-operandiin,
  kutsujan rekisterit sillä aikaa kun paluuosoite kirjoitetaan uusiksi
  paikallaan HW-pinossa, ja odottava alatavu (2026-12: pinossa ei enää
  siirretä tavuakaan, ulos mennään `rts`:llä; `PIC_BASE` poistui). Eivät
  taskikohtaisia: trampoliinit ovat suoraviivaista koodia eikä preemptio
  osu niiden sisään (vaihto tapahtuu vain `parser_stmt`-rajoilla ja
  `kbd_getchar`-odotuksessa).

### Miksi pinnausta ei tarvita

Kutsun aikana payloadiin osoittavia absoluuttisia osoitteita voisi olla
kolmessa paikassa. PC ei ole niistä yksi: GC ajetaan `alloc`in sisällä,
joten GC:n hetkellä PC on aina kernelissä.

1. *Base-rekisteri ja sen FS-kopiot.* Poistettu: `LH` on handle, base
   lasketaan käytettäessä.
2. *HW-pinon paluuosoitteet payloadiin.* Niitä ei synny:
   - `lcall` pushaa paluupisteen **offsetin** ja kernelin `sys_lret`-stubin
     osoitteen. Kutsutun rutiinin tavallinen `rts` palaa stubiin, joka
     derefaa handlen, lisää offsetin ja hyppää. A, X, Y ja P säilyvät
     molempiin suuntiin.
   - Allokoivat kernel-slotit on merkitty `sys.inc`:ssä `GATE`, ja niihin
     kutsutaan `scall(SYS_X)` = `jsr SYS_GATE` + `.word SYS_X`. Portti
     muuntaa pluginin paluuosoitteen offsetiksi ja pushaa saman
     `sys_lret`-palautuksen. Paljas `jsr SYS_STR_ALLOC` on build-virhe
     (`check_gates`). Ei-allokoivat slotit, kuten `SYS_VAL_CMP` ja
     `SYS_RS_PUSH_*`, pysyvät paljaina `jsr`:inä: ilman allokaatiota ei ole
     GC:tä eikä siirtoa, ja SORTin sisäsilmukka ei hidastu.
   - `jmp SYS_X`-tail-kutsu on sallittu myös allokoivaan slottiin: pinossa
     oleva paluuosoite on kutsujan, siis offset/`sys_lret`-kehys.
3. *Pluginin itse laskemat osoitteet* (`lptr`-tulos, `W0` = entry). Sääntö
   on sama kuin heap-osoittimilla: voimassa seuraavaan allokoivaan kutsuun
   asti. Tekijän vastuulla; todentaja ei voi tarkistaa.

Multitasking saa saman kaupan päälle: suspendoidun taskin pinokuvassa on
vain offsetteja ja kernel-osoitteita, joten toisen taskin kompaktointi ei
riko sitä. Taskin FS-locals-lohkon heap-osoittimet (EDITin puskuri) ovat
kohdan 3 sääntöä: yieldaava kutsu on allokoiva kutsu.

Hylätty vaihtoehto: GC korjaa HW-pinon paluuosoitteet itse. Pinossa on
sekaisin paluuosoitteita ja pushattuja datatavuja, eikä niitä voi erottaa;
payloadin alueelle osuva datasana korjattaisiin väärin.

`FLAG_PINNED` ja `gc_compact`in ohituskoodi poistettiin. Bitti $20 on vapaa.
`tests/test_plugin_pic.py` siirtää blobin kesken portitetun kutsun ja
nollaa vanhan kopion; ajo jatkuu uudessa.

## 3. Osoiteluokat ja korvaajat

| Luokka | Esimerkki | Korvaaja (`src/pic.inc`) | Hinta |
|---|---|---|---|
| Kutsu omaan rutiiniin | `jsr _redraw` | `lcall(_redraw)` = `jsr SYS_LCALL` + `.word off` | 5 t, ~250 syk meno-paluu (mitattu 252) |
| Hyppy omaan labeliin | `jmp _loop` | `ljmp(_loop)` (~130 syk) tai `bra(_loop)` (±127 t) | 5 t / 3 t |
| Laskettu hyppy, hyppytaulu | `jmp (tbl,x)` | taulu `.word loff(label)`, A/X ← taulu, `jmp SYS_LJMP_AX` | 13 t kernelissä |
| Osoitin omaan tauluun | `lda tbl,x` | `lptr(tbl, zp)` kerran, sitten `lda (zp),y` | 14 t |
| Allokoiva kernel-kutsu | `jsr SYS_STR_ALLOC` | `scall(SYS_STR_ALLOC)` | 5 t, ~240 syk |
| Osoitteen rakentaminen | `lda #<label` | `lptr` tai `loff()` | — |
| Oma muuttuja | `sta edit_pos` | FS-locals `(SB),y`: `sts(edit_pos)` | 4 t (vs 3) |
| Itseään muokkaava koodi | SORTin `stx _bsb_branch` | kielletty; tilalippu rekisteriin | — |
| Kernel-kutsut, statics | `jsr SYS_VAL_CMP`, `SYSD_NONE` | ennallaan, kiinteät osoitteet | — |
| Laitteisto, ZP | `$D020`, `W0` | ennallaan | — |

`lcall` ja `ljmp` säilyttävät A, X, Y ja P (myös C) kutsuttavalle, jotta
rekisteriargumentit ja lippukonventiot kulkevat läpi. Operandi on inline
kutsun perässä; trampoliini lukee sen `jsr`:n pinoon jättämästä
paluuosoitteesta, joten kutsupaikka maksaa 5 tavua eikä 7.

Sääntö kuumille silmukoille: silmukan runko branch-etäisyydellä, `lcall`
vain kylmälle polulle. SORTin sisäsilmukat eivät käytä yhtään `lcall`ia.

## 4. ABI

Payload: `+0 jsr SYS_LENTER` (signatuuri), `+3 entry`. `SYS_LENTER`
asettaa `W0` = entry (käsin kirjoitettujen `CODE()`-blobien "W0 = oma
ensimmäinen tavu"-konventio säilyy). Dispatcher (`parser.asm
_llp_code_call`) hyväksyy vain tämän signatuurin, tallentaa `LH`:n ja
`SB`:n FS:ään, asettaa `LH` = handle ja palauttaa rekisterit kutsun
jälkeen. Pinnausta ei ole.

Slotit (`sys.inc`, append-only): 0 poistettu käytöstä (oli `SYS_RELOC`,
osoittaa `sys_unimpl`iin), 34 `SYS_LENTER`, 35 `SYS_LCALL`, 36 `SYS_LJMP`,
37 `SYS_LJMP_AX`, 38 `SYS_GATE`, 39 `SYS_HEAP_REALLOC`. `sys_lret` on
kernelin sisäinen osoite, jonka `lcall` ja portti pushaavat. GATE-merkityt
slotit: `SYS_STR_ALLOC`, `SYS_ARRAY_REPEAT`, `SYS_HEAP_REALLOC`,
`SYS_SCREEN_LOCK`, `SYS_SCREEN_UNLOCK`. Merkintä on osa ABI-sopimusta:
slotti, joka alkaa allokoida, on merkittävä.
Toteutus `plugin_rt.asm`.

`CODE(s)` kehystää blobin kolmella tavulla (`jsr SYS_LENTER`); vanha
7-tavuinen header ja tyhjä fixup-taulu poistuivat.

Build-työkalu `tools/build_plugin.py`: kolmen basen diffin on oltava tyhjä;
jokainen vuotanut tavu raportoidaan offsettina ja lähimpänä edeltävänä
labelina (`entry+1`). Sama tarkistus nappaa `#<label`-vuodot ja
SMC-kirjoitukset ilman erillistä lintteriä. Lisäksi lähdetason lint hylkää
paljaan `jsr`:n GATE-slottiin. Grafiikkaprimitiivit (`plugins/gfx/*.asm`, yksi
rutiini per tiedosto) kulkevat 2026-11-01 alkaen saman `build_plugin.py`:n
läpi; erillinen `tools/gfx_pack.py` poistui (sen kolmen basen tarkistus löysi
aikanaan `HIRES_TEXT`/`MC_TEXT`in absoluuttisen `jmp`:n). `pack_object.py`
syöttää primitiivit pakkausajan mock-levylle, josta `examples/hires.admiral`
`LOAD`aa ne dictiinsä.

## 5. Tila payloadin ulkopuolella: FS-locals

Meillä on vain heap ja pinot, joten:

- **Kutsun ajan elävä tila menee FS-pinoon.** Plugin varaa alussa
  `locals_alloc(N)`: `FSP -= N`, `SB := FSP`. Tila on `(SB),y`
  vakio-offsetilla (`.label edit_pos = 11`). Koko on mielivaltainen,
  taskikohtaisuus tulee ilmaiseksi (FS on per task), GC ei näe tavuja
  (handlet juurrutetaan RS:ään kuten ennenkin), ja paniikki vapauttaa
  lohkon pinojen mukana. `locals_free(N)` ennen `rts`:ää; dispatcher
  palauttaa kutsujan `SB`:n. EDIT: 23 tavua skalaareja + 80 tavun
  leikepöytä = 103 tavua.
- **Kutsujen yli elävä tila menee heappiin kutsujan omistukseen.**
  EDITin leikepöytä eli ennen payloadissa sessioiden yli; nyt se on
  sessiokohtainen. Jos pysyvyys halutaan, se on `EDIT(s, clip)`-tyyppinen
  valinnainen argumentti tai käärijän dictissä pidettävä olio — ominaisuus-
  päätös, ei mekanismipäätös.

Hylätty: kiinteän kokoinen taskikohtainen työalue (heapista pinnattuna) —
arvaus tuntemattomalle tarpeelle, ja fragmentoi heapin.

Makrojen Y-säännöt: kaikki `(SB),y`-makrot kuluttavat Y:n. Rutiinit, joiden
kutsujat pitävät Y:tä elossa (`_edit_advance_w0` piirron sarakkeen kanssa),
suojaavat sen `tya/pha … pla/tay`.

## 6. Hylätyt vaihtoehdot

- Sivurajalle tasattu payload: lo-tavut vakioiksi, mutta vaatisi
  allokaattoriin ja kompaktoriin tasauksen eikä poista `jsr`-ongelmaa.
- Inline `jmp (zp)`-sekvenssi per kutsupaikka (15 t): trampoliini on kolme
  kertaa tiiviimpi.
- Relokaatio latauksessa + pysyvä pinnaus: fragmentoi heapin ja estää
  jakamisen yhä.
- Pinnaus kutsun ajaksi (`FLAG_PINNED`, ensimmäinen PIC-versio): toimi,
  mutta jätti kompaktoriin reiän ja erikoistapauksen; korvattiin
  handle-pohjaisella `LH`:lla ja offset-paluukehyksillä.
- Kahden ABI:n rinnakkaistuki: hylätty selkeyden vuoksi; EDIT portattiin
  ennen v2:n poistoa.

## 7. Mittaukset

| | v2 | PIC |
|---|---|---|
| SORT payload | 339 t koodia + fixupit | 353 t |
| EDIT payload | 2739 t koodia + 842 t fixupit = 3581 t | 3045 t |
| kernel top | $8AE8 | $8B79 (trampoliinit + portti + lret + dispatcherin LH/SB-tallennus − SYS_RELOC − pin-koodi) |
| testit | — | +9 (`tests/test_plugin_pic.py`, ml. payloadin siirto kesken portitetun kutsun), EDIT/SORT-testit ennallaan |
