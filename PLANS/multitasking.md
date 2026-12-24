# N taskia: statement-tason preemptio + Admiral-shell

> **Korvattu 2026-12-24 kahden shellin mallilla.** Taskeja on aina tasan
> kaksi, molemmat tasa-arvoisia shellejä omalla konsolillaan, ja task 1
> luodaan bootissa (`task_boot1`). `SPAWN`, `YIELD`, `SEND`, `RECV`, `KILL`,
> `TASKS`, `EXIT` ja `CONSOLE` on poistettu; jäljellä on vain `SLEEP`.
> Statement-tason preemptio (luku 0) ja kontekstin määrittely pätevät
> edelleen; slotit, kanavat, taskin luonti ja lopetus sekä konsolin omistajuus
> eivät. Nykytila: `ARCHITECTURE.md` (Tasks, Consoles, Stacks and the task
> area).

Tila: luonnos (2026-09-01), muokataan. Edeltäjät: `PLANS/ui-primitives.md`
(WM), `PLANS/edit-plugin.md` (plugin-ABI). Riippuvuusjärjestys:
WM → `EXEC` + SHELL → taskit.

## 0. Perusrajaus: statement-tason preemptio, ei käskytason

Tulkin ZP-tila sisältää raakoja osoittimia heap-payloadeihin (`W2`-derefit,
`LEX_PTR/LEX_END`). Mielivaltaisessa kohdassa keskeytetyn taskin osoittimet
roikkuvat heti, kun toinen task allokoi ja GC kompaktoi. Statement-rajalla
elävä tila on FS/RS-pinoissa (GC-juurrettuja handleja) ja lexer-tila
palautettavissa `LEX_SRC_HANDLE`n kautta. Siksi:

- **Ajastin-IRQ asettaa vain lipun** (`SWITCH_PENDING`).
- **`parser_stmt`-raja tarkistaa lipun** ja kutsuu `task_switch`in (~15 t
  tarkistus statementtia kohti).
- Käyttäjäsilmukat ovat statementtejä → pitkät ohjelmat vaihtuvat
  sulavasti. Yksittäinen pitkä builtin (esim. ison listan SORT) ei
  keskeydy — hyväksytään.

## 1. Pinot ja task-lohko (päivitetty 2026-11-01)

**Päähavainto:** `FSP`/`RSP` ovat ZP-osoittimia — pinot voivat asua missä
tahansa, kunhan kiinteät `FS_*`/`RS_*`-vakiot (init, GC-kävely,
NMI-näyttö) muuttuvat per-task-arvoiksi. Kysymys on vain *mistä* taskin
muisti otetaan. Kolme vaihtoehtoa on arvioitu:

| | Kiinteä task-alue (nykytila, $9800-$A46F) | Pinnattu lohko data-heapissa | **Lohko handle-päästä** |
|---|---|---|---|
| Hinta yksitaskikäytössä | 3,1 KB aina | 0 | 0 |
| Kompaktorimuutos | ei | `FLAG_PINNED`-ohitus takaisin (248ebeb) | **ei** |
| Fragmentaatio | ei | reikä pinnatun alle kunnes task kuolee | **ei** (vakiokoko + vapaalista) |
| Taskimäärän raja | 4, osoitekartta | muisti | muisti |
| Pinot/task 1..N | 256+256 | vapaa | vakio, esim. 512+512 |

Kiinteä alue maksaa 3,1 KB silloinkin kun taskeja ei ole. Pinnaus toisi
takaisin juuri sen kompaktorin erikoistapauksen, joka PIC-työssä
poistettiin, ja jättäisi pinnatun lohkon alle käyttökelvottoman reiän.
Liikkuva lohko ei tule kyseeseen: FS-kehykset sisältävät absoluuttiset
`target_RSP`/`target_FSP`/caller-`FP`-arvot, pluginien `SB` osoittaa
FS-lokaaleihin, ja kehyksiin talletettuja W-rekistereitä ei ole auditoitu
pino-osoitteiden varalta.

### 1.1 Valittu malli: task-lohkot carvataan `NEXT_HANDLE`:sta alaspäin

Heapissa on alue, jota kompaktori ei koskaan koske: handle-taulun pää.
`gc_compact` siirtää vain data-alueen lohkoja (`HEAP_BASE`..`NEXT_DATA`);
kaikki `NEXT_HANDLE`:n yläpuolella pysyy paikallaan ilman lippua tai
erikoistapausta. Varmistettu 2026-11-01: mikään ei kävele handle-taulua
osoitealueena — `gc_sweep` kulkee RESERVED-listaa, vapaat handlet tulevat
`FREE_HEAD`-listasta, `NEXT_HANDLE` on pelkkä bump-osoitin
(`alloc_carve_new`, `aii_carve`). Task-lohko handlejen välissä on GC:lle
näkymätön.

- **Carve.** `SPAWN` ottaa lohkon ensin task-vapaalistalta; jos se on
  tyhjä, tarkistaa `NEXT_HANDLE - NEXT_DATA >= TASK_BLOCK_SIZE` (sama
  tarkistus kuin `alloc_carve_new`), kutsuu tarvittaessa `gc_collect`in
  kerran ja panikoi sitten `ERR_OOM`; muuten `NEXT_HANDLE -=
  TASK_BLOCK_SIZE` ja lohko = uusi `NEXT_HANDLE`. OOM-invariantti
  `NEXT_HANDLE >= NEXT_DATA` säilyy sellaisenaan, ja `MEM()` näyttää
  lohkot kulutettuna ilman muutosta.
- **Ei handlea.** Lohko ei ole heap-olio: ei RESERVED-listalla, ei
  mark/sweep-kohde. Task-taulu pitää lohkon osoitetta (`t_blk_lo/hi`),
  ja kaikki nykyiset `t_hwbuf/t_zpsave/t_fs_end/t_rs_end/t_indent/
  t_ledit`-taulut korvautuvat `t_blk + vakio-offset`-derefeillä.
- **Vapautus.** `task_exit` linkittää lohkon task-vapaalistalle (linkki
  lohkon kahteen ensimmäiseen tavuun; FS:n pohja on vapaana ollessa
  käyttämätön). Linkitys tehdään vasta kun kohdetaskin ZP ja HW-pino on
  ladattu, eli kun kuolevan taskin pinoilla ei enää ajeta. Vakiokokoisten
  lohkojen vapaalista = ei fragmentaatiota; task-muistin kokonaismäärä on
  huippusamanaikaisuus × lohkon koko, aivan kuten handle-taulu on
  huippuelävien handlejen määrä. Carvattu task-muisti ei palaa
  data-heapiksi session aikana — sama rajoitus kuin handle-taululla.
- **GFX-konfiguraatio.** `HEAP_TOP` = $DC00 → lohkot carvataan sen alta;
  mekanismi ei muutu.
- **Rajoite.** Lohkon koko on vakio, jotta vapaalista on triviaali.
  `SPAWN(F, STACK)`-kokoparametri jää pois; kokoluokat ovat mahdollinen
  myöhempi laajennus.

### 1.2 Task 0: iso lohko bootissa, muut pienempinä ajon aikana

Task 0:n lohko carvataan **samasta päästä kuin kaikki muut** — se on vain
ensimmäinen carve, tehty bootissa ennen ensimmäistä V4'-kutsua. Sitä ei
koskaan vapauteta, joten sen koon ei tarvitse olla sama kuin
ajonaikaisten lohkojen (vapaalistalla on vain ajonaikaisia lohkoja):
task 0 saa FS 1 KB + RS 1 KB, ajonaikaiset 512+512.

Boot-järjestys (admiral.asm): `_heap_apply` → `alloc_init` (leaf, ei
pinoja) → task 0:n carve `NEXT_HANDLE -= TASK0_BLOCK_SIZE`, `t_blk[0]` =
lohko, `FSP`/`FP`/`RSP` lohkon FS/RS-päistä (korvaa `rs_init`/`fs_init`)
→ `task_init` → loput. Siitä eteenpäin task 0 kulkee samaa `t_blk +
offset`-polkua kuin muut; erikoistapauksia ei ole.

Seuraus: **`HEAP_BASE` = `kernel_end` sivulle ylöspäin pyöristettynä.**
Kernelin ja heapin välissä ei ole enää mitään kiinteää — ei $9000-rajaa,
ei task-aluetta — joten jokainen kernelistä säästetty tavu on heapia
seuraavassa buildissa, ja $8000 on tavoite, ei kynnys. Nykyisellä
kernelillä (`$8BDF` → `$8C00`) heap on `$8C00..$FFF8` miinus task 0:n
lohko (~2,5 KB huipulla) eli **+3,7 KB** nykyiseen verrattuna; kernelin
laihtuminen alle $8000:n tuo vielä +3 KB.

GFX-konfiguraatiossa `HEAP_TOP` = $DC00 ja task 0:n lohko istuu sen
alla; sama koodi.

Hinta: testit, jotka tuntevat $9000/$9400/$9800:n tai
`HEAP_DATA_START`in, lukevat jatkossa `FSP`/`RSP`/`HEAP_BASE`n bootin
jälkeen ZP:stä/staticista. Mekaaninen muutos conftestiin, ja oikea
suunta muutenkin: harness ei saa sisältää muistikarttaa.

Ajonaikaisten taskien oletus 512+512 (nyt 256+256 ≈ 11 kehystä, liian
matala funktiorekursioon). FS/RS-käyttö mitataan oikeilla ohjelmilla
(mcdemo, neuron) ennen vakioiden lukitsemista.

### 1.3 Mitä per task säilötään

Ajonaikaisen lohkon layout (`TASK_BLOCK_SIZE` = $5A0 = 1440 t; ei
sivutasausta → HW-pinon vaihto `(zp),y`-indirektiolla itsemuokkaavan
`sta TA,y`:n sijaan, osoitin laskettuna ennen `sei`:tä):

