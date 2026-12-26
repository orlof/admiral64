# Lyhyet merkkijonot arvosanassa

Tila: **kokeilu haarassa `feature/short-str`, 2026-12-26** (pohja `feature/baseline`, `f60fb40`).

## Koodaus

| Sanan alabitit | Arvo |
|---|---|
| `0` | kahvan osoite (tai tyhjä, 0) |
| `11` | pieni INT: `4n + 3`, n = -8192..8191 |
| `01` | merkkijono: `(c1 << 9) \| (c2 << 2) \| 1`, 0..2 merkkiä |

Pituutta ei tallenneta: koodi 0 tarkoittaa "ei merkkiä", joten `""` = (0,0), `"A"` = (A,0). NUL ja merkit `$80`+ jäävät kahvallisiksi. Mikä tahansa merkki 1..127 kelpaa, ei vain A–Z ja 0–9. Sanojen etumerkitön järjestys on merkkijonojen järjestys, joten kahden sanan vertailu on 16-bittinen vertailu.

## Mittaukset (`make profile`, py65)

```
kernel 21551 bytes, heap from $5C2E
against /private/tmp/claude-501/s/407127423931/scratchpad/base.prof: kernel +698 bytes
prog        cycles  frames  frame%  gc  hndl   d-cycles    d%  d-frames
loop       2376799       1    0.0%   0     2     -69463  -2.8%       +0
vars       4171215       3    0.0%   0     1    -607547 -12.7%       +0
func       2735834     122    3.0%   0   124    -355479 -11.5%       -1
attr       2032990       1    0.0%   0     2    -185937  -8.4%       +0
sub        2176334       1    0.0%   0     3    -208014  -8.7%       +0
call0      1863632     101    3.7%   0   102     -74468  -3.8%       +0
call2      2647645     101    2.6%   0   102    -201941  -7.1%       -1
names      3829676      36    0.6%   0   110     +51146  +1.4%       +0
count      2192515       2    0.1%   0     6    -163827  -7.0%       +0
render      782347      10    0.9%   0    14     -15134  -1.9%       +0
target     2779233       4    0.1%   2   265    -224964  -7.5%       +0
member     2425093      10    0.3%   0    45    -400696 -14.2%     -160
bcall      3020442      10    0.2%   0     3    -216553  -6.7%       +0
strm       1783787     122    4.7%   0   222    -115566  -6.1%       -1
```

Ohjelmat, joita `make profile` ei sisällä (sykliä, base → uusi):

| Ohjelma | base | uusi | |
|---|---|---|---|
| merkkien läpikäynti `FOR C IN T` | 961 173 | 716 653 | -25 % |
| 10×10 ruudukko merkkejä | 1 145 334 | 917 784 | -20 % |
| merkkilaskuri dictissä | 1 591 733 | 1 392 292 | -13 % |
| pitkien jonojen vertailu ja `+` | 1 586 245 | 1 488 818 | -6 % |
| jonon kasvatus `S+CHR()` | 1 243 423 | 1 188 706 | -4 % |
| laskuri yli 10 000:n | 1 215 617 | 1 227 212 | +1 % |
| vain pitkiä nimiä (8–9 merkkiä) | 1 572 518 | 1 613 063 | +3 % |
| `FOR I=9000 TO 9099` | 801 510 | 877 503 | +9 % |

Esimerkkiohjelmat (`examples/`, sykliä lataus mukaan lukien, samat syötteet, sama ruutu tai kuva molemmilla):

| Ohjelma | base | uusi | | keräyksiä |
|---|---|---|---|---|
| ASM (7 käskyn rutiini) | 11 344 561 | 10 391 645 | -8,4 % | 4 → 1 |
| NEURON (10 kierrosta 100:sta) | 6 714 997 | 6 270 326 | -6,6 % | 3 → 3 |
| MASTER (10 arvausta) | 9 091 223 | 8 562 169 | -5,8 % | 1 → 0 |
| MCDEMO | 5 291 581 | 5 046 508 | -4,6 % | 2 → 1 |
| LESS (HELP-teksti) | 4 452 941 | 4 282 940 | -3,8 % | 0 → 0 |
| GUESS (puolitushaku) | 341 262 | 320 774 | -6,0 % | 0 → 0 |

Keon käyttö, tavua (kahvat + data):

| Sisältö | base | uusi |
|---|---|---|
| 20 yksikirjaimista muuttujaa | 332 | 112 |
| 20 viisikirjaimista muuttujaa | 412 | 412 |
| lista, 200 merkkiä | 2 752 | 530 |
| 20 oliota, avaimet `X` `Y` `HP` | 1 304 | 602 |
| 20 oliota, avaimet 4 merkkiä | 1 464 | 1 442 |
| lista, 100 lukua väliltä 8192..16383 | 296 | 1 874 |

## Hinta

- Ydin kasvaa 698 tavua, eli tyhjä keko pienenee saman verran.
- Luvut 8192..16383 ja -16384..-8193 vievät 8 tavun kahvan (osoitteet, pisteet).
- **Purkupuskuri**: `deref_*` purkaa sanan kahdeksan paikan renkaaseen (`SS_BUF`). Osoitin vanhenee kahdeksannella derefillä. Tähän sorruttiin kerran (`REPLACE` piti neulan osoittimen silmukan yli).
- **Levymuoto muuttui**: pienet luvut tallennetaan arvosanoina, joten `f60fb40`:n tallentama tiedosto, jossa on luku tai säiliö, ei lataudu oikein. Yhden STR- tai CODE-tietueen tiedostot (ohjelmat, pluginit) ovat ennallaan.
- **Plugin-ABI**: merkkijonoargumentti voi olla pariton sana. SORT, EDIT ja kaksi grafiikkapluginia muutettiin; tavut luetaan `SYS_DEREF_W0_TO_W2`:lla.

## Tekemättä

- Yhdistelmää token-stream- ja nimivälimuistihaarojen kanssa ei ole mitattu: nimihaun säästöt menevät osin päällekkäin.
- Pitkän nimen haku (+3 %) maksaa etuliitesanan laskennan joka `dict_find`issä; sen voisi laskea kerran koko ketjulle (`dict_chain`).
