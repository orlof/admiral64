# Optimoinnin TODO: jäljelle jääneet kohteet ja escape-merkkien isot kirjaimet

Tila: **toteutettu 2026-12-23** lukuun ottamatta kohtia A5a–c, S1 ja B2 (ks. "Toteutus" alla); E1 on ratkaistu toisin (merkintä osoittimien käännöllä). Loppuosa tiedostosta on alkuperäinen arvio, säilytetty vertailua varten.
Lähtötila: commit `3007feb` + nimihaun optimointi (ydin 26 586 tavua, `kernel_end` = `$6FD9`, 2 144 testiä).

**Nykytila 2026-12-25** (pienten lukujen ja `int_parse`-kierroksen jälkeen): ydin 20 907 tavua (commit `7e5c04c` + `int_parse`-kierros). Avoimet kohteet ovat osioissa H (toistuvat käskyjonot), I (moduulien katselmointitilanne ja järjestysehdotus), J (J2, J3 sekä G1 ja G2), K ("Jätetty"), L (pienten lukujen jälkeen mitatut ja analysoidut vaihtoehdot) ja M (kahvan lyhennys 6 tavuun ja avainmerkkijonojen jakaminen: analysoitu, ei tehty).

## Toteutus (2026-12-23)

Lopputila: ydin **26 228 tavua (−358)**, `kernel_end` = `$6E73`, keko alkaa `$6F00` (ennen `$7000`: **+256 tavua kekoa**), 2 182 testiä. Mittaus: `make profile` (`tools/profile.py`).

| Ohjelma | Syklit ennen | Syklit nyt | Muutos | Kehyksiä ennen → nyt |
|---|---|---|---|---|
| loop | 9 588 928 | 4 805 816 | −49,9 % | 6 106 → 782 |
| vars | 15 859 542 | 7 904 399 | −50,2 % | 9 065 → 156 |
| func | 9 768 215 | 5 433 214 | −44,4 % | 4 774 → 754 |
| attr | 9 032 720 | 3 580 226 | −60,4 % | 5 895 → 421 |
| sub | 9 586 362 | 3 760 594 | −60,8 % | 6 461 → 357 |
| call0 | 7 497 127 | 3 001 317 | −60,0 % | 4 652 → 414 |
| call2 | 10 188 629 | 4 628 910 | −54,6 % | 6 052 → 616 |

Vaiheittain (kumulatiivinen muutos lähtötilaan, pienin…suurin ohjelma; ytimen koko):

| Vaihe | Kohdat | Syklit | Ydin |
|---|---|---|---|
| 1 | A1: kehyksetön allokaattori (`alloc`, `alloc_str`, INT) | −11…−13 % | −191 |
| 2 | A2, A4, A6: lausekekonteksti — `expr_a` ja NUD/LED-käsittelijät ilman kehystä, INT-vertailu `val_cmp`:n etuosassa, `int_cmp` pois | −24…−40 % | −589 |
| 3 | A3: binääriset kokonaislukuoperaatiot ilman kehystä (ei yhtä vaan nolla kehystä per operaatio) | −27…−43 % | −564 |
| 4 | C1, C2: `O.A` ja `L[I]` luetaan suoraan; builtin-kutsu ilman kehystä | attr −50 %, sub −51 % | −551 |
| 5 | D1: `NAME = expr` / `NAME op= expr` ilman nimioliota; HW-pinon vahti ja siirto FS:lle | −27…−57 % | −326 |
| 6 | B1: dictin alkukapasiteetti (4, scope 8); yleisimmät lauseet ilman kehystä | −41…−60 % | −348 |
| 7 | literaalin `×10` yhdellä tavulla, `dict_set` lisää parin omassa kehyksessään, `FOR` hakee alkion ilman kehystä | −44…−61 % | −347 |
| 8 | F1, F2, F3, T0; käyttämätön `dict_get_proto` pois | sama | −358 |

Kohdittain:

| # | Tila | Huomio |
|---|---|---|
| T0 | tehty | `tools/profile.py`, `make profile` (`--frames`, `--routines`, `--save`, `--compare`) |
| F1 | tehty (b) | kirjaintaitto, +6 tavua; `\N \T \R \X4A` toimivat, `\Q` on virhe |
| F2 | tehty, laajempana | myös numerot `A`–`F` isoina: `HEX(255)` = `0XFF`, ja lekseri lukee sen takaisin |
| F3 | tehty | `pack_str_record.py` ja `pack_object.py` muuntavat lähteen isoiksi kirjaimiksi |
| A1 | tehty | arvio 3,5–8,7 %, toteutui 11–13 % (myös `alloc`/`alloc_str` kehyksettömiksi) |
| A2 | tehty | lisäksi `×10` yhdellä tavulla kun arvo < 26 |
| A3 | tehty, pidemmälle | operaatiot kokonaan kehyksettömiä; kehykselliset kaksoset `int_*_f` niille kolmelle kutsujalle, jotka pitävät rekistereitä |
| A4 | tehty | `int_cmp.asm` poistui |
| A6 | tehty | `expression` on enää kääre `led_comma`lle |
| B1 | tehty | arvio 7,5–11 %, toteutui noin 15 % kutsuohjelmissa |
| C1, C2 | tehty | `dict_attr`, `sub_read`, `_want_lazy` |
| D1 | tehty | myös lisätty sijoitus (`+=` …) |
| A5a | ei tehty | kehyksiä on jäljellä 1,5–12 % sykleistä: hyöty olisi alle 0,5 % (arvio oli 2–3 % kun kehyksiä oli 37–49 %), eikä tavuja säästy |
| A5b | ei tehty | sama syy: +12…+36 tavua, hyöty nyt noin 0,5–1 % |
| A5c | ei tehty | suuri riski (jokainen V4'-rutiini pitäisi käydä läpi), hyöty kutistui samassa suhteessa |
| S1 | ei tehty | +21 tavua noin 1 %:n hyödystä; sivurajaan on 141 tavua ja ne kannattaa säästää |
| E1 | tehty toisin (2026-12-23) | merkintä on nyt syvyyssuuntainen kulku osoittimien käännöllä (Deutsch–Schorr–Waite, `gc_mark_w3`): ei pinoa, ei lisämuistia, hinta O(elävät paikat). `gc_mark` 78 000 → 18 000 sykliä per ajo, ohjelmat −2,8…−5,3 %; 150 sisäkkäistä listaa 4,27 M → 0,13 M sykliä per ajo. Hinta: +125 tavua, eli sivu kekoa (keko alkaa `$6E00`; sivussa 164 tavua vapaana). Heikko kohta: noin 600 sykliä per säiliö, joten leveä, pienistä säiliöistä koostuva rakenne ei nopeutunut (120 dictiä listassa: +3 %). Jatkokeino, ei tehty: säiliö, jonka lapset ovat kaikki lehtiä, ilman laskeutumista (arvio +45 tavua). Alkuperäinen huomio: vaatii suunnittelun. Mitattu: GC on 6–9 % sykleistä; `gc_mark` 71–77 000 sykliä per ajo (noin 5 kokonaista kierrosta varattujen listan yli). Jakson pidentäminen maksaisi kekoa (kuolleita kahvoja 8 tavua/kpl), joten oikea korjaus on merkintävaiheen kierrosmäärä, ei jaksotus |
| B2 | ei tehty | B1 poisti tarpeen kutsuissa (`heap_realloc` 101–127 → 6 kutsua); jäljelle jää listan kasvu, joka kaksinkertaistuu ja on siksi harvinainen |

Sivuvaikutukset, jotka eivät olleet listalla:

- **HW-pino.** Lausekkeiden sisäkkäisyys on nyt 6510:n pinossa eikä FS-kehyksissä. `expr_a` antaa `ERR_STACK`in kun S < `$40`, ja funktiokutsu siirtää pinon FS:lle kun S < `$C0` (`_llp_str_call`). Rekursio toimii syvemmälle kuin ennen (kolme testiohjelmaa: ennen 12 / 8 / 5 tasoa, nyt vähintään 12 kaikissa), ja ylivuoto päättyy aina `ERR_STACK`iin. Testit: `tests/test_names.py`.
- **`SYS_VAL_CMP`** ei säilytä `RV`:tä kahden INTin vertailussa (SORT ei sitä tarvinnut).
- `tests/test_exec_shell.py::test_shell_history_survives_a_panic_restart` lopettaa nyt kun tulos näkyy: kiinteällä 60 M askeleella nopeampi tulkki ehti kasvattaa historian yli tuhanteen riviin ja keko täyttyi.

---

Jokainen kohta on itsenäinen muutos, jonka voi toteuttaa, mitata ja hyväksyä tai hylätä erikseen. Riippuvuudet on merkitty.

## Miten lukuja luetaan

**Nopeus** = mitattu kutsumäärä × poistuvat syklit, osuutena ohjelman koko ajoajasta. Kutsumäärät ja nykyhinnat on mitattu py65:llä; säästö per kutsu on laskettu koodista (kehys = `preamble` + `postamble` = 760 sykliä). Toteutunut hyöty pitää mitata kohta kerrallaan.

**Koko** on arvio koodin lukemisen perusteella, ei käännetty tulos.

**Sivuraja ratkaisee, maksaako tavu mitään.** Keko alkaa seuraavalta sivulta ytimen jälkeen (`$7000`). Vapaata on 39 tavua.

- Kasvu ≤ 39 tavua: ei vie kekoa lainkaan.
- Kasvu 40–295 tavua: vie 256 tavua kekoa (0,8 %).
- Pienennys ≥ 217 tavua: antaa 256 tavua kekoa takaisin.

**Mittausohjelmat** (sykliä nyt):

| Ohjelma | Sisältö | Syklit | Kehyksiä |
|---|---|---|---|
| loop | `FOR` 150 kierrosta, `IF` ja aritmetiikkaa | 9,59 M | 6 106 |
| vars | `WHILE` 120 kierrosta, 13 muuttujaa, pitkät lausekkeet | 15,86 M | 9 065 |
| func | sisäkkäiset funktiot, 120 kutsua | 9,77 M | 4 774 |
| attr | `O.V + O.W`, `O.N = I`, 100 kierrosta | 9,03 M | 5 895 |
| sub | `L[1] + D["A"]`, `L[2] = I`, 100 kierrosta | 9,59 M | 6 461 |
| call0 | `F()` 100 kertaa, runko `RETURN 1` | 7,50 M | 4 652 |
| call2 | `F(X=I,Y=1)` 100 kertaa | 10,19 M | 6 052 |

## Yhteenveto

| # | Kohde | Nopeus | Koko | Riski |
|---|---|---|---|---|
| T0 | Mittari repoon | – | 0 | – |
| F1 | Escape-kirjaimet isoina (`\N \T \R \X`) | – | +2…+6 | pieni |
| F2 | `HEX()` tulostaa `0X` | – | 0 | pieni (näkyvä muutos) |
| F3 | Pakkaus muuntaa lähteet isoiksi kirjaimiksi | – | 0 (työkalu) | pieni |
| B1 | Scope-dictille alkukapasiteetti | 7,5–11,4 % kutsuissa | +4…+10 | pieni |
| A1 | Kehyksetön `alloc_inline_int` | 3,5–8,7 % | −15…−35 | pieni |
| A2 | Kehyksetön kokonaislukuliteraali | 0,7–7,2 % | −6…−12 | pieni |
| A3 | Yksi kehys binäärioperaatiota kohti | 3,0–6,9 % | 0…+25 | keski |
| A4 | Kokonaislukuvertailun pikapolku | 0–2,4 % | +10…+15 | pieni |
| A5a | `preamble`/`postamble` ilman pinokierrätystä | 2,2–3,0 % | −6…0 | keski |
| A5b | Kopiosilmukan aukikirjoitus ×2 / ×4 | 2,3–3,2 % / 3,5–4,9 % | +12 / +36 | pieni |
| C1 | `O.A`:n luku ilman laiskaa oliota | 13–15 % olio-ohjelmassa | +40…+70 | keski |
| C2 | `L[I]`:n luku ilman laiskaa oliota | 9–10 % indeksointiohjelmassa | +30…+50 | keski |
| D1 | Sijoitus ilman nimioliota | 1,8–3,8 % | +50…+90 | keski |
| S1 | ~~`_df_w3_ind` auki `dict_find`iin~~ — **tehty 2026-12-24**: 0,8–2,5 %, +3 tavua | 1–1,5 % | +21 | pieni |
| E1 | GC:n jaksotus | ≤ 3–5 %, isoissa ohjelmissa enemmän | +15…+25 | keski, vaatii suunnittelun |
| B2 | `_relink_to_tail` ilman listan läpikäyntiä | vain isoissa keoissa | ? | vaatii suunnittelun |
| A5c | Pienempi tallennettava rekisterijoukko | jopa 12–15 % | +30…+60 | suuri, vaatii kokeilun |
| A6 | `expression` ilman täyttä kehystä | 6,6–11,1 % | −10…+40 | suuri |

Nopeus ohjelmittain (% ajoajasta):

| # | loop | vars | func | attr | sub | call0 | call2 |
|---|---|---|---|---|---|---|---|
| A1 | 8,7 | 7,5 | 3,5 | 4,3 | 5,6 | 5,1 | 4,5 |
| A2 | 7,2 | 2,4 | 0,7 | 3,5 | 6,5 | 6,1 | 4,5 |
| A3 | 6,3 | 6,9 | 3,4 | 3,4 | 3,2 | 3,1 | 3,0 |
| A4 | 2,4 | 0,6 | 0 | 0,9 | 0,8 | 1,0 | 0,8 |
| A5a | 2,9 | 2,6 | 2,2 | 2,9 | 3,0 | 2,8 | 2,7 |
| A5b ×2 | 3,1 | 2,7 | 2,3 | 3,1 | 3,2 | 3,0 | 2,9 |
| A5b ×4 | 4,6 | 4,1 | 3,5 | 4,7 | 4,9 | 4,5 | 4,3 |
| A6 | 7,6 | 11,1 | 6,6 | 8,5 | 10,5 | 8,2 | 8,3 |
| B1 | 0 | 0 | 11,4 | 0 | 0 | 9,8 | 7,5 |
| C1 | 0 | 0 | 0 | 13–15 | 0 | 0 | 0 |
| C2 | 0 | 0 | 0 | 0 | 9–10 | 0 | 0 |
| D1 | 2,2 | 3,3 | 1,8 | 3,1 | 3,0 | 3,8 | 2,8 |

A1–A3 poistavat eri kehyksiä, joten niiden säästöt summautuvat (loop 22 %, vars 17 %, sub 15 %). A5a ja A5b nopeuttavat jäljelle jääviä kehyksiä: niiden hyöty pienenee samassa suhteessa kuin A1–A3 vähentävät kehyksiä.

## Suositeltu järjestys

1. **T0, F1, F2** — virheenkorjaus ja mittari, käytännössä ilmaisia.
2. **B1, A1, A2** — paras hyöty per tavu; A1 ja A2 pienentävät ydintä.
3. **A3, A5a, A5b ×2** — kohdat 1–3 yhteensä −35…+28 tavua, eli mahtuvat arvion mukaan nykyiseen sivuun.
4. **C1, C2, D1** — yhdessä +120…+210 tavua, eli sivu kekoa. Hyöty riippuu siitä, kuinka oliopainotteisia oikeat ohjelmat ovat.
5. **E1, B2, A5c, A6** — vaativat suunnittelun tai kokeilun ennen kuin niitä voi arvioida.

---

## T0 — Mittari repoon

Profilointiskriptit (ohjelmat, syklit per rutiini, kehysten rakentajat) ovat istunnon väliaikaishakemistossa, eivät repossa. Ilman niitä tämän listan lukuja ei voi toistaa.

- **Muutos:** skriptit `tools/`-hakemistoon ja `make profile`.
- **Koko:** 0 ydintavua.

## F — Escape-merkkien isot kirjaimet

**Päätös 2026-12-25 (käyttäjä): kielessä on yksi kirjainkoko.** Kaikki kielen tunnistamat kirjaimet ovat `$41–$5A`: avainsanat, nimet, `0X` / `0B`, heksanumerot `A–F`, eksponentin `E` ja escape-kirjaimet `\N \T \R \X`. Lekseri ei taita kokoa missään (F1:n taitto poistettu, samoin `0x` / `0b` / `e`), ja `lex_class` loppuu merkkiin `_`: `$60–$7F` merkkijonon ja kommentin ulkopuolella on virhe 04. Ydin −10 tavua (lekseri) eksponentin −4:n lisäksi. Sivuvaikutus poistui: `"\|"` ei enää kelpaa kenoviivan aliakseksi. Testien Admiral-lähteet ja esimerkkien escapet on muunnettu isoiksi; pakatut tiedostot ovat tavulleen samat. Alla oleva F1–F3 on historiaa.

**Nyt (mitattu):** lekseri tunnistaa escape-kirjaimet vain pieninä (`_lex_esc_chr`: `$78 $6E $74 $72`). C64:n näppäimistö tuottaa kirjaimet koodeina `$41–$5A`, shiftillä `$C1–$DA`, joten koneella ei voi kirjoittaa yhtään kirjain-escapea: `"A\NB"`, `"\X41"`, `"A\TB"` ja `"\R"` antavat virheen 04. Luvuissa `0X1F`, `0B101` ja `1E2` toimivat jo (lekseri taittaa koon). Esimerkeissä on 186 pientä escapea (`\n` 184, `\r` 1, `\x` 1); ne tulevat levylle isäntäkoneen ASCII-tiedostoista.

### F1 — Lekseri hyväksyy isot escape-kirjaimet

- **a)** `ora #$20` rutiiniin `_lex_esc_find` ja taulun `\`-alkio arvoksi `$7C`: **+2 tavua**, +2 sykliä per escape. Sivuvaikutus: neljä ylimääräistä tavua kelpaa aliakseksi (`$7C` = `\`, ohjausmerkit `$02`, `$07`, `$10` = `"`, `'`, `0`).
- **b)** Taitto vain kirjaimille (`cmp #$40 / bcc / ora #$20`): **+6 tavua**, ainoa alias `$7C`.
- **c)** Vain isot kirjaimet: 0 tavua, mutta rikkoo esimerkkien ja testien 186+ escapea, ellei F3 muunna niitä. En suosittele.
- **Hyväksyminen:** `\N \T \R \X4A \x4a` toimivat, `\Q` on yhä virhe; testit `tests/test_lexer.py`; README ja `ARCHITECTURE.md`:n rajoituslista (rivi "String escapes").

