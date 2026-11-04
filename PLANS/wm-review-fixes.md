Tila: vanhentunut (2026-11-04) — WM poistettiin; ks. PLANS/multitasking.md luku 12.

# WM ja moniajo: katselmuksen korjaukset ja parannukset

Tila: luonnos (2026-11-03). Lähtökohta: WM:n ja moniajon katselmus
2026-11-03 (haara `feature/wm-multitasking`, commit 8e3f80e). Edeltäjät:
`PLANS/multitasking.md` (luvut 3b, 8.5, Desktopit), `PLANS/ui-primitives.md`.

Kernelin yläraja on nyt $8463 (31 842 t), eli jo yli $8000-tavoitteen.
Jokainen kohta alla kirjaa tavuarvion, ja vaihe 1 aloitetaan GETC:n
yhdistämisellä, joka vapauttaa tavuja muille. Koko suunnitelman nettotavoite
kernelille on alle +40 t; RAISE ja fokusnosto menevät pluginiin, joka ei
syö kernelitilaa.

## 0. Yhteenveto

| # | Kohta | Luokka | Kernel | Plugin | Vaihe |
|---|---|---|---|---|---|
| 1 | `KEY()` ohittaa fokuksen | bugi (vahvistettu) | +5 | – | 1 |
| 2 | `WM_REFRESH_PENDING` jää päälle ilman WM:ää, 786 syk/lause | bugi (vahvistettu) | +5 | – | 1 |
| 3 | `wm_reactivate` tuhoaa RV:n switch-inissä | piilevä | 0 | – | 1 |
| 4 | Viipale ei ala alusta vaihdossa | epäelegantti | +10 | – | 1 |
| 5 | `GETC` on `kbd_getchar`in kopio | epäelegantti | −25 | – | 1 |
| 6 | Suspendoidun taskin `TB_WMCUR` ei ole GC-juuri | piilevä | +20 | – | 1 |
| 7 | Taskin kuollessa vain nykyinen ikkuna suljetaan | bugi (vahvistettu) | +25 | +10 | 2 |
| 8 | Fokus ei nosta ikkunaa; ei RAISE-opia | puute (plan 3b) | +2 | +70 | 3 |
| 9 | `desk_next` IRQ:sta kesken maalauksen | väläys | +25 | – | 4 (valinnainen) |
| 10 | `SPAWN`in oletuskursori 0,0 jaetussa ROOTissa | kosmeettinen | +12 | – | 4 (valinnainen) |
| 11 | `AT` toisen taskin nykyiseen ikkunaan | rajoite | – | – | dokumentoidaan |
| 12 | SHIFT luetaan edellisen skannauksen SHFLAGista | kosmeettinen | +15 | – | 4 (valinnainen) |

Vaiheet 1 ja 2 ovat korjauksia, 3 on suunnitelman 3b lupaama ominaisuus,
4 on harkinnanvaraista. Jokainen kohta on oma committinsa omalla testillään;
`make test` ajetaan jokaisen jälkeen.

## 1. Vaihe 1: pienet kernelikorjaukset

Järjestys on tarkoituksellinen: 5 ensin (vapauttaa tavut), sitten 1-4 ja 6.

### 1.5 `GETC` kutsuu `kbd_getchar`ia (`src/builtins.asm` `builtin_getc`)

`_bgc_spin` toistaa `kbd_getchar`in silmukan (shell-retry-nollaus,
fokusvartio, GETIN, yield) mutta ilman `wm_idle_paint`ia, joten GETC-silmukka
ei maalaa odottaessaan. Korvataan koko runko:

```
builtin_getc:
    preamble_call(0, 0)
!:  jsr kbd_getchar          // V4' sisäkkäin, kuten INPUT
    beq !-                   // 0 = desktopin paluu-"näppäin": ei GETC:n asia
    sta B0
    jsr str_alloc_1_b0
    jmp postamble
```

