# Staattiset nimihaut: alkukirjainlohkot avainsanoille, builtineille ja metodeille

Tila: **toteutettu 2026-12-23** (ks. "Toteutus" alla). Loppuosa on alkuperäinen suunnitelma.
Lähtötila: ydin 26 228 tavua, `kernel_end` = `$6E73`, keko alkaa `$6F00` (sivurajaan 141 tavua).

## Toteutus (2026-12-23)

Lopputila: ydin **26 301 tavua (+73)**, keko alkaa yhä `$6F00` (sivurajaan 68 tavua), 2 316 testiä (134 uutta, `tests/test_names.py`). Toteutus vastaa suunnitelmaa.

`make profile` (syklit, muutos lähtötilaan):

| Ohjelma | Ennen | Nyt | Muutos |
|---|---|---|---|
| loop | 4 805 816 | 4 764 401 | −0,9 % |
| vars | 7 904 399 | 7 862 361 | −0,5 % |
| func | 5 433 214 | 5 432 291 | −0,0 % |
| attr | 3 580 226 | 3 549 880 | −0,8 % |
| sub | 3 760 594 | 3 731 345 | −0,8 % |
| call0 | 3 001 317 | 2 988 403 | −0,4 % |
| call2 | 4 628 910 | 4 612 596 | −0,4 % |
| names (uusi) | 6 217 452 | 5 833 486 | −6,2 % |

Staattisten hakujen osuus ajoajasta viidessä mittausohjelmassa (avainsanat + builtinit + metodit):

| Ohjelma | Ennen | Nyt |
|---|---|---|
| pitkät nimet, funktio + builtin | 11,5 % | 3,8 % |
| pitkät nimet, vain aritmetiikkaa | 8,3 % | 3,8 % |
| yksikirjaimiset nimet | 2,8 % | 2,0 % |
| paljon builtin-kutsuja | 11,6 % | 4,8 % |
| metodikutsuja | 9,9 % | 4,9 % |

Yksittäiset haut:

| Haku | Ennen | Nyt |
|---|---|---|
| Avainsanatarkistus per tunniste (≥ 2 merkkiä) | 340–370 | noin 150 |
| Builtin, osuma | 96–1 794 | 147–375 |
| Builtin, huti | 28–1 693 | 25–283 |
| Metodi | 115–504 | 148–385 |

Avainsanatarkistus jäi arviota (noin 100) hitaammaksi: yhteinen `name_scan` maksaa kutsun ja kolme operandin paikkausta, joita erillinen lekserin silmukka ei tarvitsisi. Yhteinen rutiini pidettiin, koska ero on noin 0,5 % ajoajasta ja erillinen silmukka veisi noin 40 tavua.

## Ongelma

Merkkijonoa haetaan joukosta kolmella mekanismilla:

| # | Mekanismi | Data | Käyttäjät |
|---|---|---|---|
| 1 | `_lh_letter` (`lexer.asm`) | `kw_tab` + `kw_start`: 25 avainsanaa, 143 tavua, käsin kirjoitettu | lekseri, jokainen 2–8 merkin tunniste |
| 2 | `name_lookup` (`builtins.asm`) | `builtin_names` (50 nimeä, 351 tavua), `str_methods` / `list_methods` / `dict_methods` (137 tavua), `tools/build_tst.py` generoi | `nud_name`, `try_builtin_lookup`, `led_dot` |
| 3 | `dict_find` + `str_cmp` | dictit: scopet, `SYS`, oliot | `scope_find`, `dict_attr`, `D[K]`, `IN` |

Kohdat 1 ja 2 ovat sama ongelma (käännösaikainen nimijoukko → pieni hyötykuorma) ratkaistuna kahdesti, ja molemmat ovat hitaita. Kohta 3 on eri ongelma (dynaaminen, GC siirtää, 16-bittiset pituudet, mikä tahansa avaintyyppi) eikä kuulu tähän.

Mitattu py65:llä (viisi pikkuohjelmaa, joissa on monikirjaimisia nimiä; `make profile`n ohjelmissa nimet ovat yksikirjaimisia, joten nämä eivät näy siellä):

| Haku | Hinta | Osuus ajoajasta |
|---|---|---|
| Avainsanahaku | 340–370 sykliä per tunniste | 7,6–8,3 % (yksikirjaimisilla nimillä 2,8 %) |
| `name_lookup`, builtinit | `F` 28, `LEN` 664, `FACT` (huti) 1 673, `GLOBALS` 1 794 | 3,3–3,9 % |
| `name_lookup`, metodit | 115–504 | 1,7 % |

Syyt:

- **Avainsanat:** hudin jälkeen tietue ohitetaan merkki kerrallaan (9 sykliä per merkki).
- **Builtinit:** haku kävelee kaikkien lyhyempien nimien yli. Lisäksi pituus on huono lohkoavain: 35 nimeä 50:stä on 3–4 merkin mittaisia.
- 92 % tunnisteista ei ole avainsanoja, ja huti käy lohkonsa läpi kokonaan. Lohkon sisäinen yleisyysjärjestys vaikuttaa siksi avainsanoissa vain noin 5 %.

## Ratkaisu

Lohkoavaimeksi nimen **ensimmäinen kirjain**, ja yksi tietueformaatti ja yksi hakurutiini kaikille tauluille.

Tietueita per haku `examples/*.admiral`-tiedostojen tunnisteilla (keskiarvo / suurin):

| Tapa | Avainsanat | Builtinit |
|---|---|---|
| Nyt | 3,1 / 6 | 27,9 / 50 |
| Pituusindeksi | 3,1 / 6 | 6,3 / 18 |
| Alkukirjainlohko | 1,2 / 4 | 2,2 / 7 |
| Täydellinen hajautus | 1 / 1 | 1 / 1 |