### F2 — `HEX()` tulostaa `0X`

**Nyt (mitattu):** `HEX(255)` tulostaa `x`:n koodina `$78`, joka näkyy C64:n ruudulla grafiikkamerkkinä (ruutukoodi `$58`), ei kirjaimena.

- **Muutos:** `lda #$78` → `lda #$58` (`builtins.asm`). **0 tavua.**
- **Huomio:** näkyvä muutos (`0xFF` → `0XFF`): testit ja README.

### F3 — Pakkaustyökalu muuntaa lähteet isoiksi kirjaimiksi

**Nyt:** `tools/pack_str_record.py` päästää pienet kirjaimet läpi sellaisinaan. Levyllä olevien esimerkkien `\n` ja kuuden tiedoston muut pienet kirjaimet (kommentteja ja `320x200`-tyyppisiä tekstejä) näkyvät EDITissä grafiikkamerkkeinä.

- **Muutos:** pienet kirjaimet isoiksi pakattaessa (myös `tools/pack_object.py`). **0 ydintavua.** Vaatii F1:n.
- **Tarkistettava:** onko jossain merkkijonossa pieni kirjain tarkoituksella dataa.

### Ei kuulu tähän, havaittu samalla

`REPR("A\nB")` tulostaa rivinvaihdon sellaisenaan eikä escapena, joten tulos ei ole takaisin luettavaa lähdettä.

## A — Kehykset lausekkeissa

**Nyt (mitattu):** kehykset vievät 37–51 % ajasta. Yksi `A+B` kokonaisluvuilla rakentaa neljä kehystä: oikean puolen `expression`, `led_plus`, `int_enter2` ja `alloc_inline_int`. Kokonaislukuliteraali rakentaa kolme (`nud_int`, `int_parse_dec`, `alloc_inline_int`) ja maksaa 3 500–4 100 sykliä, josta kehyksiä 2 280.

Kehysten rakentajat (% ajoajasta): `expression` 6,6–11,1, `alloc_inline_int` 3,5–8,7, `int_enter2` 3,0–6,9, `nud_int` + `int_parse_dec` 0,7–7,2, `alloc` 1,3–6,9, `led_plus` 0,4–3,5, `dict_set` 1,8–3,8.

### A1 — Kehyksetön `alloc_inline_int`

- **Nyt:** 1 260–1 910 sykliä per kokonaisluku, 444–1 575 kutsua per ohjelma.
- **Muutos:** kahva suoraan `RV`:hen (ei `W0`-apumuuttujaa), arvo pysyy `W2:W3`:ssa. Rekisterit talteen vain harvinaisella GC-polulla (joka 256. varaus).
- **Nopeus:** ≥ 760 sykliä per kutsu → 3,5–8,7 %.
- **Koko:** −15…−35 tavua (kehyksen kutsut ja neljä `fs_push`/`fs_pop`-makroa pois, GC-polun talletus tilalle).
- **Riski:** pieni. Tarkistettava, mitä rekistereitä `gc_mark`/`gc_sweep`/`gc_collect` sotkevat.

### A2 — Kehyksetön kokonaislukuliteraali

- **Nyt:** `nud_int` 3 500–4 100 sykliä, 44–452 kutsua.
- **Muutos:** `nud_int` kehyksettömäksi kuten `nud_name` (`expression`issa elää vain `B7`); `int_parse_dec` kutsujan kehyksessä ajettavaksi apurutiiniksi.
- **Nopeus:** 1 520 sykliä per literaali → 0,7–7,2 %. A1:n kanssa literaali putoaa noin 1 400 sykliin.
- **Koko:** −6…−12 tavua.
- **Riski:** pieni. Toinen kutsuja (`INT("123")`, `builtins.asm:397`) pitää tarkistaa.

### A3 — Yksi kehys binäärioperaatiota kohti

- **Nyt:** LED-käsittelijällä on kehys ja sen kutsumalla kokonaislukuoperaatiolla (`int_enter2`) toinen. 301–1 441 operaatiota per ohjelma.
- **Muutos:** kokonaislukuoperaatiot ajetaan kutsujan kehyksessä (operandit RS:ltä `B0..B7`:ään, tulos `alloc_inline_int`illä, RS:n purku käsin).
- **Nopeus:** 760 sykliä per operaatio → 3,0–6,9 %.
- **Koko:** 0…+25 tavua. Kutsujat, jotka tarvitsevat rekisterinsä (`int_pow`, `RND`, `builtins.asm:220`, `float.asm`in `int_post_b0`-poistumiset), tarvitsevat kehyksellisen kääreen.
- **Riski:** keski: kymmenkunta kutsupaikkaa käytävä läpi.

### A4 — Kokonaislukuvertailun pikapolku

- **Nyt:** `I<120` kulkee `led_lt` → `val_cmp` (kehys, 1 956 sykliä) → `int_cmp` (kehys).
- **Muutos:** kun molemmat puolet ovat INT, vertailu suoraan ilman `val_cmp`in kehystä. A3 poistaa jo `int_cmp`in kehyksen.
- **Nopeus:** 760 sykliä per vertailu → 0–2,4 %.
- **Koko:** +10…+15 tavua.

### A5a — `preamble`/`postamble` ilman pinokierrätystä

- **Nyt:** `postamble` työntää neljä osoitintavua laitepinoon ja vetää ne heti takaisin; `preamble` tekee saman.
- **Muutos:** `FSP` palautetaan suoraan kehyksestä ja `FP` X-rekisterin kautta; `preamble`ssa vastaava.
- **Nopeus:** noin 40–50 sykliä per kehys (760:stä) → 2,2–3,0 %.
- **Koko:** −6…0 tavua.
- **Riski:** keski: jokainen V4'-rutiini kulkee tästä. Testisarja kattaa hyvin.

### A5b — Kopiosilmukan aukikirjoitus

- **Nyt:** rekisterien tallennus ja palautus on 2 × 16 kierrosta × 15 sykliä, noin 480 sykliä eli 63 % kehyksen hinnasta.
- **Muutos ×2:** kaksi tavua per kierros: −48 sykliä per kehys, **+12 tavua** → 2,3–3,2 %.
- **Muutos ×4:** neljä tavua per kierros: −72 sykliä per kehys, **+36 tavua** → 3,5–4,9 %.
- **Riski:** pieni.

### A5c — Pienempi tallennettava rekisterijoukko (vaatii kokeilun)

- **Idea:** rutiini, joka käyttää vain osaa rekistereistä, tallentaa vain ne. Rekisterikopio on 23–31 % kaikesta ajasta, joten puolittaminen antaisi 12–15 %.
- **Hinta:** kehyksen rakenne muuttuu (osoittimet alkuun, pituus kehykseen), jokaisen V4'-rutiinin käyttämät rekisterit pitää selvittää. +30…+60 tavua.
- **Riski:** suuri. Arvioitavissa vasta kokeilun jälkeen.

### A6 — `expression` ilman täyttä kehystä