`kbd_getchar` nollaa `t_shell_retry`n itse. 0-näppäin voi tulla vain koko
ruudun desktopin haltijalle eli EDITille, ei Admiral-koodin GETC:lle, mutta
`beq` maksaa 2 t ja sulkee tapauksen. Säästö noin 25 t.

Testi: olemassa olevat GETC-testit (`test_task.py`
`test_only_focused_task_reads_keyboard`) riittävät; lisätään tarkistus, että
GETC-odotuksessa oleva task maalaa `WM_REFRESH_PENDING`in (hw).

### 1.1 `KEY()` kunnioittaa fokusta (`builtin_key`)

Fokusoimaton task, joka pollaa `KEY()`:tä, syö fokusoidun shellin näppäimet
(koe: spawnattu task sai 'A':n, joka oli tarkoitettu taskille 0).

```
builtin_key:
    preamble_call(0, 0)
    ldx ts_cur
    lda #0
    sta t_shell_retry,x
    cpx TASK_FOCUS           // vain fokusoitu task lukee; muille NONE
    bne _bky_empty
    inc $01 ...
```

+5 t. Ei yieldiä: KEY on ei-blokkaava ja kutsujan silmukka on lauseita,
joten preemptio hoitaa vuorottelun.

Testi (hd): kaksi taskia, fokus taskilla 0, task 1 pollaa `KEY()`:tä
silmukassa; puskuriin 'A'; taskin 0 `GETC()` saa sen ja task 1 näkee vain
NONEa. README: KEY() palauttaa NONE, kun taskilla ei ole fokusta.

### 1.2 Repaint-pyyntö ei jää roikkumaan ilman WM:ää (`src/wmcore.asm` `wm_idle_paint`)

`wm_screen_unlock`/`desk_release` ja IRQ:n CTRL+C=-polku asettavat
`WM_REFRESH_PENDING`in riippumatta `WM_FLAGS` bit 0:sta, ja `wm_idle_paint`
palaa heti, kun WM on pois, nollaamatta lippua. Yksi EDIT-käynti tai
CTRL+C= ilman WM:ää, ja jokainen `parser_stmt` kutsuu `wm_stmt_paint`ia
lopun sessiota: mitattu 786 sykliä lausetta kohti.

Korjaus yhteen paikkaan, kuluttajaan, ei asettajiin: silloin se kattaa
myös tulevat asettajat, ja `test_desktop.py`n nykyiset `h`-testit (WM
pois), jotka odottavat lipun olevan 1 heti unlockin jälkeen, pysyvät
ennallaan.

```
wm_idle_paint:
    lda WM_REFRESH_PENDING
    beq _wip_done
    lda WM_FLAGS
    lsr
    bcc _wip_drop            // WM pois: ei mitään maalattavaa, pyyntö pois
    bne _wip_done            // bit 1/2: EDIT tai piilotettu desktop, odota
    ...
_wip_drop:
    lda #0
    sta WM_REFRESH_PENDING
_wip_done:
    rts
```

`lsr` jättää A:han bitit 1-2 siirrettyinä, joten `bne` korvaa nykyisen
`cmp #1`. +5 t. Pluginin `op_refresh` nollaa lipun jo nyt, kun WM on pois
(`_rf_off`), joten käytös on yhdenmukainen.

Testi (h): `wm_screen_lock` + `wm_screen_unlock` ilman WM:ää, sitten
`wm_idle_paint`; lippu on 0. Toinen (hd): sama tilanne ja lause
`A = 1`; `wm_stmt_paint`ia ei kutsuta toista kertaa (laskuri
`h.call`-koukulla tai lippu 0 ensimmäisen lauseen jälkeen).

### 1.3 `wm_reactivate` säilyttää RV:n

`ts_load_target_zp` palauttaa tulevan taskin ZP-tiedoston (RV mukaan
lukien) ja hyppää `wm_reactivate`en, jonka runko kutsuu `dict_get`iä
(`wm_dget_x`) ja kirjoittaa RV:n. Yksikään nykyinen vaihtopiste ei pidä
RV:tä elossa (`_pex_loop` ei kutsu `parser_stmt`ia EOF:lla), mutta
sopimusta ei ole kirjattu, ja seuraava vaihtopiste voi rikkoa sen.

