# Brother MFC-6890CDW protocol notes

Worked out by running Brother's macOS filter (`rastertobrother6490` 4.5.2, from Apple's
"Brother Printer Drivers 4.1.1") on known pages, by reading Brother's Linux scanner library
(`brscan3` 0.2.13), and by testing the scanner itself. All integers are little-endian.

## Printing (TCP 9100)

    4608 x 00 | ESC | 02 00 0B | ESC @ | page... | ESC @ | 4608 x 00

Each page:

| Bytes | Meaning |
|---|---|
| `ESC \| 02 00 0B` | JPEG page mode (`01` = halftoned pages, see below) |
| `R a b` | quality: `02 02` normal, `03 03` fine (`02 03` on photo paper), `03 04` photo |
| `q 02 02` | image is 600 dpi |
| `p W16 H16` | image size in pixels |
| `I '1'` | colour |
| `D x` | `FF` = one-direction printing, `00` = both |
| `N 04 00`, `N 05 m` | m = media: 0 plain, 1 inkjet, 2 other photo, 5 BP61, 7 BP71 (only above normal quality) |
| `T t` | tray: 1, 2, 3 = automatic |
| `s c` | paper code, see `src/papers.inc` |
| `S top16 bottom16 left16 right16` | margins, 1/600 in; different when the page is rotated 180 degrees |
| `2 S 0`, `2 R n` | duplex only; n = 1 front, 2 back |
| `h f` | bit 0 slow drying; colour mode 0 natural, 2 vivid, 6 none |
| `y n`, `Y 00 00`, `X 00 00` | n = 1 for B4, else 0; start position |
| `G len16 00 data` | JPEG data, up to 769 bytes a block |
| `G 00 00 FF` | end of page |

The JPEG is baseline YCbCr 4:2:0.

**Never combine JPEG pages with the duplex commands:** the printer hangs at "receiving data" until Stop is
pressed. Brother's driver uses halftoned pages for duplex, black-only and envelopes.

### Halftoned pages

`1B 7C 01` replaces `1B 7C 02`. Page commands: `R 02 02`, `I`, `M 08`, `D 00`, `N 04 00`, `N 05 media`,
`P 80 01 5D` (colour) / `P 80 00 5D` (`I '0'`, black only) / `P 80 00 5E` (envelopes), `T`, `s`, `S`,
duplex `2 S 00` and `2 R 01|02`, `y`, `Y`, `X`. For long-edge duplex the front is rotated 180 degrees and its
margins are swapped. Then 768 zero bytes, `I1` (colour) or `I0` (black only), and:

| Bytes | Meaning |
|---|---|
| `F len16` | feed, in 1/40 of a 600 dpi row; `pos` below is the running total in rows |
| `i 76 54 32 01` | one head pass, followed by a fixed number of row records |
| `Z` | empty row record |
| `G len16 data` | row record: 2 bits per pixel (drop size 0-3), packed |
| `0C` | end of page |

Packing: a control byte has a count of zero bytes in its low 5 bits and a count of literal bytes in its top 3;
the zeros come first.

Row records in a pass, with j counting from 0:

| Mode | Records | Page row |
|---|---|---|
| Colour | 93 x (C, M, Y, K, K) | C, M, Y: `pos - 371 + 4j`. K: `pos - 371 + 2n`, n = 2j, 2j+1 |
| Black only | 188 | `pos - 375 + 2n`; n = 0 is unused |
| Envelope | 94 x (C, M, Y, K, K) | as colour, with 375 instead of 371; last K record unused |

- Colour: the first feed and every step are 93 rows, so four passes interleave; K uses n >= 93 only.
- Pages with only black ink in colour mode: first feed 93, then steps of 185, n >= 1.
- Black only: every feed is 187 rows.
- Envelopes: groups of four passes one row apart, 376 rows per group, first at 373; the last group ends at the
  bottom edge. K prints in the first two passes; its last nozzle also prints in the other two.

### Status (SNMP v1, community public)

`1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.8.0` holds ink levels as `tag 01 02 level full`, ending in `FF`. Tags `A1`-`A4` are
black, cyan, magenta, yellow (checked against the printer's screen).

## Scanning (TCP 54921)

The scanner greets with `+OK 200`. Commands are `ESC letter \n KEY=value\n ... 80`.

- `ESC I` with `R=x,y` and `M=CGRAY` returns `len16` then `xdpi,ydpi,source,mm,px,mm,px`. Source is 2 for the flatbed.
- `ESC X` with `R M C=JPEG J=MID B=50 N=50 A=x0,y0,x1,y1` starts a scan. An empty `ESC X` asks for the next feeder page.
- `ESC R` cancels.
- Replies are records, `type len16 data`. Type bytes from `80` up are status codes: `80` finished, `81`/`84` another page follows, `83`/`E3` cancelled, others are errors. `80` can arrive late or not at all.
- Grayscale mode (`GRAY64`) returned nothing on this model, so gray is converted on the Mac.
