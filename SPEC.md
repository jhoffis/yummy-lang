# Yum language specification — v0.2

Yum is a language for writing programs together with an AI. You write the
**shape** of the program (functions, signatures, calls, returns, hard-coded
code) and describe the rest in plain language. The compiler, `yumc`, turns
that into code in a real target language, and keeps the description and the
code tied together over time.

v0.2 changed the syntax to be C-like and cheap in tokens (the source is what
the AI reads, so fewer symbols and keywords is less to pay for). There is only
the new syntax: `fn`, `let`, `const`, `var`, `<` and `name: Type` are gone,
and `yumc` says what to write instead when it meets one.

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
| `*.yum` | Yum source. The entry file is `src/main.yum` unless `main` in `.yumconfig` or the command line names another. |
| `.yumconfig` | Project settings (section 9). |
| `yum.lock` | Written by `yumc`. Hashes and snapshots of each function (section 8). Commit it. |
| `yum.fill` | Written by `yumc`, only when the program has `@` lines: the Yum code the AI wrote for them (section 5.1d). Commit it. |
| `<out>/main.<ext>` | Generated target code. Owned by `yumc`. |

## 2. Lexical rules

- Source is UTF-8. Indentation is not significant; braces are.
- A **code statement ends with `;`** and may run over as many lines as you
  like (`print(` / `"a",` / `b` / `);`). A statement that opens a block ends
  with `{` instead. A missing `;` is error E034, with the caret just after
  the statement's last character, where the `;` goes (and a note at its
  first line when it runs over several). Not statements, and so without `;`:
  `|`, `@`, `§` and `~` lines, `import`, `struct`/`enum`/`union` bodies,
  `explicit { }` blocks and `law | prose`.
- A `{` without its `}` is error E049, reported at that `{` and not at
  whatever comes after it. A block or type body ends early, as unclosed, at a
  line that can only start something at the top level: a function header
  (`main {`, `int add(int a, int b) {`), `struct`, `enum`, `union`, `extern`
  or `priv`; in a type body, at any line that ends with `{`. A note shows
  that line. When an inner block's `}` is indented less than the line that
  opened it, a second note names that inner block as the likelier culprit.
  A description (`int days | how many`) ends with its line.
- Before the AI sees anything, yumc's **precompiler** makes the source compact
  (section 8.4): one line per statement, no indentation, no `;`, no comments, and
  every block's braces numbered with their depth (`{2` ... `}2`). You write for people; the AI reads the compact form.
- `//` starts a comment when it is at the start of a line or preceded by
  whitespace, and is not inside a string. `/* ... */` is a block comment (it
  may span lines and is not nested). Comments are not sent to the AI and do
  not affect hashing.
- Identifiers: `[A-Za-z_][A-Za-z0-9_]*`.
- Literals: strings `"..."` or `'...'` (with `\"`, `\'`, `\\`, `\n` and `\t`
  escapes; inside `'...'` a `"` needs none, and the other way round). A `'`
  starts a string only where a value can start, so `don't` in prose is safe.
  A string left open at the end of a line goes on over the next lines, each
  line break being part of it:

  ```yum
  poem :: "roses are red
  violets are blue";          // the second line is kept as written, spaces and all
  ```

- **Joining**: values written next to each other are joined into one
  string; a value that isn't a string is written as `str` writes it (no
  spaces are added):

  ```yum
  line :: hero.name ' has ' hero.hp * 2 " hp";   // "Ayla has 60 hp"
  print(rec.named " jaja");
  ```

  It binds more loosely than any operator (`hp * 2` above is one value).
  Any values join, strings or not: `print(a b)` prints them with nothing
  between. Braces in a string are plain text.
- Other literals:
  integers `42`, floats `1.5`, booleans `true` / `false`.
- Inside `explicit { ... }` nothing is interpreted: the text is copied as-is
  up to the matching `}` (braces inside strings and comments of the block are
  counted, so keep them balanced).

## 3. Grammar

```ebnf
file      = { item } ;
item      = import | [ "priv" ] ( fn | global | const | struct | enum | union | class | opaque ) | attr | fill ;
fill      = "@" ( TEXT | "(" TEXT-over-lines ")" ) ;   (* Yum code written by the AI: 5.1d; also a stmt *)

fn        = [ type ] IDENT [ "(" [ param { "," param } ] ")" ] block ;
param     = [ type ] IDENT [ "::" [ expr ] | ":=" expr ] ;   (* no type: from the default, or the calls; 4.1 *)
type      = [ "!" ] [ "*" ] ( "str" | "int" | "i8" | "i16" | "i32" | "i64"
                    | "u8" | "u16" | "u32" | "u64" | "float" | "bool"
                    | "void" | "never" | "?" | "[" type "]" | IDENT ) ;   (* `*T`: a pointer, also written `T *name` (4.3c) *)

import    = "import" [ IDENT ] PATH ;  (* `import cave cave.yum`, `import lib/abc.yum`; PATH is the rest of the line, ending in .yum (4.5) *)
global    = type IDENT [ "=" [ expr ] ] [ "|" TEXT ] ;
const     = [ type ] IDENT "::" expr ;
struct    = "struct" IDENT "{" { type IDENT [ "=" expr ] [ "|" TEXT ] } "}" ;
enum      = "enum" IDENT "{" { IDENT [ "|" TEXT ] } "}" ;
union     = "union" IDENT "{" { [ type ] IDENT [ "|" TEXT ] } "}" ;
class     = "class" IDENT "{" { [ "priv" ] ( type IDENT [ "=" expr ] [ "|" TEXT ] | const | fn ) } "}" ;   (* 4.3b *)
opaque    = "type" IDENT [ "|" TEXT ] ;
(* items in { } are separated by new lines or commas; a `|` TEXT runs to the end of the line *)

block     = "{" { stmt } "}" ;
stmt      = intent | if | while | for | "X" | "U" | match | explicit
          | return | bind | assign | step | call | attr | law | hint
          | defer | free ;
defer     = "defer" ( stmt | block | "|" TEXT ) ;       (* 5.3d *)
free      = ( "free" | "destroy" ) expr ;             (* 4.3b; the same as `free(expr)` *)

(* in any prose TEXT, `$( expr )` is Yum code that runs there as written (5.1e) *)
intent    = "|" TEXT [ "{" { stmt } "}" ] | "|" "(" TEXT-over-lines ")" [ "{" { stmt } "}" ]
          | "|" "{" { prose } "}" ;
prose     = attr | explicit | TEXT [ "{" { prose } "}" ] | "(" TEXT-over-lines ")" ;
explicit  = "explicit" [ IDENT ] "{" RAW "}" ;
return    = "<-" | "<-" expr ";" ;             (* `<-` alone returns nothing; `X` leaves a loop, `U` starts its next round *)
bind      = IDENT ":=" expr | [ type ] IDENT ( "=" | "::" ) expr | type IDENT | "_" "=" expr ;
assign    = path ( "=" | "+=" | "-=" | "*=" | "/=" | "%=" ) expr ;
step      = path ( "++" | "--" ) ;
path      = [ "*" ] IDENT { "." IDENT | "[" expr "]" } ;   (* `*p = v` assigns where p points (4.3c) *)
match     = "match" expr "{" { case } "}" ;
case      = ( IDENT [ "(" IDENT ")" ] | "else" ) block ;
call      = IDENT "(" [ expr { "," expr } ] ")" ;
attr      = "~" IDENT [ ":" ] TEXT ;
law       = "law" ( expr [ "given" expr ] | "|" TEXT ) ;

if        = "if" cond block { "else" "if" cond block } [ "else" block ] [ "unless" cond ]
          | "if" cond jump [ "else" ( jump | if | block ) ] [ "unless" cond ] ;   (* one line (5.3b) *)
jump      = "X" | "U" | "<-" [ expr ] [ ";" ] ;
cond      = expr | "|" TEXT ;
while     = "while" cond block ;
for       = "for" ( expr | IDENT "in" ( expr | expr ".." expr ) ) block ;

expr      = implies ;
implies   = or { "=>" or } ;
or        = and { ( "or" | "||" ) and } ;
and       = cmp { ( "and" | "&&" ) cmp } ;
cmp       = bxor [ ( "==" | "!=" ) bxor | ( "<" | "<=" ) bxor { ( "<" | "<=" ) bxor } | ( ">" | ">=" ) bxor { ( ">" | ">=" ) bxor } ] ;   (* `0 <= x < 10` (5.3c) *)
bxor      = band { "xor" band } ;
band      = shift { "&" shift } ;
shift     = sum { ( "<<" | ">>" ) sum } ;
sum       = term { ( "+" | "-" ) term } ;
term      = unary { ( "*" | "/" | "%" ) unary } ;
unary     = ( "not" | "!" | "-" | "&" | "*" | "√" ) unary | power ;   (* `&x` a pointer to x, `*p` what p points at, `√x` sqrt(x) *)
power     = primary { "!" } [ "^" unary | SUPERSCRIPT ] ;   (* `x^2`, `x²`, `2^-1`, `n!`; `a^b^c` is `a^(b^c)`, `-x^2` is `-(x^2)` *)
(* math spellings: `≤` `≥` `≠` are `<=` `>=` `!=`, `×` `·` are `*`, `÷` is `/`, `π` `τ` are `pi` `tau` *)
primary   = atom { "." IDENT [ "(" expr ")" ] | "[" expr "]" } ;
atom      = STRING | INT | FLOAT | "true" | "false" | IDENT | call
          | IDENT "{" [ IDENT ":" expr { "," IDENT ":" expr } [ "," ] ] "}"   (* struct literal *)
          | IDENT "{" [ expr { "," expr } [ "," ] ] "}"   (* by place: the fields in order *)
          | "{" ( expr | IDENT ":" expr ) { "," ( expr | IDENT ":" expr ) } [ "," ] "}"   (* a record (4.3) *)
          | "[" [ expr { "," expr } ] "]" | "(" expr ")" ;
```

Every `stmt` that is not a `|`, `@`, `§`, `~`, `explicit` or `law |` line, and does
not open a block, ends with `;` (it may span several lines; see section 2).
`hint = "§" ( TEXT | "(" TEXT-over-lines ")" )` is also a `stmt`, and so is
`fill`.

`TEXT` runs to the end of the line (minus a trailing comment, `;` or `{`).
`else` and `unless` go on the same line as the closing brace: `} else {`,
`} else if x {`, `} unless y`.

The old keywords are errors with a hint: `fn name(a: T) -> R {` is now
`R name(T a) {`, `let x: T = v` is `T x = v`, `const X: T = v` is `T X :: v`,
`var x = v` is `x := v`, `< v` is just `v`, `import abc: abc.yum` is
`import abc abc.yum`, and `import: abc.yum` is `import abc.yum`.

## 4. Items

### 4.1 Functions

```yum
bool test_print(str text) {
    ...
}

grow(plants, weeks) { ... }     // no types: taken from the calls
main { ... }                    // no parameters: the () may be left out
```