Korjaus maksaa 0 t: RV ($0E-$0F) on heti W0:n ($10) alapuolella, joten
nykyinen säästösilmukka laajenee kahdella tavulla:

```
wm_reactivate:
    ldx #9
!:  lda RV,x                 // $0E..$17 = RV, RV+1, W0..W3
    pha
    dex
    bpl !-
    jsr _wm_reactivate_body
    ldx #0
!:  pla
    sta RV,x
    inx
    cpx #10
    bne !-
    rts
```

`sys.inc`n `SYS_WM_REACTIVATE`-kommentti: "keeps RV and W0-W3". Kukaan ei
lue RV:tä `wm_reactivate`sta (tulos on `wm_buf`-cachessa ja CURBUF-slotissa).

Testi (h): RV = $1234, `wm_reactivate` ikkunallisessa tilassa, RV ennallaan.

### 1.4 Vaihto aloittaa uuden viipaleen (`src/task.asm` `ts_load_target_zp`)

`task_switch` ei kosketa `TASK_TICKS`iä eikä `TASK_SWITCH_PENDING`iä.
Yieldin (GETIN-pollaus, RECV, SLEEP) kautta vuoron saanut task perii
edellisen viipaleen rippeet ja voi menettää vuoron ensimmäisellä
lauseellaan. `ts_load_target_zp` on yhteinen `task_switch`ille ja
`task_exit`ille, joten nollaus sen alkuun kattaa molemmat:

```
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS           // tuleva task saa täyden viipaleen
    lda #0
    sta TASK_SWITCH_PENDING
```

+10 t. IRQ kirjoittaa `TASK_TICKS`iä, mutta `sta` on atominen eikä IRQ
lue vanhaa arvoa, joten `sei`-kehystä ei tarvita.

Testi (h): kaksi taskia, `TASK_TICKS = 1`, `TASK_SWITCH_PENDING = 1`,
`task_switch`; sen jälkeen `TASK_TICKS == TASK_SLICE_TICKS` ja lippu 0.

### 1.6 Suspendoidun taskin ikkuna on GC-juuri (`task_gc_mark_all`)

`kroots_mark` merkitsee vain ajossa olevan `wm_cur_h`:n; suspendoitujen
taskien `TB_WMCUR` ei ole juuri. Jos task ei pidä ikkunaansa muuttujassa
(`SEND(Q, WM.WINDOW(...))` ja `USE`) ja toinen task sulkee sen, dict
vapautuu ja handle voi kierrättyä uudeksi ikkunaksi; `wm_find_idx_c`
hyväksyy sen ja task jatkaa kirjoittamista väärään ikkunaan.

Lisäys `_tgma_walk`in jälkeen, `t_res`-merkinnän perään, vain
suspendoiduille (ajossa olevan `TB_WMCUR` on vanhentunut kopio, jonka
merkitseminen voisi osua vapaaseen handleen):

```
    cpx ts_cur
    beq _tgma_next
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr              // $4C = &TB_WMCUR
    ldy #0
    lda ($4C),y
    sta W1
    iny
    lda ($4C),y
    sta W1+1
    jsr _tgma_gray_w1        // 0 = koko ruutu: ohitetaan
```

Noin +20 t. Seuraus: toisen taskin sulkema ikkuna jää elämään
listaamattomana, kunnes omistaja vaihtuu ROOTiin switch-inissä
(`_wra_windowed` → `_wm_root_to_cur`), minkä jälkeen se vapautuu. Juuri
tämä on haluttu käytös.

Testi (h, kernelitaso): spawnattu task suspendoituna, sen `TB_WMCUR`
osoittaa dictiin, johon ei viitata muualta; `gc_collect`; dict on yhä
varattu. Vertailu: sama ilman korjausta vapauttaa sen (testi
dokumentoi syyn).

