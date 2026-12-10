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
| [loops](loops/loops.yum) | `while`, `while {` (endless),  `for x in list`, `for i in lo..hi`, `break`, `continue`, lists, `&& || !`, `++`, bit operators, `min max abs assert` | none: no prose |
| [laws](laws/laws.yum) | `law`, `given`, `=>`: properties yumc tests for every input | none: no prose |
| [types](types/types.yum) | `struct`, `enum`, `union`, `match`, globals, strict and sized types (`u8`, `int`) | one `\|` line |
| [prose](prose/prose.yum) | prose next to code: `\| { }` and `\| ( )` blocks, prose conditions, `§` hints, statements over several lines, `~` moods | five prose holes ||` lines |
| [imports](imports/main.yum) | a program in three files: `import "lib/shapes.yum"`, `import mathx` | none: no prose |
| [files](files/files.yum) | `read_file`, `write_file`, `append_file`, `list_folder`, `make_folder`, `delete_file`, `delete_folder`, `file_exists`, and `!void main` | none: no prose |
| [lists](lists/lists.yum) | lists in code: `insert`, `remove`, `pop`, `clear`, `reverse`, `sort`, `contains`, `find`; a copy of a list never changes the original | none: no prose |
| [optionals](optionals/optionals.yum) | values that may be missing: `?T`, `null`, `orelse` (which only runs its right side when needed), `if name := maybe {`, `while name := maybe {`, a `!?T` function | none: no prose |
| [text](text/text.yum) | text in code: `a + b`, `str(x)`, `split`, `join`, `find`, `slice`, `trim`, `upper`, `replace`, `to_int`, with laws over strings | none: no prose |
| [cfrom](cfrom/cfrom.yum) | calling your own C code: `extern` functions, `extern type`, `c_headers` / `c_sources`, a law that tests a C function | none: no prose |
| [clib](clib/rules.yum) | a library for C programs: `kind = lib`, the generated `rules.h`, `host.c` that links it, a law over an enum | none: no prose |
| [ctarget](ctarget/everything.yum) | `target = c`: structs, unions, `match`, lists of lists, optionals, sized integers, globals, laws and `!T` errors, all compiled to C (`gen/main.c`) by yumc | none: no prose |
| [abc](abc/main.yum) | `import abc.yum`, `xs.len`, optional values (`?int`, `null`, `orelse`) | none: no prose |
| [errors](errors/errors.yum) | deliberately broken programs: `yumc check` shows 15 type and logic errors (`errors.yum`), `yumc check syntax.yum` the errors found while reading (`;`, `=` in a condition, missing parentheses) | never built |
| [idea.yum](idea.yum) | the original idea: a Diablo-like 3D game in mostly prose (GLFW + OpenGL) | built from the repo root |

How the cost works: yumc compiles everything that is code itself, to Zig or
(with `target = c`) to C. Any example here also builds as C: change `target`.
Only `|` lines are left as holes for Claude to fill, all in one call, and
filled holes are reused on later builds as long as their prose doesn't change.
A program without `|` lines never reaches the AI. Every build prints what it
cost.

The folders keep their generated code (`gen/main.zig`), `build.zig` and
`yum.lock`, so you can read what yumc produced, and a fresh clone builds
without calling the AI. yumc's local cache (`.yum/`) is git-ignored.

`idea.yum` is the project in the repository root: the root `.yumconfig` has
`main = examples/idea.yum`, so build it with `yumc build` from there.