The return type comes first and is left out when nothing is returned
(`void`). The name, parameter types and return type are fixed: the AI must
generate exactly this signature (mapped to the target's types, section 7).

A parameter without a type (or written `? name`) is **any type**, like `auto`
in C++: yumc works out its type from the calls (the arguments it is given), so
the source says less and still compiles to a fully typed program. All calls
must agree: `int` fits a specific integer type like `u32`, but two different
types, or no call at all, is an error (E033) with the fix.

**Parameters are written the way locals are.** A plain parameter is the
function's own copy, which it may change; `::` makes it a constant, which it
can't (E024). Either may have a default, a constant value used when a call
leaves it out (`:=` for one that may change, `::` for a constant):

```yum
int scale(int x::, int by := 10, int plus :: 1) {
    by += 1;                  // fine: by is scale's own copy
    <- x * by + plus;         // x += 1 would be E024
}

main {
    print(scale(2));          // scale(2, 10, 1): 23
    print(scale(2, 1));       // scale(2, 1, 1): 5
}
```

- Changing a parameter never changes what the caller passed in (an object
  is a reference either way: its fields change for everyone, 4.3b).
- The parameters with defaults go last (E001), so a call can leave them out
  from the end. A default must be computable while compiling (E026) and
  have the parameter's type (E014). Without a type (`by := 10`) the
  parameter has its default's type.
- A default is written with `:=` or `::`; `int by = 10` is E001 with the fix.

Like a parameter without a type, the return type can be left to yumc: `? name(...) {` returns whatever its
`<- value;` lines return, and yumc writes the type in for you. All of them
must agree (`<- null;` beside them makes it `?T`); a disagreement, or a value
whose type can't be known, is E033. With no `<- value;` at all it returns
nothing.

```yum
? twice(int x) {
    <- x * 2;                 // twice returns int
}
```

Special return types:

- `never` — the function does not return (an endless game loop, a server).
  Any statement after a call to it in the same block is unreachable (E008).
- `!T` — the function can fail. Targets with error handling (Zig `!T`, Rust
  `Result`) use it; others map it as best they can.

**Optional values: `?T`, `null`, `orelse`.** `?T` is a `T` that may be missing.
It works for variables, parameters, fields, constants and return types:

```yum
?int index_of([int] xs, int want) {
    for i in 0..xs.len {
        if xs[i] == want {
            <- i;                     // a plain int fits where ?int is wanted
        }
    }
    <- null;                          // nothing found
}

main {
    xs := [4, 8, 15];
    at := index_of(xs, 8);            // at is ?int
    print(at orelse -1);              // 1, or -1 when there was none
    if at == null {
        print("not found");
    }
}
```

- `null` fits any `?T`. It has no type of its own, so `x := null;` is an error
  (E039): write `?int x = null;`.
- `a orelse b` is `a` when it has a value, else `b`. `a` must be a `?T` (E038)
  and `b` a `T`; the result is a plain `T`. If `b` is a `?T` itself the result
  is `?T`, so `a orelse b orelse c` works as a chain.
- A `?T` can't be used where a `T` is wanted, in arithmetic or in `print`: give
  it a default with `orelse`. It is only compared with `null` (`x == null`,
  `x != null`); to compare the value, write `(x orelse 0) == 3`.
- `orelse` next to another operator needs parentheses (section 5.3c, E037).
- `if name := maybe {` takes the value out: the branch runs when `maybe` (any
  `?T` expression, evaluated once) has a value, and `name` is that value, a
  plain `T`, inside the branch only. It can't be assigned (E024); `else`,
  `else if other := ...` and `unless` work as on any `if`:

  ```yum
  if at := index_of(xs, 8) {
      print("found at", at);
  } else if n := to_int(word) {
      print("a number:", n);
  } else {
      print("neither");
  }
  ```

  On something that is never null it is an error (E038); when the value is not
  used, `if maybe != null {` says so more plainly (W121 notes it).
- `while name := maybe {` is the loop of the same kind: `maybe` is asked again
  before every turn, and the loop ends the first time it is `null`:

  ```yum
  while at := find(text, ",") {
      text = slice(text, at + 1, len(text));
  }
  ```
- A `[?T]` list can be declared, but a list literal can't mix `null` and values yet.

`main` is the program's entry point. The system calls it, not the program, so
its shape is fixed (E035): no parameters, or one that receives the
**command-line arguments**:

```yum
main(args) {                 // the same as main([str] args)
    for who in args {
        print("Hello,", who);
    }
}
```

`args` is a `[str]` holding the arguments after the program's own name, so
`len(args)` is 0 when none were given. It is an ordinary parameter: it must be
used (W121 notes it otherwise). `main` returns nothing (or `never`, `!void`).
Pass arguments with `yumc run -- Ada Linus` (everything after `--` goes to the
program).

### 4.2 Globals and constants

```yum
MAX_HP :: 100
int turns = 0               | how many turns have passed
Hero best                   | starts at the zero value
Window window               | the fullscreen glfw window
int days = | how many days  // same as `int days | how many days`
```

- `Type name [= value]` declares a **global variable**: shared state any
  function can read and assign (`turns++`, `turns = 0`). It always has a type.
  Its starting value must be a constant; without one it starts at the type's
  zero value (0, 0.0, false, "", `[]`, the first enum value, a struct of
  zero/default fields).
- `NAME :: value` declares a **global constant**; `Type NAME :: value` also
  gives its type. Its value must be computable while compiling: literals,
  other constants, enum values, struct literals and operators, but no calls
  (E026). It can't be assigned (E024).
- The optional `|` text describes the global for readers and the AI.

### 4.3 Types: `struct`, `enum`, `union`, `type`

```yum
enum Class { warrior, mage, rogue }

struct Hero {
    str name
    Class class
    int hp = MAX_HP         | defaults must be constants
    int gold = 0
    [Item] bag              | lists start empty
}

union Loot {
    int coins
    int potion              | heals this much
    nothing                 | a variant without a value
}

type Window | the glfw window handle (a pointer)
```

Items go on separate lines or are separated by commas, so short types fit on
one line (`struct Rect { int w, int h }`). On one line a field without a type
has the type of the one before it: `struct Rect { int w, h }`. A field may carry a `|` description;
it runs to the end of the line, commas included.

- A **struct** groups named, typed fields. Fields with a default may be left
  out when making one: `Hero{ name: "Ayla", class: Class.rogue }`. Every other
  field left out starts at its zero value (0, "", false, ...; an object
  field has none, so that one must be given: E021); unknown fields are errors with a suggestion
  (`colour` → "did you mean `color`?"). A struct can't contain itself by
  value (E025); use a list.
- The values may also be given **by place**, in the order the fields are
  declared: `Rect{ 3, 4 }` is `Rect{ w: 3, h: 4 }`. Leaving out the last
  ones works as above (they need defaults). A literal gives every value by
  name or every value by place, never a mix (E001). A trailing comma is fine
  either way: `Rect{ 3, 4, }`.
- A **record** is a struct made on the spot, without declaring it:
  `data := {23, named: "something"};`. Values may be given by place and by
  name, mixed. Each field's type is its value's type. A field given by name
  is reached by name (`data.named`), and every field by its place, counted
  from 0 and written out as a number: `data[0]` is 23, `data[1]` is
  `"something"` (a value given by place is also field `_0`, `_1`, ...). Its
  fields can be changed like any struct's. A record's type has no name you
  can write, so records are bound with `:=`/`::`, returned from a `?`
  function, and passed to parameters without a type. An empty list or `null`
  in a record has no type to learn from (E014).
- An **enum** is a fixed set of names: `Class.mage`. Enums can be compared
  with `==`.
- A **union** holds exactly one of its variants, each with or without a value:
  `Loot.coins(25)`, `Loot.nothing`. Its value is read with `match`.
- `type Name | description` names a type yumc can't express, such as a
  library handle. The checker knows the name; the AI defines it in the
  prelude, guided by the description.

Types are compiled by yumc itself (section 8.3), never by the AI.

### 4.3b Classes: `class`, `free` and `destroy`

```yum
class Node {
    int value
    ?Node next              | the node after this one, if any
    [Node] kids

    add(Node kid) {
        append(self.kids, kid);
    }

    int sum() {
        total := self.value;
        for kid in self.kids {
            total += kid.sum();
        }
        <- total;
    }
}

main {
    root := Node{ value: 1 };
    kid := Node{ value: 2, next: root };
    root.add(kid);
    print(root.sum());        // 3
    destroy root;             // root and kid
}
```

A **class** is a struct with methods. Its fields are written as a struct's
(defaults, `|` descriptions); its methods are functions inside its braces.

- A class has **no constructor**. `Node{ value: 1 }` makes a new **object**,
  with the same rules as a struct literal (left-out fields start at their
  zero value). To make
  objects a particular way, write a function that returns one.
- An object is a **reference**: it lives on the heap, and copying it
  (`b := a`, passing it, storing it in a field or list) copies the reference,
  so both names see the same object. Changing a field through any of them
  (`a.value = 2`, even on a parameter or a constant) changes it for all.
  `==` and `!=` ask whether two names are the *same* object.
- A **method** is called on an object: `root.add(kid)`. Inside it, `self` is
  that object. `self` is not written in the parameter list (E007), and a
  method normally uses it (W122 notes one that doesn't: it could be a plain
  function). A
  method's name can't also be a field's (E007). A misspelled method is E002
  with a suggestion. The compiled code has a plain function `Node_add(self, kid)`.
- Inside a method, the class's **members go by their bare names**: `value`
  is `self.value` and `add(kid)` is `self.add(kid)`, so `self.` is only
  needed to pass the object itself. Using a field this way counts as using
  `self` (W122). A use of `self` only in code that never runs, or in a value
  that is thrown away, doesn't count. Because a bare name always means the member, a parameter
  or local can't have the name of a field, method or constant of its class
  (E007).
- A **class constant** is written in the class body as a global constant
  is: `MAX :: 10` or `int MAX :: 10`. There is one for the whole class, not
  one per object. Inside the class it is `MAX`; outside, `Node.MAX`. Reading
  a constant does not count as using `self`. It compiles to the constant
  `Node_MAX`.
- **`priv`** before a field, constant or method makes it the class's own:
  only the methods of that class may use it (E045). A `priv` field can't be
  given in a literal outside the class, so give it a default.

```yum
class Counter {
    priv STEP :: 2
    int count
    priv int clicks = 0

    int click() {
        count += STEP;          // self.count, Counter.STEP
        clicks++;
        <- count;
    }
}
```
- A class can hold itself, directly or through other classes (`?Node next`):
  the field holds a reference, not a copy. `?Node` is an object or `null`. A
  method or field of a `?Node` is E052: take the object out first
  (`if n := maybe {`) or give a default with `orelse`.
- A global can't start with an object (E052): declare it `?Node` (it starts as
  `null`) and give it one in a function. A class can't be `match`ed (E029).

**Memory.** An object that never leaves the block it was made in is freed
where that block ends, by itself. Other objects are freed by hand; nothing
else ever is (strings, lists outside objects and structs live as long as the
program).

- **Autofree.** `node := Node{ ... };` in a block, where `node` is only read
  (`node.value`, `node.total()`, `node == other`) or its fields are changed,
  gets a `defer free node;` from yumc. It is not freed when the object
  *escapes*: it is returned, stored (in a field, a list, a literal, another
  variable), `node` is given a new object, it is passed to a function that
  keeps it (worked out from that function's body, through the calls it
  makes; an `extern` or a builtin keeps it), it is mentioned in prose or in
  `explicit` code, or it is freed by hand. Only the object itself is freed,
  as by `free`: what it refers to may still be in use. The added `defer` is
  not part of the source, so it changes no hash and costs no tokens.
- `free obj;` gives back the memory of that one object, and of the lists it
  holds (lists are values). The objects it refers to are not freed.
- `destroy obj;` frees the object **and every object it reaches**: through
  its fields, lists, optional fields, structs and unions, again and again.
  It first finds them all, then frees each one once, so cycles and objects
  that are reached twice are fine. It is the automatic destructor.
- Both take a class or a `?Class` (a `null` frees nothing); anything else is
  E051. `free(obj)` and `destroy(obj)` are the same statements.
- Using an object after it was freed is a bug the compiler does not catch,
  as in C. `defer` (5.3d) keeps the freeing next to the making:

```yum
c := Counter{ name: "clicks" };
defer free c;                 // runs where this block ends
```

### 4.3c Pointers

```yum
bump(int *n) {
    *n += 1;                  // changes the caller's variable
}

heal(Hero *h, int by) {
    h.hp += by;               // a field through a pointer: no `*` needed
}

main {
    count := 3;
    bump(&count);             // count is 4
    int *p = &count;
    *p = *p + 10;             // count is 14
    me := Hero{ name: "Ayla", hp: 30 };
    heal(&me, 5);
    bump(&me.hp);             // a field, or a list item: `&xs[i]`
}
```