## 2. Vaihe 2: ikkunalla on omistaja, exit sulkee kaikki omat

Task, joka avasi ikkunat A ja B, teki `USE(P=A)` ja kuoli, jättää B:n
`WINDOWS`-listaan ikuisesti: handle kuoli taskin scopen mukana, joten
kukaan ei voi sulkea sitä. `wm_task_release` poistaa vain nykyisen ikkunan,
koska ikkunadictissä ei ole omistajaa.

### 2.1 Omistaja-avain `"O"`

Ikkunadictiin lisätään `"O"` = luojataskin indeksi (INT). Kernelin
avaintaulukkoon (`src/wmcore.asm` `wm_key_tab`) uusi statiikka `WM_STR_O`
(11 t) ja taulukkoon sana (2 t); `sys.inc`: `WMK_O = 16`. Pluginin `_mkwin`
kirjoittaa sen samalla tavalla kuin R/C:n (`jsr SYS_TASK_CUR; ldx #WMK_O;
lcall(_dset_int)`, noin 10 t pluginia). `ts_cur` asuu kernelin kuvassa,
ei kiinteässä RAMissa, joten plugin ei saa lukea sitä osoitteella: uusi
slotti 61 `SYS_TASK_CUR` (A = ajossa olevan taskin indeksi; lehti, ei
GATE) maksaa 3 t taulukkoa + 4 t koodia. Slotteja 62-63 jää vapaaksi.

ROOT syntyy samasta `_mkwin`istä ja saa O = käynnistäjän indeksi; se ei
haittaa, koska ROOT (indeksi 0) ohitetaan aina. Taskin indeksin
uudelleenkäyttö ei sekoita: kuoleva task siivoaa kaikki omansa, joten
vanhoja O-arvoja ei jää listaan. Panikoinut task säilyttää ikkunansa
(`wm_panic_reset_task` ei vapauta), ja se on sama task edelleen.

### 2.2 `wm_task_release` kävelee listan lopusta

```
wm_task_release:
    WM pois → rts
    len(WINDOWS) → WMS_T0            // list_len (V4')
_wtr_loop:
    dec WMS_T0
    beq _wtr_flag                    // indeksi 0 = ROOT, kuolematon
    W0 = WINDOWS[WMS_T0]             // list_get → RV → W0
    ldx #WMK_O ; jsr wm_dget_byte_x
    cmp ts_cur
    bne _wtr_loop
    WINDOWS.del(WMS_T0)              // _wm_push_windows + _fs_push_ax + list_del
    jmp _wtr_loop
_wtr_flag:
    lda #1 ; sta WM_REFRESH_PENDING
    rts
```

Lopusta alkuun, jotta poisto ei siirrä käymättömiä indeksejä. Nykyinen
`_wm_cur_to_w0`-haara ja ROOT-vertailu poistuvat; nettolisäys noin 18 t,
slotin kanssa 25 t.
`WMS_T0` on vapaa, koska `wm_find_idx_c`ia ei enää kutsuta tässä.

Semantiikan muutos: nykyinen koodi sulkee taskin *nykyisen* ikkunan, vaikka
toinen task olisi luonut sen; uusi sulkee taskin *luomat* ikkunat ja jättää
lainatut rauhaan. Toisen taskin luomaa ikkunaa käyttävä task putoaa ROOTiin
seuraavassa switch-inissä, kuten nyt (`test_resume_after_window_closed_falls_back_to_root`).

Testit (hw): (a) task avaa A ja B, USE(A), exit → `WINDOWS`-pituus 1;
(b) task 0 avaa C, task 1 USE(C), task 1 exit → C on yhä listassa;
(c) nykyinen `test_task_exit_closes_its_window` pysyy.

Dokumentointi: README:n WM-osaan "ikkuna sulkeutuu luojansa mukana";
CLAUDE.md:n ikkunadict-kuvaukseen `"O"`.

## 3. Vaihe 3: RAISE ja fokusnosto

