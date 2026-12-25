# Pienet kokonaisluvut suoraan paikassa (tagged immediates)

Tila: **toteutettu 2026-12-25** (vaiheet 0, 1 ja 2; työpuussa, lähtötila commit `314d72f`). Alla ensin toteutuksen yhteenveto ja mittaukset, sen jälkeen alkuperäinen suunnitelma sellaisenaan — sen tavu- ja sykliluvut ovat arvioita, ja kohdat, joissa toteutus poikkeaa, on lueteltu yhteenvedossa.

## Toteutus

### Päätökset (käyttäjältä 2026-12-25)

1. **Plugin-argumentit kulkevat arvosanoina** (ei kahvoitusta jakelijassa). ABI muuttui: uusi hyppytaulun paikka 51 `SYS_ARG_INT` (`$08B9`), grafiikkapluginit muutettu ja käännetty uudelleen.
2. **`5 IS 5` on `TRUE` ja `ID(5)` on 11** — hyväksytty.
3. **Levyformaatti muuttui samassa muutoksessa.**

### Mitä tehtiin

- **Arvosana**: `0` = tyhjä, parillinen = kahva, pariton = pieni luku `2n + 1` (−16384…16383). Kaikki kahvat parillisissa osoitteissa: taskialueeseen täytetavu (`TA_IMG`, alueen alapäähän; `TASK_AREA_SIZE` `$192F` → `$1930`), `.align 2` jokaisen staattisen kahvan edessä, `.errorif`it molemmille katoille ja staattisille.
- **Tyypin luku**: `w0_type` / `w1_type` / `rv_type` / `rs_peek_w0_type` (handle.asm); jokainen tyypinluku arvolle, jonka tyyppiä ei tiedetä, kulkee niiden kautta (parser, assign, dict, print, str, builtins, float, array, val, shell).
- **Tuottajat**: `alloc_int_x` (+ `alloc_inline_int`, `alloc_int_b0`) valitsee muodon arvon mukaan; `alloc_int_a` / `_sa` ovat aina sanoja, `alloc_int_ax` sana kun X < `$40`. `alloc_int_box` tekee aina kahvan, `alloc_int_zbox` kahvan arvolle 0 (levylatauksen paikanpitäjä). Pieni luku ei kulje `_alloc_tick`in kautta.
- **Lukijat**: `int_load_a` / `_b`, `int_index_w1_b5b6`, `int_to_unsigned_byte_W0`, `_num_w0_to_fac1` / `_fac2`, `val_truthy`, `val_cmp` (kaksi pientä suoraan sanoina; pieni + kahvallinen INT ilman kehystä `VC_TMP`in kautta), `dict_find`in luotain, keräin (`_gm_visit`, `_gm_slot` ohittavat parittoman sanan).
- **`INT_0` ja `INT_1` poistettu**; vakiot `SMALL_INT_0` / `SMALL_INT_1` (defs.asm), `SYSD_INT0` / `SYSD_INT1` ovat sanat `$0001` / `$0003`. `INT_MAX` on yhä kahva.
- **Levy**: REF 0 = seuraavan tietueen olio, pariton = pieni luku sellaisenaan, 2 / 4 / 6 = `NONE` / `FALSE` / `TRUE`, `2n` = listan alkio `n − 1` (ensimmäinen tietue on REF 8). `SAVE` kirjoittaa INT-tietueen vain alueen ulkopuoliselle luvulle; `LOAD` hyväksyy minkä tahansa arvon INT-tietueessa. Yhden STR- tai CODE-tietueen virta on tavulleen sama kuin ennen, joten `tools/pack_str_record.py` ja `tools/build_plugin.py` eivät muuttuneet (toisin kuin suunnitelma oletti) ja vanhat ohjelma- ja plugin-tiedostot latautuvat; säiliöitä tai lukuja sisältävät vanhat tiedostot eivät.
- **Pluginit**: `arg_int_x` (int_util.asm) = `SYS_ARG_INT`: X = argumenttirekisterin ZP-osoite, sana korvataan luvun 16 alimmalla bitillä (kumpi tahansa muoto), A = alatavu, X += 2 (peräkkäiset argumentit peräkkäisillä kutsuilla), muu kuin INT on `ERR_TYPE`, ei varauksia. `SYS_TAB_END` `$08B9` → `$08BC`, BASIC-tynkä `SYS2236`. Kahdeksan grafiikkapluginia (`plugins/gfx/*`) lukevat argumenttinsa sen kautta; SORT ja EDIT tarkistavat sanan bitin 0 ennen `H_TYPE`n lukua (suunnitelma väitti, ettei niitä tarvitse muuttaa: `S(5)` ja `E(5)` olisivat lukeneet tyypin nollasivulta).
- **Vaihe 2**: `int_add` ja `int_sub` laskevat kaksi paritonta sanaa purkamatta (V → pitkä polku), `led_plus` hyppää kahdelle pienelle suoraan `int_add`iin, `num_pair` palaa heti kahdelle pienelle. **Ei tehty, mittauksen perusteella:** `nud_int`in oikopolku (literaali maksaa 566 sykliä, josta muodon valinta alle 100; `count`-ohjelmassa 0,2 % sykleistä) ja laskuri-`FOR`in oma yhteenlasku (`int_add` on pikapolun jälkeen 108 sykliä kierrosta kohden, 1,0 % `count`in sykleistä).