- A **pointer type** is written `int *n` (or `int* n`, or `*int n`) and
  shown as `*int`. It works for parameters, locals, fields and return types,
  and `**int` is a pointer to a pointer.
- **`&x`** is a pointer to a variable, a field (`&hero.hp`) or a list item
  (`&xs[i]`). Anything else, like `&(a + 1)` or `&3`, is E014. The variable
  must be one that may change: taking the address of a constant, a `::`
  local or parameter, or a loop variable is E024. A local whose address is
  taken counts as changed.
- **`*p`** is what `p` points at, to read (`*p + 1`) or to change
  (`*p = 3;`, `*p -= 2;`, `(*p)++`). `*` on something that isn't a pointer is
  E014. Changing `*p` changes the pointed-at value, not `p`, so a `::`
  parameter `int *p::` still lets the function change `*p`.
- A field of a struct is reached through a pointer with a plain `.`:
  `h.hp` where `h` is a `*Hero`.
- A pointer has **no zero value** and no `null`: `int *p;` is E052, and a
  struct field that is a pointer must be given when the struct is made
  (E021). (`?` is for values that may be missing.)
- Pointers can be compared with `==` (the same place), but not printed
  (print `*p`), and not added to: there is no pointer arithmetic.
- As in C, a pointer that outlives what it points at (a local of a function
  that returned, a list item after the list grew) is a bug the compiler does
  not catch. An object of a class (4.3b) already behaves like a reference;
  a pointer to one, `*Node`, lets a function swap the object a variable holds.
- On the zig target `*int` is `*i64`, `&x` is `&x` and `*p` is `p.*`; on the c
  target they are `int64_t *`, `&x` and `(*p)`, and `h.hp` is `h->hp`.

### 4.5 Several files: `import` and `priv`

```yum
import cave cave.yum                 // a name, then a path relative to this file
import shapes lib/shapes.yum         // the path is the rest of the line
import pics my pictures/pics.yum     // spaces and all
import util.yum                      // silent: util's names are used as they are
import "my lib/abc.yum"              // silent, with spaces: quoted
```

- `import NAME PATH`: the path is everything after the name, relative to
  this file, spaces included. It is the whole file name: `abc.yum`, not
  `abc`. Quotes around it are allowed.
- `import PATH` (one word, or a quoted path) is a silent import.
- The old forms with a `:` (`import abc: abc.yum`, `import: abc.yum`) are
  errors that say what to write instead.
- `import NAME PATH` makes the other file usable **through the name**:
  `abc.triangle(5)`, `abc.LETTERS`, `[shapes.Point]`, `shapes.Point{x: 1, y: 2}`,
  `shapes.Loot.coins(3)`, and `$abc.triangle` in prose. A reader sees at the
  call where each thing comes from.
- `import PATH` is a silent import: the file's functions, types, constants
  and globals are used as they are (`triangle(5)`). Handy for small helper
  files; a named import says more to the reader.
- A function, type, constant or global from another file written without its
  import name is an error (E044) that says what to write: `triangle` from
  abc.yum is `abc.triangle`. So is a name that file doesn't declare
  (`abc.nope`), or one from a file that this file doesn't import itself: an
  import gives access to that file only, not to what it imports in turn.
- `priv` before a declaration keeps it inside its file: `priv u16 LIMIT :: 1000;`,
  `priv int helper(int n) {`, `priv struct Cell { ... }`. Using it from another
  file, named or silent, is an error (E045).
- **Each file has its own names.** Two files may both declare `LIMIT`; in each
  file a bare `LIMIT` is that file's own, and the other one is `xyz.LIMIT`.
  A name without an import name means this file's declaration first, then a
  public one from a silent import.
- Two silent imports in one file may not both bring in the same public name
  (E046), unless this file declares that name itself: name one of the imports
  or make one of the declarations `priv`.
- Import names belong to the importing file: two imports in one file can't
  share a name, and the name can't also be a function, type, constant, global,
  parameter or local of that file (E043). Different files may import the same
  file under different names.
- An import whose file is never used is a warning (W119), and so is importing
  the same file twice in one file (W118).
- Imports go at the top level, outside functions. Only `.yum` files can be
  imported; libraries come from `deps` in `.yumconfig`.
- Every file is loaded once, so imports may form cycles. A missing file is an
  error at the import line (E032).
- `~` attributes at the top of the main file apply to the whole program. In
  an imported file they set the mood of that file's functions only.
- Diagnostics name the file they are in (`lib/shapes.yum:6:7: error ...`).
- The whole program still compiles into one output file, and `yum.lock` keeps
  one entry per function. A name declared in only one file keeps its name in
  the output, so moving a function to another file, or writing `abc.triangle`
  instead of `triangle`, costs nothing. A name declared in several files gets
  an internal name per file in the output (`LIMIT__xyz`), and `extern`
  functions and types always keep theirs (it is the C name), so two files
  can't both declare the same `extern`.

### 4.4 File attributes

A `~` attribute at the top level applies to every function in the file.

### 4.6 C code: `extern`

Yum code can call C, and C can call Yum (section 9.1). Both need
`target = zig` or `target = c`.


```yum
extern type Counter;                         // a pointer to C's `Counter`
extern int hex_distance(int q1, int r1, int q2, int r2);
extern str greet(str name);
extern Counter counter_new(int start);
extern counter_add(Counter c, int n);        // returns nothing
```

- `extern ReturnType name(Type param, ...);` declares a C function. It is
  called like any other function, and type-checked like one.
- The C side comes from `.yumconfig`: `c_headers` (your headers), `c_include`
  (where they are), `c_sources` (C files compiled into the program), or a
  library in `deps`. Without any of these an `extern` is E040.