- **Nyt:** 809–2 312 `expression`-kehystä per ohjelma, 6,6–11,1 % ajasta.
- **Idea:** `expression` tallentaa vain `B7`:n; kutsujat eivät pidä rekistereitä elossa sen yli.
- **Hinta:** noin 40 kutsupaikkaa tarkistettava. −10…+40 tavua.
- **Riski:** suuri. Vasta A1–A5:n jälkeen.

## B — Funktiokutsu

**Nyt (mitattu):** `F()` rungolla `RETURN 1` maksaa 27 300 sykliä. Siitä `scope_push_child` on 15 400 (57 %).

### B1 — Scope-dictille alkukapasiteetti

- **Nyt:** uusi scope luodaan kapasiteetilla 0. Ensimmäinen lisäys (`^`) varaa ensin parin, jolloin dict ei enää ole keon ylin lohko, ja kasvatus menee hitaalle polulle: uusi lohko, kopiointi ja `_relink_to_tail`in listahaku. Yhteensä 7 300–8 800 sykliä per kutsu.
- **Muutos:** scope-dict varataan suoraan neljän alkion kapasiteetilla (sama tila, jonka ensimmäinen lisäys nyt varaa).
- **Nopeus:** func 11,4 %, call0 9,8 %, call2 7,5 %.
- **Koko:** +4…+10 tavua.
- **Riski:** pieni.
- **Vaihtoehto:** sama oletus kaikille uusille dicteille (`<>`): ±0 tavua, mutta tyhjä dict vie 8 tavua kekoa.

### B2 — `_relink_to_tail` ilman listan läpikäyntiä (vaatii suunnittelun)

- **Nyt:** kun kasvava olio ei ole keon ylin, sen kahvan edeltäjä haetaan käymällä varattujen kahvojen lista läpi alusta: 6 000–7 900 sykliä näissä pienissä ohjelmissa, ja hinta kasvaa suoraan elävien olioiden määrän mukana.
- **Tila:** B1 poistaa yleisimmän tapauksen. Jäljelle jäävät listat ja dictit, jotka kasvavat kapasiteettinsa yli. Kahvassa ei ole tilaa takaosoittimelle, joten ratkaisu pitää suunnitella.
- **Mitattu 2026-12-24 (osio J):** kävely on 28 sykliä kahvaa kohti (ennen 44) ja alle 0,5 % ohjelmasta, joka lisää listaan 400 merkkijonoa — kasvu on geometrista, joten kävelyjä on vähän. Ei tehdä.

## C — Luku ilman laiskaa oliota

Sama periaate kuin nimen luvussa: laiska olio tehdään vain, kun lauseke voi olla sijoituksen kohde.

### C1 — `O.A`:n luku

- **Nyt:** noin 8 500 sykliä ja kaksi varausta per luku: nimi merkkijonoksi (1 470), `TYPE_REF` (2 840), `led_dot`in muu työ ja `eval` (2 640).
- **Muutos:** `led_dot` katsoo attribuutin jälkeisen tokenin; ellei se ole sijoitus, arvo haetaan lähdetekstin tavuista `dict_chain`illa (linkki `_`).
- **Nopeus:** noin 5 900 sykliä per luku → attr 13 %, ja noin 1,5 % lisää harvemmista roskienkeruista.
- **Koko:** +40…+70 tavua.
- **Riski:** keski. "Voiko olla kohde" -testi on sama kuin `nud_name`ssa ja kannattaa jakaa.

### C2 — `L[I]`:n ja `D[K]`:n luku

- **Nyt:** `TYPE_SUB`-olio (2 890) ja myöhempi `eval` (2 150) per luku.
- **Muutos:** `]`:n jälkeen sama testi; luku suoraan `array_index`illä tai dict-haulla.
- **Nopeus:** noin 4 300 sykliä per luku → sub 9 %, plus noin 1 % roskienkeruusta.
- **Koko:** +30…+50 tavua. C1:n kanssa yhteensä +60…+100.
- **Riski:** keski.

## D — Sijoitus

### D1 — Sijoitus ilman nimioliota

- **Nyt:** jokainen `X = …` varaa nimen merkkijonoksi (`_nn_lazy`, 1 280 sykliä). loop-ohjelman 158 lohkovarauksesta 151 on näitä.
- **Muutos:** nimi pidetään lähdetekstin siirtymänä oikean puolen evaluoinnin yli ja talletetaan tavuina. Olemassa olevan muuttujan päivitys ei tarvitse nimioliota lainkaan; vain uusi nimi varataan.
- **Nopeus:** noin 1 400 sykliä per sijoitus → 1,8–3,8 %, plus 0,6–0,9 % roskienkeruusta.
- **Koko:** +50…+90 tavua.
- **Riski:** keski: lähdeteksti voi siirtyä ja lekserin lähde vaihtua oikean puolen aikana (funktiokutsu), joten siirtymä pitää johtaa uudelleen.

## S — Pienet

### S1 — `_df_w3_ind` auki `dict_find`iin

- **Nopeus:** 1–1,5 %. **Koko:** +21 tavua.
- **Tehty 2026-12-24** litteän dictin jälkeen (kutsuja jäi kaksi koetta kohden, ja apurutiini poistui kokonaan): mitattu −0,8 … −2,5 % kaikissa 13 ohjelmassa, +3 tavua. `_df_miss` siirtyi `dict_find`in eteen, jotta silmukan alun haara ylettää.

## E — Roskienkeruu (uusi havainto mittauksista)

### E1 — GC:n jaksotus (vaatii suunnittelun)

- **Nyt (mitattu):** merkintä ja lakaisu ajetaan joka 256. varauksella riippumatta siitä, onko muisti vähissä. Yksi ajo maksaa 78 000–113 000 sykliä eli 3,1–5,4 % ajasta. Merkintä käy koko kahvalistan läpi niin monta kertaa kuin oliograafi on syvä (näissä ohjelmissa 4 kierrosta × noin 295 kahvaa × 51 sykliä), joten hinta kasvaa elävien olioiden määrän ja rakenteen syvyyden mukana.
- **Miksi jaksotus on olemassa:** kahvataulu ei koskaan kutistu, joten harvempi keruu jättää enemmän kuolleita kahvoja pysyvästi keon tilaa viemään (8 tavua per kahva).
- **Vaihtoehto:** keruuväli suhteessa elävien kahvojen määrään (esimerkiksi vähintään 256 tai neljännes elävistä). Pienissä ohjelmissa ei muutosta, isoissa keruun osuus pysyy rajattuna.
- **Koko:** +15…+25 tavua.
- **Riski:** keski: muuttaa muistinkäytön käyttäytymistä.
- **Tila 2026-12-24:** ei tehty; tuoreet mittaukset ja päätös osiossa J (J2).

## G — Roskienkeruun jatkokandidaatit (kirjattu 2026-12-23, ei toteutettu)

Tilanne osoittimien käännön jälkeen (`gc_mark_w3`, gc.asm). Jakaumat on mitattu py65:llä; **parannusten hyödyt ja tavumäärät ovat arvioita näistä jakaumista — yhtäkään ei ole kokeiltu.** Sivussa on 164 tavua vapaana (ydin 25 949 tavua, keko alkaa `$6E00`).

| Ohjelma | Merkintä | Lakaisu | Säiliöitä käyty | Niistä vain lehtiä sisältäviä | Pituus talletettu lohkon loppuun |
|---|---|---|---|---|---|
| loop | 1,7 % | 3,3 % | 16 | 12 | 8 |
| func | 1,1 % | 2,2 % | 46 | 36 | 32 |
| attr | 0,5 % | 1,6 % | 16 | 10 | 12 |
| 120 dictiä listassa (`<"A":I,"B":[I,I]>`) | 15,8 % | 4,1 % | 1 752 | 879 | 1 305 |

Prosentit ovat osuuksia ohjelman koko ajoajasta, lukumäärät koko ajon summia (2–5 keruuta). Tavallisissa ohjelmissa merkintä on siis enää 0,5–1,7 % ja lakaisu sitä kalliimpi. Dictilistassa noin kaksi kolmasosaa merkinnän ajasta on laskeutumista ja paluuta, noin 540 sykliä per säiliö; yksi paikka maksaa noin 100 sykliä.

### G1 — Lehtisäiliö ilman laskeutumista

- **Havainto:** vähintään puolet käydyistä säiliöistä sisältää vain lehtiä (tyypillisesti dictin avain–arvo-pari). Niihin laskeutuminen (paikan ja `O_LEN`in lainaus, palautus) on turhaa.
- **Idea:** ennen laskeutumista lapsen paikat käydään läpi vanhemmasta käsin ja lehdet merkitään; varsinainen laskeutuminen tehdään vasta, jos vastaan tulee merkitsemätön säiliö. Rajaus alle 128 paikan säiliöihin pitää indeksoinnin Y-rekisterissä. Tarvitsee toisen lohko-osoittimen ja lapsenlapsen kahvaosoittimen: nollasivun tila on tiukalla.
- **Arvio:** merkintä −28 % dictilistassa (koko ohjelma noin −4 %), +45…60 tavua.

### G2 — Pituuden palautus vasta kun säiliö on käyty

- **Havainto:** vanhemman `O_LEN` palautetaan jokaisen säiliölapsen jälkeen ja talletetaan uudelleen seuraavan kohdalla (`_gm_cap` ja `_gm_tailp` kahdesti per lapsi). 120 lapsen lista tekee sen 120 kertaa. Pituus on talletettu lohkon loppuun 75 %:ssa laskeutumisista, eli hitaampi polku on yleisempi.
- **Idea:** paluussa `O_LEN` jätetään rikki ja nollasivun lippu kertoo, että nykyinen säiliö on "likainen"; seuraava laskeutuminen kirjoittaa vain uuden offsetin, ja pituus palautetaan kerran, kun säiliön paikat loppuvat.
- **Arvio:** merkintä −15…20 % dictilistassa, +15…20 tavua. Ei hyötyä säiliölle, jolla on yksi säiliölapsi.

### G3 — Paikkasilmukan tiivistys (tehty 2026-12-24, osio J)

- **Idea:** `_gm_visit` auki silmukkaan (aliohjelmakutsu pois; juuren käsittely kahdentuu noin 25 tavulla), offsetin alatavu Y:ssä muistipaikan `B3` sijaan.
- **Arvio:** noin 100 → 75 sykliä per paikka. Merkitystä vain isoille lukulistoille; alle 0,5 % koko ohjelmasta.

### G4 — Lakaisu ei kirjoita ehjää linkkiä uudelleen (tehty 2026-12-24, osio J)

- **Havainto:** `gc_sweep` käy kaikki kahvat (myös roskat), noin 86 sykliä per kahva, ja kirjoittaa jokaisen eloonjääneen `H_NEXT`in edeltäjäänsä, vaikka linkki olisi jo oikea.
- **Idea:** kirjoitus vain, kun edellinen kahva vapautettiin.
- **Arvio:** lakaisu −20…25 %, alle 1 % koko ohjelmasta. Tavuja muutama.

### Hylätty: keruuvälin pidentäminen (ks. osio J: J1 tehty, J2 avoin)

Puolittaisi keruun kustannuksen, mutta kahvataulu ei kutistu koskaan: 256 ylimääräistä kuollutta kahvaa veisi pysyvästi 2 kilotavua kekoa.

### Suositus

Ei mitään näistä nyt: vapaat tavut ovat paremmassa käytössä `ARGS`illa ja floatin `3.0`-tulostuksella (ks. `language-inconsistencies.md`). G1 (ja sen jälkeen G2) kannattaa ottaa esiin, jos oikeat ohjelmat pitävät elossa satoja dictejä kerrallaan.

## H — Toistuvat käskyjonot (kirjattu 2026-12-24, haettu uudelleen 2026-12-25 pienten lukujen ja `int_parse`-kierroksen jälkeen; avoimia ei ole toteutettu)

**Tilanne 2026-12-25** (commit `7e5c04c` + `int_parse`-kierros): ydin 20 907 tavua (`$0801`–`$59A9`). Keko alkaa suoraan `kernel_end`istä ilman sivupyöristystä, joten jokainen säästetty tavu on tavu kekoa eikä sivurajoilla ole enää merkitystä. Ensimmäinen haku (2026-12-24, ydin 22 402 tavua) löysi 39 kohtaa ja noin 410 tavua, toinen (commit `b284891`, ydin 20 712 tavua) 16 vähintään 8 tavun kohtaa ja noin 165 tavua. Tämä kolmas löytää vähintään 8 tavun kohtia 12, yhteensä noin 130 tavua. Erotus edelliseen: H4 tehtiin `int_parse`-kierroksella, ja pienet luvut korvasivat tyypinluvun `ldy #H_TYPE / lda (W0),y` kutsuilla `w0_type` / `w1_type` / `rv_type` (50 kutsua ytimessä), jolloin H14, H19 ja H23 poistuivat.