### Tarkistuslistan löydökset

- "Ylätavu 0 = tyhjä" -testejä löytyi keräimestä (`_gm_visit`) ja levyn `_dk_visit`istä; molemmat testaavat nyt parittomuuden ensin. Sanat `$0001`…`$00FF` on testattu säiliöiden paikoissa ja keräimen yli (`test_the_collector_leaves_page_zero_alone`: nollasivulle ei kirjoiteta merkkibittiä).
- INT-kahvan muokkaus paikallaan: vain levylatauksen paikanpitäjä (`_dld_morph`) → `alloc_int_zbox`. `disk_deserialize` pitää juuren arvosanan HW-pinossa (se voi olla pieni luku, jolla ei ole listapaikkaa).
- Laskuri-`FOR`in askeleen etumerkki luettiin kahvan `H_SIZE+1`:stä: pienelle luvulle se on sanan ylätavu.
- `array_merge`n toisen operandin tyyppi ja `stmt_del` / `stmt_for` / `led_dot` / `_llp_framed` / `_llcc`n paluuarvon tarkistus lukivat tyypin suoraan.
- Testivaljaat: `Harness.make_int` tekee aina kahvan (`alloc_int_box`), `int_word(n)` ytimen normaalimuodon, `int_of(sana)` ja `type_of(sana)` lukevat kumman tahansa muodon; 50 suoraa `H_TYPE`-lukua 19 testitiedostossa vaihdettu `type_of`iin.

### Mitattu

| | ennen (`314d72f`) | nyt |
|---|---|---|
| Ydin (`admiral.prg`) | 20 587 t | 21 045 t (**+458 t**; tavoite oli ≤ 300) |
| Keko tekstikonfiguraatiossa | 36 447 t | 35 988 t (32 kt:n säännön marginaali 3 220 t) |
| 1000 pienen luvun lista (`MEM()`-erotus) | noin 10 kt | **2 078 t** (isoilla luvuilla 10 942 t) |
| Testit | 4 070 | 4 446 läpi (uudet: `tests/test_small_ints.py` 366, SORT / EDIT -argumentit) |

Ytimen kasvu rutiineittain (symbolitaulujen erotus): `val_cmp` +111 (josta pieni + kahvallinen INT ilman kehystä noin 60), `int_load_a` / `_b` +56, `arg_int_x` +30, `int_index_w1_b5b6` +37, `int_add` + `int_sub` +76 (vaihe 2), `alloc_int_*` +49, tyyppirutiinit +31, `int_to_unsigned_byte_W0` +18, levy +23, `led_plus` + `num_pair` +18 (vaihe 2), loput alle 10 kukin; `INT_0` / `INT_1` −16. Vaiheen 1 osuus on noin 360 t, vaiheen 2 noin 95 t. Karsittavaa on lähinnä `val_cmp`in sekamuotopolussa (60 t, hinta: `I < 100000` pienellä `I`:llä kulkisi kehystetyn polun kautta, noin +700 sykliä vertailua kohden) — jätetty nopeuden hyväksi.