| Offset | Koko | Sisältö | Nykyinen paikka |
|---|---|---|---|
| +$000 | 512 | **FS** — V4'-kehykset (22 t), caller-pushatut ei-handle-argumentit, body-pushit, pluginien `SB`-lokaalit. Kasvaa alas; tyhjä `FSP` = +$200. Ei GC:n skannaama. | TA+$500.. (256 t) |
| +$200 | 512 | **RS** — GC-juuret (handle-osoittimia). Kasvaa alas; tyhjä `RSP` = +$400. Pohjalla `[body, scope]`. | TA+$600.. (256 t) |
| +$400 | 256 | **HW-pinon kuva** — `$0100`-sivun käytetty osa (`t_hwsp`..$FF) kopioidaan tähän vaihdossa. Sisältää JSR-paluuosoitteet (parser-rekursio) ja pha-tallennukset. | hwbuf TA+$000.. |
| +$500 | 53 (varaus 64) | **ZP-rekisteritiedosto** $02-$1F: `FSP RSP FP SB $0A/$0B LH RV W0-W3 B0-B7`; $31-$47: `RV2 SCREEN_ROW SCREEN_COL LEX_SRC_HANDLE LEX_PTR LEX_END LEX_TOKEN_START LEX_TOKEN_END LEX_TOKEN_KIND LEX_INDENT_TARGET LEX_INDENT_CURRENT CURRENT_SCOPE ROOT_SCOPE METHOD_RECEIVER`. LEX_*-osoittimet talletetaan offsetteina ja rebasataan handlesta. | zpsave TA+$400.. |
| +$540 | 17 (varaus 20) | **Lexerin sisennystila** — `indent_stack` (16) + `indent_depth`. | TA+$B00.. |
| +$554 | 71 (varaus 72) | **Rivieditori** — `repl_line_buf` (64) + 7 skalaaria: `line_len line_pos view_shift base_col prompt_last line_anchor_row hist_view`. | TA+$B50.. |
| +$59C | 2 | **Nykyinen ikkuna** — `wm_cur_h`-handle; `wm_buf`/geometria re-derivoidaan `wm_reactivate`ssa. | t_wmcur-taulu |
| +$59E | 2 | pad / vapaalistan linkki voi käyttää myös tätä | — |

Task-tauluun (kernelin staattinen, `MAX_TASKS` alkiota) jää se, minkä on
oltava luettavissa ilman lohkoa: `t_state` (0 = vapaa), `t_blk_lo/hi`,
`t_hwsp` (HW-SP vaihdossa), `t_func_lo/hi` (body-handle; myös RS-pohjalla
juurena), `t_shell_retry`. 8 t/task. Task 0:n lohkossa FS ja RS ovat
1 KB kumpikin, muu layout sama offset-taulun kautta (`t_fs_end`/`t_rs_end`
= lohko + per-task-koko; vain nämä kaksi riippuvat lohkotyypistä).

**Jaettua, ei vaihdeta:** allokaattori + GC (`$20-$30`, `GC_COUNTER
$48`), `WM_FLAGS`, `STOP_REQUESTED`, `TASK_FOCUS`, PIC-trampoliinien
`PIC_TGT` / `PIC_A`..`PIC_LO` (suoraviivaista koodia, preemptio vain
`parser_stmt`issä), komentohistorian rengas, ruutu ja WM:n ikkunalista.

### 1.4 Muutoskohdat ja arvio

| Kohde | Muutos |
|---|---|
| `defs.asm` / `stacks.asm` | `TASK_AREA_*`, `FS_*`/`RS_*`-vakiot ja `HEAP_DATA_START` pois; `TASK_BLOCK_SIZE`, `TASK0_BLOCK_SIZE` + offset-vakiot; `HEAP_BASE` = `kernel_end` pyöristettynä |
| `task.asm` | osoitetaulut → `t_blk` + offsetit (~15 käyttökohtaa); `SPAWN`: vapaalista/carve/GC-retry; `task_exit`: vapaalistalinkitys; HW-vaihto `(zp),y` kolmessa kohdassa |
| `gc.asm` | `task_gc_mark_all`: RS-alue lohkosta. Kompaktori **ei muutu** |
| `repl.asm`/`error_handler` | pinojen reset nykyisen taskin `t_blk`-arvoista, ei `FS_END`-vakioista |
| `admiral.asm` | boot-järjestys 1.2: alloc_init → task 0:n carve → pinot lohkosta; `.error`-vahti `FS_BEGIN`ille pois (kernel_end rajaa heapin, ei päinvastoin); NMI-banner laskee FS/RS-käytön `t_blk[ts_cur]`:sta ($94/$98-literaalit pois) |
| `tests/conftest.py` | `HEAP_DATA_START`/`FS_END`/`RS_END`-vakiot pois, luetaan bootin jälkeen; GFX-relokaatio $C000 pysyy; uudet testit: carve, vapaalistan uudelleenkäyttö, GC-retry SPAWNissa, suspendoidun taskin RS-juuret huipulla, kompaktointi ei koske lohkoja |

Koodibudjetti: derefit +~100 t, carve/vapaalista +~80 t, poistuvat
taulut −~60 t, `rs_init`/`fs_init` pois → netto **+100..150 t**. Muisti:
**heap +3,7 KB yksitaskikäytössä** (1.2), −1,4 KB per elävä task, ja
jokainen tuleva kernel-säästö suoraan heapiin.
Alla alkuperäinen kahden taskin vertailu taustaksi — puolitus (b) jää
degeneroituneeksi erikoistapaukseksi eikä ole enää suositus.

### Tausta: "paljonko kaksisuuntaiset stackit maksaisivat"

Kasvusuunta on leivottu koodiin kolmessa kerroksessa:

1. `stacks.asm` (368 t): kaikki `fs_push/pop/peek`- ja `rs_push/pop/peek`-
   primitiivit dekrementoivat/inkrementoivat kiinteään suuntaan
   (~15 aliohjelmaa + makrolaajennokset).
2. `preamble.asm` (334 t): V4'-kehyksen layout (22 t kehys `FP`+offset
   -osoituksella) olettaa alaspäin kasvun; peilattu kehys kääntäisi
   kaikki offsetit, myös `arg_get`-polut.
3. `gc.asm`: markkaus kävelee RS:n lineaarisesti `RSP → RS_END` ylöspäin.

Ylöspäin kasvava variantti = peilikopiot kerroksista 1–2 (~450–550 t) TAI
suuntavektorit ZP:ssä (~15 vektoria, +3 sykliä *jokaiseen* pino-operaatioon
— kuumin polku koko tulkissa) + kerroksen 3 varianti. Lisäksi jokainen
tuleva pinokoodin muutos pitäisi tehdä kahdesti.

**Vertailu:**

| Vaihtoehto | Koodi | Muisti | Pino/task |
|---|---|---|---|
| (a) Kaksisuuntaiset pinot | +450–550 t (tai +3 syk/op) | 0 | dynaaminen, yht. 1 KB |
| (b) Puolitus: eri init-arvot | **~0 t** | 0 | 512 t FS, 512 t RS |
| (c) Task B:n pinot heapin alusta | ~10 t (init) | −2 KB heap | täydet 1 KB + 1 KB |

(a) hylätään: hinta-hyötysuhde on huonoin ja riski suurin. (b) ja (c)
korvautuvat luvun 1.1 handle-pään lohkomallilla, joka on (c):n
N-yleistys ilman kiinteää varausta.

## 2. Laitteistopino — miksi suspendoitu task tarvitsee oman tilan

**Ei blokkaavien kutsujen takia**, vaan koska tulkin jatkokohta elää
natiivina rekursiona `$0100`-sivulla: rekursiivisesti laskeutuvan tulkin
JSR-ketju (`parser_stmt → expression → led → eval → parser_stmt → ...`)
peilaa Admiral-tason kutsusyvyyttä. Statement-raja on GC-turvallinen
vaihtokohta, mutta ei natiivipinon pohja — sisäkkäisen funktion tai
WHILE-rungon lauseiden välissä pinossa ovat kaikkien ulompien tasojen
kehykset, ja ne on säilytettävä kunnes task jatkaa. Blokkaava `INPUT()`
lausekkeen sisällä on vain tämän syvin erikoistapaus.

Tarve katoaisi vain, jos (a) vaihdettaisiin vain ylimmän tason
lauserajalla — jolloin pitkä ohjelma ei koskaan luovuta, preemptio katoaa
— tai (b) tulkki kirjoitettaisiin ei-rekursiiviseksi (jatkokohta
eksplisiittisesti FS:ssä; natiivipino tyhjä lauserajoilla). (b) olisi
"oikea" ratkaisu ja tekisi vaihdosta pelkän ZP+FSP/RSP-swapin, mutta se
on parserin/evalin uudelleenkirjoitus — rajattu pois.

Mitattu syvyysdata (py65, min-SP suorituksen aikana):

| Ohjelma | HW-pinoa käytössä |
|---|---|
| suora lauseke | 29 t |
| syvä lauseke `((((((1+2)*3+4)...` | 53 t |
| 5 sisäkkäistä funktiokutsua | 49 t |
| 8-tasoinen Admiral-rekursio | 81 t |

≈ 29 t pohja + 6–10 t per Admiral-sisäkkäistaso.

Kaksi toteutusta ketjun säilyttämiselle:

- **(i) puolitus**: vain 2 taskia, syvyys 128 t/task. Hylätty — lukitsee
  taskimäärän.
- **(ii) kopiointivaihto** (valittu): yksi jaettu pino; vaihdossa käytetty
  osa kopioidaan taskin puskuriin (task-lohkossa, luku 1.3) ja tulevan
  taskin ketju takaisin. Mitatuilla syvyyksillä 30–80 t → ~1–2 ms/vaihto,
  N:stä riippumaton; ei syvyysrajaa; ~128 t puskuri/task + ~40 t koodia.

`preamble`en SP-alarajavahti (~10 t): ylivuoto panikoi siististi eikä
korruptoi.

## 3. Task-tila ja vaihto

Per-task (vaihdetaan ~60–70 t save-alueeseen): `FSP RSP FP W0-W3 B0-B7 RV
RV2 LEX_* CURRENT_SCOPE METHOD_RECEIVER SCREEN_ROW/COL` + HW-`SP` + oma
ikkuna (WM-dict).

Jaettua (ei vaihdeta): allokaattori + GC (`NEXT_HANDLE NEXT_DATA FREE_HEAD
RESERVED_HEAD GC_COUNTER ALLOC_*`).

### Scope-analyysi (2026-09-01)

Faktapohja: scope-ketju kulkee `_`-parent-linkillä (`scope_get` kävelee),
funktioscopet saavat ROOT_SCOPEn vanhemmakseen, kirjoitus varjostaa
sisimpään, `error_handler` palauttaa CURRENT_SCOPEn ROOT_SCOPEsta.