**Menetelmä.** Binääristä haetaan samana toistuvat suoraviivaiset käskyjonot (vähintään 5 tavua; ei haaroja, `jmp`/`rts`, pino-operaatioita eikä nimiötä jonon keskellä). Säästö on laskettu kaavalla *kertoja × pituus − (kertoja × 3 + pituus + 1)*, eli jono aliohjelmaksi ja jokainen esiintymä `jsr`:ksi. **Yhtäkään avointa kohtaa ei ole kokeiltu.** Summa on yläraja: osa kohdista on kuumalla polulla (`jsr` + `rts` = 12 sykliä per käyttö). Arvio toteutuvasta: noin puolet.

Ennen kuin jonon siirtää aliohjelmaan, kutsupaikasta pitää tarkistaa, ettei se ole polulla, jolla HW-pinon syvyys on rajalla (`HW_STACK_MIN`); lippuihin `rts` ei koske.

### Avoimet

| # | Jono | Esiintymät (2026-12-25) | Säästö |
|---|---|---|---|
| H2 | `ldy #4 / jsr rs_peek_at_w0` (5 t) → oma sisääntulo | 11 paikkaa (`array_slice`, `dict_set_x`, `RND`, `SPLIT` ×2, `REPLACE`, `sub_write`, `_sft_body`, `_sft_pick4`, `_llp_s_bind_done`, `_sr_have`) | 16 |
| H16 | `W0` → `RV` auki kirjoitettuna (8 t), vaikka `rv_w0` on olemassa: jokainen paikka `jsr rv_w0`:ksi | `_rtt_walk`, `_df_miss`, `_llcc_jsr` | 15 |
| H7 | `ldy #2 / jsr rs_peek_at_w0` (5 t) → oma sisääntulo | 10 paikkaa (`rs_peek2_w0_w1`, `RND`, `JOIN`, `assign`, `_as_new`, `_as_tl` ×2, `_sfor_dict`, `led_plus`, `_nn_as_obj`) | 14 |
| H15 | `jsr lexer_next / lda LEX_TOKEN` (5 t) → `lexer_next_a` | 9 paikkaa (`_ssu_next`, `_skipe_open`, `_nlp_item`, `led_not`, `nud_lbrack`, `_nlb_more`, `led_lbrack`, `_llb_slice`, `led_dot`) | 12 |
| H20 | `ldy #ARGV_Y0 / jsr arg_get_w0` (5 t) → oma sisääntulo `arg0_w0` | 9 paikkaa (`arg0_w0_deref`, `arg0_w0_push`, `preamble_call_1_1_w0`, `preamble_call_2_2_w0_w1`, `RND`, `DOS`, `INPUT`, `_bfind_range`, `list.INSERT`) | 12 |
| H24 | kahvan `H_PTR` → `GC_DEST` (`ldy #1 / lda (RV),y / sta GC_DEST+1 / dey / lda (RV),y / sta GC_DEST`, 11 t) | `array_new_cap`, `list_append`, `_lgts_done` | 12 |
| H26 | **uusi, havaittu käsin** (haku ei löydä, koska rekisterit eroavat): pienen luvun etumerkin laajennus auki kirjoitettuna kolmesti (`ora #$7F / bmi / lda #0` ja kaksi talletusta: `_il_ext`, `int_index_w1_b5b6`, `_vc_unpack`) ja purku `cmp #$80 / ror / sta / lda / ror / sta` neljästi (`_ila_small`, `_ilb_small`, `int_index_w1_b5b6`, `_vc_unpack`) | 3–4 paikkaa | 10–15 (arvio koodin lukemisesta, ei käännetty) |
| H1 | `RV`:n hyötykuorman osoite `GC_DEST`iin (`ldy #0 / clc / lda (RV),y / adc #O_HEADER / sta GC_DEST / iny / lda (RV),y / adc #0 / sta GC_DEST+1`, 16 t) | `lexer_get_token_as_string`, `_span_str` | 9 |
| H13 | `jsr array_at_w / sta W0 / stx W0+1` (7 t) → `array_at_w_w0` | `_r_item`, `_dsc_loop`, `_bsj_item`, `_le_recall` | 8 |
| H18 | `METHOD_RECEIVER` nollaksi (`lda #0 / sta $46 / sta $47`, 6 t) | `scope_new_root`, `parser_exec`, `_llp_str_prefix`, `_llp_code_call`, `_call_dispatch` | 8 |
| H22 | Pienet, 8 tavua kukin: `SPLIT`in ja `REPLACE`n erotinargumentin luku (15 t ×2); `ldx #0 / ldy #2 / jsr _preamble_call / lda B7` (`RND`, `CURSOR`, `INPUT`); `jsr _item_push / lda LEX_TOKEN / cmp #TK_COMMA` (`_pft_loop`, `_nlp_item`, `_cd_arg_loop`, `_lc_loop`) | – | 8 kukin |
| H21 | `ldy #2 / jsr rs_peek_at_w1` (5 t) → oma sisääntulo | 6 paikkaa (`array_slice`, `dict_set_x`, `SPLIT`, `REPLACE`, `sub_write`, `_lin_dict`) | 6 |
| H25 | 5–6 tavua kukin: 16-bittinen vähennys `B5:B6 − B2:B3 → B0:B1` (`array_slice`, `_bfind_range`); `W2 += B6:B7` (`_gm_tailp`, vaikka `w2_add_b6` on olemassa); `W2 += B2:B3` (`seq_part`, `_bsr_next`); `CURRENT_SCOPE → W0` (`scope_push_child`, `name_find`, `_nn_as_store`); `B5:B6 → B2:B3` (`array_slice`, `FIND`, `_bfind_range`); `W2 → W1` (`out_bytes`, `_bfind_range`, `_bsr_next`); `jsr lexer_next / lda #LBP / jsr expr_value` (`nud_minus`, `nud_plus`, `nud_caret`); `jsr infix_eval / jsr num_pair` (`led_minus`, `led_slash`, `led_dslash`, `led_percent`); **uudet:** `jsr rs_dup / jsr rs_push_rv` (`_dld_ref`, `SPLIT`, `_sft`, `_nlb_loop`); `jsr expr_value_comma / jsr rs_push_rv` (`_sp_loop`, `nud_lbrack`, `_nlb_value` ×2) | – | 5–6 kukin |

Kuumalla polulla ovat H2, H7, H15, H24 ja H26 (lausekkeet, nimien luku, `list_append`in nopea polku, pienten lukujen kerto- ja jakolasku `int_load_a/b`:n kautta): niissä 12 sykliä per käyttö pitää mitata `make profile`lla. Kylmiä ja siksi ensimmäisiä ehdokkaita ovat H16, H20, H1 ja H22 (yhteensä noin 60 tavua).

### Tehty tai poistunut

| # | Jono | Miten |
|---|---|---|
| H4 | `B0..B3` nollaksi neljästi | tehty 2026-12-25 `int_parse`-kierroksella: yksi nollaus (`ldy #0 / sty B0..B3`, nolla on samalla indeksin alkuarvo), `_f2i_zero` on `lda #0 / jsr alloc_int_a` |
| H3 | Trampoliinien yhteinen alku (`sys_lcall`, `sys_gate`, `sys_ljmp`) | tehty 2026-12-24 `plugin_rt.asm`:n kierroksella: `sys_lcall` ja `sys_gate` ovat yksi runko, `sys_ljmp` käyttää `sys_lret`in loppua (285 → 204 t) |
| H5 | `SH`:n haku dictistä kolmesti | tehty 2026-12-24 dict-kierroksella: `_sr_sh_root` / `_sr_sh` (`dict_search` + `dict_val`) |
| H6 | Tiedoston avaus kolmesti | tehty 2026-12-24 levykierroksella: yksi `disk_open` |
| H8 | Sana `(W2),y` → `W3` neljästi | poistunut GC-, array- ja assign-kierroksilla (0 esiintymää) |
| H9 | Sana `(RSP),y` → `W0` auki kirjoitettuna | poistunut: kutsujat käyttävät `rs_peek_at_w0`:aa |
| H10 | Pinojen nollaus lohkon loppuun | tehty 2026-12-24: `_tb_stacks` (task.asm) |
| H11 | Sana `(W2)` → `W0` kolmesti | poistunut (yksi esiintymä jäljellä, `_vc_array_loop`) |
| H12 | `RV` talteen `(W0)`:aan kolmesti | poistunut (yksi esiintymä jäljellä, `task_boot1`) |
| H17 | Rivieditorin sarakelasku | tehty 2026-12-24: `lineedit.asm`, sarake lasketaan yhdessä paikassa (`_le_draw`) |
| H14, H19, H23 | Tyypinluku `ldy #H_TYPE / lda (W0),y` eri alkujen perässä ja tyyppitesti sen jatkona | poistunut 2026-12-25 pienten lukujen myötä: tyyppi kysytään rutiineilta `w0_type` / `w1_type` / `rv_type` / `rs_peek_w0_type` (handle.asm), koska pariton sana ei ole osoitin. Lähteessä on jäljellä 25 auki kirjoitettua `ldy #H_TYPE` -lukua; ne kuuluvat paikkoihin, joissa sana on jo todettu kahvaksi |

### Samassa yhteydessä kirjatut, ei tehdyt

- **Hyppytaulun tiivistys.** 52 paikasta (paikka 51 `SYS_ARG_INT` lisättiin pienten lukujen myötä) 6 on eläköity (4, 8, 37, 42, 44, 47) ja 19:ää ei käytä yksikään repon plugin (`SYS_PREAMBLE`, `SYS_PREAMBLE_CALL`, `SYS_POSTAMBLE`, `SYS_POSTAMBLE_PEEK_RV`, `SYS_POSTAMBLE_RET_NONE`, `SYS_POSTAMBLE_POP_RV`, `SYS_ARG_GET_W0`, `SYS_ARG_GET_W1`, `SYS_ARG0_W0_DEREF`, `SYS_ARG0_W0_PUSH`, `SYS_LJMP_AX`, `SYS_DICT_SET`, `SYS_DICT_ALLOC`, `SYS_LIST_ALLOC`, `SYS_LIST_APPEND`, `SYS_LIST_DEL`, `SYS_ALLOC`, `SYS_ALLOC_INLINE_INT`, `SYS_CONSOLE`): 75 tavua + 6 tavua datahakemiston täytettä. Rikkoo ABI:n (paikat numeroituvat uudelleen, levylle tallennetut plugin-oliot lakkaavat toimimasta); vaatii päätöksen.
- **Vain hyppytaulun takana oleva koodi.** `list_alloc` (17 t, `SYS_LIST_ALLOC`), `list_del`in sisääntulo (2 t, `SYS_LIST_DEL`): ydin ei kutsu niitä eikä yksikään plugin käytä paikkoja. Muuta kuollutta koodia haku ei enää löydä.
- **Varatut sanat** `TRY` / `EXCEPT` / `FINALLY` / `RAISE`: noin 25 tavua nimitaulua ilman toteutusta.

## I — Moduulien katselmointitilanne (kirjattu 2026-12-24, päivitetty 2026-12-25 pienten lukujen ja `int_parse`-kierroksen jälkeen)

Koot ovat käännöksestä 2026-12-25 (commit `7e5c04c` + `int_parse`-kierros, ydin 20 907 tavua) assemblerin debug-dumpista tiedostoittain; makrolaajennusten kohdistus voi siirtää muutamia kymmeniä tavuja tiedostojen välillä.

### Ilman omaa kierrosta

Näistä **ei ole säästöarviota**, ellei rivillä toisin sanota.