`make profile` (syklit / keruut), lähtötaso → nyt:

| Ohjelma | ennen | nyt | muutos |
|---|---|---|---|
| loop | 2 806 492 / 3 | 2 474 038 / 0 | −11,8 % |
| vars | 5 549 297 / 6 | 4 796 455 / 0 | −13,6 % |
| func | 3 314 008 / 3 | 3 091 905 / 1 | −6,7 % |
| attr | 2 477 214 / 2 | 2 235 049 / 0 | −9,8 % |
| sub | 2 712 547 / 3 | 2 412 350 / 0 | −11,1 % |
| call0 | 2 172 743 / 2 | 1 959 450 / 0 | −9,8 % |
| call2 | 3 132 756 / 3 | 2 870 641 / 1 | −8,4 % |
| names | 4 110 087 / 3 | 3 797 414 / 0 | −7,6 % |
| count | 2 452 389 / 0 | 2 355 714 / 0 | −3,9 % |
| render | 821 281 / 0 | 797 941 / 0 | −2,8 % |
| target | 3 205 697 / 4 | 3 023 145 / 2 | −5,7 % |
| member | 3 098 344 / 2 | 2 840 366 / 0 | −8,3 % |
| bcall | 3 658 192 / 4 | 3 270 339 / 0 | −10,6 % |
| strm | 2 010 444 / 2 | 1 903 652 / 1 | −5,3 % |

Hyväksymiskriteerit: testisarja läpi ✔; `make` tuottaa levykuvan ✔; VICE-savutesti (x64sc, oikea KERNAL ja 1541-emulaatio: käynnistys, `PRINT`, `IS` / `ID`, `SAVE` / `LOAD`, laskuri-`FOR` alueen rajan yli, HIRES-kirjaston `COLOR` / `DRAW` / `PLOT` / `TEXT` / `SHOW`, SORT, EDIT) ✔; `loop`, `vars`, `count`, `sub`, `attr` 0 keruuta ✔; yksikään ohjelma ei hidastunut ✔; 1000 luvun lista alle 2,2 kt ✔; **ydin kasvoi 458 t, ei ≤ 300 ✘**. VICEssä ei kokeiltu: MC- ja TEXT-kirjastot (samat argumenttirutiinit kuin HIRES; py65-testit `tests/test_gfx.py` kattavat ne), kahden konsolin käyttö.

---

Alkuperäinen suunnitelma (kirjattu 2026-12-25 ennen toteutusta; lähtötilana siinä commit `b284891`, ydin 20 712 tavua):

## Miksi

Mitattu `make profile`lla (2026-12-25):

- Lähes kaikki varaukset ovat kokonaislukuja. `loop`: kolme keruuta eli vähintään noin 770 varausta, joista 4 on datalohkoja. `vars`: noin 1 500 varauksesta 15 on datalohkoja.
- Keruu ajetaan käytännössä lukuroskan takia, ja se vie näissä ohjelmissa 2,4–2,6 % sykleistä.
- Luku maksaa muistissa 10 tavua (8 kahva + 2 paikka): tuhannen luvun lista on noin 10 kt noin 35 kt:n keosta.

Tavoite: luku välillä −16384…16383 ei varaa mitään ja vie 2 tavua. Kaikki muu (kahvat, merkintä ja lakaisu, tiivistys, 32-bittinen aritmetiikka) pysyy.

## Esitysmuoto

Paikan, RS:n, `RV`:n tai W-rekisterin 16-bittinen sana on jokin kolmesta:

| Sana | Merkitys |
|---|---|
| `0` | tyhjä paikka (kuten nyt) |
| parillinen, ei 0 | kahva (kuten nyt) |
| pariton | pieni luku `n`, sana = `2n + 1` |

