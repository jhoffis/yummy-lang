# Yum language specification — v0.1

Yum is a language for writing programs together with an AI. You write the
**shape** of the program (functions, signatures, calls, returns, hard-coded
code) and describe the rest in plain language. The compiler, `yumc`, turns
that into code in a real target language, and keeps the description and the
code tied together over time.

Design goals:

1. **The prompt is the source.** A `|` line doesn't disappear after one chat
   message. It stays in the file and keeps owning the code it produced.
2. **You keep a mental model.** Functions, calls and control flow that you
   write are guaranteed. The AI fills in only what you left to it.
3. **Hard constraints win.** `explicit` code beats `|` lines, and `|` lines
   beat `~` moods.
4. **Change only what changed.** Each function is regenerated only when its
   own source (or something it depends on) changes.
5. **Less noise for the AI.** Filler words are flagged and stripped before
   the source reaches the model.
6. **Strict where it's code, free where it's prose.** Calls, bindings,
   returns and types are checked as strictly as in Zig: an ignored return
   value or an unused name is a compile error. `|` lines stay free text and
   only get warnings.

---

## 1. Files and projects

| File | Purpose |
|---|---|
| `*.yum` | Yum source. |
| `.yumconfig` | Project settings (section 9). |
| `yum.lock` | Written by `yumc`. Hashes and snapshots of each function (section 8). Commit it. |
| `<out>/main.<ext>` | Generated target code. Owned by `yumc`. |

## 2. Lexical rules

- Source is UTF-8. Indentation is not significant; braces are.
- A statement ends at the end of its line. A trailing `;` is allowed and ignored.
- `//` starts a comment when it is at the start of a line or preceded by
  whitespace, and is not inside a string. Comments are not sent to the AI and
  do not affect hashing.
- Identifiers: `[A-Za-z_][A-Za-z0-9_]*`.
- Literals: strings `"..."` (with `\"` and `\\` escapes), integers `42`,
  floats `1.5`, booleans `true` / `false`.
- Inside `explicit { ... }` nothing is interpreted: the text is copied as-is
  up to the matching `}` (braces inside strings and comments of the block are
  counted, so keep them balanced).

## 3. Grammar

```ebnf
file      = { item } ;
item      = import | fn | let | const | struct | enum | union | opaque | attr ;

fn        = "fn" IDENT "(" [ param { "," param } ] ")" [ "->" type ] block ;
param     = IDENT ":" type ;
type      = [ "!" ] ( "str" | "int" | "float" | "bool" | "void" | "never"
                    | "[" type "]" | IDENT ) ;

import    = "import" ( STRING | IDENT ) ;      (* IDENT means IDENT.yum *)
let       = "let" IDENT ":" type [ "=" expr ] [ "|" TEXT ] ;
const     = "const" IDENT ":" type "=" expr ;
struct    = "struct" IDENT "{" { IDENT ":" type [ "=" expr ] [ "|" TEXT ] } "}" ;
enum      = "enum" IDENT "{" { IDENT [ "|" TEXT ] } "}" ;
union     = "union" IDENT "{" { IDENT [ ":" type ] [ "|" TEXT ] } "}" ;
opaque    = "type" IDENT [ "|" TEXT ] ;
(* items in { } are separated by new lines or commas *)

block     = "{" { stmt } "}" ;
stmt      = intent | if | while | for | "break" | "continue" | match | explicit | ret | bind | var | assign | call | attr | law ;

intent    = "|" TEXT [ "{" { stmt } "}" ] | "|" "{" { prose } "}" ;
prose     = attr | explicit | TEXT [ "{" { prose } "}" ] ;
explicit  = "explicit" [ IDENT ] "{" RAW "}" ;
ret       = "<" [ expr ] ;
bind      = ( IDENT [ ":" type ] | "_" ) "=" expr ;
var       = "var" IDENT [ ":" type ] "=" expr ;
assign    = path ( "=" | "+=" | "-=" | "*=" | "/=" | "%=" ) expr ;
path      = IDENT { "." IDENT | "[" expr "]" } ;
match     = "match" expr "{" { case } "}" ;
case      = ( IDENT [ "(" IDENT ")" ] | "else" ) block ;
call      = IDENT "(" [ expr { "," expr } ] ")" ;
attr      = "~" IDENT ":" TEXT ;
law       = "law" ( expr [ "given" expr ] | "|" TEXT ) ;

if        = "if" cond block { "else" "if" cond block } [ "else" block ] ;
cond      = expr | "|" TEXT ;
while     = "while" cond block ;
for       = "for" ( IDENT | "_" ) "in" ( expr | expr ".." expr ) block ;

expr      = or ;
or        = and { "or" and } ;
and       = cmp { "and" cmp } ;
cmp       = sum [ ( "==" | "!=" | "<" | "<=" | ">" | ">=" ) sum ] ;
sum       = term { ( "+" | "-" ) term } ;
term      = unary { ( "*" | "/" | "%" ) unary } ;
unary     = ( "not" | "-" ) unary | primary ;
primary   = atom { "." IDENT [ "(" expr ")" ] | "[" expr "]" } ;
atom      = STRING | INT | FLOAT | "true" | "false" | IDENT | call
          | IDENT "{" [ IDENT ":" expr { "," IDENT ":" expr } ] "}"   (* struct literal *)
          | "[" [ expr { "," expr } ] "]" | "(" expr ")" ;
```