| Moduuli | Tavua | Sisältö | Huomio |
|---|---|---|---|
| Pienten lukujen uusi koodi: `val.asm`, `int_util.asm`, `alloc.asm` | 629 (oli 508), 331, 613 (oli 564) | `val_cmp`in etuosa, `int_load_a/b`:n pienet haarat, `int_index_w1_b5b6`, `arg_int_x`, luvun tekijät `alloc_int_*` | Kirjoitettu 2026-12-25 oikeellisuus ja nopeus edellä, ei katselmoitu koon kannalta. Tunnetut kohdat: H26 (10–15 t, arvio) ja L1 (52 t, mitattu, hidastaa). Suurin katselmoimaton |
| `str_to_float.asm` | 77 (oli 94 + 25 t puskuria) | `FLOAT("…")`, liukulukuliteraali | Katselmoitu ja kirjoitettu uusiksi 2026-12-25: ei kehystä, literaali suoraan lähdetekstistä (`float_parse`; ei väli-STR:ää, yksi allokaatio), puskuri `FIN_BUF` `$033C`:ssä, ROM-kutsu yhteisen kääreen kautta, vähintään yksi numero vaaditaan, eksponentin `E` vain isona (lekserissä myös: −4 t). PRG −44 t; `X=1.5` 6 212 → 4 954 sykliä `nud_float`issa. Jäljellä: ROM:n `FIN` on 75–95 % literaalin ajasta (`DIV10` per desimaali); oma jäsennin (kokonaislukumantissa + yksi `FDIVT`, jonka ROM-osuus mitattiin 1 700–2 800 sykliksi `FIN`in 3 600–34 000:n sijaan) jätettiin tekemättä koon takia, ei prototypoitu |
| `handle.asm` | 223 | deref-apurit, tyypinluku (`w0_type`, `w1_type`, `rv_type`, `rs_peek_w0_type`) | kasvoi 174:stä pienten lukujen myötä |
| `statics.asm` | 165 | staattiset oliot (`NONE`, `TRUE`, `INT_MAX`, nimivakiot) | dataa; `INT_0` / `INT_1` poistuivat pienten lukujen myötä, jokaisen olion edessä on `.align 2` |
| `mem.asm` | 107 | `mem_copy_down` / `_up`, `mem_zero_w2` | uusi 2026-12-24 (osio J) |
| `systab.asm` | 172 | hyppytaulu, 52 paikkaa | ks. osion H loppu |
| `rnd.asm` | 38 | `rand8` (Tinyrand8), `set_seed`, `rnd_init` | pieni; puuttui tästä taulukosta aiemmin |
| `plugins/sort.asm`, `plugins/gfx/*.asm` | – | levyltä ladattavia (`SORT` 368 t) | eivät vie ytimen tavuja; HIRES- ja MC-kirjastojen metodit käytiin läpi 2026-12-24 toiminnallisesti, ei koon kannalta |

### Kerran katselmoidut isot

Näillä on ollut oma kierros, mutta ne ovat yhä ytimen suurimmat, ja niihin osuu suurin osa osion H avoimista kohdista. Toisesta kierroksesta ei ole arviota.

| Moduuli | Tavua | Kierros |
|---|---|---|
| `parser.asm` | 3 881 (19 % ytimestä) | 2026-12-23 (lauseet kehyksettömiksi, `FLOW`), sen jälkeen `FOR`, operaattorit, hakasulkeet, `eval_top` |
| `builtins.asm` | 2 284 | 2026-12-23 (siivous, renderöijä, merkkijonohaku, kehyksettömät pienet builtinit) |
| `lexer.asm` | 1 338 | 2026-12-22 |
| `tst_builtins.asm` | 626 | generoitu; taulumuoto 2026-12-23 (nimihaku) |

### Katselmoitu

| Moduuli | Tavua nyt | Kierros |
|---|---|---|
| `disk.asm` | 1 294 | 2026-12-24, ks. alla |
| `array.asm` (+ `list.asm`, `tuple.asm`) | 1 150 (+ 42) | 2026-12-24, ks. alla |
| `float.asm`, `int_*.asm` (ilman `int_parse.asm`:ää ja `int_util.asm`:ää) | 726, 718 | 2026-12-24 operaattorikierros; `val.asm` ja `int_util.asm` olivat siinä mukana, mutta niiden pienten lukujen koodi on uutta (ks. yllä) |
| `int_parse.asm` | 133 | 2026-12-25, ks. alla |
| `print.asm`, `str.asm` | 635, 202 | 2026-12-23 builtin-kierros (yksi renderöijä, `str_scan`) |
| `gc.asm` | 618 | 2026-12-23 (merkintä), 2026-12-24 osio J (`alloc.asm` samoin, mutta ks. yllä) |
| `task.asm`, `console.asm` | 583, 95 | 2026-12-25 (commit `314d72f`): `task.asm` 701 → 583 t; ajastimen muuttujat PRG-kuvasta kasettipuskuriin (`T_TABLES`), kontekstin vaihto kolmena silmukkana (`_ts_ctx_swap`), `kbd_getchar` ilman kehystä, konsolikohtaiset värit |
| `stacks.asm`, `preamble.asm` | 529, 509 | 2026-12-24: ydin −120 t; `fs_carve` ainoana isona FS-varauksena, FS-argumentit pois (`preamble_args(H)`), kehys 22 → 20 t ja 760 → 680 sykliä, kuollut koodi pois (`arg_get_rv`, `fs_push_w0/w2/w3`, `fs_push_byte_call`, `_fs_push_ax`, …). Jäi: `inc_w2_w` ja `dec_b01_w` ovat yhä `stacks.asm`:ssa; `rs_peek_w3` / `rs_pop_w3` (18 t kahdelle kutsulle) |
| `dict.asm`, `scope.asm` | 497, 158 | 2026-12-23 nimihaku, 2026-12-24 dict-kierros ja litteä rakenne, ks. alla |
| `assign.asm` | 484 | 2026-12-24 osio K |
| `shell.asm`, `lineedit.asm`, `keyboard.asm`, `admiral.asm` | 481, 416, 259, 264 | 2026-12-24 `repl.asm`:n ja `admiral.asm`:n kierros (ydin −563 t): paniikkiketju ja `error_handler` → `shell.asm`, rivieditori uusiksi ilman kiinteitä soluja, IRQ / NMI → `keyboard.asm`, keko alkaa `kernel_end`istä ilman sivupyöristystä |
| `screen.asm`, `plugin_rt.asm` | 382, 204 | 2026-12-24 (ydin −130 t): trampoliinit yhdeksi rungoksi (`lcall` + `rts` 374 → 252 sykliä), rivitaulut ruudun omina osoitteina, kursori yhtenä runkona, `view_apply` taulukosta. Jäi: käänteinen solu jää tavalliseksi, kun kursori poistuu sen päältä (kirjattu rutiinin kommenttiin) |

### Kierrosten muistiinpanot (2026-12-24 ja 2026-12-25)

`disk.asm` sai oman kierroksensa 2026-12-24 (yksi `disk_open` / `disk_close_*`, tilatavun `$90` tarkistava lukija `disk_rd`, järjestysnumeroihin perustuva tallennusmuoto, kaksivaiheinen `SAVE`, `DOS`-builtin): 1 276 tavua + 105 tavua `builtins.asm`issa, ydin 22 034 tavua, keko alkaa `$5F00`. Jäljelle jäi `SAVE`n lineaarinen haku (`_dk_find`, O(N²)): merkkibitti kahvassa tekisi siitä O(N):n, mutta bitti pitäisi siivota myös paniikin jälkeen.

`array.asm` sai oman kierroksensa 2026-12-24: 1 386 → 1 117 tavua, ydin 22 021 → 21 783 tavua (keko alkaa `$5E00`, 34 946 tavua vapaana käynnistyksen jälkeen), ja `make profile`n kaikki 13 ohjelmaa nopeutuivat (0,2–5,7 %, `strm` 18 %). Tehty: `_array_grow`n hukattu carry (32 kt:n lohko leikkautui 10 tavuun) on `ERR_OOM`; yksi allokaattori (`seq_new`: STR / LIST / TUPLE, ei nollausta, `GC_DEST` = hyötykuorma) ja yksi kopiopolku (`seq_part`) viipaleelle, `+`:lle ja `*`:lle; `*` kertoo `mul32`:lla; siirrot `mem_copy_up` (uusi) / `mem_copy_down`; `list_append` ilman kehystä ja W/B-rekistereitä, kun listassa on tilaa; tyhjällä listalla tilaa neljälle (`list_new`); `array_slice` / `array_merge` / `array_repeat` / `array_find` ja `dict_alloc` kehyksettömiä; `_array_grow`lla ei omaa kehystä. `array_slot_w` laskee paikan suoraan `H_PTR`istä (ei derefiä, +14 tavua, noin 80 sykliä vähemmän alkion lukua tai kirjoitusta kohden). Jäljelle jäi: `tuple_from_rs`in täyttö indeksi kerrallaan (`dict_set`in kehys, 326 kehystä `func`-ohjelmassa, poistui dict-kierroksella).

`dict.asm` sai oman kierroksensa 2026-12-24 (valmistelu ennen litteää rakennetta): ydin 21 783 → 21 762 tavua, `func` −7,8 % (kehykset 453 → 128), `call2` −6,2 % (408 → 105), `call0` −4,0 % (206 → 103), `names` −1,8 %; muut ±0,2 %. Tehty: (1) **bugi** — `dict_find`in merkkijonopolku vertasi talletetun avaimen raakaa tyyppitagia, joten FLOAT- ja BOOL-avaimet (tagi > `TYPE_STR`, luokka numero) järjestyivät sille merkkijonojen yläpuolelle: `D=["X":1]; D[1.5]=2; D[2.5]=3; D["X"]` oli `NONE` ja `D["X"]=9` teki toisen `'X'`-merkinnän; nyt `is_num_type` (+3 t); (2) `dict_set` on kehystetty kuori (`SYS_DICT_SET`, `assign`), runko `dict_set_x` kehyksetön (pitää B7:n, W0 = arvo) — kwargs (`scope_set_x`), dict-literaali ja `c[k] = v` kutsuvat sitä; (3) `dict_ins_x` lisää indeksiin, jonka kutsujan oma haku jätti: uusi nimi ja uusi attribuutti haetaan kerran (ennen `dict_find` + `dict_set`in `dict_search`), kutsun `^`-linkki ei kertaakaan (indeksi 0); (4) `dict_get`, `MISSING`, `TYPE_MISSING`, `postamble_return_missing` ja `rv_missing_to_none` pois — puuttuva avain on Z-lippu (`import_rs`, `shell_run`in `_sr_sh`); (5) `dict_chain` seuraa enintään 255 linkkiä: `O["^"] = O` on `ERR_STACK` eikä silmukka, jota RUN/STOP ei katkaise. Testit: `tests/test_dict_round.py`.

**Litteä dict tehtiin 2026-12-24** (`[k0, v0, k1, v1, …]`, `O_LEN` = paikat; prototyyppi ensin työpuun kopiossa, mittaukset sitä vasten). Lähtötilanne: puolet kutsuohjelmien data-allokaatioista oli pariobjekteja (`func` 326/655, `call2` 303/608, `call0` 103/208), merkintä vei 16 tavua (2 paikka + 8 kahva + 6 lohko), ja `FOR P IN D` antoi dictin oman parin, joka muuttui, kun arvo päivitettiin. Tulos: merkintä 4 tavua eikä yhtään allokaatiota lisäyksessä, jossa on tilaa — 40 nimen scope 1 553 → 1 099 t, 100 avaimen dict 2 530 → 1 350 t, 20 oliota × 5 attribuuttia 3 351 → 2 229 t (`MEM()`-erotus). Nopeus (`make profile`, edellinen dict-kierros vertailukohtana): `func` −15,7 %, `call2` −12,7 %, `vars` −10,9 %, `attr` −9,2 %, `count` −9,2 %, `call0` −8,3 %, `sub` −7,9 %, `names` −7,9 %, `member` −6,3 %, `bcall` −5,6 %, `loop` −4,8 %, `render` −4,6 %, `strm` −4,6 %; erilliset dict-ohjelmat: 200 lisäystä −20,5 %, `FOR K,V IN D` −34,7 % (suora sidonta, kehykset 1 212 → 13; pelkkä rakenne olisi −4 %), `FOR P IN D` −4,1 %, `KEYS` / `VALUES` −36,9 %, `DEL` −11,1 %, olio-ohjelma (`CREATE`, attribuutit, metodi) −15,3 %, 40 globaalin luku −14,1 %. Ainoa hidastuva tapaus: lisäys ison dictin *alkuun* (siirrettävää on kaksinkertaisesti): 50 merkintää −11,5 %, 200 +3,4 %, 600 +23,3 %. Hinta: ydin 21 762 → 21 876 tavua (+114; keko alkaa yhä `$5E00`): `dict.asm` 557 → 507, `FOR … IN` +111 (dict-haara ja suora `K,V`-sidonta), lisäys +42 (`_ains_n`: yksi rutiini listalle ja dictille, raon koko A:ssa, kahden alkion talletus auki kirjoitettuna — erillinen dict-lisäys olisi ollut +95 t ja noin 1 prosenttiyksikkö `func`issa), `array_del_n` +21, `DEL` +9, `LEN` +14, tulostus −29, `KEYS` / `VALUES` −4. Jaettuna pysyi kaikki, mikä käsittelee säiliötä kahvajonona (gc, `val_cmp` / `val_eq`, `SAVE` / `LOAD`, `_array_grow`); levyformaatissa dict-tietue on 2n REFiä eikä paritietueita (ennen tätä tallennetut dict-tiedostot eivät ole yhteensopivia — levykuvan esimerkit pakataan ytimellä itsellään). `dict_find` toimii tavusiirtyminä (`RV` = merkinnän paikka, 4 / merkintä). Nimet: `dict_pair` → `dict_slot`, `dict_pair_val` → `dict_val`, `pair_put_rs` → `dict_put_rs`. `_df_w3_ind` (talletetun avaimen ja sen lohkon nouto, kaksi kutsua koetta kohden) kirjoitettiin auki `dict_find`iin: +3 tavua (ydin 21 879), kaikki 13 ohjelmaa −0,8 … −2,5 % (`vars` −2,5 %, `func` −2,1 %, `attr` −1,9 %). Jäljelle jäi: `FOR`-haaran `_sfor_push_w2` / `_w3` yhdistäminen (noin 6 t), `dict_ins_x`in loppu `rs_drop(3)`:lla (+9 t; hyötyä ei mitattu erikseen).