- **Pakkaus:** `sec / rol lo / rol hi`, kun arvo mahtuu 15 bittiin etumerkkeineen: 32-bittisen arvon bitit 14–31 ovat kaikki samat.
- **Purku:** `lda hi / cmp #$80 / ror hi / ror lo`, sitten etumerkin laajennus 32 bittiin.
- **Esimerkit:** 0 → `$0001`, 1 → `$0003`, −1 → `$FFFF`, 16383 → `$7FFF`, −16384 → `$8001`.
- **Lista `[1, 2, 3]`:** lohko `03 00 | 03 00 | 05 00 | 07 00`, yhteensä 16 tavua kahvoineen (nyt 40).

Edellytys: **jokainen kahva on parillisessa osoitteessa.**

- **Dynaamiset kahvat ovat nyt parittomissa osoitteissa.** `HEAP_HANDLE_START` (`$FFF8`, grafiikkakonfiguraatiossa `$DC00`) ja `SIZEOF_HANDLE` (8) ovat parillisia, mutta `TASK_AREA_SIZE` on `$192F` (6 447: lepokuva 327 + konsoli 1 000 + 2 × `$A00`), joten `task_boot0`n jälkeen `NEXT_HANDLE` on `$E6C9` (grafiikassa `$C2D1`) ja jokainen kahva pariton. Korjaus: taskialue parilliseksi (yksi täytetavu `TA_*`-asetteluun, hinta 1 tavu kekoa) ja `.errorif` sekä `TASK_AREA_SIZE`n että molempien `HEAP_HANDLE_START`ien pariteetille. Testivaljaat käynnistyvät samaa polkua (`_boot`), joten ne seuraavat mukana; `h.handle_top`ia siirtävät testit tarkistetaan.
- Staattiset oliot (`statics.asm`: `NONE`, `TRUE`, `FALSE`, `INT_MAX`, `FLOAT_ONE`, nimivakiot, `BUILTIN_FN`) ovat nyt mielivaltaisissa osoitteissa: jokaisen kahvan eteen `.align 2` ja perään `.errorif`, joka tarkistaa pariteetin. `int_load`in oletus, että `TRUE` ja `FALSE` eroavat osoitteen alatavussa (`.errorif` int_util.asm:ssä), pitää säilyä asettelun jälkeen.
- Testivaljaiden käsin sijoittamat kahvat (`place_int`, `place_str`, … `h.scratch + off`) pitää olla parillisissa osoitteissa; `conftest` voi tarkistaa sen.

## Säännöt

1. **Tuottajat normalisoivat.** Jokainen kokonaisluvun tuottaja kulkee jo yhden rutiinin läpi (`alloc_int_x`, jonka sisääntuloja ovat `alloc_inline_int`, `alloc_int_b0`, `alloc_int_a` / `_ax` / `_sa`). Sen alkuun tulee aluetarkistus: mahtuva arvo palautetaan sanana `RV`:ssä ilman `_alloc_tick`iä ja kahvaa.
2. **Lukijat hyväksyvät molemmat muodot.** `int_load_a` / `int_load_b` (22 kutsua), `int_index_w1_b5b6`, `int_to_unsigned_byte_W0` ja `_num_w0_to_fac1` / `_fac2` purkavat parittoman sanan ja lukevat kahvan kuten nyt. Kahvassa oleva pieni arvo ("ei-normaali") on siis laillinen syöte.
3. **Iso luku pysyy kahvan sisällä** (`H_PTR` + `H_SIZE`), 8 tavua. Perustelu: kaikki I/O-osoitteet (`$D000`–) ovat 15 bitin alueen ulkopuolella, lohko-olio maksaisi 14 tavua ja derefin, eikä erikoistapausten poisto säästäisi kuin muutaman tavun.
4. **Parittomasta sanasta ei koskaan lueta muistia.** Jokainen `(W0),y`-, `(W1),y`- tai `(RV),y`-luku arvolle, jonka tyyppiä ei vielä tiedetä, kulkee tyypinlukurutiinin kautta (alla).