Fokus on taskikohtainen (`TASK_FOCUS`), z-järjestys on `WINDOWS`-lista,
eikä niitä kytketä toisiinsa: CTRL+C= voi antaa fokuksen taskille, jonka
ikkuna on kokonaan toisen alla, ja käyttäjä kirjoittaa sokkona.
Suunnitelman 3b "fokusvaihto nostaa taskin ikkunan päällimmäiseksi" ei
toteutunut. Molemmat osat menevät pluginiin.

### 3.1 Op 7: `RAISE(P)`

`plugins/wmcore.asm`: `optab`iin `.byte 2 / .word loff(op_raise)`,
selektoriraja `cmp #7` → `cmp #8`. Runko:

```
op_raise:
    lcall(_require_listed)           // W0 = P, A = z
    sta P_Z
    (z == len-1) → _ret_none         // jo päällimmäinen
    push WINDOWS ; push P_Z ; SYS_LIST_DEL
    push WINDOWS ; push W0  ; SYS_LIST_APPEND
    jsr SYS_WM_REACTIVATE            // nykyisen ikkunan z muuttui
    lcall(_refresh)
    ljmp(_ret_none)
```

Noin 45 t pluginia. `examples/wm.admiral`: `W["RAISE"] = "RETURN ME._C(7, P)"`.
P:n handle pysyy RS:llä `_require_listed`n jälkeen samaan tapaan kuin
`op_close`ssa, joten `list_append`in mahdollinen GC on turvallinen.

### 3.2 Fokusvaihto nostaa fokusoidun taskin nykyisen ikkunan

Pyyntölipun arvo kertoo syyn: 1 = pelkkä repaint, 2 = fokus vaihtui.
Kernel asettaa 2:n kahdessa paikassa: IRQ:n `_irq_cbm_win` ja
`desk_release`n näkyvä haara (EDITistä paluu antaa fokuksen palaajalle).
Molemmat ovat `lda #1` → `lda #2` eli +0 t; `desk_next`in ikkunadesktopiin
palaava haara samoin (+0 t). Taskin exit ja CLOSE jättävät 1:n.

Pluginin `op_refresh` argc 0 -polulla (kernelin kutsu):

```
    lda WM_PENDING_ADDR
    cmp #2
    bne _rf_plain
    jsr SYS_WM_FOCUS_CUR             // W0 = fokusoidun taskin ikkuna, 0 = ei
    (0 tai ei listattu) → _rf_plain
    lcall(_raise_w0)                 // op_raisen runko ilman refreshiä
_rf_plain:
    lcall(_refresh)                  // nollaa lipun
```

Noin 25 t pluginia; `op_raise` ja tämä jakavat `_raise_w0`:n. Nosto tapahtuu
siinä taskissa, joka sattuu maalaamaan, ja `SYS_WM_REACTIVATE` korjaa vain
sen oman `wm_idx`n; suspendoidut taskit saavat omansa switch-inissä.

Käytös: CTRL+C=-kierto nostaa ikkunan kuin hiiren klikkaus. Jos joku
haluaa fokusoidun ikkunan pysyvän alla, se ei ole mahdollista; hyväksytään,
koska yhden ruudun WM:ssä piilossa oleva fokus on aina virhe.

Testit (hw): (a) `RAISE(P)` siirtää P:n listan loppuun ja MAP:n solut P:n
alueella saavat sen indeksin; (b) kaksi taskia päällekkäisillä ikkunoilla,
`task_focus_next` + lippu 2 + `wm_idle_paint` → fokusoidun ikkuna on
viimeisenä; (c) lippu 1 ei nosta mitään.

README: `WM.RAISE(P=)` ja maininta fokusnostosta. `PLANS/multitasking.md`
3b: merkitään toteutuneeksi.

## 4. Vaihe 4: valinnaiset

### 4.1 Desktopin vaihto siirretään IRQ:sta turvalliseen pisteeseen