| | 2: vain globaali | 3: vain prosessi | 1: globaali + prosessi |
|---|---|---|---|
| Toteutus | 0 t | **0 t** (ROOT/CURRENT_SCOPE jo vaihtolistalla) | +1 rivi (task-rootin `_` → jaettu dict; scope_get kävelee itsestään) |
| Top-level-muuttujat | törmäävät (kahden shellin `I`, `TMP`...) — killeri | eristetty | eristetty (varjostus) |
| Paniikki | resetoi jaettua | eristyy taskiin | eristyy taskiin |
| Moduulikirjastot | 1 LOAD, mutta tilalliset moduulit (esim. `A.GO()` mutatoi `ME.LBL`) ja jaettu EDIT-payload kilpailevat | **ei muutoksia**: LOAD per task, yhdenmukainen plugin-instanssisäännön kanssa | luettavissa jaetusti, mutta mutaatio viittauksen läpi (`UI.X = 5`) osuu jaettuun → vaatii konvention "vain tilattomat jaetaan" |
| Muisti | halvin | duplikaatio (UI ~100 t/task; EDIT 3,5 KB/käyttävä task — sääntö oli jo) | välissä |
| NONE-rajoite | — | — | jaetun nimen varjostus NONElla puhkaisee ketjun |

**Päätösesitys: 3 nyt.** 1 on 3:n yhteensopiva myöhempi laajennus
(`_`-linkin lisäys ei muuta olemassa olevaa koodia); jakaminen tuodaan
tarvittaessa eksplisiittisenä builtin-välitteisenä kanavana (`SYS`-dict
tai SEND/RECV), jolloin se on opt-in eikä nimihaun sivuvaikutus.
2 hylätään.

GC-muutos: mark kävelee task-taulun kaikkien taskien aktiiviset RS-alueet
(`RSP_i..RS_END_i`), ~50 t. FS ei ole GC:n skannaama ✓.

Kustannusarvio kernelissä: vaihto ~150 t, ajastinlippu ~30 t, GC ~50 t,
vahdit ~30 t, fokusreititys ~40 t, task-taulu + round-robin ~60 t,
elinkaari (`SPAWN(F [, STACK])`, `EXIT`, siivous) ~150-200 t ≈
**~550-600 t**. (WM:n päälle; osa voi
elää WM-pluginissa, mutta `task_switch`in on oltava kernelissä — sitä
kutsutaan `parser_stmt`istä.)

## 3b. WM-yhteentoimivuus (katselmus 2026-09-01)

- Taskin ZP-vaihtolistaan kuuluu myös WM:n kohdecache (BUF-osoitin, W, H,
  R, C, ikkunaindeksi). `task_switch` **re-resolvaa tulevan taskin
  kentät sen ikkunadictistä** (~30 t) — kattaa sekä toisen taskin
  aiheuttamat GC-siirrot että WINDOWS-listan muutokset suspendin aikana.
  Statement-atomisuus takaa, ettei lista/MAP muutu kesken timeslicen.
- Sääntö: vain omistajataski sulkee ikkunansa.
- Per-task-oletusikkuna: `SPAWN` luo taskille ikkunan ja sen ROOT on
  taskin oman scopen muuttuja (prosessi-scope tekee tästä luontevan).
- Fokusvaihto (C=+TAB) nostaa taskin ikkunan päällimmäiseksi
  (WINDOWS-järjestys + REFRESH). *Tehty 2026-11-03*
  (`PLANS/wm-review-fixes.md` vaihe 3: pyyntölipun arvo 2, op 7 = `WM.TOP`; RAISE on avainsana).
- **EDIT ikkunanatiiviksi tässä vaiheessa** (WM-vaiheessa se on koko
  ruudun modaali screen lockilla): (1) `SYS_SCR_ROW_W2_A` → rivin kanta
  nykyisen ikkunan puskuriin (stride W), plugin ei muutu; (2) uusi
  SYS-kysely: nykyisen kohteen W/H → EDITin ~10 geometria-immediatea
  latauksiksi (~30 t pluginissa); (3) inline-GETIN → uusi
  `SYS_KBD_GETCHAR`-slotti → kbd-yield + fokus ilmaiseksi;
  (4) **edit_grow-korjaus** — *tehty 2026-11-01*: `SYS_HEAP_REALLOC`
  (slotti 39) kasvattaa paikallaan kun puskuri on ylin ja muuten
  lohkaisee+kopioi, joten toisen taskin allokaatiot eivät enää estä
  kasvua. Pinnausta ei tullut: puskuri saa siirtyä, EDIT rebasee
  osoittimensa handlen kautta grow'n jälkeen. Nykykoodissa EDIT ei
  yieldaa lainkaan (inline-GETIN, ei parser_stmt-rajoja), joten session
  aikana kukaan muu ei allokoi eikä aja GC:tä. Kun kohta (3) tuo
  `SYS_KBD_GETCHAR`-yieldin, toisen taskin GC voi siirtää puskurin
  odotuksen aikana → EDITin on ajettava sama handle-rebase heti
  GETCHAR-paluun jälkeen. Tehtävä samassa muutoksessa kuin (3).

## 4. Blokkaavat kutsut

Kaikki syöte kulkee `kbd_getchar`-spinin kautta → siitä yield-piste:
"jos en ole fokusoitu task TAI näppäintä ei ole → `task_switch`".
Seuraukset:

- `GETC`/`INPUT`/EDIT-sessio luovuttavat automaattisesti odottaessaan
  (EDIT pollaa näppäimiä pluginin sisällä → vaihto tapahtuu sielläkin).
- Fokusvaihto hotkeyllä (esim. C=+TAB) `kbd`-polussa: vaihda fokus-task +
  `REFRESH`.
- Levy-I/O ei keskeydy (sarjaväylän ajoitus, IRQ:t maskattuna) —
  hyväksytään; vaihto odottaa.

## 5. Pluginien uudelleentulo

Task A voi olla suspendoituna *pluginin sisällä* (EDIT odottaa näppäintä).
Jos B kutsuu samaa payloadia, pluginin staattinen tila (payloadin sisällä)
menee sekaisin. Ratkaisu on ilmainen: **kukin task tekee oman
`LOAD("EDIT")`-kutsunsa** → kaksi payload-kopiota → kaksi instanssia.
Dokumentoidaan sääntönä. (Pinnausta ei enää ole: payload saa liikkua,
koska plugin osoittaa omiin tavuihinsa vain `LH`-handlen kautta —
`PLANS/pic-libraries.md`.)

## 6. Shell Admiral-koodiksi

> Toteutettu 2026-11: ks. `PLANS/admiral-shell.md` (ytimen REPL poistettu, `sh` importataan bootissa, `INPUT(prompt, hist)`, `EXEC` palauttaa arvon).

Palaset: stringit ovat kutsuttavia; `parser_exec` on olemassa
("REPL-flavored variant that reuses caller's scope" — tarkka sopimus
varmistettava). Tarvitaan:

1. `EXEC(S)`-builtin → `parser_exec` (~30 t): suorittaa S:n kutsujan
   scopessa, auto-print-semantiikalla.
2. `error_handler`-uudelleenohjaus: paniikki → resetoi *nykyisen taskin*
   pinot → tulosta virhe → käynnistä `SHELL`-globaali uudelleen (~40 t).
   Kernelin minimi-REPL jää fallbackiksi (SHELL puuttuu/rikki → nykyinen
   käytös).
3. `examples/shell.admiral`: `WHILE 1: EXEC(INPUT("] "))` + prompt +
   mahdolliset aliakset — käyttäjän muokattavissa.

Hyöty taskeille: kun shell on Admiral-koodia, kaikki suoritus kulkee
statement-rajojen läpi → kaikki on vaihdettavissa, ja taskit ovat
shell-/ohjelmainstansseja omissa ikkunoissaan (`SPAWN` shellistä).

## 7. Toteutusjärjestys

1. WM (ui-primitives v4) — taskit ilman ikkunoita sotkisivat ruudun.
2. `EXEC` + SHELL + error_handler-ohjaus — hyödyllinen yksinkin
   (muokattava shell), ja tekee vaihtopisteistä kattavia.
3. HW-pinon syvyysvahti + mittaus oikeilla ohjelmilla.
4. Task-tila, `task_switch`, ajastinlippu, GC:n kaksialuemark. *Tehty
   kiinteällä task-alueella (beb9744).*
4b. Task-lohkot handle-päästä (luku 1.1-1.4): kiinteä alue ja $9000-
   raja pois, task 0 carvataan bootissa huipusta, `SPAWN`-carve +
   vapaalista, `HEAP_BASE` = `kernel_end`. Heap +3,7 KB.
4c. SPAWN-argumentit, SEND/RECV, SLEEP (luku 9) — moniajo hyödylliseksi
   ilman WM:ää.
4d. Juurislotit + WM pluginiksi (luku 8); TST-nimitaulu ja NMI-banneri
   pois kernelistä. Tavoite: yläraja alle $8000.
5. kbd-yield + fokus + C=+TAB.

## 8. WM pluginiksi ja kernelin juurislotit (2026-11-01)

### 8.1 Miksi

Kernelin koko mitattuna commit kerrallaan (PRG-tavuja, yläraja = $0801 +
koko − 2):

| Vaihe | PRG | Yläraja |
|---|---|---|
| ebecff5 (toukokuu, ennen plugineja) | 30 685 | $7FE3 |
| e60c269 EDIT pluginiksi | 28 153 | $75FF |
| 36d1319 WM milestone 3 | 31 411 | $82B1 |
| d410ee6 moniajo valmis | 33 496 | $8AD7 |
| a390c7e heap realloc (nykytila) | 33 760 | $8BDF |

EDITin jälkeen on tullut 5,6 KB: WM +3 260 t, moniajo +1 660 t,
plugin-ABI/PIC +600 t, EXEC/SHELL/editori +420 t, realloc +100 t.
Alkuperäinen tavoite "kernel alle $8000" vaatii −3,2 KB. Moduulijako
(symbolitaulusta): parser 5 733, builtins 5 260, **wm 3 252**, lexer 2 591,
disk 1 677, array 1 636, float 1 113, task 1 028, repl 1 004, admiral 987,
alloc 965, tst_builtins 870. Kuollutta koodia ei ole (yksi viittaamaton
12 t label), makrot ovat jo JSR-muotoisia (rs_push 302 kohtaa à 3 t).
WM on ainoa yksittäinen ominaisuus, jonka paino vastaa koko vajetta.
Pienemmät säästöt (TST → litteä nimitaulu ~430 t, NMI-banneri ~300 t,
RND/HEX ~200 t) ovat yhteensä noin 1 KB eivätkä riitä yksin.

