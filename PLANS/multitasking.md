# N taskia: statement-tason preemptio + Admiral-shell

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

Kyllä — task 0:n lohko carvataan kerran bootissa eikä sitä koskaan
vapauteta, joten sen koon ei tarvitse olla sama kuin ajonaikaisten
lohkojen (vapaalistalla on vain ajonaikaisia lohkoja). Kaksi tapaa:

- **(A) Pohjasta, kuten nyt (suositus).** Task 0:n lohko = `$9000..` :
  FS $9000-$93FF (1 KB), RS $9400-$97FF (1 KB), sitten task 0:n
  vaihtokuvat (~400 t) → `HEAP_DATA_START` ≈ $9A00 (sivutasattu).
  `FS_END`/`RS_END` eivät muutu, testimuutokset rajautuvat
  `HEAP_DATA_START`-vakioon ja task-testeihin. Heap kasvaa ~2,7 KB
  nykyisestä, ja `HEAP_BASE` on jo muuttuja, joten task 0:n pinokoko on
  myöhemmin boot-päätös (512+512 → vielä +1 KB).
- **(B) Huipusta, kuten muut.** Käsitteellisesti yhtenäinen (task 0 on
  "vain ensimmäinen carve"), mutta siirtää task 0:n pinot $FF..-alueelle
  ja rikkoo joka testin, joka tuntee $9000-$97FF:n. Ei kannata.

Ajonaikaisten taskien oletus 512+512 (nyt 256+256 ≈ 11 kehystä, liian
matala funktiorekursioon). FS/RS-käyttö mitataan oikeilla ohjelmilla
(mcdemo, neuron) ennen vakion lukitsemista.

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
`PIC_TGT/PIC_BASE` (suoraviivaista koodia, preemptio vain
`parser_stmt`issä), komentohistorian rengas, ruutu ja WM:n ikkunalista.

### 1.4 Muutoskohdat ja arvio

| Kohde | Muutos |
|---|---|
| `defs.asm` | `TASK_AREA_*` pois; `HEAP_DATA_START` ≈ $9A00; `TASK_BLOCK_SIZE` + offset-vakiot |
| `task.asm` | osoitetaulut → `t_blk` + offsetit (~15 käyttökohtaa); `SPAWN`: vapaalista/carve/GC-retry; `task_exit`: vapaalistalinkitys; HW-vaihto `(zp),y` kolmessa kohdassa |
| `gc.asm` | `task_gc_mark_all`: RS-alue lohkosta. Kompaktori **ei muutu** |
| `repl.asm`/`error_handler` | pinojen reset nykyisen taskin `t_blk`-arvoista, ei `FS_END`-vakioista |
| `admiral.asm` | boot: task 0:n vaihtokuvat $9800-$99xx; NMI-banner laskee FS/RS-käytön `t_blk[ts_cur]`:sta ($94/$98-literaalit pois) |
| `tests/conftest.py` | `HEAP_DATA_START`; GFX-relokaatio $C000 pysyy; uudet testit: carve, vapaalistan uudelleenkäyttö, GC-retry SPAWNissa, suspendoidun taskin RS-juuret huipulla, kompaktointi ei koske lohkoja |

Koodibudjetti: derefit +~100 t, carve/vapaalista +~80 t, poistuvat
taulut −~60 t → netto **+100..150 t** (headroom ~1,1 KB). Muisti:
**heap +2,7 KB yksitaskikäytössä**, −1,4 KB per elävä task.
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
  (WINDOWS-järjestys + REFRESH).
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
4b. Task-lohkot handle-päästä (luku 1.1-1.4): kiinteä alue pois,
   `SPAWN`-carve + vapaalista, task 0:n kuvat $9800:aan, heap +2,7 KB.
5. kbd-yield + fokus + C=+TAB.

## 8. Avoimet kysymykset

1. Scope: PÄÄTETTY 2026-09-02 — vain prosessi-scope (luvun 3 analyysi);
   jaettu read-through (`_`-linkki) mahdollinen yhteensopiva laajennus
   myöhemmin.
2. `parser_exec`in tarkka sopimus — riittääkö `EXEC`ille sellaisenaan?
3. HW-pino: puolitus vs. kopiointivaihto (luku 2) — mitattava
   mcdemo/neuron-tason ohjelmilla ennen valintaa.
4. Ajastimen lähde: IRQ on nyt käytössä ($0314-polku) — riittääkö nykyinen
   jiffy-IRQ lipun asettajaksi vai tuleeko WM:n myötä jotain muuta?
5. ~~Paniikki keskellä pluginia toisen taskin ollessa pinnattuna samassa
   payloadissa~~ — rauennut 2026-11-01: pinnausta ei ole (PIC-ABI).
6. Task 0:n oletuspinokoko: 1024+1024 pohjassa $9000 pysyy (luku 1.2 A).
   Pudotus 512+512:een (+1 KB heapia) päätetään FS/RS-käyttömittauksella
   oikeista ohjelmista; `HEAP_BASE` on jo muuttuja, joten se on
   boot-vakion muutos.
7. Ajonaikaisen task-lohkon pinokoko (oletus 512+512, luku 1.2) — sama
   mittaus; lohkon koko on vakio vapaalistan vuoksi.
8. Siirto nykyisestä kiinteästä task-alueesta ($9800-$A46F, beb9744)
   lohkomalliin — toteutusjärjestyksen kohta 4b.
