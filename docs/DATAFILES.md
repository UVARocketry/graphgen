# Data files

Data files are **columns of frames**. A column has a name, a starting frame
(`skip`), and an array of `f32` values. Missing values are represented by
`NaN`; the runtime treats them as "no data" when filtering and reducing.

`parseDbgFile` (`src/parse_txt.zig:559`) memory-maps the file and chooses a
parser:

- filenames ending in `.csv` go to `parseCsv`;
- otherwise the first byte is sniffed: `!` means **V2**, anything else is the
  **legacy** text format.

The resulting `[]Column` is what every backend installs in the bytecode
interpreter as `bytecode.store.frames`. In raw V2 files, column values may point
directly into the memory map (`Column.mmapRef`), so the map outlives the columns.

## Contents

- [Column model](#column-model)
- [Legacy text format](#legacy-text-format)
- [V2 format](#v2-format)
  - [Why V2 exists](#why-v2-exists)
  - [Layout](#layout)
  - [Raw mode](#raw-mode)
  - [Human mode](#human-mode)
  - [Worked example](#worked-example)
- [Producing V2 files](#producing-v2-files)
- [CSV files](#csv-files)
- [Performance summary](#performance-summary)
- [Limits and errors](#limits-and-errors)

## Column model

```zig
pub const Column = struct {
    skip: u32,          // first frame this column has data for
    name: []const u8,   // keyref name, normally starts with '.'
    values: []const f32,
    mmapRef: bool,      // values alias the data file's memory map
};
```

A value at index `i` belongs to frame `skip + i`. Columns do not have to start
at frame zero or have the same length. A hole inside a column's frame range is
represented by a `NaN` value, not by shortening the column.

## Legacy text format

One value per line:

```
.0..timestamp_s: 1.0
.0..pos_m.z: 3.1
.0..kalmanPos_m.x: 2.0
.1..timestamp_s: 1.2
...
```

Each line is `.`, the frame number, `.`, the key (including its leading `.`),
`:`, and a float. The parser discovers columns as they first appear and assumes
values arrive in frame order. The key name is repeated on every line.

This format is still accepted for old logs, but there is no reason to emit it
for new data. Its parser must scan and convert every value and re-discover the
key on every line.

## V2 format

### Why V2 exists

V2 is a **column-oriented, mostly raw `f32`** format, and it exists so parsing
large data files is cheap. The README's "like a billion times faster to parse"
is a joke, but the asymptotic difference is real:

- **Names are stored once per column**, not once per value. Legacy repeats the
  key string on every line.
- **Raw values are already `f32`**. There is no per-value text scan, no
  `parseFloat`, and no decimal-to-binary conversion.
- **Aligned raw columns are zero-copy**. With the `#` marker, the parser aligns
  the payload in the file and then casts the mapped bytes directly to
  `[]f32`; it does no allocation or copy for the values. Parsing an aligned raw
  file is roughly O(number of columns) instead of O(number of values).
- **Column layout is what the runtime wants.** The graph backend slices one
  column per axis; it never has to reconstruct rows from per-value records.
- **It is smaller**, typically 4 bytes per value plus a small header, instead of
  a whole text line per value. That also reduces I/O and page-cache pressure.
- **It stays inspectable.** The header, field names, frame numbers, and counts
  are still ASCII; only the values are binary in raw mode. There is also a
  human mode that keeps values as text.

The tradeoff is that raw mode is host-endian and no longer human-editable
per-value. Human mode exists for debugging and small files.

### Layout

The file starts with an exact magic line and a mode line:

```
!v2
mode=<raw|human>
<field count>
<field name>
<field name>
...
```

`<field count>` is a decimal `u32`. Exactly that many field names follow, one
per line. Names are byte strings with no escaping; they normally include the
leading `.`, and they must not contain a newline.

Then there is one record per field, in **any order** (records are matched to the
header by name):

```
<field name>
<base frame>
<value count>
<payload>
```

- `<base frame>` is a decimal `u32`; it becomes `Column.skip`.
- `<value count>` is a decimal `u32`; the record supplies exactly that many
  values, covering frames `[base frame, base frame + value count)`.
- The values are interpreted as `f32`.

An unknown field name is a hard error. The header's field count is authoritative
for how many records are read.

### Raw mode

`mode=raw` means the values are a binary block. The payload starts with a
one-byte marker:

| Marker | Meaning |
| --- | --- |
| `#` | Aligned: after the marker, skip zero bytes until the **absolute file offset** is a multiple of 4, then read `valueCount * 4` bytes. The parser aliases this block directly as `[]f32`. |
| `!` | Unaligned: read `valueCount * 4` bytes starting immediately after the marker. The parser copies the block once into an aligned heap slice. |

After the value bytes comes a newline byte. `writeV2Txt` always emits `#` and
pads with zero bytes, because the zero-copy path is the fast path. `!` is
accepted for compatibility with unaligned producers.

The raw bytes are the in-memory representation of `f32`. On the usual
little-endian targets they are little-endian; the format is **not**
endian-normalized and has no endianness field.

### Human mode

`mode=human` replaces each binary payload with one textual float per line:

```
<field name>
<base frame>
<value count>
<value 0>
<value 1>
...
```

Values are parsed with `std.fmt.parseFloat(f32, ...)`; `nan`, `inf`, and
`-inf` are accepted. This mode is still column-oriented (names are not repeated
per value), but it is O(values) like the legacy format.

### Worked example

`ingest_csv` on:

```csv
t,v
0,1.5
1,2
2,nan
```

produces this raw V2 file:

```
!v2
mode=raw
2
.t
.v
.t
0
3
#<3 zero bytes><f32 0.0><f32 1.0><f32 2.0>\n
.v
0
3
#<3 zero bytes><f32 1.5><f32 2.0><f32 NaN>\n
```

The corresponding hexdump, annotated:

```
0x00  21 76 32 0a                     "!v2\n"
0x04  6d 6f 64 65 3d 72 61 77 0a      "mode=raw\n"
0x0d  32 0a                           field count 2
0x0f  2e 74 0a                        ".t"
0x12  2e 76 0a                        ".v"
0x15  2e 74 0a                        record name ".t"
0x18  30 0a                           base frame 0
0x1a  33 0a                           value count 3
0x1c  23                              '#' aligned marker
0x1d  00 00 00                        zero padding to offset 0x20
0x20  00 00 00 00                     f32 0.0
0x24  00 00 80 3f                     f32 1.0
0x28  00 00 00 40                     f32 2.0
0x2c  0a                              newline
0x2d  ...                             ".v" record follows
```

The aligned values at `0x20` are usable in place without parsing: the header
said `.t` covers frames `0..3`, so frame 1 is just `values[1]`. The `.v` column
stores a real `NaN` bit pattern for frame 2.

## Producing V2 files

The CLI producer is `ingest_csv`:

```sh
zig build run -- ingest_csv data.csv                  # raw, ./debug_out.txt
zig build run -- ingest_csv data.csv plots/data.txt --human
```

`parseCsv` takes the column count from the first row. If that row is not all
numeric, it is treated as a header. Names are sanitized into keyref form:
invalid characters become `_`, a leading `.` is added if missing, and duplicate
names get `_2`, `_3`, ... suffixes. Empty cells, `nan`, `-nan`, `+nan`, `na`,
`n/a`, and `null` become `NaN`; short rows are padded with `NaN`.

`writeV2Txt(gpa, columns, mode)` is the library entry point. The generated
columns have `skip = 0`. `parseV2Txt(gpa, data, diagnostic)` is the reader and
produces `[]Column` with `mmapRef = true` for aligned raw values.

## CSV files

CSV is accepted directly when the filename ends in `.csv`; it is not converted
in memory. `parseCsv` supports an optional header, strips a UTF-8 BOM, treats
empty cells and the usual NaN spellings as `NaN`, and pads short rows with
`NaN`. It is convenient for external tools but is text-parsed value by value,
so it is not the fast format for large logs.

Note that the extension decides: a V2 file named `*.csv` would be routed to the
CSV parser and fail, and a CSV file with another extension would be parsed as
legacy/V2.

## Performance summary

| Format | Per-value parsing | Value copying | Typical use |
| --- | --- | --- | --- |
| Legacy text | scan line, split key, `parseFloat` | heap copy, list growth | old logs |
| CSV | split fields, `parseFloat` | heap copy, list growth | interchange |
| V2 human | `parseFloat` | heap copy | debugging, small files |
| V2 raw `!` | none | one `memcpy` per column | unaligned producers |
| V2 raw `#` | none | zero-copy from mmap | recommended fast path |

All formats are memory-mapped by `parseDbgFile`, so the difference is in the
parse work, not in how the file is read.

## Limits and errors

- Field/base-frame/value counts are `u32`; each raw payload is
  `valueCount * 4` bytes.
- Names are newline-delimited and cannot contain newlines; there is no escaping.
- There is no checksum, no global value count, and no length field beyond the
  per-column counts.
- Raw mode is host-endian and assumes the target uses IEEE-754 `f32`.
- The reader diagnoses a missing `!v2` prefix, a malformed `mode=` line, an
  unknown mode, and an invalid raw marker. An unknown field name in a record is
  treated as a programming error and panics.