Säännön 2 ansiosta ei-normaali kahva on harmiton kaikkialla paitsi `IS`:ssä ja `ID()`:ssä. Sellaisen voi tuottaa vain käsin tehty levytiedosto, pluginin oma `SYS_ALLOC_INLINE_INT`, kutsujan plugin-argumentti (alla) tai testin `place_int`. Tämän takia nykyiset noin 200 `place_int`-testiä toimivat sellaisinaan.

## Muutokset moduuleittain

| Kohta | Muutos | Arvio tavuina |
|---|---|---|
| Tyypin luku | Uudet `w0_type` / `w1_type` / `rv_type`: pariton sana → `TYPE_INT`, muuten `H_TYPE`. `ldy #H_TYPE / lda (W0),y` on 35 paikassa ja W1:lle 8:ssa (`H_TYPE`-viittauksia kaikkiaan 68: parser 18, builtins 9, assign 8, dict 5, print 5, disk 4, …); jokainen käydään läpi. Sama kuin TODO-listan H19 | noin ±0 (rutiinit +40, paikat −1 kukin) |
| `alloc_int_x` | aluetarkistus ja pakkaus; erillinen sisääntulo `alloc_int_box`, joka tekee aina kahvan (levylatauksen paikanpitäjä, plugin-argumentit) | +25…30 |
| `int_load_a` / `_b`, `int_index_w1_b5b6`, `int_to_unsigned_byte_W0` | etuhaara: pariton → purku ja etumerkin laajennus | +35…45 |
| `float.asm` | `_num_w0_to_fac1` / `_fac2` ja `float_cmp` lukevat INT-operandin kahvasta käsin: pariton sana puretaan ensin | +15…20 |
| `val.asm` | `val_cmp`in etuosa: kaksi paritonta sanaa verrataan suoraan etumerkillisinä (järjestys säilyy pakkauksessa); muuten nykyinen polku `type_class`in kautta. `val_truthy`: pariton sana on tosi, ellei se ole `$0001`. `type_class` / `is_num_type` saavat tyypin `w0_type`stä | +15…25 |
| `gc.asm` | `_gm_visit`: pariton sana on lehti (`lda W3 / lsr / bcs`). Sama rutiini palvelee RS:n juurikävelyä (`gc_mark_rs_range`) ja säiliöiden paikkoja. Lakaisu ja tiivistys eivät muutu | +5 |
| `statics.asm` | `INT_0` ja `INT_1` pois (2 × 8 t); käyttäjät (`builtins.asm:392`, `parser.asm:686`, `:2403`) lataavat vakion `$0001` / `$0003`. `INT_MAX` jää kahvaksi. `.align 2` | −16, +täyte |
| `systab.asm` | datahakemiston sanat `SYSD_INT0` / `SYSD_INT1` ovat `$0001` / `$0003`. SORT lukee `SYSD_INT1`n sanana ja työntää sen RS:lle, joten se toimii muuttamatta | 0 |
| `print.asm` | luvun tulostus saa arvon `int_load_a`sta; vain tyypin luku muuttuu | 0 |
| `array.asm` | `array_index` ja `_asl_bound` lukevat indeksin `int_index_w1_b5b6`:n kautta ja katsovat ylätavut itse kahvasta: tarvitaan purettu 32-bittinen arvo (esim. `int_load_b`). Iso luku on yhä laillinen indeksi (yli 16 383 merkin merkkijono) | +10…15 |
| `builtins.asm` | neljä `TYPE_INT`-vertailua (`LEN`in tyyppivahti ennen derefiä, `INT()`, …) käydään läpi: tyyppi `w0_type`stä, arvo aina `int_load_a`n tai `int_to_unsigned_byte_W0`n kautta | ±0 |
| `disk.asm` | ks. "Levyformaatti" | +20…30 |
| `parser.asm` | `_llp_code_call`: ks. "Pluginit" | +15…20 |

Yhteensä arviolta **+150…+250 tavua**. Marginaali 32 kt:n sääntöön on 3 554 tavua.

### Tarkistuslista (ennen kuin mitään muutetaan)

