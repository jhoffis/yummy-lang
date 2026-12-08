# Yum examples

Each folder is a small Yum project with its own `.yumconfig`. Build and run one
with:

```sh
cd examples/loops
yumc run          # or: yumc check, yumc build, yumc test
```

| Example | Shows | AI cost to build |
|---|---|---|
| [hello](hello/hello.yum) | functions, `const`, a `for` range, `print` | none: no prose |
| [loops](loops/loops.yum) | `while`, `for x in list`, `for i in lo..hi`, `break`, `continue`, lists | none: no prose |
| [laws](laws/laws.yum) | `law`, `given`, `=>`: properties yumc tests for every input | none: no prose |
| [types](types/types.yum) | `struct`, `enum`, `union`, `match`, globals (`let`), strict typing | one `\|` line |
| [prose](prose/prose.yum) | prose next to code: `\| { }` blocks, prose conditions, `~` moods | three `\|` lines |
| [imports](imports/main.yum) | a program in three files: `import "lib/shapes.yum"`, `import mathx` | none: no prose |
| [errors](errors/errors.yum) | a deliberately broken program: run `yumc check` to see the errors | never built |
| [idea.yum](idea.yum) | the original idea: a Diablo-like 3D game in mostly prose (GLFW + OpenGL) | built from the repo root |

How the cost works: yumc compiles everything that is code to Zig itself.
Only `|` lines are left as holes for Claude to fill, all in one call, and
filled holes are reused on later builds as long as their prose doesn't change.
A program without `|` lines never reaches the AI. Every build prints what it
cost.

The folders keep their generated code (`gen/main.zig`), `build.zig` and
`yum.lock`, so you can read what yumc produced, and a fresh clone builds
without calling the AI. yumc's local cache (`.yum/`) is git-ignored.

`idea.yum` is the project in the repository root: the root `.yumconfig` has
`main = examples/idea.yum`, so build it with `yumc build` from there.
