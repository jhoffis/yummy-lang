The Yum language:

A new idea about how to program, augmenting AIs.
The syntax is C-like and cheap in tokens: `Type name(...) { }` functions, `;` ends a code
statement (so it can run over many lines), `{ }` blocks, `|` means natural language (a "hole"
the AI fills), `@` means natural language the AI writes as Yum code, which yumc then compiles itself (kept in `yum.fill`), `$name` inside prose points at exactly that variable or function (checked by the
compiler, and explained to the AI), `§` is a hint to the AI at that spot (a "by the way", not a step), `~` sets a
mood, and `explicit { }` injects real target code (like `asm {` in C and Delphi).
`<- value;` returns a value and `<-` alone returns nothing; `X` alone on a line leaves a loop and `U` starts its next round (the AI is shown `return`, `break` and `continue`).
The idea is to keep both the freedom of prompting and the ability to keep a mental model of the software in your head.
This is because regular prompting firstly disappears after you prompt but also because it doesn't explicitly directly affect the code the
prompt points to over time.
We should also take full inspiration from Bend's proofs and laws to prove that the code works as it should consistently.
And we read the filler words and noise in each file to reduce it for the AI when it prompts.
The precompiler turns what you write (braces, semicolons, comments, statements over many lines) into the
compact form the AI reads (one line per statement, braces numbered with their depth: `{2` ... `}2`), so you get comfort and the AI gets the cheapest text.
We have a compiler that checks that the syntax is proper, that it makes sense, and for filler words.
We should also utilize something like git blame or git diff to see which actual part of the code has been changed.

See [SPEC.md](SPEC.md) for the language and [examples](examples/README.md) for small programs.

## Building the compiler

The compiler, `yumc`, lives in [compiler](compiler) and needs only Zig:

```sh
zig build            # compiler/zig-out/bin/yumc (works from the repo root or from compiler/)
zig build test       # yumc's unit tests
```

Yum programs live under [examples](examples); build one with `yumc run` from its folder.

## A new project

```sh
yumc init hello      # .yumconfig, src/main.yum (hello world), .gitignore
cd hello
yumc run             # Hello, world!
```