- **Deref ilman tyyppitestiä.** `deref_W0_to_W2`, `deref_W0_len_b0`, `deref_W1_to_W3`, `array_at_w`, `array_slot_w`: jokaisesta kutsusta varmistetaan, että arvon tyyppi on testattu sitä ennen (tänään väärä tyyppi lukee väärän olion tavuja; pariton sana lukisi mielivaltaista muistia).
- **`H_FLAGS`- ja `H_SIZE`-luvut** arvolle, joka voi olla luku (`FLAG_LAZY`n testi `eval`issa, `FLAG_RENDERING` renderöijässä).
- **INT-kahvan muokkaus paikallaan.** Jos jokin rutiini kirjoittaa uuden arvon `alloc_int_*`:n palauttamaan kahvaan, se saa nyt sanan eikä kahvaa. Tiedossa on yksi: levylatauksen paikanpitäjä (`_dld_morph`, `heap_realloc` INT 0:lle) → `alloc_int_box`. Muut haetaan.
- **`rs_push_const`** ja muut paikat, jotka olettavat sanan ylätavun olevan nollasta poikkeava kahvalle (`lda W3+1 / beq` = tyhjä): `$0001`…`$00FF` ovat lukuja 0…127, joiden ylätavu on 0. Jokainen "ylätavu 0 = tyhjä" -testi pitää muuttaa koko sanan testiksi tai tehdä paritontestin jälkeen. `_gm_visit` tekee juuri tämän testin.
- **RS:n raa'at sanat.** Keräin tulkitsee jokaisen RS-sanan kahvaksi, joten raakoja sanoja ei siellä ole nytkään; varmistetaan, ettei mikään uusi polku työnnä RS:lle purettua arvoa.

Neljäs kohta on suunnitelman suurin yksittäinen riski: luvut 0…127 näyttävät "tyhjältä paikalta" jokaiselle koodille, joka katsoo vain ylätavua.

## Levyformaatti

Nyt: INT on tietue (`TYPE`, 4 tavua) ja siihen viitataan REFillä; `LOAD` luo ensimmäisestä REFistä paikanpitäjäkahvan, joka on jo ehditty kirjoittaa säiliön paikkaan ennen kuin tietue tulee. Pieneksi luvuksi sitä ei siis voi enää vaihtaa.

Muutos: **pieni luku kulkee REFissä itsessään.**

| REF | Merkitys nyt | Uusi |
|---|---|---|
| `0` | seuraavan tietueen olio | sama |
| `1`…`3` | `NONE`, `FALSE`, `TRUE` | `2`, `4`, `6` |
| `n` ≥ 4 | listan alkio `n − 1` | `2n` (parilliset) |
| pariton | – | pieni luku, sana sellaisenaan |

- `SAVE`: pariton sana kirjoitetaan REFinä; sitä ei viedä oliolistaan eikä haeta `_dk_find`illä. Lukulistan tallennus nopeutuu (haku on O(N²)) ja tiedosto pienenee 7 tavusta 2:een lukua kohden.
- `LOAD`: pariton REF on arvo sellaisenaan. Iso luku on yhä tietue ja paikanpitäjä (`alloc_int_box`).
- INT-tietue, jonka arvo on pieni, hyväksytään (sääntö 2); tallentaja ei kirjoita sellaista.
- Samat muutokset: `tools/pack_str_record.py`, `tools/build_plugin.py` (`pack_record`), `parse_stream` / `resolve` tiedostossa `tests/test_disk.py` (`tools/pack_object.py` ajaa ytimen omaa `SAVE`a ja seuraa mukana), formaatin kuvaus `disk.asm`:n alussa ja ARCHITECTURE.md:n luvussa "Disk". Vanhat levyt eivät lataudu.

## Pluginit

Grafiikkapluginit lukevat luvun suoraan kahvasta ilman tyyppitestiä (`plugins/gfx/gfx.inc`: "int's value bytes live AT the handle", esim. `hires_plot.asm`: `lda (W1),y`). Parittomalla sanalla ne lukisivat mielivaltaista muistia. SORT ja EDIT lukevat argumenttinsa `H_TYPE`n.