Kernelin jump table, PIC-runtime ja task-lohkot tekevät siirrosta
mahdollisen: pluginin koodi on luettavaa ja liikuteltavaa, ja sen tila on
heap-olioita (WINDOWS-lista, MAP-str, ikkunadictit), ei payloadin sisällä.

### 8.2 Jako: mikä jää kerneliin

Kernelin riippuvuudet wm.asm:ään ovat kapeat (mitattu grepillä):

| Kernelin käyttäjä | Tarvitsee | Jää kerneliin |
|---|---|---|
| screen.asm write-through | kohdecache `wm_buf wm_w wm_h wm_x0 wm_y0 wm_idx`, `wm_map_base`, `WM_FLAGS` | kohdecache + `scr_row_offset`-polut (ovat jo screen.asm:ssä) |
| screen_scroll_up | `wm_blit_window` → `wm_blit_one` (omistetut solut ruudulle) | `wm_blit_one` + `wm_find_idx_c` (~200 t) |
| gc_compact | `wm_gc_rederef` (MAP- ja CURBUF-handlesta raakaosoittimet) | kyllä (~60 t), lukee juurislotit 0 ja 1 |
| gc_mark | `wm_gc_mark_roots` | korvautuu juurislottien merkinnällä (8.3) |
| task_switch | `wm_reactivate` (ikkunadict → kohdecache) | kyllä (~150 t), lukee dictin avaimet X Y W H BUF R C |
| task_exit | `wm_task_release` (poista kuolevan taskin ikkuna WINDOWSista) | kyllä (~100 t), lukee slotin 2 |
| SPAWN | `wm_root_h` oletusikkunaksi | lukee slotin 3 |
| error_handler | `wm_panic_reset`, `wm_panic_reset_task` | kyllä (~60 t) |
| systab | `wm_screen_lock/unlock` | kyllä (12 t) |
| keyboard.asm | `wm_refresh` fokusvaihdon jälkeen | **ei** — SHELL pollaa (8.5) |

Kerneliin jää siis "kohdekerros": noin 600–650 t. Pluginiin siirtyvät
`wm_start wm_mkwin wm_border wm_interior wm_row40 wm_map_zero wm_refresh
wm_color_pass wm_use wm_args_rederef wm_dget_*/wm_dset_*` sekä builtinit
`WINDOW USE CLOSE AT REFRESH ATTR CUR` (7 TST-merkintää, ~100 t) — yhteensä
noin 2 600 t. `WGET`/`WSET` ovat ruudun suoria peek/poke-operaatioita ja
jäävät builtins.asm:ään.

Käyttö: `WM = LOAD("WM")`, `WM.WINDOW(x,y,w,h,"T")`, `WM.USE(W)` jne.
Plugin-instanssisääntö (luku 5) pätee: payload on tilaton, tila on
juurisloteissa, joten jokainen task saa ladata oman kopion ja ne
operoivat samaa ikkunajärjestelmää.

### 8.3 Juurislotit

Nykyisin `wm_gc_mark_roots` harmaa viisi kernelin staattista solua
(`wm_windows wm_map_h wm_root_h wm_cur_h wm_curbuf_h`) osoitetaulun kautta:
kernel tuntee WM:n tilan nimeltä. Pluginilla ei ole paikkaa taskeista
riippumattomalle tilalle: FS-lokaalit (`SB`) elävät kutsun ajan, scope-
muuttujat kuolevat taskin kanssa, ja `WM = NONE` shellissä vapauttaisi
MAP:n, johon kernelin kohdekerros yhä osoittaa.

Ratkaisu: kernelin staattinen taulu `KROOTS`, 8 handle-slottia (16 t).
`gc_mark` vaihe 1 harmaa jokaisen nollasta poikkeavan slotin (sama silmukka
kuin nyt, ilman osoiteindirektiota, ~20 t). Handle-rakenteet eivät liiku,
joten slotit eivät tarvitse rederefiä; slotin nollaus riittää vapauttamaan
olion seuraavassa sweepissä.

Uudet jump table -slotit (append-only ABI):

| Slotti | Sopimus |
|---|---|
| `SYS_ROOT_SET` | X = slotti, W0 = handle (0 tyhjentää) |
| `SYS_ROOT_GET` | X = slotti → RV = handle |
| `SYS_WM_ON` | tarkistaa slotit 0–3 ≠ 0, asettaa `WM_FLAGS` bit 0, kutsuu `task_set_others_root_window` |
| `SYS_WM_REACTIVATE` | ikkunadict W0 → kohdecache (sama kuin task_switchin polku); pluginin `USE` kutsuu tätä |

Slotti-indeksit ovat ABI-vakioita (`sys.inc`), koska kernelin koukut
lukevat tietyt slotit:

| # | Sisältö | Kernelin lukija |
|---|---|---|
| 0 | MAP (TYPE_STR 1000 t) | `wm_gc_rederef` → `wm_map_base`; write-through |
| 1 | CURBUF (nykyisen ikkunan BUF) | `wm_gc_rederef` → `wm_buf` |
| 2 | WINDOWS (TYPE_LIST, z-järjestys) | `wm_task_release`, `wm_blit_one` |
| 3 | ROOT (TYPE_DICT) | SPAWN-oletusikkuna, panic-reset |
| 4–7 | pluginien vapaita | — |

Per-task `wm_cur_h` pysyy task-taulussa/-lohkossa (task_switch tarvitsee
sen); se on transitiivisesti juurrutettu WINDOWS-listan kautta.

### 8.4 Pluginin tarvitsemat kernel-palvelut

WM-koodi kutsuu nyt suoraan `dict_get/dict_set/dict_alloc`,
`list_alloc/list_append/list_get/list_del/list_len`, `alloc`,
`scope_set` (ROOT-nimen sidonta), `screen_*`-primitiivejä ja
`task_set_others_root_window`. Näistä puuttuvat jump tablesta
dict- ja list-operaatiot sekä `alloc`/`scope_set`: noin 8 uutta slottia
(3 t kukin). Väri-RAM ($D800) ja `$01`-vaihto `MEM_IO`:hon ovat pluginin
omaa koodia kuten gfx-plugineissa.

### 8.5 Fokusvaihdon refresh

`kbd_getchar_spin` kutsuu `wm_refresh`iä, kun IRQ on asettanut
`WM_REFRESH_PENDING`. Pluginissa tämä hoidetaan ilman callbackia: kernel
jättää lipun, ja SHELL-silmukka (Admiral-koodia) tarkistaa sen `INPUT`in
ympärillä ja kutsuu `WM.REFRESH()`. Lipun lukemiseen `SYS_WM_PENDING`
(palauttaa ja nollaa) tai `PEEK` ABI-vakio-osoitteesta. Callback-slotti
(kernel kutsuu TYPE_CODE-handlea) jää myöhemmäksi, jos tarvetta tulee.

### 8.6 Arvio — ja toteutuma (2026-11-01, vaihe 5)

| | arvio | toteutunut |
|---|---|---|
| wm.asm pois | −3 252 | −3 252 |
| kohdekerros jää (`src/wmcore.asm`: reactivate, task_release, blit_interior, find_idx_c, rederef, panic, lock, wm_on, dget-apurit, **avainstaticit 120 t**) | +650 | +900 |
| juurislotit + SYS-slotit (20 slottia à 3 t; juurislotit kiinteässä RAMissa, ei set/get-slotteja) | +120 | +60 |
| 7 nimitaulumerkintää pois | −100 | −51 |
| NMI-banneri pois (pause + punainen reunus jää) | −300 | −228 |
| BASIC-stubin SYS-kohde, parserin 6. argumentti, task_init-nollaukset | — | +46 |
| **netto** | **≈ −2 600** | **−2 525** |

Plugin `plugins/wmcore.asm`: 2 088 t koodia; levyolio `WM` (ydin +
kääreet) 2 495 t.

Budjetti kokonaisuutena (PRG-tavuja; raja alle $8000 = 30 720):

| | | yhteensä |
|---|---|---|
| nykytila a390c7e | | 33 760 |
| task-lohkot (luku 1) | +150 | 33 910 |
| SPAWN-argumentit + SEND/RECV + SLEEP (luku 9) | +180 | 34 090 |
| WM pluginiksi | −2 600 | 31 490 |
| TST → nimitaulu | −430 | 31 060 |
| NMI-banneri pois | −300 | 30 760 |
| RND/HEX laihdutus tai DIR/RM pluginiksi | −200..−300 | ≈ 30 500 |

Toteutunut polku: 33 760 → 34 021 (lohkot, +261) → 34 554 (kanavat, +533)
→ 34 015 (nimitaulu, −539) → 33 847 (RND/HEX, −168) → **31 322** (vaihe 5,
−2 525). Yläraja $8259: tavoitteesta (< $8000, 30 720 t) jäätiin **602 t**
— ks. luvun 10 kohta 11.

Kanavat (+180) tehdään kokonaisina kernel-builtineina — ne eivät ole
oikea säästökohde — ja marginaali otetaan RND/HEX/DIR-rivistä. Koska
`HEAP_BASE` seuraa `kernel_end`iä (1.2), muutaman kymmenen tavun heitto
arviossa maksaa enintään sivun heapia, ei 3 KB:n hyppyä.

Yhden näytön Admiral toimii ilman pluginia: boot on `WM_FLAGS = 0`
(fullscreen-polku screen.asm:ssä), SPAWN antaa ikkunaksi 0, fokus ja
INPUT-yield ovat kernelissä, kursori on taskikohtainen (SCREEN_ROW/COL
ZP-tiedostossa).

## 9. Taskien välinen viestintä: SPAWN-argumentit ja kanavat

Ilman WM:ää moniajon hyöty riippuu siitä, saako taustatask tuloksensa
jonnekin. Scopet ovat taskikohtaisia (luku 3), joten tarvitaan
eksplisiittinen kanava. Mitään uutta tyyppiä ei tarvita.