`desk_next` muuttaa `DESK_VIS`iä ja `WM_FLAGS` bit 2:ta IRQ:sta.
`_refresh` ja EDITin rivipiirto eivät tarkista bittiä solu kerrallaan, joten
vaihto kesken maalauksen vuotaa soluja väärälle ruudulle. Seuraava repaint
(DESK_REDRAW tai pyyntölippu) korjaa sen, eli kyse on väläyksestä, ei
korruptiosta.

Siistimpi malli: IRQ asettaa vain `DESK_REQ = 1`, ja `wm_idle_paint`
(key-wait ja `parser_stmt`) kutsuu `desk_next`in, kun lippu on päällä.
Viive on korkeintaan yksi lause tai yksi GETIN-pollaus, ja EDIT odottaa
`kbd_getchar`issa, jossa `wm_idle_paint` ajetaan. Pitkä builtin viivästyttää
vaihtoa, kuten se viivästyttää fokusvaihdon repaintinkin. +25 t kernelille,
`sei`-kehys `desk_next`in ympäriltä jää tarpeettomaksi. Tehdään, jos
väläys häiritsee VICE-kokeissa.

### 4.2 `SPAWN` perii vanhemman kursorin

Uusi task jakaa ROOTin ja aloittaa kohdasta 0,0, eli kirjoittaa ruudun
yläreunan päälle. Vanhemman `SCREEN_ROW/COL` kopioituna lapsen
ZP-tiedostoon (+12 t) lapsi jatkaa siitä, mihin vanhempi jäi. Kursorit
eriytyvät silti heti; oikea ratkaisu on ikkuna per task, jonka shell
(`shwin.admiral`) jo tekee. Tehdään vain, jos oletusshellin käytös
häiritsee.

### 4.3 SHIFT suoraan matriisista

IRQ lukee SHIFTin KERNALin edellisen skannauksen `SHFLAG`ista ($028D), joten
CTRL+SHIFT+C= vaatii C=:n painamista viimeisenä. Oma sarakeskannaus (rivi 1
bit 7 = vasen SHIFT, rivi 6 bit 4 = oikea) maksaa noin 15 t ja poistaa
ehdon. Kosmeettinen.

### 4.4 Dokumentoitavat rajoitteet (ei koodia)

- `WM.AT(P=, X=, Y=)` siirtää elävän kursorin vain kutsujan nykyisessä
  ikkunassa. Toisen taskin nykyisen ikkunan kursori asuu sen ZP-tiedostossa,
  ja dictin R/C luetaan vain `USE`-vaihdossa; AT siihen jää näkymättömäksi.
  README:n AT-riville.
- `WM_FLAGS` bit 1 ei erota näkyvää ja piilotettua koko ruudun desktopia.
  Invariantti "desktopin haltija piirtää vain näppäimen jälkeen, ja saa
  näppäimiä vain näkyvänä" pitää, mutta se on konventio. Kommentti
  `src/wmcore.asm`in Desktops-lohkoon.
- `wm_screen_lock` taustataskista vie ruudun ja fokuksen heti. Tarkoitettu
  käytös (EDIT avautuu), kirjataan `SYS_SCREEN_LOCK`in kommenttiin.

## 5. Testit ja hyväksyntä

Uudet testit kohdittain (nimet viitteellisiä):

| Kohta | Tiedosto | Testi |
|---|---|---|
| 1.1 | `test_task.py` | `test_key_returns_none_without_focus` (hd) |
| 1.2 | `test_desktop.py` | `test_idle_paint_drops_request_without_wm` (h), `test_stmt_paint_runs_once_without_wm` (hd) |
| 1.3 | `test_wmcore.py` | `test_reactivate_keeps_rv` (h) |
| 1.4 | `test_task.py` | `test_switch_starts_fresh_slice` (h) |
| 1.5 | `test_task.py` | `test_getc_paints_while_waiting` (hw) |
| 1.6 | `test_task.py` | `test_gc_keeps_suspended_task_window` (h) |
| 2 | `test_task.py` | `test_task_exit_closes_all_its_windows`, `test_task_exit_keeps_borrowed_window` (hw) |
| 3 | `test_wm.py` | `test_raise_moves_window_to_top`, `test_focus_change_raises_window`, `test_plain_refresh_does_not_raise` (hw) |

