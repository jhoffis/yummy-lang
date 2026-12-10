"""Count Claude tokens for variants of examples/prose/prose.yum.

Uses the real tokenizer through the count_tokens endpoint (free, needs a key):

    $env:ANTHROPIC_API_KEY = "sk-ant-..."
    python tools/count_tokens.py

Each variant is sent as one user message. Every call has the same fixed
overhead, so the script subtracts a one-word baseline and prints the rest.
"""
import json, os, sys, urllib.request

MODEL = os.environ.get("YUM_COUNT_MODEL", "claude-sonnet-5-5")
KEY = os.environ.get("ANTHROPIC_API_KEY")
if not KEY:
    sys.exit("set ANTHROPIC_API_KEY first")


def count(text: str) -> int:
    body = json.dumps({"model": MODEL, "messages": [{"role": "user", "content": text}]}).encode()
    req = urllib.request.Request(
        "https://api.anthropic.com/v1/messages/count_tokens",
        data=body,
        headers={"x-api-key": KEY, "anthropic-version": "2023-06-01", "content-type": "application/json"},
    )
    with urllib.request.urlopen(req) as r:
        return json.load(r)["input_tokens"]


# What yumc sends is the canonical text: no comments, filler stripped.
# So the baseline is the current file WITHOUT comments, not with them.
CURRENT = """~ tone: cozy and short

int days = | how many days the garden has been growing

u32 grow(int plants, ? weeks) {
    ? count = plants
    # ? inc = 1
    for _ in 0..weeks {
        count += inc
        days += 7
    }
    (count)
}

main {
    n = grow(2, 3)
    print("plants:", n, "days:", days)
    | {
        draw a small ascii-art flower for each of the `n` plants, side by side
        wish the gardener a good day
    }
    if | `days` is more than two weeks {
        print("Time to harvest.")
    } else {
        print("Keep watering.")
    } unless | today is saturday
}
"""

# Same program, words instead of symbols.
KEYWORDS = (
    CURRENT.replace("? count = plants", "var count = plants")
    .replace("# ? inc = 1", "const inc = 1")
    .replace("(count)", "return count")
)

# Same program, symbols from the original syntax (`<` for return).
ORIGINAL_RETURN = KEYWORDS.replace("return count", "< count")

# Indentation is not significant in Yum, so the canonical text could drop it.
FLAT = "\n".join(l.lstrip() for l in CURRENT.splitlines()) + "\n"

# `| {` block collapsed to one prose line.
ONE_PROSE = CURRENT.replace(
    "    | {\n"
    "        draw a small ascii-art flower for each of the `n` plants, side by side\n"
    "        wish the gardener a good day\n"
    "    }\n",
    "    | draw a small ascii-art flower per `n` plant, side by side; wish the gardener a good day\n",
)

# Local `inc` removed: it only holds the constant 1.
NO_INC = CURRENT.replace("    # ? inc = 1\n", "").replace("count += inc", "count += 1")

# Everything at once.
BRUTAL = "\n".join(l.lstrip() for l in NO_INC.splitlines()) + "\n"

VARIANTS = [
    ("current (no comments)", CURRENT),
    ("words: var / const / return", KEYWORDS),
    ("words: var / const / <", ORIGINAL_RETURN),
    ("no indentation", FLAT),
    ("prose block -> one line", ONE_PROSE),
    ("drop `inc`, use 1", NO_INC),
    ("no indentation + no `inc`", BRUTAL),
]

base = count("x")
ref = count(CURRENT) - base
print(f"model {MODEL}; fixed overhead {base} tokens removed\n")
print(f"{'variant':<34}{'tokens':>8}{'vs current':>12}")
for name, text in VARIANTS:
    n = count(text) - base
    print(f"{name:<34}{n:>8}{n - ref:>+12}")