`int_parse.asm` sai oman kierroksensa 2026-12-25 (katselmointi ja prototyyppi toisessa sessiossa ennen pieniä lukuja, toteutus niiden päälle): 258 → 133 tavua, ydin 21 045 → 20 907 tavua (**−138**), `make profile`n kaikki 14 ohjelmaa −0,1 … −1,5 % (`sub` −1,5 %, `loop` −1,4 %, `call0` −1,4 %, `bcall` −1,3 %). Tehty: (1) kolme rutiinia (`int_parse_dec` / `_hex` / `_bin`) on yksi `int_parse` — `X` = bitit per numero (4 heksa, 1 binääri, 0 desimaali), span `W2`:ssa, joten `INT("…")` ei kopioi osoitinta; (2) nollaus kerran, ja nolla tulee `Y`:stä, joka on samalla indeksi (`B4` ei enää ole indeksi vaan siirtomäärä); (3) ensimmäinen numero menee nollattuun akkuun sellaisenaan — silmukka kertoo vain kahden numeron välissä; (4) numeromuunnos 8 tavulla kaikille kannoille (`cmp #$41 / bcc / adc #8 / and #$0F`; heksan muunnos oli prototyypin raportin mukaan 29 t); (5) täysi ×10 on `(acc*4 + acc)*2` kopio HW-pinossa (6 tavua pinoa) eikä `W2:W3`:ssa, joten `W0..W3` säilyvät; (6) `nud_int` / `nud_hex` / `nud_bin` ovat yksi runko `$2C`-ketjulla, `_lex_span_w0` poistui; (7) `_f2i_zero` on `lda #0 / jsr alloc_int_a`. Nopea polku "akku alle 26" säilyi (prototyypin raportin mukaan ilman sitä −23 t, mutta kaksinumeroinen literaali 257 sykliä eikä 126). **Käytösmuutos:** `0X` ja `0B` ilman numeroita ovat `ERR_LEX` (ennen ne luettiin nollana: `0X+5` oli 5), koska silmukka nojaa vähintään yhteen numeroon; +12 t lekseriin. Vaihtoehto olisi ollut 4 tavun vartija jäsentimessä ja vanha käytös. Literaalin hinta rutiinin alusta `alloc_int_b0`:aan (sykliä, ennen → nyt): `7` 116 → 57, `42` 200 → 125, `255` 284 → 193, `1000` 544 → 411, `16383` 797 → 622, `53280` 966 → 765, `2147483647` 2 062 → 1 677, `0xFF` 424 → 244, `0xD020` 787 → 611, `0b10101010` 708 → 569. Testit `tests/test_int_parse.py`: mallitesti (noin 1 000 tapausta Pythonia vastaan likaisesta rekisteritiedostosta: nopean polun rajat 25 / 26 ja 259 / 260, etunollat, kierto mod 2³², `W0..W3`:n, `B6`:n, `B7`:n ja S:n säilyminen), ensimmäisen numeron hinta, muodon valinta arvon mukaan (16383 / 16384), `0X` / `0B`. Jäljelle jäi: liian suuri literaali kiertää (`4294967296` on 0; avoin kysymys `language-inconsistencies.md`:ssä); kaksi valitsematta jätettyä säätöä: kertolaskun yhteenlasku silmukkana (−10 t, +30 sykliä per täysi kertolasku) ja numeromuunnos lekserin kanssa jaettuna `jsr`:nä (−5 t, +12 sykliä per numero).

Järjestysehdotus, kun tavuja taas tarvitaan: (1) osion H kylmät kohdat (H16, H20, H1, H22; noin 60 t), (2) H26 yhdessä `make profile`n kanssa (10–15 t, arvio), (3) toinen kierros `parser.asm`:lle ja `builtins.asm`:lle yhdessä osion H kuumien kohtien mittauksen kanssa, (4) L1 vain, jos tavut ovat tiukemmalla kuin nopeus (52 t, hidastaa). Tehty 2026-12-24: `disk.asm`, `array.asm`, `dict.asm`, `stacks.asm` + `preamble.asm`, `repl.asm` + `admiral.asm`, `alloc.asm` + `gc.asm`, `assign.asm`, `screen.asm` + `plugin_rt.asm`. Tehty 2026-12-25: `task.asm` + `console.asm`, `int_parse.asm`, `str_to_float.asm`.

## J — Allokaattorin ja keräimen kierros (`alloc.asm`, `gc.asm`; 2026-12-24)

Katselmointi ja korjaukset samana päivänä. Ydin 21 196 → 21 006 tavua (**−190**; `alloc.asm` 745 → 576, `gc.asm` + uusi `mem.asm` 739 → 718), `make profile`n kaikki 13 ohjelmaa −0,3 … −1,2 %, 3 907 testiä (35 uutta: `tests/test_alloc_round.py`, ylimmän lohkon leikkaus `tests/test_realloc.py`ssä).

### Tehty

| Kohta | Muutos | Tavut | Vaikutus |
|---|---|---|---|
| J1 — keruu vain, kun vapaalista on tyhjä | `_alloc_tick`: keruu *erääntyy* 256 varauksen jälkeen, mutta ajetaan vasta varauksella, joka löytää vapaalistan tyhjänä (`GC_COUNTER` pysyy sitä ennen arvossa 1). Jakso on max(256, taulun kahvat − elävät). Kahvataulu kasvaa täsmälleen kuten ennen: kahva lohkaistaan vain, kun lista on tyhjä ja edellisestä keruusta on alle 256 varausta | +6 | ks. taulukko: 56 → 15 keruuta, kun 2 000 alkion lista on kuollut |
| Ankkuri `RES_ANCHOR` | Nollasivun osoite `RESERVED_HEAD − H_NEXT` luettuna kahvana: "ensimmäistä edeltävä kahva" ja tyhjän listan häntä. `_handle_take`, `_relink_to_tail` ja `gc_sweep` kirjoittavat jokaisen linkin edeltäjän kautta ilman pään tai tyhjän listan erikoistapausta | — | `_handle_take` 109 → 95 sykliä |
| `_relink_to_tail` | kävely ankkurista, loppu on `_handle_take`n lisäys (`_ht_append`) | 131 → 57 | 44 → 28 sykliä / kahva |
| `heap_realloc` | `_heap_carve_try` pois (yksi kutsuja, joka oli jo laskenut saman tarpeen); välin tarkistukset `_heap_gap_ge`llä; uuden lohkon loppu = `GC_DEST` kopion jälkeen + delta | 256 → 178 | — |
| Ylimmän lohkon leikkaus | `NEXT_DATA` laskee `H_SIZE`n mukana: tavut ovat heti vapaat, ja lohko on yhä ylin, kun se kasvaa uudelleen (ennen: kopio) | (sisältyy) | EDITin F1 |
| `gc_sweep` (G4) | ankkuri; linkki kirjoitetaan vain roskan jälkeen | 146 → 113 | 96 → noin 55 sykliä / kahva |
| Merkinnän paikkasilmukka (G3) | `_gm_visit` auki silmukkaan, ylätavu ensin (tyhjä paikka), lehtityypit (INT, STR) ensin, offsetin alatavu Y:ssä | +26 | 95 → 66 sykliä / elävä kahva |
| `gc_compact` | pää X:ssä, `H_PTR` kirjoitetaan vain siirrettävälle lohkolle | 104 → 93 | 42 900 → 37 300 sykliä / ajo (466 kahvaa) |
| Pienet | `alloc_int_sa` / `_a` / `_ax` yhteinen talletus (−8), `gc_mark` on `task_gc_mark_all`in toinen nimi (−3), `$0A/$0B` on `GC_END`, `mem_copy_down` / `_up` / `mem_zero_w2` omaan tiedostoonsa `mem.asm` | −11 | — |

Mittaus (py65, HEAD `004e891` → tämä kierros; "keräin" = merkintä + lakaisu + tiivistys koko ajosta):

| Ohjelma | Syklit | Keräin | Keruita | Kahvahuippu |
|---|---|---|---|---|
| 1 000 väliaikaista, pieni elävä joukko | −1,4 % | 4,2 → 3,9 % | 23 → 23 | 263 → 263 |
| 1 000 elävää kokonaislukua listassa | −7,9 % | 21,7 → 15,6 % | 27 → 27 | 1 265 → 1 265 |
| 2 500 elävää kokonaislukua | −11,8 % | 32,1 → 23,4 % | 33 → 33 | 2 765 → 2 765 |
| huippu 2 000, sitten 500 elävää | −10,2 % | 14,2 → 5,0 % | 56 → 15 | 2 047 → 2 047 |
| 400 merkkijonoa listaan | −1,6 % | 4,3 → 3,2 % | 3 → 3 | 515 → 515 |
| merkkijonoroskaa, 7 tiivistystä | −2,6 % | 6,7 → 5,0 % | 55 → 53 | 466 → 466 |

Laskettu ja jätetty tekemättä:

- **Yhteinen `heap_gap`-apurutiini** (`MEM`, käynnistysbanneri, `_heap_gap_ge`): −7 tavua, mutta +18 sykliä jokaiseen datavaraukseen; ilman `_heap_gap_ge`tä +1 tavu. Kopioita on enää kolme (ennen viisi).
- **`ALLOC_GC_TRIED`in poisto** ja **`mem_copy_up`in tiukempi silmukka** (2 sykliä / tavu, yksi kutsuja): ei mitattavaa hyötyä.

### J2 — Elävään joukkoon skaalautuva keruujakso (ei tehty; päätös 2026-12-24: kirjataan)

- **Nyt:** kun elävä joukko vain kasvaa, vapaalista on tyhjä joka kerta kun keruu erääntyy, joten J1 ei auta ja keruu ajetaan 256 varauksen välein. Yksi ajo maksaa 66 sykliä / elävä kahva (merkintä) + 55 sykliä / kahva (lakaisu), eli varausta kohti noin 55 + 121 · L / 256 sykliä: L = 1 000 → noin 530, L = 2 500 → noin 1 240 (mitattu: keräin 15,6 % ja 23,4 % ajasta).
- **Idea:** lakaisu laskee eloonjääneet (16-bittinen laskuri) ja asettaa seuraavan jakson, esimerkiksi 256 + L/2. `GC_COUNTER`ista tulee sana.
- **Arvio:** L = 2 500, jakso 1 506: noin 250 sykliä / varaus (nyt 1 240) eli keräin noin 6 % ajasta. Koko +20 tavua.
- **Hinta:** kahvataulun jousto on jakson pituinen: 256 kahvaa (2 kt) → L/2 kahvaa (2 500 elävällä 10 kt), ja taulu ei kutistu (J3). Jakso 256 + L/4 puolittaa jouston (5 kt) ja antaa noin 400 sykliä / varaus.
- **Riski:** keski — muuttaa muistinkäyttöä juuri niissä ohjelmissa, joissa muisti on jo tiukalla. Kannattaa tehdä yhdessä J3:n kanssa tai sen jälkeen.

### J3 — Kahvataulun leikkaus (ei tehty; vaatii suunnittelun)

- **Nyt:** `NEXT_HANDLE` liikkuu vain alaspäin. 3 000 luvun lista jättää 24 kt kahvatauluksi uudelleenkäynnistykseen asti, vaikka lista kuolisi: iso teksti ei enää mahdu. Jaksollinen keruu (ja J2:n hinta) on olemassa vain tämän takia.
- **Idea:** `gc_collect`issa (vain muistin loppuessa ja `MEM()`issä) lakaisun jälkeen taulu käydään läpi osoitejärjestyksessä `NEXT_HANDLE`sta ylöspäin: alun vapaat kahvat palautetaan välille (`NEXT_HANDLE` nousee), loput vapaat ketjutetaan vapaalistaksi niin, että ylin osoite otetaan ensin. Tarvitaan (1) vapaan kahvan tunniste — lakaisu kirjoittaa `H_TYPE` = 0 —, (2) taulun yläpään osoite soluun (nyt `task_boot0` vain vähentää tehtäväalueen), (3) jaksollisen lakaisun vapaalista vanhin ensin: nyt lista on LIFO, joten ison rakenteen kuoltua seuraavat pitkäikäiset oliot saavat *alimmat* osoitteet ja lukitsevat taulun alapään. J1:n jälkeen jaksollinen lakaisu alkaa aina tyhjästä vapaalistasta, joten lisäys listan loppuun riittää.
- **Rajoitus:** kahvaa ei voi siirtää (osoite on olion identiteetti; RS:n lisäksi osoitteita on W-rekistereissä ja FS:llä, jota keräin ei käy läpi), joten yksi elävä kahva taulun alapäässä lukitsee kaiken sen yläpuolella. Hyöty on mitattava oikeilla ohjelmilla ennen kuin tavut käytetään.
- **Arvio:** 60–80 tavua, +8 sykliä / vapautettu kahva lakaisussa.