### 9.1 Jaettu olio = kanava: `SPAWN(F [, ENV])`

Admiral-funktiot saavat argumenttinsa **nimettyinä** (`F(Q=Q)`;
`_llp_str_call` sitoo kwargsit uuteen scopeen), eikä builtin-polku välitä
kwargseja. Siksi SPAWNin toinen argumentti on **ENV-dict, josta tulee
taskin ROOT_SCOPE** sellaisenaan: SPAWN tekee nyt `dict_alloc`in tyhjälle
scopelle, ja jos `ENV` on annettu ja TYPE_DICT, se käytetään sen sijaan
(~20 t). Vanhempi pitää viitteen samaan dictiin, joten jokainen sen
arvo on jaettu — kanava on mikä tahansa mutable-olio dictissä:

```
Q = []
SPAWN(WORKER, {"Q": Q})   # WORKER: Q.APPEND(TULOS)
...
WHILE LEN(Q) == 0: YIELD()
R = Q.POP(0)
```

Tämä on luvun 3 "jakaminen eksplisiittisenä opt-in-kanavana" ilman
uutta mekanismia. Statement-tason preemptio tekee `APPEND`ista ja
`POP`ista atomisia toisiin taskeihin nähden: lukkoja ei tarvita, koska
vaihto tapahtuu vain lauseiden välissä. Kirjataan kielen takuuksi
(README). `FOR X IN Q` toisen taskin lisätessä on turvallinen: stmt_for
iteroi 16-bit indeksillä ja lukee `O_LEN`in joka kierroksella.

### 9.2 SEND / RECV builtinit

Yllä oleva odotussilmukka toimii, mutta kuluttaa: jokainen YIELD on
vaihto (~kiloaskel syklejä), ja odottava task saa aikaviipaleita
turhaan. Kerneliin:

- `SEND(Q, X)` = `Q.APPEND(X)`; pelkkä nimi, ~20 t.
- `RECV(Q)` → jos `LEN(Q) > 0`, palauta `Q.POP(0)`; muuten merkitse
  `t_wait_h[cur] = Q` ja `task_switch`. `ts_pick_next` ohittaa taskin,
  jonka `t_wait_h` osoittaa tyhjään listaan (yksi `O_LEN`-luku handlen
  kautta). Herätessä RECV jatkaa popilla. ~80 t.
- Odottava task ei kuluta viipaleita; ilman lähettäjiä `ts_pick_next`
  palaa fokustaskiin (shell). Jos kaikki odottavat, shell on aina
  aktiivinen (INPUT-spin), joten deadlock ei pysäytä konetta.
- `t_wait_h` on juuri: `task_gc_mark_all` merkitsee sen (lista on
  käytännössä aina juurrutettu ENV-dictin kautta; silti merkitään).

### 9.3 Mitä kanavat mahdollistavat

- **Työntekijä**: shell lähettää töitä `JOBS`-kanavaan, worker vastaa
  `DONE`-kanavaan; shell pysyy vastaavana.
- **Tuloksen odotus / JOIN**: `SPAWN` palauttaa tuloskanavan (lista),
  johon runko-paluuarvo lähetetään `task_exit`issä; `RECV(T)` = join.
- **Ajastin**: `SLEEP(N)` jiffyinä samalla ohitusmekanismilla
  (`t_wake_tick`, IRQ laskee) — tilarivitask ilman busy-YIELDia.
- **Tapahtumat**: fokustaskin näppäimet voidaan ohjata kanavaan
  (`GETC` → `SEND(KEYS, K)`), jolloin WM-plugin tai peli lukee
  tapahtumia samalla RECV-rajapinnalla.
- **Putket shellissä**: `A | B` = yhteinen lista A:n ja B:n välillä, kun
  shell on Admiral-koodia.

### 9.4 Rajat

- Kanava on lista, joten muisti kasvaa jos vastaanottaja ei lue;
  rajaamaton puskuri on tietoinen valinta (yksinkertaisuus).
- Jaettu dict toimii yhtä lailla "jaettuna muistina"; mutaatiot ovat
  lauseatomisia, mutta usean lauseen invariantit eivät (lue-muokkaa-
  kirjoita yli kahden lauseen). Dokumentoidaan.
- Iteraatio (`FOR X IN Q`) toisen taskin lisätessä: FOR pitää indeksiä,
  ei osoitinta, joten se ei kaadu mutta voi nähdä uudet alkiot.

Kustannus kernelissä: SPAWN ENV ~20 t + tuloskanava ~40 t, SEND/RECV +
scheduler-ohitus ~100 t, SLEEP ~40 t ≈ 200 t. Tehdään ennen WM-pluginia: se tekee
WM-vapaasta moniajosta hyödyllisen ja antaa WM-pluginille
tapahtumakanavan.

## 10. Avoimet kysymykset

1. Scope: PÄÄTETTY 2026-09-02 — vain prosessi-scope (luvun 3 analyysi);
   jaettu read-through (`_`-linkki) mahdollinen yhteensopiva laajennus
   myöhemmin. *Toteutettu 2026-11-02 rajattuna:* jaettu on vain
   järjestelmä-dict `SYS` (`KROOT_SYS`), jota `scope_get` hakee kerran
   ketjun lopussa (implisiittinen, ei tallennettua linkkiä: ei näy
   `GLOBALS()`:ssa eikä kulkeudu `SAVE`n mukana). `IMPORT "NIMI"` lataa
   kirjaston `SYS`:iin, ellei se ole jo siellä (atominen lause), ja
   `wm_on` sitoo `ROOT`in sinne. Samalla scopen vanhempi-linkin avain
   vaihtui `_` → `^`: REPLin viimeinen tulos (`_`) vuoti nimihakuun, jos
   se oli dict.
2. `parser_exec`in tarkka sopimus — riittääkö `EXEC`ille sellaisenaan?
3. HW-pino: puolitus vs. kopiointivaihto (luku 2) — mitattava
   mcdemo/neuron-tason ohjelmilla ennen valintaa.
4. Ajastimen lähde: IRQ on nyt käytössä ($0314-polku) — riittääkö nykyinen
   jiffy-IRQ lipun asettajaksi vai tuleeko WM:n myötä jotain muuta?
5. ~~Paniikki keskellä pluginia toisen taskin ollessa pinnattuna samassa
   payloadissa~~ — rauennut 2026-11-01: pinnausta ei ole (PIC-ABI).
6. ~~Task 0:n pinokoko~~ — RATKAISTU 2026-11-01 mittauksella (vaihe 1):
   FS 2 KB + RS 1 KB (`TASK0_BLOCK_SIZE` = $DA0).
7. ~~Ajonaikaisen task-lohkon pinokoko~~ — RATKAISTU 2026-11-01: FS 1,5 KB +
   RS 512 (`TASK_BLOCK_SIZE` = $9A0).
8. ~~Siirto kiinteästä task-alueesta lohkomalliin~~ — TEHTY vaiheessa 1
   (d296f3a).
9. ~~Juurislottien määrä ja varausprotokolla~~ — PÄÄTETTY 2026-11-01:
   8 slottia kiinteässä RAMissa (`KROOTS` = $02D0, sys.inc), numerot 0–3
   ABI-vakioita (MAP, CURBUF, WINDOWS, ROOT), 4–7 vapaita; plugin kirjoittaa
   handlen suoraan, 0 vapauttaa. Dynaamista varausta ei tarvittu.
10. RECV useasta kanavasta (select) — tarvitaanko, vai riittää yksi
   kanava per odottaja?
11. **Kernelin koko vaiheen 5 jälkeen: 31 322 t, yläraja $8259 — tavoite
   < $8000 (30 720 t) jäi 602 t päähän.** Syyt (8.6): kerneliin jäänyt osa
   on 900 t arvioidun 650 sijaan (ikkunadictin avainstaticit 120 t,
   `wm_on`, dget-apurit, W0–W3:n säilytys `wm_reactivate`ssa), NMI-säästö
   228 arvioidun 300 sijaan ja nimitaulun säästö 51 arvioidun 100 sijaan.
   Ehdokkaita loppumatkalle: avainstaticit heap-listaksi juurislottiin 4
   (≈ −95 t), `wm_panic_reset`in kursorilataus pois (−14 t), DIR/RM
   pluginiksi (≈ −250 t), `builtin_str`/`led_lparen` laihdutus.
12. Kernelin käynnistämä repaint-callback (luku 8.5): nyt kernel jättää
   lipun ($02A7) ja shell-silmukka kutsuu `WM.REFRESH()`. Kuolleen taskin
   ikkuna ja EDITin jäljet näkyvät siihen asti, kunnes fokusoitu shell
   palaa INPUT:sta; kernelin REPL (ilman levyn SHELLiä) ei pollaa lainkaan.
   Jos tämä häiritsee, `kbd_getchar_spin` voisi kutsua juurislottiin 4
   talletettua TYPE_CODE-handlea (~40 t kernelissä).

## 11. Toteutusohje (runbook, 2026-11-01)

Päätökset: RND ja HEX laihdutetaan semantiikkaa muuttamatta; **DIR/RM
eivät siirry pluginiin**; kanavat (luku 9) tehdään kokonaisina
kernel-builtineina. Kaikki vaiheet yhdessä ajossa, jokainen vaihe omaan
committiin, `make test` vihreänä joka commitissa. Jos jokin arvio ei
pidä, kirjataan poikkeama tähän tiedostoon ja jatketaan — ei pysähdytä
kysymään. Jos vaihe 5 ei riitä alle $8000:n, se kirjataan avoimeksi
kysymykseksi mitatulla luvulla; muut vaiheet toteutetaan silti.

### Vaihe 1 — task-lohkot ja liukuva HEAP_BASE (luku 1)

- `defs.asm`: `TASK_AREA_*`, `HEAP_DATA_START` pois; `TASK_BLOCK_SIZE`
  ($5A0), `TASK0_BLOCK_SIZE` (FS 1 KB + RS 1 KB + kuvat), `TB_*`-offsetit
  (1.3). `stacks.asm`: `FS_*`/`RS_*`-vakiot, `fs_init`, `rs_init` pois.
