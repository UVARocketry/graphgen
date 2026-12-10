# `.graph` grammar

This document describes the syntax accepted by the typed `.graph` parser.

Sources of truth, in order:

1. `src/parse/lexer.zig` — tokens, whitespace, comments, literals.
2. `src/parse/parse.zig` — statements, schema-driven objects, expressions.
3. `tree-sitter-graph/grammar.js` — an approximate grammar used for syntax
   highlighting. It is intentionally *not* authoritative; see
   [Tree-sitter differences](#tree-sitter-differences).

Because the parser is reflection-driven, the exact set of allowed keys is
defined by the Zig type being parsed. The file format is therefore
*schema-parameterized*: the grammar below describes the syntax, and
[Schema-driven parsing](#schema-driven-parsing) describes how a schema maps that
syntax onto struct fields.

## Contents

- [Lexical grammar](#lexical-grammar)
- [Syntactic grammar](#syntactic-grammar)
- [Expressions](#expressions)
- [Labels and references](#labels-and-references)
- [Schema-driven parsing](#schema-driven-parsing)
- [Statement and newline rules](#statement-and-newline-rules)
- [Diagnostics](#diagnostics)
- [Tree-sitter differences](#tree-sitter-differences)
- [What the language is not](#what-the-language-is-not)

## Lexical grammar

### Whitespace, newlines, comments

- Any byte `<= 32` is whitespace.
- A run of whitespace that contains at least one `\n` lexes as a single
  `newline` token. Multiple blank lines therefore collapse to one statement
  separator.
- `;` starts a comment. The comment runs to the end of the line and lexes as a
  `newline` token. Comments are therefore statement terminators, not free
  whitespace: they cannot appear in the middle of an expression.
- `\r\n`, `\n`, and runs of blank lines are all equivalent to one `newline`.
- There is no block comment syntax.

```graph
; a whole-line comment
saveto "out.png" ; a trailing comment

graph {
    ; comments inside objects are fine
}
```

### Tokens

| Token | Spelling |
|-------|----------|
| identifier | `[A-Za-z_][A-Za-z0-9_]*` |
| keyword | `fn`, `import`, `foreign`, `null` |
| number | decimal literal, see below |
| string | `"..."` or `'...'` |
| keyref | `.` followed by zero or more alphanumerics, `_`, or `.` |
| value-ref declaration | `#` followed by an identifier |
| naked value-ref | `!` `#` followed by an identifier |
| operators | `=`, `+`, `-`, `*`, `/`, `>`, `<`, `>=`, `<=` |
| punctuation | `(` `)` `{` `}` `,` `:` |
| reserved/unused | `@` (lexed, never accepted by the parser) |

Keywords are lexed as distinct tokens and may not be used as identifiers,
function names, parameters, object keys, or access types. `import` and
`foreign` are reserved but not implemented; encountering them produces a
`KeywordAsIdentifier` diagnostic.

### Identifiers

Identifiers start with an ASCII letter or `_` and continue with letters, digits,
or `_`:

```
foo  _x  x1  value_2
```

### Numbers

Numbers are decimal, must start with a digit, and may contain at most one `.`:

```
0  1  3.28  1.  0.5
```

- `.5` is **not** a number. A leading `.` starts a keyref, so `.5` is a keyref
  token.
- Scientific notation, hex, and other bases are not supported. `1e3` is an
  error because a letter follows a number.
- A second dot (`1.2.3`) is an `ExtraFloatingPointDot` lexer error.
- `-` is always a separate token. A negative value in value position is parsed
  as `-` followed by a number; in expressions it is unary negation.
- `+` is an operator, never part of a literal.

### Strings

<!-- TODO: emphasize that the restriction may be relaxed eventually -->

Strings are delimited by single or double quotes. The delimiter may appear
inside the string if it is the other quote:

```
title "timestamp (s)"
subtitle 'single quoted'
```

- There are no escape sequences.
- The string value is the text between the delimiters.
- The lexer runs until the matching quote, so a newline inside a string is
  currently accepted. The terminating quote is required; unterminated strings
  are not diagnosed (the lexer makes no progress at EOF).

### Keyrefs

A keyref starts with `.` and continues over letters, digits, `_`, and `.`:

```
.timestamp_s
.worldSpace.acc_mps2.z
.kalmanPosZ_m_agl
.
```

`.` alone is a valid (if useless) keyref token. A keyref is followed by an
optional access suffix:

```
.timestamp_s:last
.worldSpace.acc_mps2.z:mean
```

The suffix is `:` plus one of the access names below. With no suffix the access
defaults to `current`.

| Access | Meaning |
|--------|---------|
| `first` | first value in the window |
| `last` | last value in the window |
| `min` | minimum in the window |
| `max` | maximum in the window |
| `mean` | mean over the window |
| `current` | value at the current frame (default) |
| `prev` | value at the previous frame |

Any other name is an `UnknownAccessType` error, and a keyword after `:` is a
`KeywordAsIdentifier` error.

### Value references

Two forms exist:

- `#name` — a *label declaration* when it follows an object key, and a
  *reference to labelled bytecode* when it appears inside an expression.
- `!#name` — a *naked value reference*. This is only valid as a field value for
  a bytecode field; it reuses the labelled bytecode range directly. It is not
  valid inside expressions.

Both require an identifier (letter or `_`) immediately after `#`.

```graph
value #accel = .acc_mps2.z / 9.8   ; declaration
y !#accel                          ; reuse as a field value
; y !#accel is equivalent to:
y = .acc_mps2.z / 9.8
x = #accel:max                     ; reference in an expression
```

## Syntactic grammar

The top level of a file is the body of the schema's root struct, without
surrounding braces. For the graph backend that root is `Graphs`
(`src/backends/graph.zig`):

```zig
pub const Graphs = struct {
    use: []const u8,
    graph: []Graph,
};
```

so `use` and repeated `graph` keys are ordinary schema fields. There is no
special `use` or `graph` keyword.

### EBNF

```ebnf
file        = { NEWLINE | function-definition | pair } ;
function-definition =
    "fn" IDENT "(" [ param { "," param } [ "," ] ] ")" "=" expression ( NEWLINE | EOF ) ;
param       = IDENT ;
pair        = key [ label ] value EOS_PAIR
            | key [ label ] "=" expression ( NEWLINE | EOF ) ;
key         = IDENT | "_" ;             (* "_" is special only if no schema field is named "_" *)
label       = "#" IDENT ;
value       = "null"
            | STRING
            | number
            | "-" number
            | IDENT
            | "!#" IDENT
            | object ;
object      = "{" { NEWLINE | pair } "}" ;

EOS_PAIR    = NEWLINE | "}" | EOF ;
```

A pair or function definition therefore occupies one logical line. A literal
value may be followed directly by `}`, but an `=` expression must be terminated
by a newline or EOF before the enclosing `}`; `x { value = .a }` on one line is a
parse error.

### Function definitions

```graph
fn name() = 1.0
fn mps2_to_g(value) = value / 9.8
fn lerp(a, b, t) = a * t + b * t
```

- The name, parameter list, `=`, and body must all be on the same line.
- Parameters are comma-separated identifiers; an empty list is allowed.
- A trailing comma in the parameter list is accepted: `fn f(a,) = a`.
- At most 32 parameters are supported (`TooManyParams`).
- Duplicate function names are `AlreadyDefined`.
- Functions may be called before their definition (forward references are
  resolved after parsing).
- Recursion is not supported. It is not necessarily rejected at parse time and
  may fail later while executing or sizing the stack.
- Parameters are referenced by their bare name. There is no `param()` call
  syntax; `inp()` is a parse error. <!-- TODO: this line doesnt make sense -->

### Pairs

A pair is `key value` separated by whitespace, or `key = expression`:

```graph
saveto "out.png"
title "acceleration"
dx -20
hint monotonic
value = .accel / 9.8
line !#accel
```

- Key and value must be on the same line.
- Object pairs use whitespace, not `:`.
- Only one pair may appear per line inside an object.
- `key #label = expression` attaches a label to the parsed bytecode.
- `_ #label = expression` defines labelled bytecode outside the schema (see
  [Labels and references](#labels-and-references)).

### Objects

```graph
graph {
    saveto "out.png"
    x {
        value = .timestamp_s
        title "timestamp (s)"
    }
}
```

- `{}` is an empty object.
- Newlines between the braces are skipped.
- A literal pair value may be followed by `}` instead of a newline. An `=`
  expression still needs a newline to terminate before the `}`.
- Commas are **not** accepted between object pairs (see
  [Tree-sitter differences](#tree-sitter-differences)).

### Value forms

In value position (after a key), the parser accepts:

| Form | Example | Notes |
|------|---------|-------|
| string | `title "x"` | `[]const u8` fields |
| number | `dx -20`, `x 1.5` | `-` only in value position |
| identifier | `hint monotonic` | enum variant name |
| `null` | `style null` | only for optional fields |
| object | `x { ... }` | nested struct |
| naked value-ref | `y !#accel` | only for bytecode fields |
| `= expression` | `value = .a * 2` | bytecode/expression fields |

Unknown enum variant names produce a type error listing the valid names. `null`
is only accepted for optional fields; it is not an expression.

## Expressions

Expressions appear after `=` (pair values and function bodies). They are
single-line: a newline or EOF ends an expression, and inside calls `,`/`)` and
inside parentheses `)` end it. A `}` does not terminate an expression.

### Grammar and precedence

Operator precedence is borrowed from C, from tightest to loosest. All binary
operators are left-associative.

| Level | Operators | Associativity |
|-------|-----------|---------------|
| 1 (tightest) | unary `-` | right |
| 2 | `*` `/` | left |
| 3 | `+` `-` | left |
| 4 (loosest) | `>` `<` `>=` `<=` | left |

```ebnf
expression  = comparison ;
comparison  = additive { ( ">" | "<" | ">=" | "<=" ) additive } ;
additive    = multiplicative { ( "+" | "-" ) multiplicative } ;
multiplicative = unary { ( "*" | "/" ) unary } ;
unary       = "-" unary | primary ;
primary     = number
            | keyref
            | value-ref
            | IDENT
            | call
            | "(" expression ")" ;
call        = IDENT "(" [ expression { "," expression } [ "," ] ] ")" ;
keyref      = KEYREF [ ":" access ] ;
value-ref   = "#" IDENT [ ":" access ] ;
```

Examples:

```graph
a = 1 + 2 * 3          ; 1 + (2 * 3)
b = (1 + 2) * 3
c = 10 - 2 - 3         ; (10 - 2) - 3
d = -.5                ; unary negation of keyref ".5"
e = min(remaining() * (.ratio:last - .ratio), 600)
f = .timestamp_s > 3800
```

Notes:

- There are no string literals, booleans, nulls, or lists in expressions.
- Parenthesized expressions cannot span lines because a newline ends the
  expression before the `)` is seen.
- A trailing comma in a call is accepted: `f(.a,)`.
- Keyrefs accept an optional `:access` suffix; it defaults to `current`.
- `#name` in an expression references labelled bytecode as a nested axis and
  may also carry `:access`. `!#name` is not allowed in expressions.
- Bare identifiers are parameters if they match a parameter of the enclosing
  function; otherwise the identifier must be followed by `(` and is treated as a
  function call.

### Built-in functions

Calls whose name starts with `sp_` in the bytecode opcode table are compiled
directly to opcodes. The source names are:

| Call | Arity | Opcode |
|------|-------|--------|
| `ln(x)` | 1 | `sp_ln` |
| `exp(x)` | 1 | `sp_exp` |
| `sqrt(x)` | 1 | `sp_sqrt` |
| `abs(x)` | 1 | `sp_abs` |
| `max(a, b)` | 2 | `sp_max` |
| `min(a, b)` | 2 | `sp_min` |
| `pow(a, b)` | 2 | `sp_pow` |
| `if(cond, real, else)` | 3 | `sp_if` |

The parser enforces the exact arity for built-ins (`TooFewArguments` /
`ExcessArguments`). User-defined functions do not enforce an argument count at
parse time. <!-- TODO: user defined function arity should be checked now that parsing is single pass -->

### Comparison semantics

Comparisons are gates, not booleans. `a > b` evaluates to `a` when the
comparison passes and to `NaN` when it fails. `NaN` always fails a comparison.
`if` treats `NaN` as false and every other value as true. This is what lets a
filter expression double as a value expression. See `docs/BYTECODE.md` for the
runtime details.

## Labels and references

There is a single namespace per kind: functions and labelled values are looked
up separately, so a function and a value may share a name.

Declaration forms:

```graph
; attach a label to a bytecode field
value #accel = .acc_mps2.z / 9.8

; define labelled bytecode outside the schema
_ #x = .gpsAlt_m_agl * 3.28084
```

Use forms:

```graph
line !#accel        ; field value: reuse the exact bytecode range
x = .timestamp_s    ; normal expression
y = #accel:max      ; expression: nested bytecode evaluated as an axis
```

Rules:

- A label may only be attached to a bytecode-valued field. Attaching one to a
  string, number, enum, object, or list is a `TypeMismatch`. <!-- TODO: this should change eventually... -->
- `_` is a pseudo-key that is accepted when the schema has no field named `_`.
  It is meant to be written as `_ #name = expr`; without the label the parser
  prints a debug message and discards the definition. <!-- TODO: explain why this was added (it was added so that graph{} objects can be copied between folders that have data files with different keys and then all that needs to change is just the _ value) -->
- Labels and functions may be used before their definition. A final cleanup pass
  patches placeholder bytecode references. <!-- TODO: maybe dont do this anymore... it keeps things simpler and easier to read tbh. also banning lifting prevents recursion... -->
- Referring to an unknown label is `Undefined`; defining the same label twice is
  `AlreadyDefined`.

## Schema-driven parsing

The parser walks the token stream according to the target Zig type. It does not
have a fixed dictionary of keys.

For each struct field:

- The key must match a field name exactly.
- Unknown keys are `UnknownField`, unless the struct declares an `extraFields`
  slice (see below). <!-- TODO: eliminate this maybe... -->
- Fields are required unless they have a default value, are optional (`?T`), or
  are slices (`[]T`).
- Omitted optional fields become `null`; omitted fields with defaults use the
  default; omitted slices become empty.

Field kinds:

| Zig type | Parsed as |
|----------|-----------|
| `f32`, integer types | number (optional leading `-`) |
| `[]const u8` | a single string, **not** a list of bytes |
| enum | bare identifier matching the variant name |
| `?T` | `null` or a `T` |
| struct | `{ ... }` object |
| `[]T` (other `T`) | repeated key; each occurrence appends one element |
| bytecode field | `= expression` or `!#label` |

Bytecode fields are structs with `pub const special: SpecialTypes = .bytecode`
and integer/enum `start` and `len` handles (`src/parse/types.zig`). They may
declare restrictions <!-- TODO: restrictions currently aren't checked and might be removed -->: 

```zig
pub const restrictions: struct {
    keyrefs: bool = true,
    axisrefs: bool = true,
} = .{};
```

`src/parse/resulttype.zig` exposes a `Bytecode(keyrefs, axisrefs)` helper.
Restrictions are checked while parsing: a keyref in a field that forbids keyrefs
(or an axis reference in a field that forbids axis references) is a
`TypeMismatch`.

### Lists

There is no list literal syntax. A slice field simply repeats its key:

```graph
point {
    x 1
    y 2
}
point {
    x 3
    y 4
}
item 10
item 20
```

produces `point = [{1,2}, {3,4}]` and `item = [10,20]`. Repeated keys may be
interleaved with other keys. A list field cannot carry a `#label`.

### `extraFields`

If a struct declares a field named `extraFields`, it must be a slice of a struct
with exactly two fields: `name: []const u8` and `value: V`. Unmatched keys are
appended there instead of erroring. This is how open-ended option objects can be
supported.

### Duplicates

For non-slice fields, giving the same key twice is `AlreadyDefined`. For slices,
each occurrence appends. For labels, duplicate definitions are `AlreadyDefined`.

## Statement and newline rules

- Statements are newline-delimited. There is no semicolon separator; `;` starts
  a comment.
- A statement ends at a newline, `}`, or EOF, but an `=` expression must reach a
  newline before the `}` (see the EBNF note above).
- A pair or function must fit on one logical line. Object bodies may span lines.
- Blank lines and comment-only lines are skipped at statement boundaries.
- A comment ends the line, so it cannot appear inside a multi-token statement
  (`x = .a ; rest` is fine as a trailing comment; `x = (.a ; rest\n + 1)` is an
  error).
- All whitespace inside a line is equivalent; formatting is free-form as long as
  token boundaries are respected.

## Diagnostics

Parser errors include a source reference and optional notes. Common errors:

| Error | Trigger |
|-------|---------|
| `UnexpectedToken` | Token not valid in this position |
| `MissingEndOfStatement` | More tokens after a pair on the same line |
| `MissingParenthese` | Unclosed `(` or a newline inside a delimited list |
| `KeywordAsIdentifier` | Keyword used as a name, key, or access type |
| `Undefined` | Unknown label or unresolved function/value |
| `AlreadyDefined` | Duplicate function, label, or non-list key |
| `UnknownAccessType` | Invalid `:access` name |
| `TooManyParams` | More than 32 function parameters |
| `ExcessArguments` / `TooFewArguments` | Wrong arity for a built-in |
| `TypeMismatch` | Wrong value type, label on a non-bytecode field, etc. |
| `UnknownField` | Key does not match any schema field |
| `MissingField` | Required schema field was not provided |

## Tree-sitter differences

`tree-sitter-graph/grammar.js` is an approximation tuned for highlighting. The
Zig parser is authoritative. Key differences:

- Tree-sitter extracts only `fn` as a keyword. The Zig lexer also reserves
  `null`, `import`, and `foreign`.
- Tree-sitter treats comments as `extras`. The Zig lexer turns `; ...` into a
  `newline`, so comments terminate expressions and statements.
- Tree-sitter accepts any identifier as an access type and validates nothing.
  The Zig parser checks the seven access names and rejects keywords.
- Tree-sitter models `#name` / `!#name` syntactically but does not enforce the
  Zig rules about where a label may be declared or reused, nor label typing.
- Tree-sitter is schema-blind: it does not know about required fields, defaults,
  optional fields, slices, `extraFields`, bytecode restrictions, built-in
  arities, or forward-reference resolution.
- The checked-in corpus under `tree-sitter-graph/test/corpus/` contains examples
  the Zig parser rejects, such as calling a parameter (`inp()`) and putting a
  comma after an object pair. Treat the corpus as highlighting tests, not as the
  language specification.
- Both accept multiline strings; the Zig parser does so incidentally, while
  strings are intended to be single-line.

## What the language is not

- No booleans, `null` expressions, or list literals.
- No `==`, `!=`, `%`, `^`, or `&&`/`||` operators. Use comparisons as gates and 
  `if(cond, a, b)` for selection. <!-- TODO: note that == is intentionally left out due to == being inexact for floats, maybe add an `eq(v1, v2, delta)` builtin eventually that reduces to zig approxeq or something -->
- No string escapes, interpolation, or heredocs.
- No multi-line expressions or multi-line function definitions.
- No blocks, control flow, or statements other than pairs and function
  definitions.
- No comments other than `;` to end of line.
- `import`, `foreign`, and `@` are reserved/lexed but not implemented.
