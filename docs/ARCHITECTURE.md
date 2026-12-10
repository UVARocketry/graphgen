# Architecture

graphgen is a small compiler for data plots. A `.graph` file is parsed into two
things at once:

1. **an object value** — a typed configuration tree describing what to produce
   (chart titles, axes, filters, CSV columns, annotation text, output file...);
2. **bytecode** — the expressions from the file compiled into a flat stream for
   a stack interpreter, with a table of the data-file columns ("keyrefs") they
   reference.

The object value carries only short `types.Bytecode` handles (offset + length)
into that stream. A **backend** then takes the object value plus bytecode,
loads the data file named by the object (if the backend needs it), executes the
bytecode over the data, and writes output. Some backends are *multipart*: the
Zig side emits an intermediate dump on stdout and a script does the final
rendering.

```mermaid
flowchart LR
    SRC[".graph source"] --> PARSE["ParserPass1.pass<br/>lexer + schema"]
    PARSE --> OBJ["Object value<br/>(Graphs, transformcsv.Type, ...)"]
    PARSE --> BC["Bytecode stream<br/>+ keyref table"]
    OBJ --> BE{{"Backend"}}
    BC --> BE
    DATA[("Data file<br/>.csv / legacy .txt / !v2 .txt")] --> LOAD["parseDbgFile"]
    LOAD --> BE
    BE --> OUT["Output writer"]
    OUT -->|"graph --out=human"| TEXT["text chart dump"]
    OUT -->|"graph --out=bare"| PY["debuggraph2.py"]
    OUT -->|"graph --out=none"| BENCH["benchmarking only"]
    OUT -->|"rlgraph"| RL["raylib window"]
    OUT -->|"transformcsv"| CSV["transformed CSV"]
    OUT -->|"queryrange"| REPORT["range report"]
    PY --> RENDER["matplotlib / plotly HTML"]
```

<!-- TODO: for raylib say that it uses raylib to generate the jpegs which is much faster than matplotlib but uglier and misses some configuration values -->

## Stages

### 1. Parse

`src/main.zig` reads the `.graph` file and runs
`parse.ParserPass1.pass(gpa, T, &diagnostic)`, where `T` is the schema the
command wants (for example `graph.Graphs` or `transformcsv.Type`). The parser
is driven by the shape of `T`: field names in the source are matched against
the struct, and the same pass

- builds the output object value,
- emits bytecode for every expression (`types.Bytecode` handles point into the
  stream),
- records encountered keyrefs in `parser.keyrefTable` (first-use order),
- resolves named values/functions and reports diagnostics.

String fields point into the source buffer, which must outlive the object.

### 2. Build the interpreter

The command constructs a `bc.BytecodeInterpreter` from the parser:

```zig
var bytecode: bc.BytecodeInterpreter = .{
    .keyrefNames = parser.keyrefTable.items,
    .reader = .{ .bytecode = parser.bytecodeStream.arr.items },
    .datastoreAllocator = gpa,
    .store = .{ .maxFrame = 0, .leftFrame = .nil, .rightFrame = .nil,
                .frames = &.{}, .cache = &cache },
};
```

The maximum value-stack depth is computed by walking the bytecode handles in the
object value (`main.maxStackUsage` / the backend's equivalent), then passed to
the backend.

### 3. Backend contract

All backends take the same shape:

```zig
run(io, gpa, pageAlloc, objectValue, writer, bytecode[, outputType])
```

Backends that need data load it with
`parseOut.parseDbgFile(io, gpa, pageAlloc, obj.use, &diagnostic)`
(`src/parse_txt.zig:559`). That memory-maps the file and parses it as CSV
(`parseCsv`) or as the legacy/V2 column format (`parseDbgOut`), producing
`[]Column { skip, name, values }`. A frame is the index into those columns;
`skip` lets a column start at a non-zero frame.

The backend then:

1. keeps only the columns named by `bytecode.keyrefNames` so keyref ids stay
   dense and data-file order is preserved;
2. calls `bytecode.renameKeyrefs(names)` to rewrite keyref ids in the stream;
3. installs the frames in `bytecode.store`, runs the filter to set
   `leftFrame`/`rightFrame`, and executes expressions in batches of
   `bc.batch_len` (32) frames.

### 4. Output

The `--out=` mode selects the serialization: `human` is readable text, `bare`
is length-free binary, and `none` runs the computation without writing data
(useful for benchmarks). The graph/legacy chart dump is a sequence of `CHART`
blocks plus `ANNOTATIONS`; frame rows are terminated by the 4-byte sentinel
`\x7F\x80\xAB\xCD`.

## Backends

| Backend | Entry point | Data file | Output |
| --- | --- | --- | --- |
| `graph` | `src/backends/graph.zig:134` | `Graphs.use` | chart dump on stdout (`human`/`bare`/`none`) |
| `graph_raylib` | `src/backends/graph_raylib.zig:680` | via `graph.run` | interactive window |
| `transformcsv` | `src/backends/transformcsv.zig:30` | `Type.use` | transformed CSV |
| `query_range` | `src/backends/query_range.zig:94` | `Graphs.use` | frame-range report |

`graph` executes `x`, every `y`, and annotation expressions over the filter
window, applies `skip`, drops NaN frames, and emits `saveto`, titles, fonts,
frame data, and the selected annotations (`first`/`last`/`min`/`max`).

`transformcsv` is row-preserving: it emits a header, every column not listed in
`drop`, and computed `add` columns for every frame in the filter window. It
errors on a keyref missing from the data file rather than warning like `graph`.

`query_range` does not emit data. It intersects the filter bounds with each
keyref's availability (including global/`prev` access rules) and reports which
frames would be produced and why.

### Multipart: `graph` + `debuggraph2.py`

The normal graphing path is deliberately split:

```
.graph -> debuggraph_zig graph <file> --out=bare -> debuggraph2.py -> matplotlib / plotly
```

`debuggraph2.py` locates `zig-out/bin/debuggraph_zig`, runs `graph` (or the
legacy `plot`) with `--out=bare`, parses the binary chart dump
(`parse_bare_output`), and renders each chart with matplotlib or into a single
interactive HTML page via plotly. The Zig binary never links Python or a
plotting library.

`graph_raylib` is the same split done in-process: it calls `graph.run` with
`--out=bare` into an in-memory buffer, then parses that buffer and renders it
with raylib.

## Auxiliary commands

- `ingest_csv` is data preparation, not a backend: `parseCsv` -> `writeV2Txt`
  writes the compact V2 data format.
- `parse` runs the new parser and dumps the generated bytecode for debugging.
- `plot` uses the older JSON pipeline: `first.compilePlotJson` ->
  `second.compileToBytecode` -> `third.compile` -> `interpret.interpretBytecode`.
  It shares the same `human`/`bare` chart-dump format and the same Python
  renderer, but does not use `ParserPass1` or the backend contract above.

## Boundaries

- The parser owns the source buffer; object strings borrow from it.
- The bytecode stream and keyref table are owned by the parser/command; the
  interpreter borrows them.
- Data columns are owned by `Parsed`; the interpreter borrows frames.
- Backends own only their temporary stacks/series and write to the supplied
  writer.