- `admiral.asm`: boot-järjestys 1.2; `HEAP_BASE` = `kernel_end` sivulle
  ylös (`_heap_apply` laskee; GFX-haara asettaa vain `HEAP_TOP`);
  `FS_BEGIN`-`.error` pois; NMI-bannerin $94/$98-literaalit `t_blk`-
  pohjaisiksi (poistuvat vaiheessa 5 joka tapauksessa).
- `task.asm`: `t_blk_lo/hi`; kaikki `t_hwbuf/zpsave/fs_end/rs_end/indent/
  ledit`-taulut → `t_blk + TB_*`; HW-pinon kopiointi `(zp),y`
  (task_switch, task_exit, builtin_spawn); SPAWN: vapaalista → carve →
  `gc_collect`-retry → `panic_oom`; task_exit linkittää vapaalistalle
  kohteen latauksen jälkeen; `task_gc_mark_all` lukee RS-alueen lohkosta.
- `repl.asm`/`error_handler`: pinojen reset `t_blk[ts_cur]`:sta.
- Testit: `conftest.py` lukee `HEAP_BASE`, `FSP`, `RSP` bootin jälkeen
  symboleista/ZP:stä; `HEAP_DATA_START`-vakio ja sitä käyttävät 11
  testitiedostoa (test_alloc, test_dict, test_gc_compact, test_gc_sweep,
  test_list, test_realloc, test_str, test_stacks, test_tuple,
  test_val_cmp, test_task) siirtyvät fixturen antamiin arvoihin. Uudet
  testit: carve, vapaalistan uudelleenkäyttö, GC-retry SPAWNissa,
  suspendoidun taskin RS-juuret, kompaktointi ei koske lohkoja, task 0:n
  lohko GFX-konfiguraatiossa ($DC00:n alla).
- Hyväksyntä: `make test` vihreä; `MEM()` bootissa ≥ nykyinen + 3,5 KB;
  `tests/test_task.py` 26 testiä vihreinä lohkomallilla.

### Vaihe 2 — kanavat (luku 9)

- `SPAWN(F [, ENV])` → palauttaa tuloskanavan (TYPE_LIST); `task_exit`
  lähettää rungon paluuarvon siihen (`t_result_h` task-taulussa, juuri).
- `SEND(Q, X)`, `RECV(Q)`, `SLEEP(N)`; `t_wait_h`/`t_wake_tick`
  task-tauluun; `ts_pick_next` ohittaa odottavan/nukkuvan; IRQ laskee
  `t_wake_tick`ejä. `kbd_getchar_spin` ei muutu.
- TST: SEND, RECV, SLEEP lisätään `tools/build_tst.py`:hin.
- Testit: tuottaja/kuluttaja kahdella taskilla, RECV tyhjästä ei kuluta
  viipaletta (ts_pick_next ohittaa), JOIN tuloskanavalla, SLEEP herää
  oikealla tickillä, ENV jaettu (vanhemman muutos näkyy lapsessa).
- README: SPAWN/SEND/RECV/SLEEP + lauseatomisuuden takuu.

### Vaihe 3 — TST → litteä nimitaulu

- `tools/build_tst.py` tuottaa `tst_builtins.asm`:ään taulun
  `[len][chars…][impl_lo][impl_hi]` nimen pituuden mukaan ryhmiteltynä
  (ensin pituusvertailu, sitten tavut); `try_builtin_lookup`
  (builtins.asm) kirjoitetaan sen päälle. Sopimus (W0 = nimen handle →
  C=1 + impl-osoite / C=0) säilyy.
- Hyväksyntä: koko ≤ 450 t (nyt 870 + walker); `make test` vihreä.

### Vaihe 4 — RND ja HEX laihdutus

- `builtin_rnd` (292 t): neljä haaraa (int/float × 1/2 arg) jakavat
  nyt vähän; yhteinen "diff → rand → skaalaa → + start" -runko, jossa
  start = 0 yhden argumentin tapauksessa. Tavoite ≤ 180 t. Semantiikka
  ja testit (test_montecarlo, test_mc_bisect, test_parser) ennallaan.
- `builtin_hex` (190 t): tavoite ≤ 120 t; "0x"/"-0x"-etuliite, nollien
  trimmaus ja nibble-muunnos yhteen silmukkaan. Testit test_parser/
  test_int_boundary ennallaan.

### Vaihe 5 — juurislotit, jump tablen laajennus, WM pluginiksi (luku 8)

- Jump table: 40/48 slottia käytössä, tarve ~12 → `SYS_TAB_END` =
  `SYS_TAB + 3*64` ($08E0), kernel-koodi alkaa sen jälkeen. Append-only
  säilyy (vanhat slotit eivät liiku). `systab.asm`:n `.for`-täyte ja
  `.error` päivitetään; EXTENSIONS.md:n slottilista päivitetään.
- Uudet slotit: `SYS_ROOT_SET/GET`, `SYS_WM_ON`, `SYS_WM_REACTIVATE`,
  `SYS_WM_PENDING`, `SYS_DICT_GET/SET`, `SYS_DICT_ALLOC`,
  `SYS_LIST_ALLOC/APPEND/GET/DEL/LEN`, `SYS_ALLOC`, `SYS_SCOPE_SET`.
  Allokoivat merkitään GATE.
- `KROOTS` (8 slottia) + `gc_mark`-silmukka; `wm_gc_mark_roots` pois;
  kernelin koukut lukevat slotit 0–3 (8.3).
- `plugins/wm.asm`: wm.asm:n plugin-osa (8.2) PIC-muotoon (pic.inc:
  `lcall/ljmp/bra/lptr`, `scall` GATE-slotteihin, tila heapissa
  juurisloteissa, väliaikaiset `SB`-lokaaleissa). Metodit `WINDOW USE
  CLOSE AT REFRESH ATTR CUR` dictin jäseninä; `LOAD("WM")`.
- Kerneliin jää `screen.asm`:n kohdekerros + `wm_reactivate`,
  `wm_task_release`, `wm_blit_one`, `wm_find_idx_c`, `wm_gc_rederef`,
  `wm_panic_reset(_task)`, `wm_screen_lock/unlock` (siirretään
  screen.asm:ään tai pieneen `wmcore.asm`:ään; wm.asm poistuu).
- `keyboard.asm`: `wm_refresh`-kutsu pois; lippu jää. `examples/
  shell.admiral`: `WM.REFRESH()` kun `SYS_WM_PENDING` (PEEK tai builtin).
- Esimerkit `help shwin ui wtest` → `WM = LOAD("WM")` + `WM.`-etuliite.
  `ui` on OBJECT_EXAMPLES-kirjasto: `tools/pack_object.py` seedaa WM-
  pluginin pack-ajan mock-levylle kuten gfx-pluginit. Makefile:
  `plugins/wm.asm` kulkee olemassa olevaa `PLUGIN_BINS`-sääntöä.
- Testit: `test_wm.py` (22), `test_ui.py`, `test_disk.py`:n WM-osat ja
  `test_task.py`:n 8 WM-viittausta lataavat pluginin mock-levyltä kuten
  `test_plugin_sort.py` (`hd.kernal_mock.files[b"WM"] = record`).
  Juurislottitestit: slotin merkintä, nollaus vapauttaa, kompaktointi
  rederef MAP/CURBUF sloteista.
- NMI: banneri pois (`_nmi_save…_nmi_nib`, rivin 0 talletus, `_nmi_word_
  at_x`), RESTORE-pause (NMI_PAUSED-odotus, PAUSE_BLOCKED-vartio) jää.
  Testeissä ei ole NMI-riippuvuuksia (tarkistettu).
- Hyväksyntä: `make prg` → `build/admiral.prg` koko ≤ 30 720 t
  (yläraja < $8000); `make` (d64) onnistuu; `make test` vihreä; README,
  EXTENSIONS.md ja CLAUDE.md:n muistikartta päivitetty.

### Lopuksi

- Mittaa ja kirjaa tähän: PRG-koko ja yläraja, `MEM()` bootissa text- ja
  GFX-konfiguraatiossa, task-lohkon todellinen koko.
- Päivitä luvun 8.6 taulukko toteutuneilla luvuilla ja luvun 10 avoimet
  kysymykset.

### Toteutuma (kirjataan vaihe kerrallaan)

Lähtötila a390c7e: PRG 33 760 t, yläraja $8BDF; `MEM()` bootissa text
23 432 / GFX 14 224 (heap $A470..$FFF8 / $DC00).

**Vaihe 1 — task-lohkot ja liukuva HEAP_BASE.** PRG 34 021 t (+261),
yläraja $8CE4. `MEM()` bootissa text **25 944** (+2 512), GFX **16 736**
(+2 512). Poikkeamat suunnitelmasta:

- *Kuvat ensin, pinot perässä.* Lohkon layout on `+$000` HW-kuva, `+$100`
  ZP-tiedosto, `+$140` sisennys, `+$154` rivieditori, `+$19C` ikkuna,
  `+$1A0` FS ja sen päällä RS (1.3:n taulukossa pinot olivat ensin). Näin
  kuvien offsetit ovat samat task 0:n ja ajonaikaisten lohkojen välillä ja
  vain pinojen koot eroavat (`_tb_end`-taulu, 4 alkiota).
- *Pinokoot mitattu, ei 512+512.* Koko testisarja ajettiin FS/RS-
  profiililla (`ADMIRAL_FS_PROFILE=1`): `examples/asm.admiral` käyttää
  FS:ää **1 452 t** (sisäkkäiset V4'-kehykset + 30 t lexer-snapshot per
  silmukkataso), rekursiotestit ~1 KB; RS enintään 256 t; HW-pinon kuva
  125 t. Vanhassa kartassa 1 KB:n FS ylivuoti huomaamatta tyhjään rakoon
  `$8BDF..$9000`; lohkomallissa ylivuoto osuisi kuviin ja handle-tauluun.
  Siksi task 0: FS 2 KB + RS 1 KB (`TASK0_BLOCK_SIZE` = $DA0 = 3 488 t),
  ajonaikainen: FS 1,5 KB + RS 512 (`TASK_BLOCK_SIZE` = $9A0 = 2 464 t).
  Avoimet kysymykset 6–7 ratkaistu tällä mittauksella.
- *FS-ylivuotovahti.* `preamble` vertaa FP:tä `fs_floor`-staticiin
  (= lohko + `TB_STACKS`, päivitetään `task_boot0`/`ts_load_target_zp`) ja
  panikoi uudella koodilla `ERR_STACK` ($0A). ~25 t, 9 sykliä/kutsu.