Hyväksyntä: `make test` vihreä; `make prg` ja kernelin koko kirjataan
jokaisen vaiheen Toteutuma-riville; VICE-koe `shwin.admiral`illa kahdella
shellillä (CTRL+C= nostaa ikkunan, EDIT-käynti ilman WM:ää ei hidasta
REPLiä).

## 6. Toteutuma (kirjataan vaihe kerrallaan)

**Vaiheet 1-3 ja 4.4 tehty 2026-11-03.** Vaiheen 4 valinnaiset (4.1-4.3)
jätettiin tekemättä suunnitelman mukaisesti.

- Vaihe 1 kuten suunniteltu: GETC → `kbd_getchar` (0-näppäin ohitetaan
  `beq`-silmukalla), KEY():n `cpx TASK_FOCUS`, `wm_idle_paint` pudottaa
  pyynnön WM:n ollessa pois (`lsr/bcc/bne`), `wm_reactivate` säästää
  $0E-$17 (RV + W0-W3) nollakustannuksella, viipaleen nollaus
  `ts_load_target_zp`n alussa, `task_gc_mark_all` merkitsee suspendoitujen
  `TB_WMCUR`in. `test_wm.py`n vanha
  `test_key_wait_skips_repaint_without_wm` kirjasi vanhan käytöksen;
  korvattu `..._drops_request_without_wm`illa.
- Vaihe 2: `"O"` (`WMK_O = 16`, `WM_STR_O`), slotti 61 `SYS_TASK_CUR`,
  `wm_task_release` kävelee listan lopusta ja poistaa omat; lippu asetetaan
  vain, jos jotain poistui. Lainattu ikkuna jää omistajalleen
  (`test_task_exit_keeps_borrowed_window`).
- Vaihe 3: op 7 toteutettu, mutta **`RAISE` on kielen avainsana
  (`TK_RAISE`)**, joten wrapperin nimi on `WM.TOP(P=)`. Pyyntölipun arvo 2
  asetetaan IRQ:n CTRL+C=-polulla, `desk_release`n näkyvässä haarassa,
  `desk_next`in ikkunadesktop-haarassa ja `task_exit`in fokuksen
  siirrossa. `_refresh` ei enää ylikirjoita seisovaa pyyntöä piilotettuna
  (2 säilyy paluuseen). `_raise_w0` ohittaa ROOTin (z = 0): MAP-rakennus
  olettaa ROOTin indeksiin 0, ja spawnatun taskin oletusikkuna on ROOT,
  joten fokusnosto ilman ohitusta nosti ROOTin kaiken päälle (löytyi
  `test_desktop.py`n EDIT-testeistä). Huomio pluginissa: `lcall` tuhoaa
  A:n, joten z talletetaan `P_Z`:aan ennen kutsua.
- 4.4: AT-rajoite README:ssä, bit 1 -konventio ja taustataskin lock
  `src/wmcore.asm`in kommenteissa.

Kernel 31 842 → 31 900 t (+58; arvio oli +40: viipaleen nollaus 10,
GC-merkintä 20, slotti 7, omistajakävely ja `task_exit`in lippu loput,
GETC:n −25 vastaan). Plugin `plugin_wmcore.bin` 2 129 → 2 269 t (+140).
Testejä lisätty 16 (KEY-fokus, pyynnön pudotus ×2, RV, viipale, GETC-maalaus,
GC-juuri, exit ×2, omistaja, TOP ×5, fokusnosto ×2); koko sarja 1 935
testiä vihreä, `make` tuottaa levykuvan.
README, CLAUDE.md, EXTENSIONS.md, `examples/help.admiral` ja
`PLANS/multitasking.md` 3b päivitetty.
