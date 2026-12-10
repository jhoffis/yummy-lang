#!/bin/sh
# Builds every example that has no open prose hole with both backends (zig and
# c), checks its laws, and compares what the two programs print. No AI calls:
# an example that would need one is skipped.
#
#   sh compiler/tests/both_targets.sh            (from the repository root)
#
# Needs yumc (zig build, in compiler/), zig and a C compiler.
set -u
root=$(cd "$(dirname "$0")/../.." && pwd)
yumc="$root/compiler/zig-out/bin/yumc"
[ -x "$yumc" ] || { echo "build yumc first: (cd compiler && zig build)"; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

for dir in "$root"/examples/*/; do
    name=$(basename "$dir")
    [ -f "$dir/.yumconfig" ] || continue
    [ "$name" = errors ] && continue
    for target in zig c; do
        copy="$work/$name-$target"
        mkdir -p "$copy"
        # the sources and the filled holes, not the build products
        (cd "$dir" && tar cf - --exclude=.zig-cache --exclude=zig-out --exclude=.yum --exclude='*.o' --exclude='*.a' .) | (cd "$copy" && tar xf -)
        own=$(sed -n 's/^target *= *\([a-z]*\).*/\1/p' "$copy/.yumconfig")
        [ -n "$own" ] || own=zig
        if [ "$own" != "$target" ]; then
            # another target: none of the generated code carries over
            rm -rf "$copy/gen" "$copy/yum.lock" "$copy/build.zig"
            sed -i.bak "s/^target *=.*/target = $target/" "$copy/.yumconfig"
            grep -q '^target' "$copy/.yumconfig" || echo "target = $target" >> "$copy/.yumconfig"
        fi
        if ! (cd "$copy" && "$yumc" build --dry-run 2>&1 | grep -q "no AI call needed"); then
            echo "skip  $name ($target): has prose that isn't filled for this target"
            rm -rf "$copy"
            continue
        fi
        if ! (cd "$copy" && "$yumc" test > build.log 2>&1); then
            echo "FAIL  $name ($target): yumc test"
            tail -n 15 "$copy/build.log"
            fail=1
            rm -rf "$copy"
            continue
        fi
        kind=$(sed -n 's/^kind *= *\([a-z]*\).*/\1/p' "$copy/.yumconfig")
        if [ "$kind" = lib ]; then
            echo "ok    $name ($target): library, laws hold"
            rm -rf "$copy"
            continue
        fi
        if [ "$target" = zig ]; then
            exe=$(find "$copy/zig-out/bin" -type f ! -name '*.pdb' | head -n 1)
        else
            exe="$copy/gen/main"
        fi
        (cd "$copy" && "$exe" > "$work/$name-$target.out" 2>&1)
        echo "ok    $name ($target)"
    done
    if [ -f "$work/$name-zig.out" ] && [ -f "$work/$name-c.out" ]; then
        # (a C program on Windows ends its lines with \r\n: that is not a difference)
        if diff -q --strip-trailing-cr "$work/$name-zig.out" "$work/$name-c.out" >/dev/null; then
            echo "same  $name: zig and c print the same"
        else
            echo "FAIL  $name: zig and c print different things"
            diff --strip-trailing-cr "$work/$name-zig.out" "$work/$name-c.out" | head -n 10
            fail=1
        fi
    fi
done
[ "$fail" = 0 ] && echo "all good" || echo "something failed"
exit "$fail"