- You write Yum types; yumc converts each value to whatever the header really
  uses. `extern int f(int n)` fits a C `int`, `long`, `size_t` or `uint8_t`
  alike (a value that doesn't fit stops the program in a debug build). A
  declaration that the header contradicts, such as a wrong parameter count,
  is a build error.

  | Yum | C |
  |---|---|
  | `int`, `i8`..`u64` | any integer type |
  | `float` | `float`, `double` |
  | `bool` | `bool`, or an integer (0 is false) |
  | `str` | `const char *` (copied to end in 0 on the way in; NULL comes back as `""`) |
  | an `enum` | an integer or a C enum with the same order of values |
  | an `extern type` | a pointer to the C type of that name (needs a `typedef`) |

  Lists, `?T`, `!T`, unions and Yum structs don't cross (E040).
- `extern type Name;` values can only be passed around: C made them and C
  reads them.
- A `law` can call an `extern` function, so Yum can property-test C code.
- For the zig target an `extern` function compiles to a small wrapper, with
  no AI. Prose lines can use the same C code as `c.name(...)`.

## 5. Statements

Statements run in the order written. Code statements end with `;`.

### 5.1 `|` intent

```yum
| print `text`
| endless game loop {
    | fight enemies
}
```

Plain language the AI turns into code. An intent line followed by `{` owns
the nested statements, which run inside it (a loop body, a branch, a scope).

Wrap a name in backticks to point at a parameter, variable or function. The
compiler checks that it exists (E010), and the AI is told it is a real
reference, not a word. A `$name` does the same and more (section 5.1c).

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

Inside a prose block, `~ key: value`, `§ text` and `explicit { }` keep their
meaning, a leading `|` is allowed, and everything else is prose. The block is
exactly the same as writing `|` in front of each line: same canonical text,
same hash, so switching between the two styles never triggers regeneration.

**Long prose.** `| (` ... `)` is **one** prompt written over several lines.
The lines are joined with spaces, so a long request can be laid out freely:

```yum
| (
    then write a two-line poem about the garden
    that mentions how many days it has been growing
)
```

**Spelling.** Prose is spell-checked (W110). A word gets a warning only if it
is unknown and one letter away from a known word (`pritn` → `print`,
`enemis` → `enemies`), so names and jargon stay quiet. Known words are a
built-in list, every identifier in the file (`greeting_count` adds `greeting`
and `count`), their inflections, and the `words` key in `.yumconfig`. Fixing a
typo afterwards is a cosmetic change and costs no tokens (section 8.2).

### 5.1c `$` references in prose

```yum
walk(Player p, int steps) {
    trail := [p.pos];
    | move $p.pos by $steps and add the old position to $trail
    | paint $p in $Color.red, then call $spawn
}
```

A `$` in front of a name in prose points at **exactly that** parameter,
local, global, constant, function or type. It works in `|` lines, `| { }`
and `| ( )` blocks, prose conditions (`if | ... {`), prose laws, `§` hints and
the `| description` of a global, field or type.

- `$name.field.field` follows struct fields; `$list.len` and `$text.len` are
  the length; `$Type.value` is an enum value or union variant. A `.` that
  isn't followed by a name ends the reference, so `move $p.` ends a sentence.
- `$$` is a plain `$`, and a `$` that isn't followed by a letter or `_` is
  just text: `costs $5` needs no escaping.

What the compiler does with it:

- **Checks it.** The name must be visible at that line (E041): a local
  declared further down, a local of another function and a typo each get
  their own message (`did you mean $player?`). Each field must exist on the
  type it is on (E042), with the fields that do exist listed. A prose law can
  only name parameters and globals, never a local (E041), because the law runs
  outside the function. A `$name` counts as using that name (no W121).
- **Tells the AI what it is.** In the prompt the reference is written in
  backticks, and a `ref:` line under the hole says what it is in the compiled
  code, with its target name and type:

  ```
  // FILL #1 (stmt, L3): move `p.pos` by `steps` and add the old position to `trail`
  //   ref: `p.pos` is `p.pos: Hex`, a field of the parameter `p: Player`
  //   ref: `steps` is the parameter `steps: i64`
  //   ref: `trail` is the local `trail: std.ArrayList(Hex)`
  ```

  The AI no longer has to guess which `p` or which list the text means.
- **Leaves the words alone.** Spelling (W110), filler (W101) and vague-word
  (W102) checks skip `$` references, so `$hp_max` is never a "typo".
- **Suggests it.** Prose that names a parameter, local, global, constant or
  function with a `_` in it (`max_steps`) but without the `$` is a warning
  (W117). Names without a `_` aren't flagged, since `score` may just be a
  word.

A `$` reference is part of the prose text, so adding or removing one changes
the hole and regenerates it, like any other prose edit.

### 5.1e `$( )` code in prose

```yum
| spawn spiders until there are three
| fight the closest spider $(spider.weapon.hit(&me.hp))
| show $me and the spiders, and $(log_turn(turn)) when the round is over
```

`$( expr )` in prose is **Yum code that must run at that point, exactly as
written**. The prose says what happens around it; the code says the one thing
that may not be left to interpretation. It works wherever `$name` does.

- The code is one expression, usually a call: what goes between `$(` and the
  matching `)` (parentheses in it are counted, and those in its strings are
  not). A `$(` without its `)` is E001.
- **It is checked.** Its syntax is read like any expression. When every
  variable in it is known at that line, it is type-checked as code is
  (E010, E014, E002, ...). A variable it uses that isn't declared may be one
  the prose brings in (`spider` above, made by the line before): yumc leaves
  that to the AI, but a name that is a near miss of a real one is a warning
  (W124: `$(sccore)` next to `score`). A name that only differs in case from a
  type (`spider` and `Spider`) is not a near miss.
- **The AI gets it word for word.** The prompt shows the code in backticks,
  with a `ref:` line that says it must run there as written and translated as
  it is, and a `ref:` line for each known variable it uses.
- Names in it count as used (no W121), and a local it names may change, as
  with `$name`.
- `$$(` is a plain `$(`.

### 5.1d `@` fill: prose that becomes Yum code

```yum
struct Item {
    str name
    int price
}

@ a function `total` that adds up the prices of a list of items

main {
    basket := [Item{ name: "tea", price: 30 }, Item{ name: "jam", price: 45 }];
    @ print each item of $basket as "name: price"
    print("total:", total(basket));
    @ (
        if the total of $basket is over 90 print "that is a lot",
        otherwise print "cheap"
    )
}
```

A `|` line is a hole in the *compiled* program: the AI fills it with target
code (Zig, C). An `@` line is one step earlier. The AI writes **Yum code** for
it, and yumc then checks and compiles that Yum itself, exactly like code you
wrote by hand. So what the AI wrote is something you can read in the language
you are already writing, it is type-checked, it works the same on every
target, and after the first build it costs nothing.

- **Inside a function** an `@` line becomes statements. They see the
  parameters, the locals declared above the line, and everything the program
  declares.
- **At the top level** it becomes declarations: functions, structs, enums,
  unions, constants, globals. The rest of the program uses them like any
  other (`total(basket)` above).
- `@ (` ... `)` is one request over several lines, as for `|`. An `@` line
  takes no `{ }` block: say everything in the text.
- **"this"**: an `@` line written right above code, with no empty line
  between, is about that code, up to the next empty line, the end of the
  block, or a `~`, `|`, `@` or `§` line. The AI gets that code and writes
  its new version, which replaces the `@` line *and* that code:

  ```yum
  @ make this playable: ask the player whether to attack or flee
  while hero_hp > 0 and slime_hp > 0 {
      ...
  }
  ```

- The `~` moods above an `@` line in its scope are given to the AI with it,
  and what it writes fits them (5.5).
- `$name` and backtick references work as in `|` lines inside a function.

**The code replaces the `@` line in your source.** Once the Yum the AI wrote
compiles, yumc puts it into the `.yum` file where the `@` line (all of
`@ (` ... `)`) was, indented the same. From then on it is code you wrote:
read it, edit it, keep it. Until it compiles, it is kept in **`yum.fill`**,
next to `yum.lock`, while yumc has it written again:

```
@ shop.yum | main | print each item of $basket as "name: price"
for item in basket {
    print(item.name + ":", item.price);
}
@end
```

One entry per `@` line: the file, the function (`-` at the top level), the
text, then the code. An entry leaves the file once its code is in the
source, and the file goes when it is empty.

`yumc build` does this before anything else:

1. Every `@` line that has an entry is replaced by its code. From here on
   the program is plain Yum: it is checked (section 6), hashed and compiled
   (section 8) as if you had typed it. Its diagnostics point at the `@` line.
   Code that passes is then written into the source (above), so the hashes
   don't change and nothing is compiled differently.
2. The lines without an entry go to `model` in **one** call, with the
   project's source and a short description of Yum. Only the answers are
   output: no target code is written in this call.
3. If the code that came back doesn't parse or doesn't pass the checks, the
   errors go back with it and it is written again, up to `max_repairs` times.
   The first try runs at `first_effort`, the others at `effort`. If it still
   doesn't compile, the build stops and shows the code next to the errors.
4. The code must be plain Yum: no `|`, `@`, `§` or `~` lines, no `explicit`,
   no prose conditions or laws. Code that isn't is E048 and is written again.

An `@` line is written again only when its text changes, when its code no
longer compiles (you renamed something it used), with
`yumc build --redo=NAME` for the lines of that function, or with `--force`
for all of them. Editing the code around it costs nothing. An entry whose
`@` line is gone is dropped the next time yumc writes the file.

`yumc check` asks nothing: lines without code are reported as a count, and a
name that only a missing `@` line would declare is still unknown (E002).
`yumc build --dry-run` prints the request for the `@` lines instead of sending
it.

When to use which: `@` when the task can be said in Yum (logic over your own
types, text, lists, files), `|` when it needs the target language or a
library (`deps`), since Yum code can only call what Yum has.

### 5.1b `§` hint

```yum
§ the poem below goes in a text box, no longer than 40 characters per line
§ (
    this can also run over several lines
)
```

A hint is a **note to the AI at that spot**, a "by the way". Unlike a `|`
line it is not a step: it asks for no code of its own and creates no hole. The
AI is told to take it into account when it writes the holes around it. It goes
inside a function (top-level `§` is an error), is spell-checked and its
backticked names are checked like prose, and it is part of the function's
hash: changing it regenerates the function (a cosmetic edit does not, as for
`|`). A hint never overrides `explicit`, `|` or the compiled code.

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
language. Inside the block nothing is parsed, so its own `;` and braces are
left alone.

The AI must make the surrounding code fit the block. Example: Zig parameters
are constant, so for `text = "asdf";` the generated function copies the
parameter into a variable named `text` first.

### 5.3 Return

`<- value;` returns the value. `<-` alone on a line, without a `;`, returns
early from a function that returns nothing:

```yum
int clamp(int x, int lo, int hi) {
    if x < lo {
        <- lo;               // returns lo
    }
    <- x;                    // returns x
}

greet(str who) {
    if who == "" {
        <-                   // leaves the function
    }
    print("Hello,", who);
}
```

- **The last line returns.** A value alone on the last line of a function is
  what the function returns, without `<-`; so is a call there, when the
  function and the call both return a value:

  ```yum
  int twice(int x) {
      x * 2;
  }
  ? greet(str who) {
      "hello {who}";            // `?`: the type is learned (str)
  }
  ```

- A value alone on any other line does nothing and is an error (E012): return
  it with `<- value;`, bind it, or discard it with `_ = value;`.
- Returning a value from a function without a return type is an error (E004).
- A function with a return type must return a value on every path (E005).
- The value must match the declared type (E006).
- Statements after a return in the same block are unreachable (W105).

### 5.3d `defer`

```yum
int copy_count(str path) {
    log := Logger{ name: path };
    defer free log;               // however this function is left
    if path == "" {
        <- 0;                     // log is freed here
    }
    ...
    <- n;                         // and here, after n is worked out
}
```

`defer` runs a statement when the block it is in is left: at its end, or
earlier by `<-`, `X`, `U` or an error passed on. The statement is not run
where it is written. Several `defer`s in one block run last-first. Forms:
`defer stmt;`, `defer { ... }` for several statements, and `defer | prose`.

- A `<-` runs the `defer`s after working out the value it returns.
- `X` and `U` run the `defer`s of the blocks they leave, up to the loop.
- A `defer` in a loop runs at the end of every turn.
- A `defer` can't leave anything itself: `<-`, or an `X` / `U` that would
  leave it, is E050.
- In the C target the `defer`'s code is written again at every place its
  block is left. Prose a `defer` holds is one hole, used at each place. A
  `return` the AI writes in a hole does not run the `defer`s (in the zig target
  it does).

### 5.3b `if`

```yum
if hp <= 0 {
    | play the death animation
} else if | the player is standing in lava {
    hp -= 5;
} else {
    | regenerate a little health
} unless | the player is invincible
```

Real control flow, generated as an if statement with exactly these
branches. A condition is either:

- an **expression**, which is checked and must be `bool` (E014): `if ok`,
  `if hp > 0 && !paused`; or
- **`| prose`**, which the AI turns into a condition: `if | the player is
  dead {`. Backticked names in it are checked (E010).

**One line, no braces**, when the body is a single jump: `X`, `U`, `<-`
or `<- value;` ends the line.

```yum
while true {
    if hp <= 0 X               // leave the loop
    if busy U                  // next round
    if done <-                 // return nothing
}
int first(int limit) {
    if limit < 0 <- 0;         // return a value
    ...
}
```

It is the same as the jump inside braces; a `<-` in it needs a space before
it. `else` and `unless` work as with braces, on the same line or on the
lines below:

```yum
int sign(int n) {
    if n > 0 <- 1; else if n < 0 <- -1; else <- 0;
}
while true {
    if hp <= 0 X else U
    if busy U
    else if | the door is locked {
        | knock
    } else {
        | walk in
    }
    if tired X unless | the boss is near
}
if hp > 0 {
    | fight on
} else <- ;
```

An `else` or `unless` line belongs to the one-line `if` just above it (after
a block, it goes on the closing brace's line as before), and `} else X` ends
a block `if` with a one-line `else`.

`unless` after the last brace skips the **whole** `if` section when its
condition is true. Each branch is its own scope: a local bound inside it is
gone after the closing brace. `else` and `unless` go on the same line as the
closing brace.

### 5.3c Operators

| Precedence | Operators | Operand types | Result |
|---|---|---|---|
| lowest | `=>` (implies, laws) | bool | bool |
| | `orelse` | `?T`, then a `T` | `T` |
| | `or` `\|\|` | bool | bool |
| | `and` `&&` | bool | bool |
| | `==` `!=` `<` `<=` `>` `>=` | same type / numbers (an int and a float too) | bool |
| | `xor` | integers | integer |
| | `&` | integers | integer |
| | `<<` `>>` | integers | integer |
| | `+` `-` | numbers | int, or float if either side is float |
| | `*` `/` `%` | numbers | int, or float if either side is float |
| | `not` `!`, unary `-`, `&` `*` (4.3c) | bool / number | same |
| highest | `^` (power, right to left) | numbers | int for two ints, else float |

`and`/`&&`, `or`/`||` and `not`/`!` are the same operators, so use the
shorter one. Comparing is always `==`; a single `=` is an assignment, and
**assigning where a value is expected is an error (E036)**: `if x = 3`,
`if x := 3`, `while i += 1` and `if n++ > 2` are all rejected, and a change
goes on a line of its own. `|` is **not** a bit operator (it starts prose).
Parentheses group.

**Partial precedence** (as in Zig): arithmetic (`*` `/` `%` over `+` `-`),
comparisons, and `and` over `or` keep the order in the table, but a few mixes
have no order worth remembering and **need parentheses** (E037):

- a bit operator (`&` `xor` `<<` `>>`) next to another operator that isn't
  `and`/`or`: `a & b == c`, `1 << n - 1`. Write `(a & b) == c`, `(1 << n) - 1`.
- `orelse` next to any other operator: `x orelse y == z`. Write
  `(x orelse y) == z` or `x orelse (y == z)`.

The same operator repeated is fine (`a & b & c`, `x orelse y orelse z`).

**Math notation.** `*` is always written (`4*x`, never `4x`), so a name can
never start with a digit and `4*x^2 + 3*x` reads as in math:

- **`^` is a power**: `x^2`, `2^10`, `level^1.25`, `2.0^-1`. It binds
  tighter than everything else, `-x^2` included (that is `-(x^2)`), and runs
  right to left: `2^3^2` is `2^9`. Two integers give an integer, in the
  base's type; a power that doesn't fit, or an integer to a negative power
  (a fraction), stops the program, and a negative literal exponent on an
  integer is E014 (`float(x)^-1`). A float on either side gives a float.
  Bitwise xor, which other languages write `^`, is `xor`: `6 xor 3`.
- **Comparisons chain** one way, as in math: `0 <= x < 10` is
  `0 <= x and x < 10`, `a > b >= c` is `a > b and b >= c`. Mixing the
  directions (`a < b > c`) or chaining `==`/`!=` is E001, and so is a call
  in the middle (it would run twice: put it in a local first).
- **An integer and a float can be compared** (`xp >= 4*level^1.25 + 10`):
  the integer is compared as a float. Arithmetic still never mixes them.
- **Math builtins**, for any number: `sqrt(x)`, `sin(x)`, `cos(x)`,
  `tan(x)` (radians), `ln(x)`, `exp(x)` give a float; `floor(x)`, `ceil(x)`
  and `round(x)` (halves away from zero) give an int.
- **Math symbols** are other spellings of the same things, for those who
  like them (`yumc fmt` leaves them as written):

  | write | same as |
  |---|---|
  | `a ≤ b`, `a ≥ b`, `a ≠ b` | `a <= b`, `a >= b`, `a != b` |
  | `a × b`, `a · b`, `a ÷ b` | `a * b`, `a * b`, `a / b` |
  | `x²`, `x³`, `2¹⁰`, `x⁻¹` | `x^2`, `x^3`, `2^10`, `x^-1` |
  | `√x`, `√(x + 1)` | `sqrt(x)`, `sqrt(x + 1)` |
  | `π`, `τ` | `pi`, `tau` |

  `√` takes what follows it as `-` does, so `√x²` is `√(x²)`.
- **`n!`** is the factorial of an integer, `factorial(n)`: written right
  after the value (`n!`, `(a + b)!`), it binds tighter than `^`, so
  `2^3!` is `2^6` and `3!²` is `36`. A negative `n`, or a result too large
  for the type (`21!` for an `int`), stops the program. `n != 3` is still
  "not equal".
- **`pi` and `tau`** (2π) are builtin constants, as exact as a `float`
  holds them (`pi` is 3.141592653589793). A local, parameter, global or
  constant with the same name hides them.
- **Division.** `/` on two integers already divides as integers
  (`7 / 2` is `3`), so there is no `//`: that stays a comment.
- **`rand`** gives random numbers, seeded from the system when the program
  starts:

  | call | gives |
  |---|---|
  | `rand()` | a float, 0 ≤ r < 1 |
  | `rand(n)` | an integer from `0` to `n - 1` (`xs[rand(xs.len)]`); with a float `n`, a float 0 ≤ r < n |
  | `rand(a, b)` | an integer from `a` to `b`, both included (`rand(1, 6)` is a die); with a float, a ≤ r < b |

  The result has the type of the first argument (`rand(damage)` with
  `int damage` is an `int`). `rand(n)` with `n <= 0`, or `rand(a, b)` with
  `b < a`, stops the program.

There are no implicit conversions besides int → float, so
`"hp: " + hp` is an error (E014): build text with a `|` line instead. Integer
division truncates.

Operators work everywhere an expression is allowed: arguments, bindings,
returns, `if` conditions and laws (`law clamp(x, lo, hi) >= lo`).

### 5.4 Calls

`open_window();` is a direct call to a Yum function. It is guaranteed to
happen, in this place, with these arguments. Unknown functions (E002), wrong
argument counts (E003) and arguments of the wrong type (E014) are errors.

A call to a function that returns a value can't stand alone: the value must
be used, returned (`<- f();`, section 5.3) or discarded on purpose (E012), as
in Zig:

```yum
test_print("heisann");          // E012: the bool is ignored
ok := test_print("heisann");    // bind it and use it below
_ = test_print("heisann");      // or say you don't need it
```

### 5.4b Variables and bindings

```yum
ok := test_print("heisann");     // declares ok, type inferred (bool)
int count = 3;                   // declares with the type written
int total;                       // starts at the zero value: 0
limit :: 10;                     // a constant (also: int limit :: 10)
hp -= 5;                         // assignment: = += -= *= /= %=
out := hero;                     // a copy; fields can now be changed
out.gold += 25;
turns++;                         // a global; also `--`
_ = test_print("again");         // discard a value
```

- `Type name;` declares a local without a value: it starts at the type's
  zero value, as a global does (0, 0.0, false, "", `[]`, `null` for a `?T`,
  the first enum value, a struct of its defaults and zero values). An object
  has no zero value (E052): give it one, or declare it `?Node n;`.
- `name := expr` declares a local and `Type name = expr` declares one with its
  type written (and checked). `name :: expr` declares a **constant**: it can't
  be assigned (E024). Locals are visible to the statements after them in the
  same block, including nested blocks.
- **Mutability is inferred.** There is no `var`: if the code assigns a local
  it is mutable in the output, otherwise it is constant, and a name that only
  prose or `explicit` code mentions is assumed mutable. There is no "never
  changed" error.
- Assigning a constant, or a parameter written `Type name::`, is an error
  with the fix (E024). A plain parameter may be assigned: it is the
  function's own copy (4.1).
- A local that is never used is noted (W121, a warning: the program still
  compiles). It counts as used when code,
  a backtick reference or a word in a `|` line, `§` hint, `law` or `explicit`
  block mentions it.
- Names can't be reused: not for another local, a parameter, a constant, a
  type or a function (E007). Assigning a global changes the global.
- `_ = expr;` evaluates and throws away the value (`_ := expr;` and
  `_ :: expr;` do the same). Binding the result of a
  function that returns nothing is an error (E015).

### 5.4c Strict typing

Every value has one type, known at compile time, and Yum never converts
silently:

- Arguments must have the parameter's type, return values the return type,
  assigned values the variable's type (E014). Passing a variable passes a copy
  of its value.
- **`int` is "any integer"** (it compiles to `i64`) and adapts to a specific
  integer type where it meets one: `u32 n = 3 + count` is fine when `count` is
  `int`. The specific types are `i8 i16 i32 i64 u8 u16 u32 u64`.
- **Two different specific types** (`u8 + i32`) are checked the usual way
  first. If yumc can prove the result always fits the smaller type, it is
  that type: `a % K` with `u8 a` and `i32 K :: 5` is `u8` (yumc follows
  literals and constants through `+ - * / %` and `-x`). Otherwise the result
  is widened to the smallest type that holds every value of both (`u8 + i32`
  is `i32`, `u8 + i8` is `i16`, `u32 + i32` is `i64`), with a warning (W123).
  Convert one side yourself (`i32(a)`) to say which one you mean.
- A parameter without a type is **any type**: its type is taken from the
  calls. If calls disagree, or there is none to learn from, it is E033.
- `int` and `float` don't mix: `speed * n` with `n: int` is an error with the
  fix: `speed * float(n)`. The exceptions are an integer literal where a
  float is expected (`float x = 3`, `2 * speed`), comparing an int with a
  float (`n < 2.5`), the math builtins (`sqrt(n)`) and `^` (`n^0.5`).
- Built-in conversions: `float(int)`, `int(float)` (truncates), and
  `len(str or list) -> int`, also written `xs.len` / `name.len` (a struct
  field called `len` is still a field).
- Other builtins: `print(a, b, ...)` prints str, int, float, bool and enum
  values separated by spaces, then a new line; `append(list, value)` adds to
  a list; `xs[i]` reads or assigns an item (`i` must be an integer);
  `min(a, b)`, `max(a, b)`, `abs(x)` on numbers, `rand`, and the math builtins of
  5.3c (`sqrt`, `sin`, `floor`, ...); `assert(cond)` stops the
  program with a message when `cond` is false.
- Lists. Also compiled by yumc, for any item type unless noted:

  | builtin | does |
  |---|---|
  | `append(list, value)` | adds `value` at the end |
  | `insert(list, i, value)` | puts `value` at position `i` (0 to `len(list)`); the items from there move up |
  | `remove(list, i)` | takes out item `i`; the items after it move down |
  | `pop(list)` | takes out the last item and gives it; the list must not be empty |
  | `clear(list)` | empties the list |
  | `reverse(list)` | turns the order around, in place |
  | `sort(list)` | orders it, smallest first, in place: numbers by value, `str` byte by byte (so `"Z"` comes before `"a"`) |
  | `contains(list, value)` | `bool`; items are numbers, `str`, `bool` or enum values |
  | `find(list, value)` | `?int`: the position of the first item equal to `value`, or `null` |

  Those that change the list need a list variable (or a field of one) that
  may change (E024). A position outside the list stops the program.
- Lists are values, like numbers and structs: `copy := xs;`, `hero.bag = found;`
  and `append(rows, row);` each store a copy of the list, so changing one
  never changes the other. Passing a list to a function copies nothing
  (parameters can't be changed), and a function gives back its own local list
  as it is.
- Text. All of it is compiled by yumc (zig and c targets), so working with
  strings costs no tokens:

  | builtin | gives |
  |---|---|
  | `a + b` | the two `str` values joined. A number must be turned into text first: `"hp: " + str(hp)` |
  | `str(x)` | what `print` shows for a number, bool or enum value |
  | `contains(s, part)`, `starts_with(s, part)`, `ends_with(s, part)` | `bool` |
  | `find(s, part)` | `?int`: where `part` first starts in `s`, or `null` |
  | `slice(s, from, to)` | the characters from `from` up to, not including, `to`; positions outside the text are moved inside it |
  | `split(s, sep)` | `[str]`: `split("a,b,,c", ",")` is `a`, `b`, the empty string, `c` |
  | `join(parts, sep)` | `str`: the items of a `[str]` with `sep` between them |
  | `trim(s)` | without spaces, tabs and line breaks at its ends |
  | `upper(s)`, `lower(s)` | with a-z changed; other characters are kept |
  | `replace(s, old, new)` | every `old` replaced by `new` |
  | `repeat(s, n)` | `s` written `n` times |
  | `to_int(s)`, `to_float(s)` | `?int` / `?float`: the number `s` spells, or `null` if it isn't one (`to_int(line) orelse 0`) |

  Positions and `len` count bytes, so a letter like `ø` counts as two.
- **Reading what the user types**: `input("> ")` shows the text, waits for a
  line and gives it as a `str`, without its line break (`""` when there is no
  more input). `input()` shows nothing first. `to_int(input("hp? ")) orelse 0`
  reads a number.
- Files and folders (paths are `str`, relative to the working folder). Those
  that can fail return `!T`, so their caller must too (E028):

  | builtin | gives |
  |---|---|
  | `read_file(path)` | `!str`, the whole file |
  | `write_file(path, text)` | `!void`; creates or replaces the file |
  | `append_file(path, text)` | `!void`; creates the file if needed |
  | `delete_file(path)` | `!void` |
  | `file_exists(path)` | `bool`; also true for a folder |
  | `list_folder(path)` | `![str]`, the entry names, sorted |
  | `make_folder(path)` | `!void`; makes the folders above it too; fine if it exists |
  | `delete_folder(path)` | `!void`; with everything in it |
  | `open_file(path)`, `open_folder(path)` | `!void`; shows it in the system's default app |

  A function of your own with the same name replaces the builtin. For the
  zig and c targets yumc compiles these itself (the `builtins` section), so they
  cost no tokens.
- `==` and `!=` work on numbers, `bool`, `str`, enums and objects (the same
  object or not). Structs, unions and lists can't be compared directly:
  compare fields, or `match`.
- A function that calls one returning `!T` must itself return `!T` (E028);
  the compiled code passes the error on with `try`.
- `[]` is an empty list; its element type comes from the declaration
  (`[Item] bag = [];`). `[1, 2, 3]` is a list of its items' type. List
  fields of a struct start empty and may be left out of a struct literal. So
  may `?T` fields: they start as `null`.
- Strings take `\n`, `\t`, `\"` and `\\`.

### 5.4e Loops: `while` and `for`

```yum
while hp > 0 {          // any bool expression
    hp -= 10;
}
while true {            // until `X`; `while {` means the same
    if done() {
        X
    }
}
while | the player hasn't quit {   // a prose condition: one hole for Claude
    step();
}
for item in bag {       // each item of a list
    print(item);
}
for i in 0..len(xs) {   // a range: 0, 1, ..., len(xs) - 1 (the end is excluded)
    xs[i] = xs[i] * 2;
}
for 3 {                 // only the repetition (the same as `for _ in 0..3`)
    print("again");
}
```

- A `while` condition must be `bool` (E014); one that can never be true is an
  error (E019). `while true` with no `X` counts as an endless loop for
  W107.
- `for` goes over a list `[T]` (the variable is a `T`) or an `int` range
  `lo..hi` (E014 otherwise). The end of a range is computed once. A range
  that is empty by its literals, like `5..2`, is a warning (W115).
- The loop variable is a new plain binding: it can't be assigned, must be
  used (W121 otherwise; `for n {` is the loop without one), and can't
  reuse a name (E007).
- `X` alone on a line leaves the innermost loop and `U` alone on a line starts
  its next round (break and continue; neither takes a `;`); outside a loop
  they are errors (E031). Code after them in the same block
  never runs (W105). A `| text { }` block may be a loop, so they are allowed
  inside one.
- Loops are compiled by yumc (`while`, `for (xs.items) |x|`); only a prose
  condition reaches the AI.

### 5.4d `match`

```yum
match loot {
    coins(n) {
        out.gold += n;
    }
    potion(amount) {
        out = heal(out, amount);
    }
    nothing {
        | print that the chest was empty
    }
}
```

`match` picks the case for an enum or union value (E029 for other types).
`variant(name)` binds a union variant's value. Every variant must have a case,
or there must be an `else { }` as the last case (E023); a useless `else` is a
warning (W114). Unknown and duplicate cases are errors (E022, E007). `<- value;`
inside a case returns from the function, as everywhere else.

### 5.5 `~` attributes (moods)

```yum
game {
    ~ style 3D but like Diablo
    | make player
}
```

An attribute sets the **vibe, mood or style** of what the AI writes after it
(the colon after the key is optional). It is not a step and not a literal
instruction. It applies to the rest of the enclosing scope (file, function or
intent block), and nested scopes inherit it. A nested attribute with the same
key overrides the outer one.

A mood only shapes lines the AI works on: `|` lines (also `| prose`
conditions and laws), `@` lines and `§` hints. Code you wrote yourself is
left as it is. So a `~` must have at least one of those after it in its
scope, or it does nothing, which is an error (E053): put it above the lines
it is for. When an `@` line's code goes into the source (5.1d) and a `~`
was there only for it, the `~` line becomes a comment (`// ~ ...`).

Priority when they conflict: `explicit` > `|` intent > `§` hint > `~`
attribute. If the mood says "like Diablo" and an intent says "move with
WASD", WASD wins.

Changing an attribute regenerates its whole scope, because it can change
every line in it.

### 5.6 `law`

```yum
int clamp(int x, int lo, int hi) {
    law clamp(x, lo, hi) >= lo && clamp(x, lo, hi) <= hi given lo <= hi;
    law lo <= x && x <= hi => clamp(x, lo, hi) == x;
    law | never allocates
    | limit `x` to the range `lo`..`hi`
}
```

A law is a property the function must always satisfy, inspired by Bend and by
"proof driven development". It holds **for every value** of the parameters it
mentions, not only for the cases a test happens to try. An expression law
ends with `;` like any statement; a prose law (`law | ...`) is prose and ends
with its line.

- **Expression laws** are checked by yumc itself. It writes their tests into
  a compiler-owned `laws` section of the output and never sends them to the
  AI, so the AI can't make a law pass by weakening its test. Each law runs
  over every combination of edge values of its parameters (0, ±1, limits of
  the parameter's type, empty strings, unicode, ...) and then 2,000 random
  samples from a fixed seed. A failure prints the inputs that break it:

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
- Laws range over parameters of type `int`, the sized integers, `float`,
  `bool`, `str` and enums (E016 otherwise; every value of an enum is tried),
  and may use globals and call functions.
  Locals are not allowed (E010): the law runs outside the function.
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
| E005 | error | Function with a return type doesn't return a value on every path |
| E006 | error | Returned value doesn't match the declared type |
| E007 | error | Duplicate name (function, parameter, local, constant, type); reassigning a parameter |
| E008 | error | Statement after a call to a `never` function |
| E009 | error | `explicit` language tag doesn't match the target |
| E010 | error | Backtick reference to an unknown name |
| E011 | error | Empty `\|` line |
| E012 | error | A value is ignored (a call's result, or a value alone on a line that isn't the last line of a function); bind it (`x := f();`), return it (`<- f();`) or discard it with `_ =` |
| W121 | warning | Unused parameter or local (the program still compiles) |
| W122 | warning | A method that doesn't use `self`: it could be a plain function |
| W123 | warning | Two different integer types are mixed and the result can't be proven to fit the smaller one, so it is worked out in a wider type |
| W124 | warning | A `$( code )` in prose uses an undeclared name that is a near miss of a real one (section 5.1e) |
| E014 | error | Type mismatch (argument, binding or assignment) |
| E015 | error | Binding the result of a function that returns nothing |
| E016 | error | A law ranges over a parameter whose type yumc can't generate (only integers, float, bool, str, enums) |
| E014 | error | (also) two different specific integer types mixed (`u8` and `u32`) |
| W101 | warning | Filler word (stripped before sending to the AI) |
| W102 | warning | Vague word (`stuff`, `things`, `somehow`, `etc`) |
| E047 | error | No `main`, or an empty file (not for `kind = lib`) |
| E048 | error | The Yum code written for an `@` line can't be used: it doesn't parse, isn't plain code, or is missing (section 5.1d) |
| W105 | warning | Statement after `<-`, `X` or `U` |
| W106 | warning | Attribute with no value |
| W107 | warning | Statements after a call to a function that looks endless; consider `-> never` |
| W108 | warning | Global that is never used |
| W109 | warning | Discarding a literal (`_ = 42`) does nothing |
| W110 | warning | Possible typo in prose (`pritn`: did you mean `print`?) |
| E017 | error | The same `~` attribute set twice in one scope with different values |
| E018 | error | Prose contradicts other prose or an attribute in scope (2D vs 3D, "X" vs "never X") |
| E019 | error | A condition or law that can never be true; laws that can't all hold; a `given` that rules out everything |
| W111 | warning | A condition that is always true |
| W112 | warning | An `else if` branch that earlier branches already cover |
| E020 | error | Unknown type |
| E021 | error | Unknown struct field, or a literal missing an object field (which has no zero value) |
| W120 | warning | A function that is never called: left out of the program (8.5) |
| E022 | error | Unknown enum value or union variant |
| E023 | error | A `match` that doesn't handle every variant and has no `else` |
| E024 | error | Assigning a constant (`::`), a `::` parameter or something that can't be assigned |
| E025 | error | A struct that contains itself by value |
| E026 | error | A constant, default or global starting value that isn't a constant |
| E028 | error | Calling a function that can fail from one that can't |
| E029 | error | `match` on something that isn't an enum or union |
| E033 | error | The type of a parameter without a type can't be worked out from the calls (none, or they disagree) |
| E034 | error | A code statement doesn't end with `;` |
| E049 | error | A `{` (function, block, `match`, `struct`, `enum`, `union` or `class`) that is never closed with `}` |
| E050 | error | A `defer` that leaves its block itself: `<-`, or an `X` / `U` that would leave the `defer` (section 5.3d) |
| E051 | error | `free` or `destroy` on something that isn't an object (a class or `?Class`) |
| E052 | error | An object misused: a method or field of a `?Class` (it may be null), or a global that starts with an object (section 4.3b); a pointer without a value (`int *p;`, section 4.3c) |
| E053 | error | A `~` mood with no `|`, `@` or `§` line after it in its scope: it would shape nothing (section 5.5) |
| E035 | error | `main` with more than one parameter, a parameter that isn't `[str]`, or a return value |
| E036 | error | An assignment (`=`, `:=`, `::`, `+=`, `++`, ...) inside a condition or value; compare with `==` |
| E037 | error | Operators that need parentheses between them (`a & b == c`, `x orelse y == z`) |
| E038 | error | `orelse` on something that can't be null (not a `?T`) |
| E039 | error | `null` with no type to hold it (`x := null;`) |
| E040 | error | An `extern` function with a type that can't cross to C, or with no C code named in `.yumconfig` |
| E031 | error | `X` or `U` outside a loop |
| E032 | error | An imported file can't be read |
| W114 | warning | A `match` `else` that can never run |
| W115 | warning | A `for` range that is empty, like `5..2` |
| W116 | warning | A file imports itself |
| E043 | error | An import name used twice in one file, or also declared in that file (a function, type, constant, global, parameter or local) |
| E044 | error | Another file's name written without its import name, an import name with a name its file doesn't declare, or a name from a file this file doesn't import |
| W118 | warning | The same file imported twice in one file |
| W119 | warning | An import whose file is never used |
| E045 | error | Using a `priv` declaration from another file |
| E046 | error | Two silent imports in one file that bring in the same public name |
| E041 | error | A `$name` in prose that names nothing visible at that line (unknown, declared later, a local of another function, or a local in a prose law) |
| E042 | error | A `$name.field` whose field, length or enum value doesn't exist |
| W117 | warning | Prose names a parameter, local, global, constant or function with a `_` in it without `$` |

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
   When every hole goes to the `triage` model anyway (all simple), there is
   no expensive call to protect: the filler lists contradictions in a
   `#contradictions` section of its own answer instead, and the separate
   call is skipped. If the backend can't run at all (`claude` not installed,
   no API key), the build stops at the first call.

## 7. Targets

The target comes from `target` in `.yumconfig`. Default: `zig`.

| Yum | zig | c | rust |
|---|---|---|---|
| `str` | `[]const u8` | `const char *` | `&str` / `String` |
| `int` | `i64` | `int64_t` | `i64` |
| `float` | `f64` | `double` | `f64` |
| `bool` | `bool` | `bool` | `bool` |
| `void` | `void` | `void` | `()` |
| `never` | `noreturn` | `_Noreturn void` | `!` |
| `!T` | `!T` | `T`, with the error in `yum_err` | `Result<T, E>` |
| `?T` | `?T` | `yum_opt_T { has, value }` | `Option<T>` |
| `[T]` | `std.ArrayList(T)` | `yum_list_T { items, len, cap }` | `Vec<T>` |
| `struct` | `struct` | `struct` | `struct` |
| `enum` | `enum` | `enum` | `enum` |
| `union` | `union(enum)` | tagged `union` | `enum` with data |
| `class` | `*T` (a `struct` with methods as functions) | `T *` | `Rc<RefCell<T>>` |

For `zig`, `yumc` also writes `build.zig` itself (not the AI) from `deps`,
so linking is deterministic. For `c` it runs the C compiler itself:
`cc -std=gnu11 -fwrapv -O2 gen/main.c ... -o gen/main`, with `c_include`, `c_defines`,
`c_sources` and `deps` from `.yumconfig` (`cc = clang` or `cc = zig cc` picks
another compiler). Other targets use the `build` / `run` commands from
`.yumconfig`.

## 8. Compilation

`yumc build` does:

1. **Parse and check** (section 6). Errors stop the build.
2. **Canonicalise.** Each function is re-printed without comments and with
   filler words removed, in the compact form of section 8.4. This canonical
   text is what gets hashed and what the AI sees, so editing a comment,
   re-wrapping a statement over more lines or deleting a filler word doesn't
   trigger regeneration.
3. **Hash.** A function's hash covers its canonical text, the attributes it
   inherits, the signatures of the functions it calls, the globals, the
   target and the deps.
4. **Diff against `yum.lock`.** Functions whose hash changed, new functions,
   and functions missing from the output are candidates. Each one goes through
   the cost checks in section 8.2; only what survives them is **dirty**. If
   nothing is dirty, the build skips the AI.
5. **Generate.** The AI gets only what the dirty functions need: their
   canonical source (line numbers on prose lines only), the other functions as signatures, the
   current prelude, the dirty functions' old sections and the declarations of
   the others. It replies with only the dirty sections (and the prelude, if it
   must change). The output file is a list of sections:

   ```
   // yum:begin prelude
   (imports, shared globals, shared types)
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
   laws. If either fails, yumc first does everything that costs nothing, and
   pays for a repair round only when the AI could actually fix the problem:
   - **Nothing to fix, no call.** If the AI wrote nothing in the program (no
     prose, no helpers, the default prelude), or the errors are all in code
     yumc compiled itself or in the `laws` section, or your C headers don't
     translate, yumc stops with the error. Paying the AI to fix code it can't
     change is waste.
   - **Free fixes.** Errors with one mechanical fix are fixed by yumc and the
     build is run again. Zig: a `var` that never changes becomes `const`, an
     unused local is discarded, a pointless discard is removed. C: a
     standard header the compiler says is missing (`include <assert.h>`) is
     added to the prelude. Only AI-written code is touched.
   - **A focused round.** Otherwise the AI gets the errors (each with its
     source line, without the build system's noise, first error first), the
     sections of the functions the errors point at, the types in reach and
     the signatures of everything else. Only the holes of those functions may
     be replaced. It replies with only what it changes, up to `max_repairs`
     times.
   - **No repeats.** A repair that changes nothing, or gives the same code
     again, ends the build: another round would fail the same way.

   Explicit blocks are re-enforced after every repair.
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
4. **Route.** A prose line that yumc can compile itself never becomes a hole
   (section 8.3c): only what is left goes to a model. Those holes don't all
   need the same model. A function whose open holes
   are all **simple** goes to the `simple` model (default `claude-haiku-5-5`,
   at low effort); every other function goes to `model`. A hole is simple when
   it is a statement or a condition (not a block or a law) described in at
   most 12 words. yumc decides this from the source alone: asking a model
   would cost more than it saves. Three rules keep the routing from costing
   money instead of saving it:
   - Functions are never split over two models: their holes share a scope.
   - The split is used only if its estimated price (input tokens and a rough
     output size per hole, at each model's price) is lower than one call to
     `model`. A second call repeats the instructions, and has to earn that back.
   - With `deps` (C libraries) nothing counts as simple: a short line such as
     "open a window" can still be hard.

   If the build or a law then fails, the simple model gets one try at fixing
   its own holes first. That try costs a fraction of a repair round on `model`
   and doesn't count against `max_repairs`. After it, repairs go to `model`,
   which may replace any hole. `simple = off` turns the routing off.
   `yumc build --dry-run` shows each call and the estimated cost with and
   without the split.
5. **Cheap first try.** Most of what a call costs is the model's thinking,
   not the code it writes (measured on `examples/prose`: about 230 tokens of
   code in 1 500 output tokens at `effort = medium`). A wrong answer is
   caught by the build, so the first attempt at a hole runs at
   `first_effort` (default `low`) and only repairs get the full `effort`.
   With `deps` the first attempt gets the full `effort` too.
6. **Generate** (section 8, step 5) with the minimal context.

The `claude-cli` backend replaces Claude Code's own system prompt with
yumc's, which saves several thousand input tokens per call. The `api` backend
turns on prompt caching. `yumc build --dry-run` shows what would be sent and
its size, and sends nothing.

Generated code marks the Yum line each piece came from with
`// yum:L<n>` comments.

### 8.3 Compile first, then Claude (zig and c targets)

For the `zig` target, yumc is a traditional compiler first. It translates
everything that is code itself, deterministically and for free:

- types, constants and globals, into a compiler-owned `types` section;
- every function signature;
- bindings, `var`s, assignments, `if`, `match`, calls, returns, operators and
  `explicit` blocks;
- expression laws, into the `laws` section (section 5.6);
- the file builtins a program uses (`read_file`, ...), into a `builtins` section.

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
are until they change. Targets other than `zig` and `c` still have the AI
write whole functions (section 8, step 5).

### 8.3c Prose yumc compiles itself

Some prose is code written as a sentence. yumc compiles those lines itself,
before any model is asked: they cost nothing, need no network, and give the
same code on every build. A function whose prose is all of this kind never
reaches the AI.

```yum
| add $steps to $score            // score += steps;
| append $steps to $trail         // append(trail, steps);
| print $who, $score and "points" // print(who, score, "points");
if | $score is at least 10 and $trail is not empty {
    | call $beep with 2           // beep(2);
}
```

The order is: yumc first, then the `simple` model, then `model`. yumc only
takes a line when **nothing is left to guess**:

1. **Every value is exact**: a `$` reference (5.1c), a number, a quoted text,
   `true`, `false` or `null`. A bare word could be a name or a word, so
   `| print hello` goes to the AI and `| print "hello"` doesn't.
2. **The whole line is one known sentence.** After filler words and `the`
   are dropped, every remaining word must belong to the sentence, with none
   left over: `| print $who in red` goes to the AI.
3. **The types fit.** `add $x to $list` appends only when the list holds
   what `$x` is; `set $a to $b` needs a `$a` that can be assigned (not a
   parameter, constant or loop variable); `call $f` needs an `$f` that
   returns nothing and takes exactly the values given.

A line that fails any of these is an ordinary hole. There is no partial
match and no "close enough".

Statements (`%` is a value):

| Sentence | Code |
|---|---|
| `print %`, `print %, % and %` | `print(...)` (numbers, text, bool, enum values) |
| `set % to %` | `a = b;` |
| `add % to %` | `a += b;` for a number, `append(a, b);` for a list |
| `increase/increment/raise % by %`, `increase/increment %` | `a += b;`, `a += 1;` |
| `subtract % from %`, `decrease/decrement/lower % by %`, `decrease/decrement %` | `a -= b;`, `a -= 1;` |
| `multiply % by %`, `divide % by %` | `a *= b;`, `a /= b;` |
| `append % to %`, `push % to/onto %` | `append(a, b);` |
| `clear %` / `empty %`, `sort %`, `reverse %` | `clear(a);`, `sort(a);`, `reverse(a);` |
| `call %` / `run %`, `call % with %, % and %` | `f();`, `f(a, b, c);` |

Conditions, after `if |`, `while |` and `unless |`:

| Sentence | Code |
|---|---|
| `% is %`, `% equals %`, `% is equal to %` | `a == b` |
| `% is not %`, `% is not equal to %`, `% does not equal %`, `% differs from %` | `a != b` |
| `% is below/under/less than/smaller than/lower than %` | `a < b` |
| `% is above/over/greater than/more than/larger than/bigger than/higher than %` | `a > b` |
| `% is at least %`, `% is at most %` | `a >= b`, `a <= b` |
| `% is empty`, `% is not empty` | `a.len == 0`, `a.len > 0` (a list or text) |
| `% is zero/positive/negative` | `a == 0`, `a > 0`, `a < 0` |
| `% is even/odd` | `a % 2 == 0`, `a % 2 != 0` (integers) |
| `% is null` / `is missing` / `has no value`, `% is not null` / `has a value` | `a == null`, `a != null` (a `?T`) |
| `%`, `not %` | `a`, `!a` (a `bool`) |

Tests can be joined with `and` alone or with `or` alone. A line that mixes
them goes to the AI: prose has no rule for which binds tighter.

The sentence is turned into Yum code and compiled like any other statement,
for both targets. The generated file keeps the prose as a comment above its
code (`// | add `steps` to `score``), and the build says how many lines were
compiled this way. `| text {` blocks and prose laws always go to the AI.

### 8.3b The C backend

`target = c` is compiled the same way: yumc writes the C for everything that
is code, the AI fills only the `|` holes, filled holes are reused, and laws
are tested. A program without prose costs nothing on either target, and gives
the same output on both.

How Yum looks in the C that yumc writes (`gen/main.c`, one file):

| Yum | C |
|---|---|
| `int`, `i8`..`u64`, `float`, `bool`, `str` | `int64_t`, `int8_t`..`uint64_t`, `double`, `bool`, `const char *` |
| `[T]` | `yum_list_T { T *items; int64_t len, cap; }`; `append` is `YUM_PUSH(list, value)` |
| `?T` | `yum_opt_T { bool has; T value; }` |
| `enum Color { red }` | `typedef enum { Color_red } Color;` and `Color_names[]` for `print` |
| `union Loot { int coins; nothing }` | `struct Loot { int tag; union { int64_t coins; } as; }`, tags `Loot_coins`, `Loot_nothing` |
| `match` | an `if` chain over the tag (so `X` in a case still leaves the loop) |
| `!T` | the function returns a `T`; a failure sets `yum_err` and `yum_err_msg`. Every call that can fail is checked before its value is used, like Zig's `try`. A failed `main` prints the error and exits with 1. |
| `xs[i]` | bounds-checked: an index outside the list stops the program and names the Yum line (`game.yum line 12: index 7 is outside a list of 3`); so do `pop` on an empty list and a failed `assert` |
| `law` | a test program inside the same file, compiled with `-DYUM_TEST` to `gen/main_test` |
| globals | file-scope variables; values C can't write as constants are set before `main` |

- The sections come in the order C needs: the runtime (`builtins`, with the
  standard headers), the `prelude` (your `c_headers` and what the AI adds),
  `types` (also the prototypes, so functions may call each other in any
  order), the functions, `exports`, `laws`.
- Memory is freed only by `free`, `destroy` and autofree (section 4.3b), as
  in the Zig backend: other values live as long as the program. For them yumc writes, per
  class, a function that frees one object and one that finds the objects it
  refers to; `destroy` walks them with a worklist and a set of the objects
  found, then frees each once.
- `extern` functions are called directly; the headers are `#include`d. If a
  header has a type with the same name as a Yum type (an enum mirrored in
  Yum), the Yum one is renamed in the C output, so the two don't collide.
- `kind = lib` gives `gen/libNAME.a` and `gen/NAME.h`. `c_sources` are not put
  in the library (the program that links it has them already); they are
  compiled into the law tests.
- `yumc run` starts `gen/main`; `yumc test` runs `gen/main_test`.
- The file builtins use POSIX calls for folders.
- Differences from the zig target: `print` writes to stdout (zig: stderr), and
  integer overflow wraps around (yumc passes `-fwrapv`) instead of stopping the
  program.

### Hand edits

If a generated section no longer matches the hash in `yum.lock`, someone
edited the output by hand. `yumc diff` reports it. The edit survives until
the function is regenerated; to keep it for good, move it into an
`explicit` block.

### 8.5 Unused code and optimization

yumc leaves out of the generated code every function the program can never
run (W120), so it costs neither tokens nor a place in the program. The roots
are `main`, every function of a library (its exports), functions with a
`law` and `extern` declarations; a function is reached when code calls it or
when prose or `explicit` code names it (the AI may call it). The generated
code of a function that drops out is kept in `.yum/unused.zig` (or `.c`), so
calling it again costs no tokens either.

The program is built optimized: `-O2` for C, ReleaseSafe for Zig (fast, with
Zig's safety checks kept). `yumc debug` builds an unoptimized copy for the
debugger.

### 8.4 The precompiler: what the AI actually reads

yumc does a lot before any AI call, so it helps to think of it in two halves:
the **precompiler** reshapes your source, and the compiler proper translates
it. The precompiler, in this order:

1. **Join.** Statements that run over several lines are joined into one line
   (they end with `;`, so yumc knows where they stop). Line numbers still
   count from your file.
2. **Strip.** Comments (`//`, `/* */`) and filler words are removed. `|`
   lines keep their text; spelling mistakes are only warned about.
3. **Compact.** The `;` is dropped, since the line break already ends the
   statement, and so is the indentation. Blocks keep their braces, but yumc
   **numbers each pair with its depth**: `{1` ... `}1` for a function body,
   `{2` ... `}2` for a block inside it, and so on. The numbers are added by
   the precompiler, never by the AI, so the AI doesn't have to count braces:
   a `}3` closes the nearest open `{3`. `explicit` blocks keep their plain
   braces: that is target code, not Yum.
   The jump symbols are spelled out as the words every model knows: `<- v`
   becomes `return v`, `<-` becomes `return`, `X` becomes `break` and `U`
   becomes `continue`. For `@` lines the AI also writes those words, and yumc
   turns them back into the symbols before it stores the code in `yum.fill`.
4. **Number.** Only prose, `~` and law lines get a line number (`L12`), because
   they are the only lines anything refers back to.
5. **No double context.** The AI gets either the compact Yum or the compiled
   skeleton of a function around its holes, not both.
6. **Only the rules that apply.** The instructions say only what the call
   contains: `block` holes, `law` holes, `§` hints, moods, lists, C
   libraries, already filled holes (`// filled:`, which must not be done
   again) and the clock are explained only when the call has one. The clock
   rule is sent when the prose is about time (`today`, `now`, a weekday,
   ...): it names the one way to read the time that this Zig has, which
   saves a repair round.
7. **Slice.** Like a linker, yumc sends only what the holes can reach: the
   types named by the functions with holes (and the types their fields use),
   and the signatures of functions whose name appears in that code or prose
   (`open the window` reaches `open_window`). Everything else is listed by name
   only, so the AI doesn't reuse a taken name. Globals and constants are
   always sent: one line each.

   **Prune.** Inside a function with holes, a block of compiled code (`if`,
   a loop, a `match` case) of three lines or more that holds no hole to fill
   is cut to its header and one `…` line. Nothing declared in it is visible
   to a hole, and the AI can't change it. What a pruned block mentions is not
   in reach either.

   **Call tree.** Around each function with holes yumc sends a tree
   `context` calls deep (`.yumconfig`, default 1):
   - *down*, level 1: the signatures of the functions in reach, each with up
     to two of its expression laws (what it promises). A function that only
     gives one of a few fixed texts shows them (`// gives: "the Brave", "the
     Wise"`), so the hole that prints its result knows what the words are.
     Every further level adds the signatures of what the level before it
     calls.
   - *up*, level 1: the lines that call the function, at most three, as
     `// called in main: n := grow(2, 3);`. They show the arguments it really
     gets and what happens to its result. Every further level adds the lines
     that call those callers. A caller that is shown whole anyway is skipped.

   One level is the default because compiled code is fixed: to call a
   function the AI needs its signature, not what it calls in turn. `context
   = 0` sends names only; 2 or more helps when prose leans on how a helper
   works.
8. **Shorten.** A long compiled line is cut to what the AI can use: a
   declaration keeps its name and type (`const chests: std.ArrayList(Loot) =
   …;`), a print keeps its first arguments. Only the prompt is shortened,
   never the output.
9. **Short replies.** Output tokens cost several times more than input, so
   the AI answers `#1`, then the code of hole 1, `#2`, and so on (`#` never
   starts a line of Zig), instead of wrapping every hole in begin and end
   markers. `#helpers NAME` and `#prelude` work the same way.

So this, as you write it:

```yum
main {
    n := grow(2, 3);       // a comment
    print(
        "plants:", n
    );
    § keep lines short
    | draw a flower
}
```

reaches the AI as:

```
main() {1
n := grow(2, 3)
print("plants:", n)
§ keep lines short
L6 | draw a flower
}1
```

and with nesting, `if x {2` ... `}2 else {2` ... `}2`, `for n {2` ... `}2`,
`match v {2` with its cases at `{3` ... `}3`.

You get braces and semicolons for comfort and freedom of layout; the AI gets
the cheapest form. Both forms hash the same, so changing the layout of your
code never regenerates anything.

## 9. `.yumconfig`


```ini
# key = value, one per line; # starts a comment
target      = zig                 # zig (default) or c: both compiled by yumc itself; other languages are written whole by the AI
main        = src/main.yum        # entry file (default src/main.yum)
out         = gen                 # output directory (default gen)
deps        = glfw, gl            # system libraries the code may use
kind        = exe                 # exe (default) or lib: a static library with a C header (9.1)
prefix      = yum_                # lib: put before every exported C name
c_headers   = board.h, hex.h      # your own C headers, for `extern` lines and prose (4.6)
c_include   = src, src/engine     # folders the headers are looked up in
c_sources   = src/hex.c           # C files compiled into the program
c_defines   = DEBUG, LEVEL=2      # macros for the C code
cc          = cc                  # target = c: the C compiler (cc, clang, `zig cc`, ...)
backend     = claude-cli          # claude-cli (default) or api
model       = claude-sonnet-5-5   # model for code generation (default: sonnet, to save tokens)
effort      = medium              # low | medium | high | xhigh | max (default medium)
first_effort = low                # effort of the first attempt at a hole; repairs use `effort`; off = always `effort`
triage      = claude-haiku-5-5    # cheap model for "is this rewording a change?"; off = always regenerate
simple      = claude-haiku-5-5    # cheap model that fills the simple prose holes; off = `model` fills them all
contradictions = stop             # stop | warn | off: cheap contradiction check before generating
max_repairs = 3                   # build-fix rounds before giving up
context = 1                       # calls of context around a function with holes (0 = names only)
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

### 9.1 A library for C programs: `kind = lib`

```
kind   = lib        # default: exe
prefix = yum_       # optional: put before every C name
```

`yumc build` then makes `zig-out/lib/lib<name>.a` (`<name>.lib` when the
target is Windows) and `zig-out/include/<name>.h`, where `<name>` is the main
file's name. No `main` is needed. A C program uses it like any library:

```sh
cc -Izig-out/include host.c zig-out/lib/librules.a -o host
```

- Every function whose parameters and return type have a C form is exported:
  numbers (`int` is `int64_t`), `float` (`double`), `bool`, `str`
  (`const char *`), enums, `extern type` pointers, and structs whose fields
  are all of those except `str`. Such structs and all enums get C's layout
  and appear in the header.
- `!void` becomes `bool`: false if it failed. Other `!T`, `?T`, lists and
  unions have no C form: the function still works from Yum, and the header
  lists it under "Not callable from C" with the reason.
- A `str` given back to C is a copy that is never freed. Globals are not
  exported: give C a function that returns them.
- `zig build -Dtarget=x86_64-windows-gnu` (or any other Zig target) builds
  the library for another system. `yumc test` still checks the laws;
  `yumc run` has nothing to run.

## 10. Commands

| Command | Does |
|---|---|
| `yumc init [dir]` | Start a project in `dir` (default: here): `.yumconfig`, a hello world in `src/main.yum` and a `.gitignore`. A file that already exists is kept, so running it twice changes nothing. |
| `yumc check [file]` | Parse and check; no AI. |
| `yumc build [file]` | Check, regenerate dirty functions, build. `--redo=NAME,...` fills the prose holes of those functions again, for when you do not like what the AI wrote (everything else is reused, so only they cost tokens). `--force` compiles everything and fills every hole again. When the generated code, the build files and the C sources and headers named in .yumconfig are the same as at the last successful build, the build tool and the laws are not started again ("the program is up to date"); `--force` and a `build = ...` command of your own always run. `--dry-run` prints the prompt instead of calling the AI. `@` lines get their Yum code first (section 5.1d); `--redo` and `--force` write that again too. |
| `yumc run [file] [-- args]` | `build`, then run the program. What follows `--` is passed to it (`main(args)`). A crash is reported as a line of the Yum source (10.1). |
| `yumc test [file]` | `build`, then run the laws as tests. |
| `yumc fix [file] [--dry-run]` | The AI fixes the crashes kept in `.yumc-errors/`, mainly in the generated code, then builds (10.3). |
| `yumc diff [file]` | Show which functions changed since the last build, line by line, and any hand edits. |
| `yumc adopt [file]` | Write `yum.lock` for an existing output file without calling the AI (marks everything clean). |
| `yumc debug [file] [-- args]` | `build`, then open the program in gdb or lldb. With `target = c` breakpoints and steps are in Yum lines (10.2). |
| `yumc fmt [file] [--check]` | Lay the file and what it imports out the usual way: four spaces per block, one more level for a statement that runs on, prose blocks indented, runs of empty lines made one, no space at line ends. Only white space changes, so nothing is compiled or sent to the AI because of it; yumc checks that the program means the same before it writes. `--check` changes nothing and fails if a file would change. |
| `yumc clean [--all]` | Delete the build output: `zig-out/`, `.zig-cache/`, and the programs, objects and libraries compiled into `out`. The generated source, `yum.lock`, `yum.fill` and the AI caches in `.yum/` stay, so the next build costs no tokens. `--all` also deletes `.yum/`. Outside a Yum project (no `.yumconfig`, `yum.lock` or `src/main.yum`) it deletes nothing; with `build = ...` it leaves that build's output alone. |
| `yumc def FILE:LINE:COL` | Where the name at that place is declared, as `path:line:col: text`. Functions, types, fields, enum values, constants, globals, parameters and locals, across imported files. No AI, no build. |
| `yumc refs FILE:LINE:COL` | Every place that name is used, in the same format (a quickfix list). A local or a parameter is only looked for in its function; words in comments, strings and prose do not count. `editor/yum.lua` binds both to `gd` and `gr` in Neovim; `editor/syntax/yum.vim` colours Yum files. |

### 10.1 When the program crashes

A program that stops by itself (an index outside a list, a division by zero,
`pop` on an empty list, a failed `assert`, an error that reaches `main`) says
where that is in the Yum source, not in the generated code:

```
the program stopped: index out of bounds: index 7, len 3
    at game.yum:2  (fn pick)
    at game.yum:18  (fn main)
```

- **zig**: yumc tags the first line of every compiled statement with its Yum
  line (`// L12` in `gen/main.zig`). `yumc run` starts the program itself and
  reads its stderr: frames in the generated code are shown as Yum lines, with
  the calls that led there, and frames inside Zig's own library are left out.
  A crash inside a `|` hole is reported at the line of its prose. The tags are
  cut from every prompt, so they cost no tokens. Started without yumc
  (`./zig-out/bin/game`), the program prints Zig's own trace.
- **c**: the checks are in the program, so it reports the line however it is
  started: `game.yum line 2: index 7 is outside a list of 3`, and for an
  error that reaches `main`, `game.yum line 16: error: can't read: save.txt`.
  What the program printed before is flushed first, so nothing is lost when
  its output goes to a file.

Every crash is also kept, as a report in `.yumc-errors/` (one file a crash:
the message, the Yum frames, and on the zig target the last lines of stderr
and a hash of the generated code). On zig `yumc run` writes it; on c the
program writes it itself, into the folder it runs in (not when the laws run).
`yumc fix` deals with them (10.3).

### 10.2 Debugging

`yumc debug [file] [-- args]` builds the program and opens it in `gdb` (or
`lldb`).

- **c**: yumc writes `gen/main.debug.c`, the generated C with a `#line` in
  front of every statement, and compiles it with `-g -O0` to `gen/main_debug`.
  The debugger then works in the Yum source: `break game.yum:12`, `next`,
  `step`, `bt`, `print hero`, `info locals`. The code of a `|` hole is at the
  line of its prose (one `next` runs the whole hole). Lists show as
  `{items, len, cap}`, optionals as `{has, value}`; a name that C already uses
  has a `_` at its end. The normal build (`gen/main`) is not touched.
- **zig**: the debugger shows `gen/main.zig`; the `// L12` at the end of a
  line is its Yum line. To step through Yum itself, build with `target = c`.

### 10.3 `yumc fix`

`yumc fix [file] [--dry-run]` sends the stored crashes to the AI and builds
the fixed program. Only for target = zig and c.

- Reports that are the same crash (the same message but for its numbers, at
  the same place) are sent once, with how often it happened. A crash that
  points nowhere into the Yum source costs nothing: it goes to
  `.yumc-errors/skipped/` unsent.
- For each crash the AI gets the message, its Yum lines, and the functions
  involved (the one that stopped and its caller): their Yum source and the
  code yumc generated for them, plus the lines that call them. Nothing else.
- The fix goes **mainly into the generated code**: into the code of a `|`
  hole, which the AI wrote and which every build keeps (a hole is matched by
  its prose). With it comes a `§` hint above that prose line in the Yum
  source, so the hole still takes care of it if it is ever written again.
  Code yumc compiled from plain Yum is written again by every build, so a bug
  there is fixed in the Yum source: the whole function, or one line (a call
  with a wrong argument, say).
- The functions it changed are compiled again without asking the triage
  model; their holes keep the fixed code, so the build costs no more tokens
  unless a `|` line itself changed.
- If the fixed program has errors or doesn't build, every file is put back as
  it was and the reports stay. Otherwise they move to `.yumc-errors/fixed/`;
  a crash that comes back after a fix is sent with a note that the earlier
  fix did not work. A crash the AI says the code can't prevent (a missing
  input file) moves to `.yumc-errors/skipped/` with its reason.
- `--dry-run` prints the prompt and sends nothing. The cost is reported.

### Missing build tools

When the compiler needs a toolchain it can't find (`zig` for the zig target,
`cargo`, `cc`, `go`, ...), it doesn't just fail. In a terminal it shows a menu:
use another target that is installed, install the missing tool (with `winget`
or `brew` when available), choose another language, or stop. A choice can be
saved as `target = ...` in `.yumconfig`. Without a terminal (CI, pipes) it
prints the same options as an error.

## 11. Not yet

Maps and dictionaries; generics; stepping through Yum lines on the zig target.