`TEXT` runs to the end of the line (minus a trailing comment, `;` or `{`).
`else` goes on the same line as the closing brace: `} else {`, `} else if x {`.

## 4. Items

### 4.1 Functions

```yum
fn test_print(text: str) -> bool {
    ...
}
```

The name, parameters and return type are fixed: the AI must generate exactly
this signature (mapped to the target's types, section 7). Without `->` the
function returns nothing (`void`).

Special return types:

- `never` — the function does not return (an endless game loop, a server).
  Any statement after a call to it in the same block is unreachable (E008).
- `!T` — the function can fail. Targets with error handling (Zig `!T`, Rust
  `Result`) use it; others map it as best they can.

`fn main()` is the program's entry point.

### 4.2 Globals: `let` and `const`

```yum
const MAX_HP: int = 100
let turns: int = 0          | how many turns have passed
let best: Hero              | starts at the zero value
let window: Window          | the fullscreen glfw window
```

- `let` declares a **global variable**: shared state any function can read
  and assign (`turns += 1`, `turns = 0`). It always has a type. Its starting
  value must be a constant; without one it starts at the type's zero value
  (0, 0.0, false, "", `[]`, the first enum value, a struct of zero/default
  fields).
- `const` declares a **global constant**. Its value must be computable while
  compiling: literals, other constants, enum values, struct literals and
  operators, but no calls (E026). It can't be assigned (E024).
- The optional `|` text describes the global for readers and the AI.

### 4.3 Types: `struct`, `enum`, `union`, `type`

```yum
enum Class { warrior, mage, rogue }

struct Hero {
    name: str
    class: Class
    hp: int = MAX_HP        | defaults must be constants
    gold: int = 0
    bag: [Item]             | lists start empty
}

union Loot {
    coins: int
    potion: int             | heals this much
    nothing                 | a variant without a value
}

type Window | the glfw window handle (a pointer)
```

Items go on separate lines or are separated by commas, so short types fit on
one line. A field may carry a `|` description.

- A **struct** groups named, typed fields. Fields with a default may be left
  out when making one: `Hero{ name: "Ayla", class: Class.rogue }`. Every other
  field must be given (E021); unknown fields are errors with a suggestion
  (`colour` → "did you mean `color`?"). A struct can't contain itself by
  value (E025); use a list.
- An **enum** is a fixed set of names: `Class.mage`. Enums can be compared
  with `==`.
- A **union** holds exactly one of its variants, each with or without a value:
  `Loot.coins(25)`, `Loot.nothing`. Its value is read with `match`.
- `type Name | description` names a type yumc can't express, such as a
  library handle. The checker knows the name; the AI defines it in the
  prelude, guided by the description.

Types are compiled by yumc itself (section 8.3), never by the AI.

### 4.5 Several files: `import`

```yum
import "lib/shapes.yum"   // a path relative to this file
import mathx              // short for "mathx.yum" next to this file
```

- An import makes everything in the other file usable: functions, types,
  consts and globals. All files of a program share **one namespace**, so a
  name may be declared only once in the whole program (E007, naming both
  files). There is no `mathx.clamp`: write `clamp`.
- Imports go at the top level, outside functions. Only `.yum` files can be
  imported; libraries come from `deps` in `.yumconfig`.
- Every file is loaded once, so imports may form cycles. A missing file is an
  error at the import line (E032).
- `~` attributes at the top of the main file apply to the whole program. In
  an imported file they set the mood of that file's functions only.
- Diagnostics name the file they are in (`lib/shapes.yum:6:7: error ...`).
- The whole program still compiles into one output file, and `yum.lock` keeps
  one entry per function, so moving a function to another file costs nothing.

### 4.4 File attributes

A `~` attribute at the top level applies to every function in the file.

## 5. Statements

Statements run in the order written.

### 5.1 `|` intent

```yum
| print `text`
| endless game loop {
    | fight enemies
}
```

Plain language the AI turns into code. An intent line followed by `{` owns
the nested statements, which run inside it (a loop body, a branch, a scope).

Wrap a name in backticks to point at a parameter, `let` or function. The
compiler checks that it exists (E010), and the AI is told it is a real
reference, not a word.

**Prose blocks.** `| {` opens a block where every line is a `|` line, so you
don't have to repeat the bar:

```yum
| {
    make player
    make terrain        // comments still work
    endless game loop {  // `text {` nests, as with `| text {`
        fight enemies
        get xp
    }
    when you die restart loop
}
```

Inside a prose block, `~ key: value` and `explicit { }` keep their meaning, a
leading `|` is allowed, and everything else is prose. The block is exactly the
same as writing `|` in front of each line: same canonical text, same hash, so
switching between the two styles never triggers regeneration.

**Spelling.** Prose is spell-checked (W110). A word gets a warning only if it
is unknown and one letter away from a known word (`pritn` → `print`,
`enemis` → `enemies`), so names and jargon stay quiet. Known words are a
built-in list, every identifier in the file (`greeting_count` adds `greeting`
and `count`), their inflections, and the `words` key in `.yumconfig`. Fixing a
typo afterwards is a cosmetic change and costs no tokens (section 8.2).

### 5.2 `explicit` code

```yum
explicit {
    text = "asdf";
}
explicit zig {
    std.debug.print("hi\n", .{});
}
```

Target-language code that must appear in the output exactly as written. The
compiler (not the AI) copies it into the generated code, so the AI cannot
change it. If a language tag is given and it is not the configured target,
compilation fails (E009). Untagged blocks are assumed to be in the target
language.

The AI must make the surrounding code fit the block. Example: Zig parameters
are constant, so for `text = "asdf";` the generated function copies the
parameter into a variable named `text` first.

### 5.3 `<` return

`< expr` returns a value; a bare `<` returns nothing.

- A value in a function without a return type is an error (E004).
- A function with a return type must return a value (E005).
- The value must match the declared type (E006): `< true` in `-> int` fails.
- Statements after `<` in the same block are unreachable (W105).

### 5.3b `if`

```yum
if hp <= 0 {
    | play the death animation
} else if | the player is standing in lava {
    hp = hp - 5
} else {
    | regenerate a little health
}
```

Real control flow, generated as an if statement with exactly these
branches. A condition is either:

- an **expression**, which is checked and must be `bool` (E014): `if ok`,
  `if hp > 0 and not paused`; or
- **`| prose`**, which the AI turns into a condition: `if | the player is
  dead {`. Backticked names in it are checked (E010).

Each branch is its own scope: a local bound inside it is gone after the
closing brace. `else` goes on the same line as the closing brace.

### 5.3c Operators

| Precedence | Operators | Operand types | Result |
|---|---|---|---|
| lowest | `or` | bool | bool |
| | `and` | bool | bool |
| | `==` `!=` | same type | bool |
| | `<` `<=` `>` `>=` | numbers | bool |
| | `+` `-` | numbers | int, or float if either side is float |
| | `*` `/` `%` | numbers | int, or float if either side is float |
| highest | `not`, unary `-` | bool / number | same |

Parentheses group. Comparisons don't chain (`a < b < c` is an error: write
`a < b and b < c`). There are no implicit conversions besides int → float, so
`"hp: " + hp` is an error (E014): build text with a `|` line instead. Integer
division truncates.

Operators work everywhere an expression is allowed: arguments, bindings,
returns, `if` conditions and laws (`law clamp(x, lo, hi) >= lo`).

### 5.4 Calls

`open_window()` is a direct call to a Yum function. It is guaranteed to
happen, in this place, with these arguments. Unknown functions (E002), wrong
argument counts (E003) and arguments of the wrong type (E014) are errors.

A call to a function that returns a value can't stand alone: the value must
be used or discarded on purpose (E012), as in Zig:

```yum
test_print("heisann")        // E012: the bool is ignored
ok = test_print("heisann")   // bind it and use it below
_ = test_print("heisann")    // or say you don't need it
```

### 5.4b Variables and bindings

```yum
ok = test_print("heisann")        // immutable local, type inferred (bool)
count: int = 3                    // immutable local, type written
var hp = 40                       // a local that can change
hp -= 5                           // assignment: = += -= *= /= %=
var out = hero                    // a copy; fields can now be changed
out.gold += 25
turns += 1                        // a global `let`
_ = test_print("again")           // discard a value
```

- `name = expr` binds an **immutable local**. `var name = expr` declares a
  **mutable local** (a starting value is required). Both are visible to the
  statements after them in the same block, including nested blocks. The type
  is inferred, or written (`name: T = expr`) and checked.
- Only `var`s, `let`s and their fields can be assigned (E024). Assigning a
  plain binding or a parameter is an error with the fix (E007/E024): pass
  values in and copy them with `var copy = param` to change them.
- A `var` that is never changed is an error (E027), unless prose or explicit
  code mentions it (they may change it).
- A local that is never used is an error (E013). It counts as used when code,
  a backtick reference or a word in a `|` line, `law` or `explicit` block
  mentions it.
- Names can't be reused: not for another local, a parameter, a `const`, a
  type or a function (E007). `name = expr` on a `let` assigns the global.
- `_ = expr` evaluates and throws away the value. Binding the result of a
  function that returns nothing is an error (E015).

### 5.4c Strict typing

Every value has one type, known at compile time, and Yum never converts
silently:

- Arguments must have exactly the parameter's type, return values the return
  type, assigned values the variable's type (E014). Passing a variable passes
  a copy of its value.
- `int` and `float` don't mix: `speed * n` with `n: int` is an error with the
  fix: `speed * float(n)`. The only exception is an integer literal where a
  float is expected (`x: float = 3`, `2 * speed`).
- Built-in conversions: `float(int)`, `int(float)` (truncates), and
  `len(str or list) -> int`.
- Other builtins: `print(a, b, ...)` prints str, int, float, bool and enum
  values separated by spaces, then a new line; `append(list, value)` adds to
  a list held in a `var` (E024 otherwise); `xs[i]` reads or assigns an item
  (`i` must be `int`).
- `==` and `!=` work on numbers, `bool`, `str` and enums. Structs, unions and
  lists can't be compared directly: compare fields, or `match`.
- A function that calls one returning `!T` must itself return `!T` (E028);
  the compiled code passes the error on with `try`.
- `[]` is an empty list; its element type comes from the declaration
  (`var bag: [Item] = []`). `[1, 2, 3]` is a list of its items' type. List
  fields of a struct start empty and may be left out of a struct literal.

### 5.4e Loops: `while` and `for`

```yum
while hp > 0 {          // any bool expression
    hp -= 10
}
while true {            // until `break`
    if done() {
        break
    }
}
while | the player hasn't quit {   // a prose condition: one hole for Claude
    step()
}
for item in bag {       // each item of a list
    print(item)
}
for i in 0..len(xs) {   // a range: 0, 1, ..., len(xs) - 1 (the end is excluded)
    xs[i] = xs[i] * 2
}
for _ in 0..3 {         // only the repetition
    print("again")
}
```

- A `while` condition must be `bool` (E014); one that can never be true is an
  error (E019). `while true` with no `break` counts as an endless loop for
  W107.
- `for` goes over a list `[T]` (the variable is a `T`) or an `int` range
  `lo..hi` (E014 otherwise). The end of a range is computed once. A range
  that is empty by its literals, like `5..2`, is a warning (W115).
- The loop variable is a new plain binding: it can't be assigned, must be
  used (E013; write `_` if not), and can't reuse a name (E007).
- `break` leaves the innermost loop and `continue` starts its next round;
  outside a loop they are errors (E031). Code after them in the same block
  never runs (W105). A `| text { }` block may be a loop, so they are allowed
  inside one.
- Loops are compiled by yumc (`while`, `for (xs.items) |x|`); only a prose
  condition reaches the AI.

### 5.4d `match`

```yum
match loot {
    coins(n) {
        out.gold += n
    }
    potion(amount) {
        out = heal(out, amount)
    }
    nothing {
        | print that the chest was empty
    }
}
```

`match` picks the case for an enum or union value (E029 for other types).
`variant(name)` binds a union variant's value. Every variant must have a case,
or there must be an `else { }` as the last case (E023); a useless `else` is a
warning (W114). Unknown and duplicate cases are errors (E022, E007).

### 5.5 `~` attributes (moods)

```yum
fn game() {
    ~ style: 3D but like Diablo
    | make player
}
```

An attribute sets the **vibe, mood or style** of the code that follows it.
It is not a step and not a literal instruction. It applies to the rest of
the enclosing scope (file, function or intent block), and nested scopes
inherit it. A nested attribute with the same key overrides the outer one.

Priority when they conflict: `explicit` > `|` intent > `~` attribute. If the
mood says "like Diablo" and an intent says "move with WASD", WASD wins.

Changing an attribute regenerates its whole scope, because it can change
every line in it.

### 5.6 `law`

```yum
fn clamp(x: int, lo: int, hi: int) -> int {
    law clamp(x, lo, hi) >= lo and clamp(x, lo, hi) <= hi given lo <= hi
    law lo <= x and x <= hi => clamp(x, lo, hi) == x
    law | never allocates
    | limit `x` to the range `lo`..`hi`
}
```

A law is a property the function must always satisfy, inspired by Bend and by
"proof driven development". It holds **for every value** of the parameters it
mentions, not only for the cases a test happens to try.

- **Expression laws** are checked by yumc itself. It writes their tests into
  a compiler-owned `laws` section of the output and never sends them to the
  AI, so the AI can't make a law pass by weakening its test. Each law runs
  over every combination of edge values of its parameters (0, ±1, limits,
  empty strings, unicode, ...) and then 2,000 random samples from a fixed
  seed. A failure prints the inputs that break it:

  ```
  LAW FAILED  hello.yum:6  in fn add
    add(a, b) == a
    is false for
    a = 0
    b = 1
  ```

- `given COND` limits the law to inputs where COND holds. A law whose `given`
  rules out every input is **vacuous**: it checked nothing, and it fails.
- `a => b` means "a implies b" (lowest precedence; allowed anywhere in an
  expression).
- Laws range over parameters of type `int`, `float`, `bool` and `str` (E016
  otherwise), and may use `let`s and call functions. Locals are not allowed
  (E010): the law runs outside the function.
- **Prose laws** (`law | ...`) are turned into tests by the AI.

`yumc build` runs the laws after every successful build (Zig:
`zig build test`). If the AI's code breaks a law, that's a repair round. If
only a law changed and it fails, yumc reports it and stops: the code or the
law is wrong, and only you can say which.

Changing an expression law never needs the AI (section 8.2).

## 6. Diagnostics

`yumc check` runs these without calling the AI.

| Code | Kind | Meaning |
|---|---|---|
| E001 | error | Syntax error |
| E002 | error | Call to an unknown function |
| E003 | error | Wrong number of arguments |
| E004 | error | Return value in a function without a return type |
| E005 | error | Function with a return type has no `< value` |
| E006 | error | Returned value doesn't match the declared type |
| E007 | error | Duplicate function, parameter, local or `let`; reassigning a local or parameter |
| E008 | error | Statement after a call to a `never` function |
| E009 | error | `explicit` language tag doesn't match the target |
| E010 | error | Backtick reference to an unknown name |
| E011 | error | Empty `\|` line |
| E012 | error | A returned value is ignored; bind it or discard it with `_ =` |
| E013 | error | Unused parameter or local |
| E014 | error | Type mismatch (argument, binding or assignment) |
| E015 | error | Binding the result of a function that returns nothing |
| E016 | error | A law ranges over a parameter whose type yumc can't generate (only int, float, bool, str) |
| W101 | warning | Filler word (stripped before sending to the AI) |
| W102 | warning | Vague word (`stuff`, `things`, `somehow`, `etc`) |
| W103 | warning | No `fn main()` |
| W105 | warning | Statement after `<` |
| W106 | warning | Attribute with no value |
| W107 | warning | Statements after a call to a function that looks endless; consider `-> never` |
| W108 | warning | `let` that is never used |
| W109 | warning | Discarding a literal (`_ = 42`) does nothing |
| W110 | warning | Possible typo in prose (`pritn`: did you mean `print`?) |
| E017 | error | The same `~` attribute set twice in one scope with different values |
| E018 | error | Prose contradicts other prose or an attribute in scope (2D vs 3D, "X" vs "never X") |
| E019 | error | A condition or law that can never be true; laws that can't all hold; a `given` that rules out everything |
| W111 | warning | A condition that is always true |
| W112 | warning | An `else if` branch that earlier branches already cover |
| E020 | error | Unknown type |
| E021 | error | Unknown struct field, or a struct literal missing a field without a default |
| E022 | error | Unknown enum value or union variant |
| E023 | error | A `match` that doesn't handle every variant and has no `else` |
| E024 | error | Assigning something that isn't a `var`, a `let` or a field of one |
| E025 | error | A struct that contains itself by value |
| E026 | error | A `const`, default or `let` starting value that isn't a constant |
| E027 | error | A `var` that is never changed |
| E028 | error | Calling a function that can fail from one that can't |
| E029 | error | `match` on something that isn't an enum or union |
| E030 | error | (no longer used: list literals with items are compiled) |
| E031 | error | `break` or `continue` outside a loop |
| E032 | error | An imported file can't be read |
| W114 | warning | A `match` `else` that can never run |
| W115 | warning | A `for` range that is empty, like `5..2` |
| W116 | warning | A file imports itself |

Strict where it's code, free where it's prose: anything with a definite
meaning (calls, bindings, returns, types, names) is checked like a strict
language, and mistakes are errors. `|` lines are only linted, with
warnings.

Filler words: `just`, `basically`, `really`, `actually`, `simply`, `very`,
`please`, `kind of`, `sort of`, `literally`, `totally`, `quite`, `maybe`.
Add more with `filler = ...` in `.yumconfig`.

### 6.1 Contradictions

Two parts of a program that can't both be true are a logical error. yumc
looks for them in three layers, cheapest first:

1. **The checker** (free, deterministic, part of `yumc check`):
   - E017: `~ mood: grim` and `~ mood: cheerful` in the same scope. A deeper
     scope setting the same key is an override, not a contradiction.
   - E018: mutually exclusive terms in one function, including the file
     attributes it inherits (`~ style: 3D` and `| make a 2D map`; fullscreen
     and windowed; turn-based and real-time ...), and a line next to its own
     negation (`| play music` and `| never play music`). One line that names
     both terms (`switch between 2D and 3D`) is fine, and so are different
     `if` branches.
   - E019 / W111 / W112: comparisons against numbers are reasoned about as
     ranges. `if hp > 50 and hp < 10` can never be true; `hp > 5 or hp <= 5`
     is always true; in `if hp > 10 {} else if hp > 20 {}` the second branch
     can never run; `law half(x) > 100` and `law half(x) < 50` can't both hold.
2. **The AI's notes** (free). The generator explains every ambiguity or
   contradiction it had to resolve in a `yum:note` comment; yumc prints these
   after the build.
3. **A cheap check before paying** (one small call, cached). Right before a
   generation, the functions about to be generated go to the `triage` model,
   which lists contradictions as `L<a> L<b>: reason`. With
   `contradictions = stop` (the default) the build stops there, before the
   expensive call. `warn` reports and continues; `off` skips the check. The
   answer is cached by prompt, so an unchanged source is never asked twice.

## 7. Targets

The target comes from `target` in `.yumconfig`. Default: `zig`.

| Yum | zig | c | rust |
|---|---|---|---|
| `str` | `[]const u8` | `const char *` | `&str` / `String` |
| `int` | `i64` | `long` | `i64` |
| `float` | `f64` | `double` | `f64` |
| `bool` | `bool` | `bool` | `bool` |
| `void` | `void` | `void` | `()` |
| `never` | `noreturn` | `_Noreturn void` | `!` |
| `!T` | `!T` | `T` + error code | `Result<T, E>` |
| `[T]` | `std.ArrayList(T)` | `T *` + length | `Vec<T>` |
| `struct` | `struct` | `struct` | `struct` |
| `enum` | `enum` | `enum` | `enum` |
| `union` | `union(enum)` | tagged `union` | `enum` with data |

For `zig`, `yumc` also writes `build.zig` itself (not the AI) from `deps`,
so linking is deterministic. Other targets use the `build` / `run` commands
from `.yumconfig`.

## 8. Compilation

`yumc build` does:

1. **Parse and check** (section 6). Errors stop the build.
2. **Canonicalise.** Each function is re-printed without comments and with
   filler words removed. This canonical text is what gets hashed and what the
   AI sees, so editing a comment or deleting a filler word doesn't trigger
   regeneration.
3. **Hash.** A function's hash covers its canonical text, the attributes it
   inherits, the signatures of the functions it calls, the `let`s, the
   target and the deps.
4. **Diff against `yum.lock`.** Functions whose hash changed, new functions,
   and functions missing from the output are candidates. Each one goes through
   the cost checks in section 8.2; only what survives them is **dirty**. If
   nothing is dirty, the build skips the AI.
5. **Generate.** The AI gets only what the dirty functions need: their
   canonical source with line numbers, the other functions as signatures, the
   current prelude, the dirty functions' old sections and the declarations of
   the others. It replies with only the dirty sections (and the prelude, if it
   must change). The output file is a list of sections:

   ```
   // yum:begin prelude
   (imports, shared lets, shared types)
   // yum:end prelude
   // yum:begin fn NAME
   (the function, plus any helpers only it uses)
   // yum:end fn NAME
   ```

6. **Splice.** Clean functions keep their old section, byte for byte, even
   if the AI changed them. Dirty functions and the prelude come from the AI.
7. **Enforce `explicit`.** For each explicit block, the compiler finds the
   matching `yum:explicit begin` / `yum:explicit end` markers in the
   function's section and writes the original block between them. Missing
   markers are an error, which goes into a repair round.
8. **Build, check laws, repair.** `yumc` runs the target's build and then the
   laws. If either fails, the errors and the file go back to the AI, which
   replies with only the sections it changes, up to `max_repairs` times.
   Errors that are all inside the compiler-owned `laws` section never go to
   the AI (that would be paying it to fix yumc's code). Explicit blocks are
   re-enforced after every repair.
9. **Lock.** `yum.lock` records each function's hash, canonical text, the
   hash of its generated section, and its canonical text and context when the
   AI last generated it. Every section is also cached in `.yum/cache` by
   function hash.

After every build yumc prints what it cost:

```
yumc: cost: 2 AI call(s): 3.4k input (1.5k cached), 366 output tokens, $0.0169
```

### 8.2 Spending as few tokens as possible

A compile should cost nothing when nothing meaningful changed, and as little
as possible when something did. A changed function goes through these checks
in order, cheapest first, and the AI is used only if all of them fail:

1. **Section cache** (free). The function was generated before with exactly
   this source and context (an undo, a revert, switching branches): reuse that
   code.
2. **Essentially the same** (free, deterministic). The function's canonical
   text is compared with the text it had when the AI last generated it (not
   the last build, so small edits can't pile up unnoticed). If the code
   structure (calls, bindings, `if`, `explicit`, returns, signature,
   `~ key:`) is identical and the prose differs only in case, punctuation,
   plurals, filler or typos, the old code is kept. Changes to expression laws
   are ignored here, because yumc writes those tests itself. Typos are judged
   conservatively: one inserted, deleted or swapped letter in a word of 4+
   letters, or one replaced letter in a word of 7+ letters. Numbers and
   backticked names must match exactly, and `fast` → `last` is a change.
3. **Triage** (one tiny call). If only the prose was reworded, the old and new
   lines of every such function go to a cheap model (`triage`, default
   `claude-haiku-5-5`) in a single call of a few hundred tokens, about
   $0.0002. It answers SAME or CHANGED per function. If it's unsure or the
   call fails, the answer is CHANGED.
4. **Generate** (section 8, step 5) with the minimal context.

The `claude-cli` backend replaces Claude Code's own system prompt with
yumc's, which saves several thousand input tokens per call. The `api` backend
turns on prompt caching. `yumc build --dry-run` shows what would be sent and
its size, and sends nothing.

Generated code marks the Yum line each piece came from with
`// yum:L<n>` comments.

### 8.3 Compile first, then Claude (zig target)

For the `zig` target, yumc is a traditional compiler first. It translates
everything that is code itself, deterministically and for free:

- types, constants and globals, into a compiler-owned `types` section;
- every function signature;
- bindings, `var`s, assignments, `if`, `match`, calls, returns, operators and
  `explicit` blocks;
- expression laws, into the `laws` section (section 5.6).

Only prose is left for Claude, as **holes** in the compiled function:

| Yum | hole | Claude writes |
|---|---|---|
| `\| make player` | statement | Zig statements |
| `\| endless loop { ... }` | block | code around one `// yum:children` line, where yumc puts the compiled nested statements |
| `if \| the player is dead {` | condition | one boolean expression |
| `law \| never allocates` | law | the body of a test |

All holes of a build go to Claude in **one** call. The call shows only what
they need: the functions' Yum source, the compiled code around each hole,
the compiled types and signatures, and the prelude. Claude replies with only
the hole bodies (plus helpers or a new prelude, if needed). That is far less
output, which is the expensive part, than writing whole functions.

In the output, each filled hole is wrapped in markers:

```zig
.nothing => {
    // yum:hole L41 print that the chest was empty
    std.debug.print("The chest was empty.\n", .{});
    // yum:end hole
},
```

That makes the expensive part reusable:

- A function without prose never reaches the AI.
- When a function changes, it is compiled again and every hole whose prose is
  unchanged keeps its code. A code-only edit (a new number, another call, a
  changed condition) costs nothing.
- Only holes with new or changed prose are sent.

Repairs work the same way: Claude can only replace holes, helpers and the
prelude. If every build error is in code yumc compiled, no repair is
attempted (it would be paying the AI for a yumc bug). Errors the AI can fix
from a hole, such as an unused variable, still go to it.

Functions written whole by the AI before yumc compiled code are kept as they
are until they change. Other targets still have the AI write whole functions
(section 8, step 5).

### Hand edits

If a generated section no longer matches the hash in `yum.lock`, someone
edited the output by hand. `yumc diff` reports it. The edit survives until
the function is regenerated; to keep it for good, move it into an
`explicit` block.

## 9. `.yumconfig`

```ini
# key = value, one per line; # starts a comment
target      = zig                 # default zig
main        = idea.yum            # entry file (default: the only *.yum)
out         = gen                 # output directory (default gen)
deps        = glfw, gl            # system libraries the code may use
backend     = claude-cli          # claude-cli (default) or api
model       = claude-opus-5-5     # model for code generation
effort      = medium              # low | medium | high | xhigh | max (default medium)
triage      = claude-haiku-5-5    # cheap model for "is this rewording a change?"; off = always regenerate
contradictions = stop             # stop | warn | off: cheap contradiction check before generating
max_repairs = 3                   # build-fix rounds before giving up
filler      = honestly, anyway    # extra filler words
words       = voxel, roguelite    # extra words the spelling check accepts
build       = zig build           # build command (default per target)
run         = zig build run       # run command (default per target)
```

Backends:

- `claude-cli` runs the Claude Code CLI (`claude -p`) with tools disabled.
  It uses your existing Claude login.
- `api` calls the Claude API over HTTPS. It needs `ANTHROPIC_API_KEY` (or
  `ANTHROPIC_AUTH_TOKEN`).

## 10. Commands

| Command | Does |
|---|---|
| `yumc check [file]` | Parse and check; no AI. |
| `yumc build [file]` | Check, regenerate dirty functions, build. `--force` regenerates everything; `--dry-run` prints the prompt instead of calling the AI. |
| `yumc run [file]` | `build`, then run the program. |
| `yumc test [file]` | `build`, then run the laws as tests. |
| `yumc diff [file]` | Show which functions changed since the last build, line by line, and any hand edits. |
| `yumc adopt [file]` | Write `yum.lock` for an existing output file without calling the AI (marks everything clean). |

## 11. Not in v0.1

Namespaces per file (`mathx.clamp`); maps and dictionaries; generics; a formatter; mapping target errors back to Yum lines.
