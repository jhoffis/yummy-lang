# Yum examples

Each folder is a small Yum project with its own `.yumconfig`. Build and run one
with:

```sh
cd examples/loops
yumc run          # or: yumc check, yumc build, yumc test
```

| Example | Shows | AI cost to build |
|---|---|---|
| [hello](hello/hello.yum) | functions, `::` constants, `for n`, `print`, `main(args)` (try `yumc run -- Ada Linus`) | none: no prose |
| [loops](loops/loops.yum) | `while`, `while {` (endless),  `for x in list`, `for i in lo..hi`, `X` (break), `U` (continue), lists, `&& || !`, `++`, bit operators, `min max abs assert` | none: no prose |
| [laws](laws/laws.yum) | `law`, `given`, `=>`: properties yumc tests for every input | none: no prose |
| [types](types/types.yum) | `struct`, `enum`, `union`, `match`, globals, strict and sized types (`u8`, `int`) | one `\|` line |
| [prose](prose/prose.yum) | prose next to code: `\| { }` and `\| ( )` blocks, prose conditions, `§` hints, statements over several lines, `~` moods | five prose holes ||` lines |
| [imports](imports/main.yum) | a program in three files: `import shapes: lib/shapes.yum` (used as `shapes.area`), `import: mathx.yum` | none: no prose |
| [files](files/files.yum) | `read_file`, `write_file`, `append_file`, `list_folder`, `make_folder`, `delete_file`, `delete_folder`, `file_exists`, and `!void main` | none: no prose |
| [lists](lists/lists.yum) | lists in code: `insert`, `remove`, `pop`, `clear`, `reverse`, `sort`, `contains`, `find`; a copy of a list never changes the original | none: no prose |
| [optionals](optionals/optionals.yum) | values that may be missing: `?T`, `null`, `orelse` (which only runs its right side when needed), `if name := maybe {`, `while name := maybe {`, a `!?T` function | none: no prose |
| [objects](objects/objects.yum) | `class` with methods (`self`, `obj.method()`), objects as references, `free` (one object) and `destroy` (everything it reaches, cycles too), `defer` at the end of a block, a loop turn and a `<-` | none: no prose |
| [text](text/text.yum) | text in code: `a + b`, `str(x)`, `split`, `join`, `find`, `slice`, `trim`, `upper`, `replace`, `to_int`, with laws over strings | none: no prose |
| [cfrom](cfrom/cfrom.yum) | calling your own C code: `extern` functions, `extern type`, `c_headers` / `c_sources`, a law that tests a C function | none: no prose |
| [clib](clib/rules.yum) | a library for C programs: `kind = lib`, the generated `rules.h`, `host.c` that links it, a law over an enum | none: no prose |
| [ctarget](ctarget/everything.yum) | `target = c`: structs, unions, `match`, lists of lists, optionals, sized integers, globals, laws and `!T` errors, all compiled to C (`gen/main.c`) by yumc | none: no prose |
| [abc](abc/main.yum) | `import abc: my lib/abc.yum` and `abc.first_letters(5)`, `import: xyz.yum`, `priv`, `xs.len`, optional values (`?int`, `null`, `orelse`) | none: no prose |
| [errors](errors/errors.yum) | deliberately broken programs: `yumc check` shows 15 type and logic errors (`errors.yum`), `yumc check syntax.yum` the errors found while reading (`;`, `=` in a condition, missing parentheses) | never built |
| [plain](plain/plain.yum) | prose yumc compiles itself: `$name` references, and sentences like `add $steps to $score` or `if \| $score is at least 10` that leave nothing to guess | none: ten `\|` lines, no AI |
| [fill](fill/fill.yum) | `@` lines: prose the AI writes as Yum code (a function at the top level, statements inside `main`), kept in `yum.fill` and compiled by yumc | none as committed; three `@` lines, one call, if `yum.fill` is deleted |
| [window](window/window.yum) | a system library used from prose: `deps = glfw`, and `\|` lines that open a window and run its loop (needs GLFW installed) | three `\|` lines |

How the cost works: yumc compiles everything that is code itself, to Zig or
(with `target = c`) to C. Any example here also builds as C: change `target`.
Only `|` lines are left as holes for Claude to fill, all in one call, and
filled holes are reused on later builds as long as their prose doesn't change.
A program without `|` lines never reaches the AI. Every build prints what it
cost.

The folders keep their generated code (`gen/main.zig`), `build.zig` and
`yum.lock`, so you can read what yumc produced, and a fresh clone builds
without calling the AI. yumc's local cache (`.yum/`) is git-ignored.

`window` is the exception: it has no generated code yet, so its first
`yumc build` calls the AI (and needs GLFW installed to link).