**Ehdotus vaiheeseen 1 (ABI säilyy):** `_llp_code_call` tekee jokaisesta parittomasta argumentista kahvan (`alloc_int_box`) ennen kuin se asettaa `W1`…`B4:B5`:n. Plugin näkee aina kahvan kuten nyt; yhtään pluginia ei tarvitse kääntää uudelleen, ja levylle tallennetut plugin-oliot toimivat.

- Hinta: 8 tavun roskakahva ja yksi varaus per pieni lukuargumentti per kutsu, arviolta +15…20 tavua jakelijassa. **Tämä on nykyistä huonompi muuttuja-argumenteille:** nyt muuttujan arvo on valmis kahva, joka välitetään sellaisenaan, ja vain literaali tai välitulos varaa. `H.PLOT(X, Y, 1)` silmukassa tekisi kolme kahvaa per kutsu (nyt yhden), eli keruu noin 85 kutsun välein.
- Argumentit ovat jo RS:llä (`_llcc_arg_loop` työntää jokaisen), joten kahva kirjoitetaan RS-paikkaan paikallaan ja on juurrettu ennen seuraavaa varausta.
- Pluginin palauttama tai säiliöön tallentama argumentti on ei-normaali kahva (sääntö 2: harmiton paitsi `IS`).
- Säiliön alkioita lukeva plugin saa yhä parittomia sanoja: SORT vertaa alkiot `SYS_VAL_CMP`:llä eikä lue niitä itse, joten se toimii. EXTENSIONS.md:hen sääntö: "säiliön paikka voi olla pariton sana = pieni luku; älä lue sen kautta".

**Vaihtoehto (ABI muuttuu):** argumentit sellaisenaan ja pluginille makro, joka purkaa parittoman sanan paikallaan (`pic.inc`). Grafiikkakutsu ei silloin varaa mitään (nyt literaalit varaavat). Vaatii kaikkien lukuargumentteja lukevien pluginien muutoksen ja uudelleenkäännön (`plugins/gfx/*.asm`; SORT ja EDIT eivät lue lukuja), ja levylle aiemmin tallennetut grafiikkaoliot (`HIRES`, `MC`, `TEXT`) pitää tallentaa uudelleen. Jos grafiikan nopeus on tärkeä, tämä kannattaa tehdä suoraan vaiheessa 1 kahvoituksen sijaan.

## Näkyvät muutokset

- `A = 5; B = 5; A IS B` on `TRUE` (nyt `FALSE`: kaksi eri oliota). Isoilla luvuilla `IS` toimii kuten ennen.
- `ID(5)` on 11 (sana itse), ei kahvan osoite.
- `MEM()` näyttää enemmän vapaata lukupainotteisissa ohjelmissa.
- Levyformaatti muuttuu.
- Aritmetiikka, ylivuoto (mod 2³²), vertailut, tulostus ja dictin avainjärjestys eivät muutu.

## Vaiheet

Jokainen vaihe jättää testisarjan vihreäksi ja on commitoitavissa erikseen.

**Vaihe 0 — valmistelu, käytös ei muutu.**
1. `w0_type` / `w1_type` / `rv_type` ilman paritontestiä; kaikki tyypinluvut niiden kautta. Mitataan hinta `make profile`lla (arvio: +12 sykliä per tyypinluku).
2. Kaikki kahvat parillisiin osoitteisiin: taskialueen täytetavu (dynaamiset), `.align 2` (staattiset), `.errorif`it; `conftest` tarkistaa käsin sijoitetut kahvat. Testi: jokainen `alloc`in palauttama kahva on parillinen molemmissa konfiguraatioissa.
3. Tarkistuslista käydään läpi ja löydökset kirjataan tähän tiedostoon.
4. Testien apurutiini luvun lukemiseen tuloksesta (`read_int` 39 viittausta 13 tiedostossa, lisäksi suorat `H_SIZE`-luvut): yksi funktio, joka hyväksyy sekä kahvan että sanan.
5. Mitataan `alloc_int_b0`:n nykyinen hinta kutsua kohden (profiloijan rutiinilistassa sitä ei ole) — tästä saadaan odotettu hyöty.

