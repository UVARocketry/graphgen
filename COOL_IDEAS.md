# Goals

kinda long term plans:

## Cwd stability

Basically, a graph run should not really depend on the cwd (it currently does both 
for data search AND output search)

Ideally, i think data search dir should default to the dir of the `.graph` file and 
output dir should default to cwd. BUT they should both be configurable with cmd flags

### Cwd stability for modules

For a future `import` statement, it should only ever be relative to the `.graph` dir

## Import stuff

ideally, we could pass access refs to an import (something like):

```
import ./thing.graph with:
  #x as #cool,
  #idk as #other and
  get #ooga as #idk
```

then inside that file (`thing.graph` here) it can use `#cool` and `#other`. maybe it should also have a `needs #cool, #other` statement at the top of the file

imports should default to just functions, maybe keys should also be provided

## Cumulative functions

It would be really cool if people could define their own cumulative functions and use them for whole axis analysis:

```
fn ema(current, prevRet, alpha) = alpha * current + (1 - alpha) * prevRet
```

then people can do:

```
value = .accInput_mps2.z|ema(0.9)
```

## Foreign functions

Should foreign functions be allowed? like they kinda smash the ability to do simd
processing on the stack, maybe we should be able to say:

```
foreign fn [stackwidth=32] cool(v1, v2)
```

foreign functions should prolly also have the opportunity to operate directly on stack 
slots

## Analysis functions

Functions that operate on the entire sequence

## Complicated

Is this all too complicated?

## Cool idea

if it really was a tree evaluator (would that be faster?) we could have a "dirty" bit
that basically says whether a parent is a dirty operation (eg if). A dirty operation is one that can take a nan value on the stack and produce a non-nan value (i think `min` and `max` are both dirty). if we had a tree evaluator rather than a bytecode evaluator, we could short circuit if we are in a non-dirty section of the tree that when we see a nan we just completely empty out the stack and return nan (basically if there is a dirty operation, it makes ALL children nodes dirty):

```
+ (clean)
  .accel_mps2.z (clean)
  -  (clean)
    min (dirty)
      + (dirty)
        3 (dirty)
        .timestamp_s (dirty)
      #x (dirty)
    .kalmanPos_m.z (clean)
```

Basically, when we are evaluating and see that `.accel_mps2.z` is nan, we can completely skip evaluating everything else bc we know the result will be nan...

Is this even faster? Like with all the checks we would add to the code would it really save time overall?

## CLI Args

Backends should be able to provide a CLI arg struct:

```zig
pub const GraphArgs = struct {
  out: enum {human, none, bare },
};
```

then the args parser reads that and passes it to the backend function