### Formaatti

```
tietue:  .byte len, merkit[1 .. len-1], hyötykuorma     (len 0 päättää lohkon)
```

Ensimmäinen merkki on lohkon valinnut, joten se puuttuu tietueesta ja pituustavu on sen paikalla: `tietue[y]` vastaa `nimi[y]`:tä kun y = 1 … len−1, ja hyötykuorma alkaa kohdasta `tietue[len]`. Ohitus on yksi yhteenlasku (`len + hyötykuorman koko`).

- **Avainsanat:** hyötykuorma 1 tavu (`TK_*`). Indeksi `kw_idx`: 8-bittinen siirtymä per kirjain, 0 = kirjaimella ei ala avainsanaa.
- **Builtinit:** hyötykuorma 2 tavua (`>impl, <impl`; ylätavu ensin, koska se ei ole koskaan 0 ja kelpaa osumalipuksi). Indeksi `builtin_idx_lo/hi`: lohkon osoite per kirjain, ylätavu 0 = tyhjä.
- **Metodit:** kolme pientä taulua (3–9 nimeä) ilman indeksiä, yksi lohko per taulu. Tietueessa on koko nimi ja pituustavuna `len + 1`; kutsuja antaa osoittimen `nimi − 1` ja pituuden `len + 1`, jolloin sama vertailusilmukka käy sellaisenaan.

Lohkon sisällä järjestys on generaattorin lähdelistan järjestys: yleisimmät ensin.

### Koodi

- `name_scan1` / `name_scan2` (hyötykuorma 1 tai 2 tavua): lohkon läpikäynti. Taulukursori `NAME_TAB` (`$55`, vapaa ZP-sana, ei taskikohtainen: rutiinissa ei ole luovutuskohtaa). Nimen osoittimen ZP-osoite, pituus ja hyötykuorman koko paikataan käskyjen operandeiksi, joten rutiini ei koske W/B-rekistereihin ja kelpaa lekserille.
- Lekseri (`_lh_letter`): yhden merkin tunniste ja kirjain, jolla ei ala avainsanaa, ovat huteja ilman kutsua.
- `builtin_lookup` (W2 = nimi, X = pituus → W3 = impl): `nud_name` ja `try_builtin_lookup` kutsuvat; `led_dot` käyttää sen loppuosaa metodeille.
- `tools/build_tst.py` generoi myös avainsanataulun (`kw_idx`, `kw_tab`); käsin kirjoitettu heksataulu poistuu lekseristä.
- `tools/profile.py`: uusi ohjelma `names` (monikirjaimiset nimet, builtin- ja funktiokutsu), jotta nämä kustannukset näkyvät `make profile`ssa.

### Arvio

| | Nyt | Arvio |
|---|---|---|
| Avainsanahaku, keskimäärin | 223 sykliä | noin 100 |
| Builtin-haku, keskimäärin | 1 139 sykliä | noin 150–200 |
| Koko | – | noin +70 tavua (mahtuu sivurajaan, keko ei pienene) |

Syklit ovat käsin laskettuja; toteutunut hyöty mitataan `make profile`lla ja `names`-ohjelmalla.

## Hylätyt vaihtoehdot

| Vaihtoehto | Miksi ei |
|---|---|
| Builtinit `SYS`-dictiin | noin 1,8 kt kekoa 351 tavun sijaan; builtin löytyisi vasta scope-ketjun lopusta; muuttaisi säännön "builtin ennen muuttujaa kutsussa" (`tests/test_names.py`) |
| Avainsanat ja builtinit samaan tauluun, haku lekserissä | jokainen muuttujan luku kävisi läpi myös builtinit |
| Pituusindeksi builtineille | 6,3 tietuetta per haku; alkukirjain antaa 2,2 samalla tavumäärällä |
| Täydellinen hajautus | avainsanoille löytyy (`(c0<<3 ^ c1<<1 ^ vika) & 63`), mutta +50 tavua noin 20 syklin lisähyödystä, ja 1 250 kokeillusta funktiosta vain 3 kelpaa: uusi avainsana voi vaatia koodimuutoksen. Builtineille halpaa törmäyksetöntä funktiota ei löytynyt edes 256 paikalla |
| Tunnistus kahdesta ensimmäisestä kirjaimesta | ei erota edes avainsanoja (`NOT`/`NONE`, `TRY`/`TRUE`, `ELIF`/`ELSE`); nielisi 117 eri tunnistetta esimerkkiohjelmista |
| Binäärihaku | vaatii tasamittaiset tietueet tai osoitintaulun (noin 100 tavua) ja noin kuusi vertailua |
| Hakupuu (TST) | kokeiltu aiemmin: 870 tavua, korvattiin nykyisellä taululla |
| Tokenointi syöttövaiheessa | poistaisi haut ajosta, mutta funktioiden rungot ovat merkkijonoja eikä tokenoija erota koodia datasta |

## Hyväksyminen

- `make test` läpi; uudet testit: jokainen avainsana ja builtin löytyy, etuliite / jatke / sama alkukirjain eri pituudella / `_`-alkuinen nimi ovat huteja, metodi väärällä tyypillä on `ERR_TYPE`.
- `make profile`: nykyiset seitsemän ohjelmaa eivät hidastu; `names` nopeutuu.
- Ytimen kasvu alle 141 tavua (keko alkaa yhä `$6F00`).
- `ARCHITECTURE.md` ja `CLAUDE.md` kuvaavat uuden formaatin.
