# Proof Driven Development for C

You write **laws** about your C code. The machine checks them for every input,
not just the ones a test happens to try. The app only builds if every law holds.

```
law clamp_in_bounds {
    for x, lo, hi: int;
    unless lo > hi;
    let c = clamp(x, lo, hi);
    c >= lo and c <= hi;
    clamp(c, lo, hi) == c;
}
```

## The compiler

`lawc` is one C program (`lawc.c`). It translates `.law` and `.proof` files,
compiles them with your C code, runs them, and drives the prover.

```
cc -o lawc lawc.c
```

| Command | What it does |
|---|---|
| `lawc check [paths]` | Runs every law: exhaustive where the domain is small, sampled otherwise. Fast. |
| `lawc prove [paths]` | Proves every law for all inputs with [CBMC](https://github.com/diffblue/cbmc/releases). Nothing is executed. |
| `lawc emit [paths]` | Prints the generated C. |
| `lawc selftest` | Checks that `check` accepts true laws and rejects false and vacuous ones. |
| `lawc prove-selftest` | The same for `prove`. **Run this once before trusting `lawc prove`.** |

A path is a `.law` file or a directory of them; the default is `laws/`.
Options: `--src DIR` (default `src`), `--build DIR`, `--cc CMD`, `--cbmc CMD`,
`--unwind N`. `CC` and `CFLAGS` are honoured. `LAW_SEED=123 lawc check` tries
other samples.

`make`, `make laws`, `make prove` are thin wrappers; `make` builds `app` only
if every law holds.

## Status

`lawc check` and `lawc selftest` are tested (GCC, Clang, and strict
`-std=c11 -pedantic-errors`). `lawc prove` has **not yet been run against a real
CBMC**, and the `LOOP_INVARIANT` pipeline even less so. `lawc prove-selftest`
tells you in one command whether both work on your machine.

## Layout

```
lawc.c            the compiler and driver
laws.h            runtime the generated C includes (next to lawc)
proof.h           loop annotations for code in src/
laws/NAME.law     laws about your code       (yours)
laws/NAME.proof   proofs for NAME.law        (may be written by an AI)
selftest/         laws with known outcomes
src/              your C code; src/main.c is left out of law builds
```

`NAME.proof` is loaded with `NAME.law`. It may only hold `proof` and `lemma`
blocks, so editing it can never change what is being proved.

## The language

A `.law` file is C plus the constructs below. **Statements end with `;`**,
blocks use `{ }`, and layout is free. Plain C at the top level (`#include`,
types, functions) passes through.

**Order never matters.** Everything `lawc` loads is one program: a law can use
a type, function, lemma or macro that is defined further down, or in another
file. Pull in files from elsewhere with:

```
import "types/range_t.law";      // relative to this file; loaded once
```

### Laws

```
law NAME {
    for a, b: int;                every int
    for a: int (500 samples);     500 runtime samples instead of 100
    for a, b: u16 (all);          force exhaustive at runtime (u8/u16 only)
    for buf: u8[16];              every array of 16; point into it for pointers
    for i in 0..10;               every integer from 0 to 10
    given a <= b;                 only cases where this is true
    unless a == 0;                skip cases where this is true
    let m = mid(a, b);            name a value; shown in counterexamples
    use some_lemma(a, b);         bring in a lemma
    m >= a and m <= b;            a claim: must be true
    claim is_sorted(buf);         a claim that is not a comparison
    printf("%d\n", m);            anything else is plain C
}
```

A statement that compares (`== != < > <= >=`, `and`, `or`, `not`, `=>`,
`unless`) and does not assign is a **claim**. Anything else is C. For a claim
with no comparison in it, such as a bare boolean call, write `claim ...;`.

In claims: `and`, `or`, `not`, `a => b` (implies), and `a unless b` (a must
hold, except when b does).

Built-in types for `for`: `u8 u16 u32 u64 i8 i16 i32 i64 int bool`.
`u8` and `u16` are tried exhaustively at runtime while a law stays under about
16 million cases. Everything else is sampled, with edge values (0, 1, -1, min,
max) mixed in. `lawc prove` always covers every value.

### Your own types

```
valid  range_t r: r.lo <= r.hi;                what makes a range_t valid
show   range_t r: "[%d, %d]", r.lo, r.hi;      how to print one
sample tank_t {                                how to pick one at runtime
    level in -10..120;
    valve in 0..1;
}
```

`for` only ever sees valid values. `sample` steers runtime sampling only;
proofs ignore it and range over every bit pattern that is `valid`.

### Lemmas and builders

```
lemma clamp_bounded(int x, int lo, int hi) {   // a law with parameters
    given lo <= hi;
    clamp(x, lo, hi) >= lo;
}

law hull_commutes = commutative(range_t, range_hull, range_eq);
```

Under `check` a used lemma is re-checked at the point of use. Under `prove` it
is taken as a fact, and proved once on its own. Lemmas may not form a circle.

Builders are the `LAW_*` macros at the bottom of `laws.h`: `closed1`, `closed2`,
`commutative`, `associative`, `idempotent1`, `idempotent2`, `identity`,
`roundtrip`. Add a `LAW_FOO` there and `law x = foo(...);` works.

### Theorems and proofs

A theorem is true in **every reachable state**, however long the system runs.

```
theorem tank_safe {
    start s: tank_t = tank_start();
    step demand: u8 -> tank_tick(s, demand);    // or:  step -> next(s);
    always s.level >= 0 and s.level <= 100;
}
```

It is proved by induction: the start state satisfies everything, and any state
that satisfies everything steps to one that still does. Often `always` alone is
not enough for the second part, and the proof must add invariants:

```
proof tank_safe {                 // in tank.law or tank.proof
    s.level >= 18 and s.level <= 84;
    s.valve => s.level < 80;
    s.level > 20 unless s.valve;
}
```

This also covers induction on a number (put the counter in the state) and
lists of any length (each step consumes one element).

### Loops in your C code

`lawc prove` follows a loop round by round, up to `--unwind N` (default 65).
A loop that can run longer fails the proof with an explanation; it is never
silently cut short. To prove a loop for **any** number of rounds, annotate it:

```c
#include "proof.h"

for (unsigned i = 0; i < n; i++)
    LOOP_INVARIANT(i <= n && sum <= 255u * i)
    LOOP_DECREASES(n - i)
{
    sum += p[i];
}
```

In a normal build the annotations vanish. Under `lawc prove` they become CBMC
loop contracts.

### Meta: macros and compile-time execution

```
macro within(e: expr, lo: expr, hi: expr) {     // your own statement
    e >= lo and e <= hi;
}

each T in u8, u16, u32 {                        // once per item
    law $(T)_add_commutes {                     // $(T) splices inside a name
        for a, b: T;
        (T)(a + b) == (T)(b + a);
    }
}

each k in 1..3 {                                // once per integer
    law shift_by_$(k)_is_times_$(1 << k) {      // $(...) is computed now
        for a: u8;
        (u8)(a << k) == (u8)(a * $(1 << k));
    }
}

when (sizeof(int) >= 4 && clamp(7, 0, 5) == 5) { ... } else { ... }

run {                                           // C that runs while compiling;
    printf("law generated { 1 == 1; }\n");      // its output is compiled
}
```

- Macro parameters marked `expr` are substituted inside parentheses, so
  `within(a + 1, 0, n)` means what it says. Unmarked parameters (types, names)
  are substituted as written.
- `$(X)` splices in place, including inside a name. If X is a macro or `each`
  parameter it is spliced as written; otherwise it is a C expression computed
  at compile time.
- `$(...)`, `when (...)`, `each i in lo..hi` and `run { }` are **executed at
  compile time**. That code sees the types, constants and functions written in
  the `.law` files and can call your real C code in `src/`.

## Reading a failure

```
FAIL  tank_safe_step
  laws/tank.law:7
      s.level >= 0 and s.level <= 100
  is false for
      s before = {level 97, valve 1}
      demand = 237
      s after = {level 101, valve 0}
  why: Not inductive: ...
```

`vacuous` means a law ran but never reached a claim, so it checked nothing.
Usually a `given` or invariant throws away every sampled case: add a `sample`.

Syntax and content errors show the line, what was expected, and the correct
forms.

## Limits

- `lawc check` samples, so it can miss a bug that only one rare input triggers.
  `lawc prove` is what covers every input.
- Macros are still substitution, not a syntax tree: an unmarked parameter is
  pasted as written.
- Compile-time code sees C written directly in the files, not C generated by
  macros.
- A `#if ... #endif` group at the top level is kept together as written; the
  declarations inside it are not reordered.
- The generated C is plain C11. `let x = e;` uses the compiler's `typeof`; on a
  compiler without one, write `let x: TYPE = e;`. `lawc` itself needs a POSIX
  system (`dirent.h`, a shell).