### Avoimet vanhat: G1 ja G2

Säiliöön laskeutuminen maksaa yhä noin 540 sykliä (G1, G2 yllä). Merkitystä vasta, kun elossa on satoja pieniä dictejä tai listoja.

## K — Laiskojen kohteiden kierros (`assign.asm`; 2026-12-24)

Katselmointi ja korjaukset samana päivänä. Ydin 21 006 → 20 842 tavua (**−164**; `assign.asm` 596 → 489, loput parserista, `scope.asm`ista ja `TYPE_NAME`-paikkauksista), `make profile`n 13 vanhaa ohjelmaa −0,6 … −2,9 %, uusi `target`-ohjelma −19,6 % (kehykset 906 → 6), 4 009 testiä (102 uutta, joista 101 tiedostossa `tests/test_assign_round.py`).

### Virheet (kaikki varmistettu py65:ssä ennen korjausta)

| Syöte | Ennen | Nyt | Syy |
|---|---|---|---|
| `A,B=[0]*258`, `()=[0]*256` | meni läpi | `ERR_ARITY` | pituuksista verrattiin vain alatavu; nyt sanoina |
| `B,C=2,3` → `GLOBALS().KEYS()[0]`, `FOR K,V IN GLOBALS()` | avaimen paikalla muuttujan arvo; `PRINT GLOBALS()` → `['A':1,B:2,C:3]`; `SAVE(GLOBALS())` ei onnistunut | avain on merkkijono | `assign` vei `TYPE_NAME`-kohteen sellaisenaan dictin avaimeksi, ja `eval` luki sen läpi uudelleen. Nyt uusi nimi saa oman `TYPE_STR`-kopion (`_as_new`: `str_part` + `dict_ins_x` haun jättämään paikkaan) |
| `"X"=5`, `FOR "X" IN L` | sitoi X:n | `ERR_TYPE` | `TYPE_STR` kelpasi kohteeksi |
| yli 127 kohteen kuvio | indeksi kiersi ympäri (`asl / tay`) | toimii 255:een asti | alkiot `array_at_w`:llä |

Alavirran paikkaukset tallennetulle `TYPE_NAME`-avaimelle poistuivat: `dict_find` (−4 t), `val_str` (−4), `render` (−4), `type_class` (−6).

### Tehty

| Kohta | Muutos | Tavut |
|---|---|---|
| `alloc_ref` / `alloc_sub` | `tuple_from_rs` toisella tyypillä (`seq_from_rs`); kehys ja turha `rs_push(RV)` pois | 52 → 10 |
| `eval` kehyksetön | nimi = `scope_find` suoraan tavuista, REF = `dict_proto`, SUB putoaa `sub_read`iin; laiska tuple: indeksi (tavu) HW-pinossa, tuple RS:llä, alkiot `array_at_w` / `tuple_set_leaf` / `eval_rv` | 175 → 124 |
| `eval_top` | pakottaa RS:n päällimmäisen paikallaan: viisi kutsujaa (`_infix_lhs`, `led_is`, `led_lbrack`, `led_dot`, `_llp_framed`) teki `jsr eval` + `rs_push(RV)`. Arvopolku laskettuna noin 60 sykliä (ennen pop + testi + push noin 155) | +34, kutsujista −15 |
| `assign` kehyksetön, `assign_x` pois | nimi: `name_find` → `dict_put_rs` tai `_as_new`; REF / SUB: purku RS:lle ja `sub_write`; kuvio: indeksi HW-pinossa, sisäkkäinen kuvio on `assign` itse. Kehyksellinen `scope_set` (ainoa kutsuja) pois | 203 → 196, `scope.asm` −6 |
| `sub_write` | säiliö `rs_peek_at_w0`:lla, arvo luetaan suoraan W1:een; palauttaa W0 = arvo kuten `dict_set_x` → `led_lbrack`in pha/pla-pari (12 t) ja `_assign_store`n `rv_to_w0` pois | 56 → 44 |
| `_pair_unpack` | neljän tavun kopiosilmukka | 25 → 14 |
| `str_char` (`str.asm`) | merkkijonon indeksointi oli kahdesti (`sub_read`, `FOR C IN S`) | 44 → 26 |

Sopimus: `eval` (laiskalle kahvalle), `assign`, `sub_read`, `sub_write` sotkevat W0..W3 / B0..B6 ja pitävät B7:n. Mikään kutsuja ei pitänyt rekistereitä niiden yli; `_assign_rv` saa arvon W0:sta.

### Mittaus (py65; lauseen hinta sykleinä, silmukan runko vähennettynä)

| Lause | Ennen | Nyt | Muutos | Kehyksiä |
|---|---|---|---|---|
| `L[2]+=1` | 9 851 | 7 439 | −24 % | 3 → 0 |
| `D["A"]+=1` | 10 587 | 8 180 | −23 % | 3 → 0 |
| `O.V+=1` | 10 808 | 8 408 | −22 % | 3 → 0 |
| `A,B=B,A` | 17 732 | 12 505 | −29 % | 6 → 0 |
| `A,B=T` | 10 471 | 7 840 | −25 % | 3 → 0 |
| `T=A,B` | 9 963 | 7 377 | −26 % | 3 → 0 |
| `FOR L[0] IN M` (kierros, yli `FOR X IN M`:n) | 1 223 | 425 | −65 % | 1 → 0 |

`make profile`: `attr` −2,9 %, `vars` −2,7 %, `sub` −2,7 %, `call0` −1,8 %, `loop` / `func` / `call2` / `names` −1,7 %, `member` −1,6 %, `bcall` −1,5 %, `strm` −1,3 %, `render` −0,9 %, `count` −0,6 % — näissä vaikuttaa lähinnä `eval_top`. Profiloijassa on nyt 14. ohjelma `target` (`L[2]+=I`, `O.V+=1`, `A,B=B,A+B`, `T=A,L[0]`), koska vanhat 13 eivät käyneet näillä poluilla lainkaan.

### Jätetty

- **Laiskan tuplen myöhäinen luku**: `T = X, F()` lukee X:n vasta, kun koko lista on jäsennetty (F:n jälkeen); `[X, F()]` lukee heti. Seuraa siitä, että pilkkulistan alkio voi olla kohde. Dokumentoitu (README, ARCHITECTURE.md), ei korjattu: yksipäästöinen parseri ei tiedä pilkun kohdalla, seuraako `=`.
- **`c[i] op= e` ilman `TYPE_SUB`-oliota** (parserissa kuten `NAME op= e`): säästäisi yhden 14 tavun roskaolion ja noin 300 sykliä lausetta kohden, maksaisi noin 30 tavua `led_lbrack`issa. Ei tehty.
- **`_as_new`n ja `nud_name`n `_nn_as_new`n yhteinen häntä** (noin 12 t): `_nn_as_set` päättyy `_assign_rv`:hen, joten jakaminen vaatisi paikan välittämisen muuten kuin HW-pinossa.

## L — Pienten lukujen jälkeen (2026-12-25)

Pienet luvut (`PLANS/small-ints.md`) kasvattivat ydintä 458 tavua (20 587 → 21 045) ja nopeuttivat `make profile`n kaikkia ohjelmia 2,8–13,6 %. Kasvu rutiineittain: `val_cmp` +111, `int_add` + `int_sub` +76, `int_load_a/b` +56, luvun tekijät (`alloc_int_*`) noin +49, `int_index_w1_b5b6` +37, tyypinluku +31, `arg_int_x` noin +30, `disk.asm` +23, `int_to_unsigned_byte_W0` +18, `led_plus` + `num_pair` +18, staattiset −16.

### L1 — `val_cmp`in sekamuotopolku pois (mitattu, ei tehty)

Pieni luku leveää vastaan puretaan nyt `VC_TMP`:hen (`_vc_unpack`) ja verrataan ilman kehystä. Ilman polkua pari putoaa kehystettyyn runkoon (`_vc_framed` → `_vc_num` → `int_load_a/b`), joka osaa jo molemmat muodot, joten muutos on toiminnallisesti turvallinen. Kokeiltu työpuun kopiossa: ydin **−52 t** (ei 60, kuten ensin arvioitiin), vertailu-, pienluku-, dict- ja operaattoritestit (746) läpi; koko sarjaa ei ajettu.

| `val_cmp`, sykliä | Nyt | Ilman polkua |
|---|---|---|
| pieni – pieni | 151 | 151 |
| leveä – leveä | 207 | 202 |
| pieni – leveä | 229–271 | 1 255–1 299 |
| pieni – sama arvo kahvassa | 292 | 1 307 |

| Ohjelma (py65, sykliä) | Nyt | Ilman polkua | Muutos |
|---|---|---|---|
| `FOR I=1 TO 20000`, 300 kierrosta | 3 530 561 | 3 840 140 | +8,8 % |
| `WHILE I<20000`, 300 kierrosta | 4 051 331 | 4 358 818 | +7,6 % |
| `IF I==65535` silmukassa, 300 kierrosta | 2 828 721 | 3 138 312 | +10,9 % |
| `7 IN L`, listassa neljä leveää lukua, 100 kertaa | 1 385 532 | 1 797 780 | +29,8 % |
| dict leveillä avaimilla, haku pienellä avaimella | 1 351 407 | 1 562 748 | +15,6 % |
| dict leveillä avaimilla, haku leveällä avaimella | 1 415 251 | 1 416 714 | +0,1 % |

Samat silmukat pienellä rajalla (10000) ja `make profile`n 14 ohjelmaa eivät muutu (±0,1 %). Hinta osuu aina, kun toinen luku on välillä ±16383 ja toinen sen ulkopuolella: silmukka isoon rajaan (kunnes laskuri itse ylittää rajan), vertailu osoitteeseen tai vakioon kuten 53280, pienen luvun haku leveiden joukosta. Suositus: polku pidetään; 52 tavua on 0,14 % keosta.

### L2 — Esitysmuodon vaihtoehdot (analysoitu, ei tehty)

Kaikki luvut ovat arvioita koodin lukemisesta; mitään ei ole käännetty.

- **Rajamalli** (jokainen sana rajan B alla on luku). Säästö 20–40 t. Raja `$8000`: sama lukualue, mutta kahvataululle tulee katto (tekstitilassa noin 3 290 kahvaa, grafiikkatilassa noin 2 140), staattiset oliot pitää siirtää RAMiin rajan yläpuolelle. Raja ytimen alla (esim. `$5000`): ei kattoa, mutta lukualue noin ±10 000, ja esitysmuoto, levyformaatti ja plugin-ABI sitoutuvat muistikartan vakioon. Parempi: alatavu on arvon alatavu, vertailu etumerkitön. Huonompi: `+` ja `-` tarvitsevat erillisen aluetestin (noin 8 t kumpikin), sana 0 pitää rajata pois.
- **Peilikuva** (pariton = kahva parittomassa osoitteessa, parillinen = luku `2n`). Säästö 6–10 t ja 2 sykliä per `+` / `-` (`eor #1` ja `ora #1` pois, `sec / rol` → `asl`); purku ei muutu. Nollattu muisti olisi kelvollinen arvo ja keräimelle riittäisi yksi testi. Hinta: kokonaisluku 0 olisi sana `$0000`, joka nyt tarkoittaa tyhjää — levyformaatin REF 0 pitäisi koodata uudelleen ja jokainen nollatesti käydä läpi (läpikäyntiä ei ole tehty).
- **Vain ei-negatiiviset pienet luvut** (0…32767, ei etumerkin laajennusta). Säästö noin 40 t ja muutama sykli per purku. Hinta: jokainen negatiivinen luku on 8 tavun kahva ja varaus — silmukassa oleva `-1`-literaali varaisi joka kierroksella (lähde luetaan uudelleen), nollan alle menevä erotus kulkisi pitkää polkua, `CMP`in −1 (`alloc_int_sa`) varaisi, ja `-1 IS -1` olisi `FALSE`, vaikka `1 IS 1` on `TRUE`.

## M — Kahvan koko ja avainten jakaminen (analysoitu 2026-12-25, ei tehty)

Kaksi tapaa pienentää pienistä olioista koostuvaa kekoa. Mitään ei ole käännetty eikä kokeiltu: tavu- ja sykliarviot ovat koodin lukemisesta. Mitattu on vain lähtötilanne — elävät oliot tiivistyksen lopussa (`_gcc_done`, varattujen lista käveltynä) commitin `7e5c04c` käännöksessä py65:ssä (ydin 21 045 tavua, keko alkaa `$5A34`). Jokainen kuorma päättyy `X = MEM()`iin.

