# Bytecode

This document describes the bytecode emitted by the typed `.graph` parser and
executed by the interpreter in `src/parse/bytecode.zig`.

The engine is a stack machine: every expression compiles to a byte stream that
pushes and pops `f32` values. Bytecode is produced while parsing an expression
(`src/parse/parse.zig`) and is stored as a `BytecodeRef` into one shared stream.

> The legacy pipeline under `src/passes/` uses structured `Keyref`/`Operation`
> values, not a byte stream. Everything below is about `src/parse/bytecode.zig`.

<!-- TODO: Data layout + framewise evaluation context -->

<!-- TODO: why axis refs are even useful... -->

<!-- TODO: assumption about frame values never being nan (ie collectKeyrefs is useful bc you can assume that it only will be nan outside the referenced keyrefs range -->

## Contents

- [Stream layout](#stream-layout)
- [References](#references)
- [Instruction encoding](#instruction-encoding)
- [Push instructions](#push-instructions)
- [Operation instructions](#operation-instructions)
- [Stack and call convention](#stack-and-call-convention)
- [Frame and reduction semantics](#frame-and-reduction-semantics)
- [Filter windows](#filter-windows)
- [Interpreter API](#interpreter-api)
- [Caching](#caching)
- [Keyref ids and remapping](#keyref-ids-and-remapping)
- [Worked disassembly example](#worked-disassembly-example)
- [Limits](#limits)

## Stream layout

All bytecode for a file lives in a single `[]u8` stream (`BytecodeBuilder.arr`).
There is no length-prefixed container: a reference points at a byte offset and a
byte length, and the interpreter decodes instructions until it reaches the end of
that range.

```
stream:  | ... | instruction | instruction | instruction | ... |
                     ^                            ^
                     start                        start + len
```

Multi-byte payloads are copied into the stream as raw native bytes
(`BytecodeBuilder.addType` uses `@ptrCast`). On the supported little-endian
targets this means 16/32-bit fields are little-endian.

## References

A `BytecodeRef` is a 4-byte value:

```zig
pub const Bytecode = struct {
    start: u16, // byte offset into the stream
    len: u16,   // number of bytes in the range
};
```

The range is `[start, start + len)`. The same type is used both for the
expression stored in a struct field and for the payload of `axis` pushes and
`call` instructions.

## Instruction encoding

Every instruction starts with one *header* byte. The low bit selects the
instruction family:

| Bit(s) | Meaning                                              |
|--------|------------------------------------------------------|
| 0      | `1` = push instruction, `0` = operation instruction  |
| 1-2    | push type (push only)                                |
| 3-7    | access type (keyref/axis push) (push only)           |
| 1-7    | opcode (operations only)                             |

In Zig terms the header is a `packed struct(u8)`:

```zig
isKeyref: bool,          // bit 0
rest: packed union(u7) { // bits 1-7
    keyref: PushTypes,   // push: tp (2 bits) + access (5 bits)
    operation: OpTypes,  // operation: opcode (7 bits)
},
```

So, with `tp`, `access`, and `opcode` being their numeric enum values:

```
push header      = 1 | (tp << 1) | (access << 3)
operation header = opcode << 1
```

The operation header is simply the enum value shifted left by one, because bit
0 must stay clear. For example `plus` is opcode 1, so its byte is `0x02`.

### Push types

`PushTypes.Tp` occupies bits 1-2:

| Value | Name     | Payload                          |
|-------|----------|----------------------------------|
| 0     | `keyref` | 1 byte `keyrefId`                |
| 1     | `axis`   | 4 byte `BytecodeRef`             |
| 2     | `value`  | 4 byte `f32`                     |
| 3     | `fn_arg` | 1 byte `argIndex`                |

For `keyref` and `axis`, bits 3-7 hold an `AccessType`. For `value` and `fn_arg`
those five bits are **unused and must be ignored by the decoder** (the parser
leaves them `undefined`).

### Access types

`AccessType` occupies bits 3-7:

| Value | Name      | Scope              |
|-------|-----------|--------------------|
| 0     | `first`   | reduction over window |
| 1     | `last`    | reduction over window |
| 2     | `min`     | reduction over window |
| 3     | `max`     | reduction over window |
| 4     | `mean`    | reduction over window |
| 5     | `current` | single frame       |
| 6     | `prev`    | single frame (`frame - 1`) |

`first`/`last`/`min`/`max`/`mean` are the global (window) reductions;
`current`/`prev` are per-frame.

<!-- TODO: Examples for a global window reduction -->

## Push instructions

A push adds one value to the stack.

| Push | Header (with zero unused bits) | Payload |
|------|-------------------------------|---------|
| keyref `first`  | `0x01` | `u8` keyref id |
| keyref `last`   | `0x09` | `u8` keyref id |
| keyref `min`    | `0x11` | `u8` keyref id |
| keyref `max`    | `0x19` | `u8` keyref id |
| keyref `mean`   | `0x21` | `u8` keyref id |
| keyref `current`| `0x29` | `u8` keyref id |
| keyref `prev`   | `0x31` | `u8` keyref id |
| axis            | `0x03 \| (access << 3)` | 4-byte `BytecodeRef` |
| value           | `0x05` (unused bits unspecified) | 4-byte `f32` |
| fn_arg          | `0x07` (unused bits unspecified) | 1-byte `argIndex` |

Semantics:

- **keyref** pushes one column value. `current` reads the column at the current
  frame, `prev` at `frame - 1`, and the global access types reduce the column
  over the active filter window.
- **axis** pushes the result of evaluating a nested bytecode range. The
  access type decides whether the nested range is evaluated at one frame
  (`current`/`prev`) or reduced across the window (`first`/...).
- **value** pushes a literal.
- **fn_arg** pushes a function argument. Indices are reverse-indexed: `0` is the
  last argument, `1` the one before it, and so on.

The parser emits `axis` and `call` references as placeholders (`start` = index
into the parser's scope table, `len` = 0) and patches them with the real
`BytecodeRef` once all functions/values have been parsed, so forward references
work.

<!-- TODO: this is actually technically unnecessary bc parser is single pass now -->

## Operation instructions

An operation pops its operands and pushes (or modifies) the result. The opcode
is the enum value; the encoded byte is `opcode << 1`.

| Opcode | Byte | Name       | Stack effect (`a` pushed before `b`) |
|--------|------|------------|--------------------------------------|
| 0  | `0x00` | `negate`   | `a -> -a`                            |
| 1  | `0x02` | `plus`     | `a, b -> a + b`                      |
| 2  | `0x04` | `minus`    | `a, b -> a - b`                      |
| 3  | `0x06` | `times`    | `a, b -> a * b`                      |
| 4  | `0x08` | `div`      | `a, b -> a / b`                      |
| 5  | `0x0a` | `call`     | `[args...] -> return` (see below)    |
| 6  | `0x0c` | `sp_ln`    | `a -> ln(a)`                         |
| 7  | `0x0e` | `sp_exp`   | `a -> exp(a)`                        |
| 8  | `0x10` | `sp_max`   | `a, b -> max(a, b)`                  |
| 9  | `0x12` | `sp_min`   | `a, b -> min(a, b)`                  |
| 10 | `0x14` | `sp_sqrt`  | `a -> sqrt(a)`                       |
| 11 | `0x16` | `sp_abs`   | `a -> abs(a)`                        |
| 12 | `0x18` | `sp_pow`   | `a, b -> a ^ b`                      |
| 13 | `0x1a` | `gte`      | `a, b -> a >= b ? a : NaN`           |
| 14 | `0x1c` | `gt`       | `a, b -> a > b ? a : NaN`            |
| 15 | `0x1e` | `lte`      | `a, b -> a <= b ? a : NaN`           |
| 16 | `0x20` | `lt`       | `a, b -> a < b ? a : NaN`            |
| 17 | `0x22` | `sp_if`    | `cond, real, else -> isnan(cond) ? else : real` |

Notes:

<!-- TODO: better explanation of NaN... -->

- Comparison operators are **gates**, not booleans. On success they pass the
  left operand through; on failure they push `NaN`. This is what lets filter
  expressions use `NaN` to mean "fail", and it makes any `NaN` operand fail a
  comparison.
- `sp_if` treats `NaN` as false and every other value (including `0`) as true.
- The `sp_` prefix marks built-in functions. The parser strips it when matching
  source-level calls, so `ln`, `exp`, `max`, `min`, `sqrt`, `abs`, `pow`, and
  `if` compile directly to these opcodes (with the arg counts below) instead of
  a `call`.
- Unary `negate` is produced by the unary minus operator, not a function.

### `call`

`call` has a 6-byte payload:

```zig
struct {
    bytecode: BytecodeRef, // 4 bytes: function body
    argsPassed: u16,       // 2 bytes: number of arguments on the stack
};
```

Execution evaluates the function body with the arguments still on the stack,
then removes `argsPassed` values and pushes the single return value.

## Stack and call convention

- Operands are emitted left to right, then the operator.
- `execRange` must leave exactly one value above `stackBase`; it panics with
  `"improper stack usage"` otherwise. <!-- TODO: what is execRange... -->
- Functions are called by pushing arguments in source order and then emitting
  `call`. The callee executes with its stack base *above* the arguments, so
  `fn_arg(k)` reads `stack[stackBase - k - 1]`. <!-- TODO: wth is stackBase -->
- Because arguments are pushed left to right, the last argument sits on top.
  Reverse indexing means parameter `0` of the source function is the last
  argument and gets the highest `argIndex`.
- The interpreter uses ordinary stack slots for scalar execution, and a
  different layout for batched execution (see [Interpreter API](#interpreter-api)).

`getMaxStackUsage` walks a range (including nested axis bodies and function
bodies) and returns the maximum number of live stack slots needed. Callers use
it to size the stack.

## Frame and reduction semantics

Data columns are stored as a `Frame` per keyref:

```zig
pub const Frame = struct {
    skip: u32,        // first frame number present in this column
    values: []const f32,
};
```

`valueAtFrame` returns `NaN` for frames before `skip` or past the end of the
column.

- `current` / `prev` read a single frame (`prev` is `NaN` at frame 0).
- Global keyref accesses (`first`, `last`, `min`, `max`, `mean`) reduce over the
  active window clipped to the column's stored range. They operate on the raw
  stored values (NaNs are not specially skipped by keyref reductions); `mean`
  divides by the clipped window length.
- Global axis accesses evaluate the nested bytecode once per frame in the window
  and then reduce the results. Here NaNs *are* skipped: `first`/`last` return the
  first/last non-NaN result, `min`/`max` ignore NaNs, and `mean` averages the
  non-NaN results. An all-NaN window (or no epoch data) yields `NaN`.

All of these reductions are memoized in the `ValueCache` keyed by the source
(keyref id or nested bytecode ref), reduction type, and window bounds.

## Filter windows

Filters restrict the frame window that reductions see. A `BytecodeFilter` has an
optional left and right section:

```zig
const FilterSection = struct {
    value: BytecodeRef,
    hint: enum { monotonic, spike, none },
};
```

A filter expression passes a frame when it evaluates to a non-NaN value.
`setFilterBounds` resolves both sides against the pre-existing window:

- The left bound is inclusive, the right bound is exclusive.
- If the filter already passes at the edge frame, that side is unrestricted
  (`.nil`).
- `none` scans inward from the edge until the filter passes.
- `spike` scans inward looking for the edge of a passing run surrounded by
  NaNs (skips isolated passes at the edge).
- `monotonic` binary-searches assuming the pass/fail region is monotonic.

Both bounds are resolved before either is stored, and a resolved right bound of
`0` is normalized back to `.nil`. <!-- TODO: does this make sense? -->

## Interpreter API

`BytecodeInterpreter` holds the reader, keyref names, the `DataStore`, and a
reference to the cache.

```zig
pub fn execRange(
    self: *BytecodeInterpreter,
    range: BytecodeRef,
    frameNo: u32,
    stack: []f32,
    stackBase: u32,
) f32;
```

Evaluates `range` for a single frame and returns its one result.

```zig
pub fn execRangeBatch(
    self: *BytecodeInterpreter,
    range: BytecodeRef,
    frameStart: u32,
    out: []f32,
    stack: []f32,
    baseSlot: u32,
) void;
```

Evaluates `batch_len = 32` consecutive frames at once. Each logical stack slot
is a `[batch_len]f32` column laid out slot-major, so the scratch `stack` must
hold `maxStack * batch_len` floats. `out` receives up to `batch_len` results.
This is the fast path used by the graph and CSV backends; the per-frame values
of `current`/`prev` are filled as columns while window reductions are computed
once and splatted.

Other members:

| Member | Purpose |
|--------|---------|
| `getMaxStackUsage(range)` | Size the scratch stack (includes nested bodies). |
| `collectKeyrefs(range, forceGlobal, out)` | Walk bytecode and report every keyref access and whether the expression is "impure" (`sp_if`/comparisons can produce NaN even with data). |
| `analyzeFrame(keyref, saveType)` | Evaluate a global keyref reduction with caching. |
| `analyzeAxis(ref, access, ...)` | Evaluate an axis reduction with caching. |
| `renameKeyrefs(names, diagnostic)` | Remap keyref ids to loaded column order. |
| `setFilterBounds(filter, stack)` | Resolve filter bounds into the store. |
| `dbgPrint(range)` | Print an AST-like listing of a range. |

`BytecodeBuilder` is a thin helper used by tests:

```zig
try builder.addOp(alloc, op);
try builder.addType(T, alloc, value);
```

## Caching

Reduction results are cached per `SaveTypes` bucket (`first`, `last`, `min`,
`max`, `mean`). Each `SavedValue` records:

- what it was derived from (a keyref id or a nested bytecode ref),
- the left and right window bounds it was computed for,
- the resulting `f32`.

Cache hits require the same source and the same window. `current`/`prev`
accesses are never cached (they are frame-local). Cache stores are best-effort:
allocation failures are ignored and the value is simply recomputed next time.
Nested bytecode refs whose length does not fit in 15 bits are not cached.

<!-- TODO: the point about allocation failures being ignored so that this can be used
in an embedded context -->

## Keyref ids and remapping

The parser assigns keyref ids in order of first appearance and keeps the names
in `parser.keyrefTable`. Data files, however, have columns in their own order.
Before execution a backend calls `renameKeyrefs` with the loaded column names:

- every keyref push in the stream is rewritten in place to the new id,
- nested axis and function bodies are walked too,
- names referenced by bytecode that are missing from the file are appended as
  empty frames (so they read as `NaN`),
- columns the bytecode never uses are dropped.

After this, `keyrefNames` matches the `frames` array in the `DataStore`.

## Worked disassembly example

For:

```graph
value = .a * 2 + .b:last
```

the parser emits operands left-to-right, then each operator:

```
29 <id_a>     ; push keyref .a:current
05 00 00 00 40; push f32 2.0 (little-endian)
06            ; times
09 <id_b>     ; push keyref .b:last
02            ; plus
```

Decoding the first byte as a push header: bit 0 = 1, type = keyref (0),
access = current (5), giving `1 | (0 << 1) | (5 << 3) = 0x29`. The `plus`
header is `1 << 1 = 0x02`.

A function call such as `f(.a, .b)` pushes `.a`, pushes `.b`, then emits:

```
0a <start:u16> <len:u16> <argsPassed:u16>
```

The function body reads `.a` and `.b` through `fn_arg` pushes (indices 1 and 0
respectively, since `0` is the last argument).

## Limits

- A stream range must fit in 16 bits: `start`/`len` are `u16`.
- Keyref ids are one byte, so at most 256 columns; `renameKeyrefs` rejects more.
- `argsPassed` is a `u16`.
- Cached nested bytecode refs use a 15-bit length, so ranges of 32768 bytes or
  more are executed but not cached.
- The push type field is 2 bits (four push kinds) and the access type field is 5
  bits (seven defined accesses).