- *Koodibudjetti* +261 t arvion +100..150 sijaan: derefit (`_tb_ptr`,
  `_tb_end`, 9 käyttökohtaa), carve + vapaalista, vahti, `task_get_wmcur`.
  Hyöty heapissa +2,5 KB arvion +3,7 KB sijaan, koska task 0:n lohko on
  3,5 KB (mitattu tarve) eikä 2,5 KB.
- *Testiharness.* Kiinteät scratch-osoitteet (`0x8C00`, `0x9400`, …, 447
  kohtaa) muutettiin `h.scratch + off`-muotoon; `conftest._boot` ajaa
  saman järjestyksen kuin `admiral.asm` ja kiinnittää `HEAP_BASE`n
  scratch-ikkunan ($1100) yläpuolelle. GETIN-stub ($FFE4) osuu task 0:n
  lohkoon, joten `_stub_getin_queue` carvaa lohkon uudelleen $C000:n alle.
  `hfp` pitää heapin $C000..$E000:ssa; task 0:n lohko istuu KERNAL-kuvan
  yläpäässä ($F258..$FFF8), jota FP-rutiinit eivät käytä.

**Vaihe 2 — kanavat (luku 9).** PRG 34 554 t (+533), yläraja $8EF9.
`MEM()` bootissa text **25 432** (−512), GFX **16 224** (−512).
Toteutettu luvun 9 mukaan: `SPAWN(F [, ENV])` palauttaa tuloskanavan
(TYPE_LIST, `t_res`), `task_bootstrap` lähettää rungon arvon siihen;
`SEND`/`RECV`/`SLEEP`; `t_wait`/`t_wake` taskitaulussa; `ts_pick_next`
ohittaa nukkuvan ja tyhjää listaa odottavan (`_ts_runnable`); IRQ laskee
`t_wake`-sanoja; `task_gc_mark_all` merkitsee `t_wait`/`t_res`.
Poikkeamat ja tarkennukset:

- *Koodibudjetti* +533 t arvion ≈ 200 sijaan. Jakauma: SPAWN ENV +
  tuloskanava ≈ 120, RECV ≈ 75 (tyyppitarkistus, STOP-katkaisu, pop(0)
  = `list_get` + `list_del`), SLEEP ≈ 55, SEND ≈ 30, scheduler-ohitus ≈ 50,
  GC-juuret ≈ 40, IRQ-laskuri ≈ 20, taulut ja alustus ≈ 30, TST +56
  (kolme nimeä; poistuu vaiheessa 3), `ctrl_unwrap_rv` ≈ +30 netto.
- *RETURN task-rungossa.* `parser_exec` ei purkanut TYPE_CTRL-paluuta
  (REPL-rivillä `RETURN` jatkoi seuraavasta lauseesta), joten tuloskanava
  olisi saanut sentinelin. Purku siirrettiin jaettuun `ctrl_unwrap_rv`-
  rutiiniin (parser.asm), jota sekä `_llp_str_call` että `parser_exec`
  käyttävät: `RETURN` päättää nyt myös EXEC-/REPL-/task-rungon ja antaa
  arvonsa RV:hen; irrallinen BREAK/CONTINUE panikoi ERR_LEX kuten
  funktiorungossa.
- *RECV ja RUN/STOP.* RECV tyhjästä kanavasta ilman lähettäjää
  pyörii `task_switch`-silmukassa (ei lausetta välissä), joten se tarkistaa
  `STOP_REQUESTED`in joka kierroksella ja panikoi ERR_BREAK. Odotusmerkki
  nollataan ennen jokaista tarkistusta, joten paniikki ei jätä taskia
  "odottavaksi". Sama SLEEPissä (nollaa `t_wake`n ennen paniikkia).
- *Paniikkiin kuollut task ei lähetä mitään* tuloskanavaan
  (error_handler → task_exit ohittaa `task_bootstrap`in lähetyksen);
  dokumentoitu READMEssä.
- *SLEEP(N)* käyttää N:n alinta 16 bittiä (IRQ laskee 16-bittistä
  sanaa taskia kohti); SLEEP(0) = YIELD.
- `MAX_TASKS` siirtyi defs.asm:ään (IRQ-silmukka admiral.asm:ssä tarvitsee
  sen).
- README: uusi jakso "Multitasking and channels" lauseatomisuuden takuineen;
  "no multitasking" poistettu Status-listasta.

**Vaihe 3 — TST → nimitaulu.** PRG 34 015 t (−539), yläraja $8CDE.
`MEM()` bootissa text **25 944** (+512), GFX **16 736** (+512).
`tools/build_tst.py` tuottaa nyt yhden taulun `builtin_names`
(pituusjärjestyksessä, `len, merkit, <impl, >impl`, loppu 0): 53 nimeä =
370 t (TST:n SoA-taulut 926 t). Uusi `try_builtin_lookup` (~70 t) vertaa
samanpituiset alkiot tavu tavulta ja lopettaa ensimmäiseen pidempään.
Tiedosto- ja työkalunimet (`tst_builtins.asm`, `build_tst.py`) säilytettiin
Makefile-/CLAUDE.md-viittausten vuoksi; sisältö ja kommentit päivitetty.
Arvio −430 ylittyi (−539), koska kolmen uuden nimen TST-kustannus (+56 t
vaiheessa 2) poistui samalla.

**Vaihe 4 — RND ja HEX.** PRG 33 847 t (−168), yläraja $8C36. `MEM()`
bootissa text 25 944 / GFX 16 736 (sama sivu kuin vaiheessa 3).
`builtin_rnd` 292 → **199 t**: `rnd(end)` ajetaan muotona `rnd(INT_0, end)`
ja INT-/FLOAT-haarat jakavat RS-pinoamisen apurutiinit (`_brnd_push_*`);
tulokset bittitarkasti samat (nolla lisätään/vähennetään tarkasti, yksi
satunnaisveto per kutsu). Tavoite ≤ 180 ei aivan täyttynyt: kahden
tyyppihaaran 8 kutsua eivät jaa enempää ilman hyppytaulua, joka olisi
ollut yhtä suuri. `builtin_hex` 190 → **116 t**: nibble-merkit työnnetään
FS-tavupinoon LSB-ensin ja jaettu `int_to_str_finish` (int_to_str.asm)
lisää etumerkin, allokoi ja purkaa; itseisarvo jaetussa `int_abs_b0`:ssa
(int_util.asm; int_to_str käyttää samaa, −22 t siellä).

**Vaihe 5 — juurislotit, jump table, WM pluginiksi, NMI.** PRG **31 322 t**
(−2 525), yläraja **$8259**. `MEM()` bootissa text **28 504** (+2 560), GFX
**19 296** (+2 560). Task-lohkot ennallaan: task 0 $DA0 (3 488 t), muut
$9A0 (2 464 t). Tavoite < $8000 **ei täyttynyt** (602 t yli) — kirjattu
luvun 10 kohdaksi 11; kaikki vaiheen osat on silti toteutettu. Testejä
1 853 → 1 872 (test_wm 22 → 31, uusi test_wmcore 6, test_task ja test_ui
siirretty kirjastoon; test_code_type: kuuden argumentin paniikkitesti →
kuusi argumenttia toimii, seitsemän panikoi).

Toteutus ja poikkeamat suunnitelmasta:

- *Plugin `plugins/wmcore.asm`* (2 088 t, PIC-tarkistettu) on **yksi ydin
  valitsinargumentilla** `_C(op, …)`: 0 WINDOW, 1 USE, 2 CLOSE, 3 AT,
  4 ATTR, 5 CUR, 6 REFRESH. Metodit ovat `examples/wm.admiral`-dictin
  TYPE_STR-kääreitä avainsana-argumenteilla: `WM.WINDOW(X=,Y=,W=,H=[,T=])`,
  `WM.USE(P=)`, `WM.CLOSE(P=)`, `WM.AT(P=,X=,Y=)`, `WM.ATTR(P=,X=,Y=,W=,F=)`,
  `WM.CUR()`, `WM.REFRESH()`. `tools/pack_object.py` pakkaa dictin ja
  ytimen levyolioksi `WM` (`--code WMCORE=build/plugin_wmcore.bin`;
  uusi `NAME=polku`-muoto). Suunnitelman "metodit dictin jäseninä" oli
  avoin sille, ovatko ne erillisiä TYPE_CODE-olioita; yksi ydin jakaa
  apurutiinit (border, refresh, mkwin) ilman seitsemää kopiota.
- *TYPE_CODE-argumentteja 5 → 6* (`B4:B5` = $1C:$1D), koska ATTR tarvitsee
  valitsimen lisäksi viisi argumenttia. EXTENSIONS.md päivitetty.
- *Kielirajoite:* NONE-arvoinen nimi luetaan sitomattomaksi (scope_getin
  dokumentoitu kaveatti), joten `T=NONE` ei kulje kääreen läpi. Kääre
  testaa `"T" IN LOCALS()`; reunaton ikkuna = T jätetään pois. Ydin
  hyväksyy NONE-otsikon suoraan kutsuttuna (`WM._C(0, …, NONE)`).
- *Pluginin tila kiinteässä RAMissa, ei SB-lokaaleissa.* WM-operaatiot
  eivät koskaan luovuta vuoroa (lausetason preemptio, ei blokkaavia
  kutsuja), joten yksi jaettu raapustuslohko `WM_SCRATCH` ($02A8–$02CF,
  sys.inc) on turvallinen — sama sopimus kuin kernelin entisillä
  staticeilla. Lohko on jaettu: `WMS_IX..IH` (`SYS_WM_INTERIOR`n tulos),
  `WMS_CUR` (= `wm_cur_h`, ajossa olevan taskin ikkuna), kernelin
  `WMS_T0..T3`, pluginin 30 tavua. Säästää ~30 % pluginin koodista
  (`lds/sts` 4 t + Y:n tuhoutuminen vs. absoluuttinen 3 t). EDIT, joka
  blokkaa näppäimistöön, pysyy SB-lokaaleissa.