| Kuorma | Eläviä kahvoja | Taulun koko | Elävät tavut (kahvat + data) | Tavua / olio |
|---|---|---|---|---|
| `master.admiral` (`M.NEW()`) | 15 | 22 | 1 189 | 79 |
| `asm.admiral` ilman kommentteja + yksi `A.GO(...)` | 130 | 426 | 5 263 | 40 |
| 500 lyhyttä merkkijonoa (`L.APPEND("N"+STR(I))`) | 504 | 657 | 7 972 | 15,8 |
| 500 kahden alkion tuplea (`L.APPEND((I,I+1))`) | 504 | 624 | 8 082 | 16,0 |
| 150 tietuetta (`L.APPEND(["NAME":"P"+STR(I),"X":I,"Y":I*2])`) | 754 | 805 | 11 860 | 15,7 |
| 500 leveää lukua (`L.APPEND(100000+I)`) | 504 | 624 | 5 082 | 10,1 |

Kaksi havaintoa taulukosta: pienistä olioista koostuvassa keossa olio on noin 16 tavua, josta kahva on puolet; ja tietuekuorman 602 merkkijonosta 450 on samojen kolmen avaimen kopioita (150 × (14 + 11 + 11) = 5 400 tavua 11 860:stä).

### M1 — Kahva 8 → 6 tavuun (`H_NEXT` pois)

- **Nyt:** `H_NEXT` ketjuttaa vapaalistan ja varattujen listan. Varattujen listaa lukevat `gc_sweep`, `gc_compact`, `render_unflag_all` ja `_relink_to_tail`; vain tiivistys tarvitsee sen *järjestyksen* (`H_PTR` nouseva).
- **Idea:**
  - Vapaalistan linkki `H_PTR`iin (vapaalla kahvalla ei ole lohkoa); vapaan kahvan tunniste `H_TYPE` = 0.
  - Lakaisu ja `render_unflag_all` käyvät taulun osoitejärjestyksessä 6 tavun askelin. Jaksollinen keruu ajetaan vain vapaalistan ollessa tyhjä (J1), jolloin taulu = varatut, eli kahvoja ei käydä enempää kuin nyt. Tarvitaan taulun yläpään osoite soluun (`task_boot0` vain vähentää tehtäväalueen).
  - Tiivistys kahdella läpikäynnillä: (1) taulu — jokaisen elävän lohkollisen kahvan `O_LEN` vaihdetaan kahvan osoitteeseen, `O_LEN` talteen `H_PTR`iin; (2) datakeko `HEAP_BASE` … `NEXT_DATA` — lohkon ensimmäinen sana ≥ `NEXT_HANDLE` on kahva (koko `H_SIZE`stä; siirto, `O_LEN` takaisin, `H_PTR` = uusi paikka), pienempi sana on aukon koko. Sekaannusta ei voi tulla: aukko on aina pienempi kuin `NEXT_HANDLE − HEAP_BASE`.
  - Jokainen kuollut lohko alkaa koollaan: `gc_sweep` kirjoittaa sen vapauttaessaan kahvan, `heap_realloc` hitaalla polulla hylätyn lohkon alkuun ja leikatun hännän alkuun. Yhden tavun häntää ei leikata (merkki ei mahdu).
- **Arvio (muisti):** 2 tavua taulun paikkaa kohti — ei elävää kahvaa kohti, koska taulu ei kutistu: `asm` 852 t (elävistä 260 t = 4,9 %), `master` 2,5 %, pienten olioiden kuormat 12,5–12,7 %, leveät luvut 19,8 %. Täyteen 36 kt:n kekoon mahtuu noin 2 260 kuudentoista tavun oliota, 6 tavun kahvalla noin 2 580. Float 15 → 13 tavua.
- **Arvio (koko ja nopeus):** ydin noin ±50 t — pois `_relink_to_tail`, hännän ylläpito `_handle_take`ssa ja `RES_ANCHOR`, 14 staattista kahvaa 2 t lyhyempiä; tilalle taulun askellus, aukkomerkit ja tiivistyksen ensimmäinen läpikäynti. `_handle_take` noin 95 → 60 sykliä. B2 (`_relink_to_tail`in kävely) poistuu kokonaan. Tiivistys saa yhden taululäpikäynnin lisää (vain muistin loppuessa ja `MEM()`issä).
- **Hinta:**
  - Uusi kantava sääntö "datakeko on käveltävissä" (jokainen aukko merkitty) korvaa säännön "lista on `H_PTR`-järjestyksessä". Virhe näkyy vasta seuraavassa tiivistyksessä: testeihin keon kävelevä tarkistin, jota ajetaan laajasti.
  - Testit: 30 tiedostoa viittaa kahvan asetteluun, 9 määrittelee vakiot itse; `test_reserved_list.py`, `test_gc_sweep.py` ja osa `test_alloc_round.py`:stä kirjoitetaan uudelleen. Työn suurin osa.
  - Plugin-ABI: `plugins/edit.asm` ja `plugins/sort.asm` lukevat `H_TYPE`n suoraan, joten siirtymä 6 → 4 rikkoo vanhoilla levyillä olevat pluginit (uudelleenkäännös riittää).
- **Kytkökset:**
  - **J3** tarvitsee samat kolme pohjatyötä (vapaan kahvan tunniste, taulun yläpään solu, taulun läpikäynti) ja auttaa `asm`in kaltaisessa tapauksessa enemmän: taulussa on 296 kuollutta paikkaa eli 2,4 kt. Tehdään samassa kierroksessa tai ei ollenkaan.
  - **Float kahvan sisään** (8 tavun kahva ilman `H_NEXT`iä, float 15 → 8) ja 6 tavun kahva sulkevat toisensa pois: 5 tavun float ei mahdu neljään. Poikkeus: tyyppi ja liput yhteen tavuun (14 tyyppiä + 3 lippua mahtuvat), jolloin float mahtuu 6 tavun kahvaan — mutta jokainen tyypinluku tarvitsee maskin.
  - `PLANS/small-ints.md`n huomio "säästää vain kahvallisista luvuista" on liian kapea: säästö koskee jokaista oliota.
  - M2 poistaa juuri niitä pieniä merkkijonoja, joista tämä säästäisi eniten: hyödyt menevät osin päällekkäin.
- **Riski:** keski–suuri (keräimen ydin ja koko testisarjan asetteluoletukset).

### M2 — Avainmerkkijonojen jakaminen

- **Nyt:** jokainen uusi dictin merkintä saa oman avainmerkkijononsa (8 + 2 + pituus tavua). Kopiot syntyvät kolmessa paikassa:
  - nimen ensimmäinen sidonta — `NAME = expr`, `obj.NAME = expr`: `dict_find` hakee nimen lähdetekstin tavuina ja hudin jälkeen `_span_str` tekee siitä merkkijonon (`_nn_as_new`, parser.asm); kuviot ja `FOR`-kohteet `_as_new`issa (assign.asm);
  - avainsana-argumentit — jokainen kutsu `F(A=1, B=2)` tekee nimistä uudet merkkijonot (`lexer_get_token_as_string`, `_llp_s_have_name`);
  - dict-literaali ja `D[K] = V` — avain on lauseke, joten merkkijono on jo varattu, kun se tulee `dict_set_x`:ään.

  Kahdessa ensimmäisessä nimi on vielä tavuina, joten jakaminen säästää koko varauksen (ja sen osuuden keruusta); kolmannessa vain muistin — tilapäinen kopio jää roskaksi. Merkkijonot ovat muuttumattomia (`sub_write` ottaa vain listan ja dictin), joten jaettu avain näkyy ohjelmalle vain `IS`-vertailussa.
- **Vaihtoehdot, halvimmasta alkaen:**
  1. **Prototyypin avain.** `obj.NAME = expr`n hudin jälkeen haku `^`-ketjusta (`dict_chain`, tavuilla); osumasta avainkahva `_span_str`in sijaan. Ei muistia, ei keräimen muutosta, noin 20–30 t. Auttaa vain olioita, joiden prototyypissä kenttä on.
  2. **Luovuttajadict.** Yksi solu muistaa dictin, joka sai viimeksi uuden merkkijonoavaimen; uusi avain haetaan ensin sieltä. Solu nollataan `gc_mark`issa. Heiluu, kun funktiokutsut ja tietueet vuorottelevat.
  3. **Atomitaulu, joka tyhjennetään keruun jälkeen.** Tavallinen dict `KROOTS`-paikassa, avaimena merkkijono. `gc_mark` asettaa lipun, seuraava haku nollaa `O_LEN`in (laiskasti, koska taulun oma kasvu voi käynnistää keruun kesken lisäyksen). Noin 10 t keräimeen, mutta jokainen keruujakso tekee käytössä olevista avaimista uuden kopion ja jakson ensimmäinen käyttö on aina huti.
  4. **Heikko atomitaulu.** Taulu ei ole juuri (sen kahva merkitään käsin); merkinnän ja lakaisun välissä karsitaan merkinnät, joiden avaimella ei ole `FLAG_MARKED`ia. Tarkka, noin 40–50 t ja noin 30 sykliä / atomi / keruu. Karsinta siirtää merkintöjä, joten hutipolun järjestys on: haku tavuilla → tila yhdelle merkinnälle → merkkijonon varaus → haku uudestaan → lisäys.
  5. **Kiertävä lista, N viimeistä (esim. 20).** Kiinteä alue juurina: `$033C-$0376` on vapaa (59 t), merkintä yhdellä `gc_mark_rs_range`-kutsulla, nollaus `task_init`issä. Poisto on ylikirjoitus, joten heikkoa viittausta, karsintaa, taulun kasvua tai lisäyskohdan ylläpitoa ei ole; lista pitää elossa enintään N merkkijonoa. Heikkoudet: haku on lineaarinen (noin 45 sykliä / hylätty paikka, huti lähes 1 000 sykliä — korvattava varaus on noin 400 + osuus keruusta), ja kun aktiivisia nimiä on enemmän kuin paikkoja, osumat putoavat nollaan (silmukka, joka sitoo vuorotellen N + 1 nimeä: haettava on aina juuri pudonnut). Aktiivinen joukko = tietueen avaimet + kaikkien silmukassa kutsuttujen funktioiden paikalliset ja argumenttinimet.
  6. **Hajautettu paikka.** Sama kiinteä, juurena pidetty alue, mutta paikka lasketaan nimestä: esimerkiksi (ensimmäinen merkki + 2 × viimeinen + pituus) mod 16 tai 32 — ei pelkkä XOR, jolla yhden merkin nimet osuvat kaikki samaan paikkaan. Yksi vertailu, noin 100 sykliä osumalle ja hudille; huti ylikirjoittaa paikan. Ylikuormassa vain törmäävät nimet menettävät jaon. 32 paikkaa on 64 t (viisi enemmän kuin vapaassa alueessa: 16 paikkaa, tai lista keossa).
  7. **Jaettu avainvektori** (tietueet jakavat avainrivin, tallettavat vain arvot). Säästäisi eniten, mutta ei sovi litteään, avaimen mukaan lajiteltuun dictiin. Ei realistinen.
- **Käyttö (3–6):** tavupoluilla haku ennen `_span_str`iä / `lexer_get_token_as_string`ia; `dict_set_x`n hudissa merkkijonoavaimelle sama haku sen tavuilla, osuma korvaa tuodun avaimen. Vain lyhyet avaimet (esim. ≤ 16 t).
- **Arvio:** tietuekuormassa 450 kopiosta jää kourallinen: elävä joukko noin 11,9 → 6,6 kt. `SAVE` kirjoittaa jaetun avaimen yhtenä tietueena ja viittauksina, joten tietuelistojen tiedostot pienenevät ja `LOAD` palauttaa jaon. Koko 60–100 t vaihtoehdosta riippuen.
- **Suositus:** jos tehdään, vaihtoehto 6 ensin — ainoa, joka on todennäköisesti nopeampi kuin nykyinen varaus myös pienessä keossa. Vaihtoehto 5 on ennustettavampi, mutta maksaa jokaisesta hausta.
- **Mitattava ennen päätöstä:** tietuekuorma (muisti) ja `make profile`n `func`, `call2`, `names` (nopeus); kuinka suuri osa oikeiden ohjelmien avaimista tulee literaaleina eikä laskettuina merkkijonoina.
- **Avoin:** alue on yhteinen molemmille tehtäville. Vaihto tapahtuu vain lauserajalla, joten haku ja kirjoitus eivät katkea kesken — tätä ei ole tarkistettu koodista.
- **Riski:** pieni (5, 6) – keski (4: keräimen sisäosat).