Päätöspiste: jos vaiheen 0 hidastus on yli 2 % `make profile`n ohjelmissa, harkitaan tyypinluvun aukikirjoitusta kuumimmissa paikoissa ennen jatkoa.

**Vaihe 1 — esitysmuoto.**
Lukijat (sääntö 2) ensin: ne ovat vaarattomia yksinään, koska parittomia sanoja ei vielä synny. Sitten samassa commitissa: paritontesti tyypinlukuun, keräin, `val_cmp` / `val_truthy`, `alloc_int_x`:n normalisointi, `INT_0` / `INT_1` pois, levyformaatti työkaluineen, `_llp_code_call`in argumenttien kahvoitus.

Uudet testit (`tests/test_small_ints.py`): alueen rajat molemmin puolin (−16385, −16384, 16383, 16384) jokaisella operaattorilla; sekamuodot (pieni ja iso, pieni ja FLOAT, pieni ja BOOL, ei-normaali kahva ja pieni); luvut 0…127 säiliön paikoissa, RS:llä ja juurina keruun ja tiivistyksen yli; `IS`, `ID`; dictin avaimet (pieni, iso, float samassa dictissä); `SAVE` / `LOAD` jokaiselle muodolle ja juurena; plugin-kutsu lukuargumentein (gfx, SORT listalle pieniä lukuja); ei yhtään varausta lauseille `X = 5`, `I += 1`, `L[0] = L[1] + 2`.

**Vaihe 2 — nopeat polut (valinnainen, vain mittauksen perusteella).**
- `led_plus` / `led_minus`: kaksi paritonta sanaa lasketaan purkamatta (`(2a+1) + (2b+1) − 1`, V-lippu → nykyinen polku).
- `nud_int`: lyhyt desimaaliliteraali suoraan sanaksi ilman `B0..B3`:a.
- Laskuri-`FOR`: pieni laskuri ja askel ilman `int_add`ia.
- Plugin-ABI:n muutos (yllä), ellei sitä tehty jo vaiheessa 1.

## Hyväksymiskriteerit

- Koko testisarja läpi; `make` tuottaa levykuvan; VICE-savutesti (käynnistys, `PRINT`, `SAVE` / `LOAD`, grafiikkakirjasto, SORT, EDIT).
- `make profile`: `loop`, `vars`, `count`, `sub`, `attr` 0 keruuta (nyt 2–6); yksikään 14 ohjelmasta ei hidastu yli 1 %.
- Tuhannen pienen luvun lista vie alle 2,2 kt (`MEM()`-erotus; nyt noin 10 kt).
- Ydin kasvaa enintään 300 tavua.

## Mitä tämä ei tee

- **Kahvan lyhentäminen 8 → 6 tavuun** (`H_NEXT` pois) kilpailee samasta hyödystä: se säästää 2 tavua vain kahvallisista luvuista, joita tämän jälkeen on vähän. Ei tehdä molempia.
- **Float kahvan sisään** (15 → 8 tavua) on erillinen idea, joka vaatisi `H_NEXT`in poiston 8 tavun kahvassa.
- **BOOL ja NONE** pysyvät staattisina kahvoina.

## Avoimet päätökset

(Ratkaistu 2026-12-25: 1 = sana sellaisenaan, 2 = hyväksytään, 3 = samassa muutoksessa. Ks. "Toteutus".)

1. Plugin-argumentit: kahvoitus jakelijassa (ABI säilyy, mutta grafiikkasilmukat roskaavat enemmän kuin nyt) vai sana sellaisenaan (ei varauksia, ABI muuttuu ja grafiikkapluginit käännetään uudelleen)?
2. `IS` pienille luvuille: hyväksytäänkö arvovertailu (yllä), vai pitääkö `IS`:n olla luvuille virhe tai dokumentoimaton?
3. Tehdäänkö levyformaatin muutos samassa commitissa (suositus), vai tallennetaanko pienet luvut väliaikaisesti INT-tietueina (jolloin `LOAD` tuottaa ei-normaaleja kahvoja)?