- *Juurislotit kiinteässä RAMissa* (`KROOTS` = $02D0–$02DF), plugin
  kirjoittaa suoraan; `SYS_ROOT_SET/GET`-slotteja ei tarvittu. `task_init`
  nollaa slotit, `wm_cur_h`:n ja lipun (eivät ole PRG-kuvassa).
  `kroots_mark` harmaa slotit + `wm_cur_h`n (gc_mark, vaihe 1).
- *`SYS_SCOPE_SET` jäi pois:* `SYS_WM_ON` sitoo globaalin `ROOT`in itse
  (kernelin avainstatic `WM_STR_ROOT`, `dict_set` ROOT_SCOPEen), asettaa
  `WM_FLAGS`in, johtaa `wm_map_base`n ja ohjaa muut taskit ROOTiin.
  `SYS_WM_PENDING`-slottia ei tarvittu: lippu on `PEEK(679)` / suora osoite.
- *Uudet slotit 40–59* (60/64 käytössä; 60–63 varattu): `SYS_WM_ON` (GATE),
  `SYS_WM_REACTIVATE`, `SYS_DICT_GET/SET/ALLOC`, `SYS_LIST_ALLOC/APPEND/
  GET/DEL/LEN`, `SYS_ALLOC`, `SYS_ALLOC_INLINE_INT`, `SYS_WM_DGET_X`,
  `SYS_WM_DGET_BYTE_X`, `SYS_WM_INTERIOR`, `SYS_WM_ROW40`,
  `SYS_WM_FIND_IDX_C`, `SYS_WM_BLIT_INTERIOR`, `SYS_WM_FOCUS_CUR`,
  `SYS_FS_PUSH_AX`. Hakemistoon `SYSD_WM_KEYS` (avaintaulun osoite:
  plugin tekee `dict_set`-kirjoitukset itse — kernel vain lukee
  ikkunadictejä). Taulu $0810–$08DF; BASIC-stubin SYS 2224 → **2272**
  ($08E0).
- *Kerneliin jäi 900 t* (`src/wmcore.asm`), ei 650: avainstaticit + taulu
  120 t, `wm_on` ~60, dget-apurit, `wm_focus_cur`, ja `wm_reactivate`
  säilyttää nyt W0–W3 (22 t). Jälkimmäinen korjasi piilevän virheen:
  task_switch kutsuu reactivatea ZP-tiedoston palautuksen *jälkeen*, ja
  RECV pitää kanavaansa W0:ssa vaihdon yli — ikkunoidussa taskissa RECV
  olisi lukenut roskaa (vanha koodi tuhosi W0:n ikkunapolulla).
- *Repaint-sopimus (8.5):* kernel ei maalaa. `wm_task_release` poistaa
  kuolevan taskin ikkunan WINDOWSista ja asettaa lipun; `wm_panic_reset`
  ohjaa ROOTiin (kursori ROOTin R/C:stä) ja asettaa lipun;
  `wm_screen_unlock` ja fokusvaihto asettavat lipun; `keyboard.asm`:n
  refresh-kutsu poistettu. `examples/shell.admiral` pollaa:
  `IF PEEK(679) AND "WM" IN GLOBALS(): WM.REFRESH()`. Näkyvä muutos:
  kuolleen ikkunan kehys jää ruudulle, kunnes fokusoitu shell palaa
  INPUT:sta (avoin kysymys 12). `test_task_exit_closes_its_window`
  tarkistaa nyt lipun ja kehyksen katoamisen `WM.REFRESH()`n jälkeen.
- *CLOSE/USE suljetulle ikkunalle* panikoi ERR_TYPE (plugin tarkistaa
  `SYS_WM_FIND_IDX_C`llä ennen `SYS_WM_REACTIVATE`a, joka itse putoaa
  hiljaa ROOTiin — task_switchin tarve).
- *NMI:* banneri pois; RESTORE pysäyttää (reunus punaiseksi) ja toinen
  painallus jatkaa. 276 → 48 t. $02A7–$02CE vapautui WM:n käyttöön.
- *Esimerkit:* `shwin`, `wtest` lataavat WM:n (`WM = LOAD("WM")`); `ui`
  upottaa oman WM-kopionsa (`U["WM"] = LOAD("WM")`, metodit `ME.WM.X(…)`);
  Makefile: `OBJECT_EXAMPLES += wm`, `OBJECT_CODE_wm/ui`-seedit,
  riippuvuudet `wm.bin ← plugin_wmcore.bin`, `ui.bin ← wm.bin`; `help`
  päivitetty. Spawnattu task saa WM:n ENV-dictinä (`<"WM": WM>`).
- *Testit:* conftest `wm_record` (session: build_plugin + pack_object
  omiin `*_test.bin`-tiedostoihin) ja `hw`-fixture; `test_ui`n `ui_record`
  seedaa WM:n; `test_shwin` ajaa `hw`:llä. Harnessin jokainen
  `parser_eval`-kutsu saa tuoreen scopen, joten WM-testit aloittavat
  lähteen `WM = LOAD("WM")`-rivillä. Uusi `test_wmcore.py`: slotit
  kiinteässä RAMissa ja nollattuina, slotti pitää olion elossa / nollaus
  vapauttaa, `kroots_mark`, `wm_gc_rederef` sloteista, kompaktointi +
  ikkunatulostus, `wm_on` ilman slotteja panikoi.
- *README/EXTENSIONS/CLAUDE.md:* ikkunaosio READMEen, EXTENSIONS 6
  argumenttia + juurislotit/kiinteä RAM + WM-esimerkki, CLAUDE.md
  muistikartta ($02A7–$02DF, taulu $0810–$08DF, SYS $08E0).

**Lopputila:** commitit 7cfc20d (suunnitelma), d296f3a (vaihe 1),
e45553e (vaihe 2), b06a8d1 (vaihe 3), 8458920 (vaihe 4) ja vaihe 5.
PRG 31 322 t, yläraja $8259; `MEM()` bootissa text 28 504 / GFX 19 296;
task-lohkot $DA0 / $9A0.

### Desktopit (2026-11-02) — vanhentunut, ks. luku 12

EDIT ei enää ole kaiken pysäyttävä modaali WM:n kanssa. Ikkunat ovat yksi
desktop; jokainen EDIT-sessio saa oman koko ruudun desktopin
(`SYS_SCREEN_LOCK` = avaa + näytä, `UNLOCK` = pudota; `t_desk`,
`DESK_VIS`, `DESK0_FOCUS`, `DESK_REDRAW` taskissa). CTRL+SHIFT+C= kiertää
desktopit (`desk_next` IRQ:sta, SHIFT kernalin SHFLAGista $028D),
CTRL+C= kiertää vain ikkunadesktopin taskeja. `WM_FLAGS` bit 1 = ajossa
olevalla taskilla on oma desktop (raakakirjoitus ruutuun, asetetaan
switch-inissä `t_desk`istä), bit 2 = ikkunadesktop piilossa
(write-through, scroll-blit, `_refresh`, ATTR-peili ja inherit pois;
`_refresh` jättää vain pyynnön). EDIT odottaa näppäintä
`SYS_KBD_GETCHAR`illa (slotti 60, GATE), joten muut taskit ajavat ja
voivat GC:tä: EDIT rebaseaa puskuriosoittimensa jokaisen näppäimen
jälkeen (`edit_rebase`). Palaava koko ruudun desktop saa
`kbd_getchar`ilta 0-"näppäimen" ja piirtää itsensä. Ilman WM:ää
`kbd_getchar` ei yieldaa desktopin haltijalle: EDIT pysyy modaalina,
kuten ennen. Ikkunadesktop on kierrossa vain, jos jokin sen taski voi
ottaa fokuksen; muuten fokus on $FF (ei kenellekään). Kernalin MODE
($0291) = $80 bootissa: SHIFT+C= ei vaihda merkistöä. Kernel +251 t
(31 576 → 31 827); `tests/test_desktop.py` 19 testiä.


## 12. Konsoli per task (2026-11-04)

Päällekkäiset ikkunat (WM-plugin, `src/wmcore.asm`, ruudunlukitus, fokus)
poistettiin kokonaan. Tilalla VT/tmux-malli: **konsoli = taskin koko ruudun
näyttö**, enintään `MAX_TASKS` kappaletta, identiteetti = taski-indeksi.

Säännöt:
- `CONSOLE()` antaa taskille oman konsolin ja näyttää sen heti tyhjänä
  (no-op jos jo omistaa). Taski 0 omistaa konsoli 0:n bootista; sen puskuri
  varataan ensimmäisessä `CONSOLE()`-kutsussa missä tahansa.
- Konsoli = 1000 tavun TYPE_STR `t_scr[x]` (GC-juuri) + omistajan kursori
  (ZP $33/$34, per taski). Näkyvä konsoli (`CON_ON`) elää $0400:ssa,
  piilotettu puskurissaan; vaihto kopioi molempiin suuntiin ja täyttää
  värimuistin. Tulostuspolku (`scr_row_offset_to_w2`) valitsee kohteen joka
  rivillä `t_out[ts_cur]`:n ja `CON_ON`:n perusteella — ei välimuistitettua
  raakaa osoitinta.
- `t_out[x]` = taskin tulostuskonsoli; SPAWN perii vanhemman. Omistajan
  poistuessa riippuvaiset siirtyvät konsoli 0:lle.
- CTRL+C= (IRQ, `con_next`) siirtää vain `CON_VIS`-tavua; `con_service`
  (`task_switch`in alussa, `con_open`ista ja `task_exit`istä) tekee kopiot.
- Vain `CON_VIS`:n omistaja lukee näppäimiä. RUN/STOP (painallus, ei
  vapautus) → `t_brk[CON_VIS]`; `KILL(T)` → `t_brk` kanavan T omistajalle;
  `task_brk_check` lausekohdissa ja RECV/SLEEP-silmukoissa → ERR_BREAK.
- EDIT: `scall(SYS_CONSOLE)` alussa, ei lukitusta, ei repaint-näppäintä,
  poistuu tyhjälle ruudulle.
- SYS-taulu numeroitiin uudelleen (51 slottia, `$0820-$08B8`, SYS 2233);
  KROOTS = 4 slottia ($02D0-$02D7, SYS = 0).

Mitattu: kernelin yläraja `$8506` → `$7F0F` (PRG 32005 → 30480 tavua, −1525); keossa WM-plugin
ja kääreet (3,2 KB) poissa, konsoli maksaa 1 KB + kahva.
