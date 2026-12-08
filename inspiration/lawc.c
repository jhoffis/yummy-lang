// lawc - compiler and driver for .law / .proof files. Plain C + POSIX dirent.
//
//   cc -o lawc lawc.c
//   lawc check [paths]     translate, compile and run every law   (default: laws/)
//   lawc prove [paths]     prove every law for all inputs with CBMC
//   lawc emit  [paths]     print the generated C
//   lawc selftest          check that `check` accepts true laws, rejects false ones
//   lawc prove-selftest    the same for `prove`
//
//   --src DIR  --build DIR  --cc CMD  --cbmc CMD  --unwind N
//
// A path is a .law file or a directory of them. NAME.proof next to NAME.law
// is loaded with it. Everything loaded is compiled as ONE program, so order
// never matters: a law may use a type, function, lemma or macro defined
// further down or in another file.
//
// The language (statements end with ; and blocks use { }):
//
//   import "other.law";
//
//   law NAME {
//       for a, b: int;                every valid int
//       for a: int (500 samples);     500 runtime samples instead of 100
//       for a, b: u16 (all);          force exhaustive at runtime (u8/u16)
//       for buf: u8[16];              every array of 16
//       for i in 0..10;               every integer from 0 to 10
//       given a <= b;                 only cases where this is true
//       unless a == 0;                skip cases where this is true
//       let m = mid(a, b);            name a value   (let m: int = ...; also works)
//       use some_lemma(a, b);         bring in a lemma
//       m >= a and m <= b;            a claim: a comparison that must be true
//       claim is_sorted(buf);         a claim that is not a comparison
//       printf("%d\n", m);            anything else is plain C
//   }
//   In claims: and, or, not,  a => b  (implies),  a unless b  (a, or else b).
//
//   law NAME = builder(args);         LAW_BUILDER(NAME, args) from laws.h
//   lemma NAME(int x, int y) { ... }
//   valid T x: EXPR;                  what makes a T valid
//   sample T { field in lo..hi; }     how to pick a T at runtime
//   show T x: "fmt", args;            how to print a T
//
//   theorem NAME {                    true in EVERY reachable state
//       start s: T = INIT;
//       step m: M -> NEXT;            (or `step -> NEXT;`)
//       always EXPR;
//   }
//   proof NAME { EXPR; EXPR; }        invariants that make `always` inductive
//
//   macro NAME(a, e: expr) { ... }    `expr` parameters are substituted in ( )
//   each X in a, b, c { ... }         once per item
//   each i in 0..7 { ... }            once per integer (bounds computed at compile time)
//   when (COND) { ... } else { ... }  COND computed at compile time
//   $(X)                              splices in place, also inside a name: law $(T)_ok.
//                                     X is a macro/each parameter (spliced as written)
//                                     or any C expression (computed at compile time)
//   run { C code }                    runs at compile time; its output is .law source
//
// Compile-time code sees the types, constants and functions of the .law
// files and can call the project's own C code in src/.
#include <ctype.h>
#include <dirent.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------- basics ----
typedef struct { char *s; size_t n, cap; } sb_t;
typedef struct { const char *file; int line; } pos_t;
typedef struct { const char *path; char *text; int proof; } file_t;

static file_t files[512];
static int nfiles;

static void sb_add(sb_t *b, const char *f, ...) {
    va_list ap;
    va_start(ap, f); int n = vsnprintf(NULL, 0, f, ap); va_end(ap);
    if (b->n + n + 1 > b->cap) b->s = realloc(b->s, b->cap = (b->n + n + 1) * 2);
    va_start(ap, f); vsnprintf(b->s + b->n, n + 1, f, ap); va_end(ap);
    b->n += n;
}

static char *fmt(const char *f, ...) {
    va_list ap;
    va_start(ap, f); int n = vsnprintf(NULL, 0, f, ap); va_end(ap);
    char *s = malloc(n + 1);
    va_start(ap, f); vsnprintf(s, n + 1, f, ap); va_end(ap);
    return s;
}

static char *dupn(const char *s, size_t n) {
    char *d = malloc(n + 1);
    memcpy(d, s, n); d[n] = 0;
    return d;
}

static char *sdup(const char *s) { return dupn(s, strlen(s)); }

// Copy of [b, e) without surrounding whitespace.
static char *trimdup(const char *b, const char *e) {
    while (b < e && isspace((unsigned char)*b)) b++;
    while (e > b && isspace((unsigned char)e[-1])) e--;
    return dupn(b, e - b);
}

static char *trim(const char *s) { return trimdup(s, s + strlen(s)); }

// msg is "what went wrong\nhint line\nhint line".
static void die(pos_t at, const char *msg) {
    const char *nl = strchr(msg, '\n');
    fprintf(stderr, "\n%s:%d: error: %.*s\n", at.file ? at.file : "lawc", at.line,
            nl ? (int)(nl - msg) : (int)strlen(msg), msg);
    for (int i = 0; i < nfiles && at.file; i++) {
        if (strcmp(files[i].path, at.file)) continue;
        const char *p = files[i].text;
        for (int l = 1; l < at.line && p; l++) { p = strchr(p, '\n'); if (p) p++; }
        if (p) fprintf(stderr, "  %4d | %.*s\n", at.line, (int)strcspn(p, "\n"), p);
    }
    for (int first = 1; nl; first = 0) {
        const char *e = strchr(++nl, '\n');
        fprintf(stderr, "  %s %.*s\n", first ? "hint:" : "     ", e ? (int)(e - nl) : (int)strlen(nl), nl);
        nl = e;
    }
    fputc('\n', stderr);
    exit(1);
}

static char *read_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    sb_t b = {0};
    sb_add(&b, "%s", "");
    for (int c; (c = fgetc(f)) != EOF;) if (c != '\r') sb_add(&b, "%c", c);
    fclose(f);
    return b.s;
}

static int exists(const char *path) { FILE *f = fopen(path, "rb"); if (f) fclose(f); return f != NULL; }

// --------------------------------------------------------------- scanner ----
static pos_t cur;  // where the scanner is, for its own errors

static int isid(int c) { return isalnum((unsigned char)c) || c == '_'; }
static size_t idlen(const char *p) { size_t n = 0; while (isid(p[n])) n++; return n; }
static int word_is(const char *p, const char *w) { size_t n = strlen(w); return !strncmp(p, w, n) && !isid(p[n]); }
static int lines_in(const char *a, const char *b) { int n = 0; for (; a < b; a++) n += *a == '\n'; return n; }

// Skips a string/char literal starting at p; returns the char after it.
static const char *skip_lit(const char *p) {
    char q = *p++;
    while (*p && *p != q) p += (*p == '\\' && p[1]) ? 2 : 1;
    return *p ? p + 1 : p;
}

// Skips whitespace and comments.
static const char *skipc(const char *p) {
    for (;;) {
        while (isspace((unsigned char)*p)) p++;
        if (p[0] == '/' && p[1] == '/') p += strcspn(p, "\n");
        else if (p[0] == '/' && p[1] == '*') { const char *e = strstr(p + 2, "*/"); p = e ? e + 2 : p + strlen(p); }
        else return p;
    }
}

static int at_comment(const char *p) { return p[0] == '/' && (p[1] == '/' || p[1] == '*'); }

// p is at ( [ or {. Returns the char after the matching closer.
static const char *skip_group(const char *p) {
    char o = *p, c = o == '(' ? ')' : o == '[' ? ']' : '}';
    int d = 0;
    while (*p) {
        if (*p == '"' || *p == '\'') { p = skip_lit(p); continue; }
        if (at_comment(p)) { p = skipc(p); continue; }
        if (*p == o) d++;
        else if (*p == c && --d == 0) return p + 1;
        p++;
    }
    die(cur, fmt("this %c is never closed\nadd the matching %c", o, c));
    return p;
}

// First `ch` at nesting depth 0 from p, or NULL if the enclosing block ends first.
static const char *find_top(const char *p, char ch) {
    while (*p) {
        if (*p == '"' || *p == '\'') { p = skip_lit(p); continue; }
        if (at_comment(p)) { p = skipc(p); continue; }
        if (*p == ch) return p;
        if (*p == '(' || *p == '[' || *p == '{') { p = skip_group(p); continue; }
        if (*p == ')' || *p == ']' || *p == '}') return NULL;
        p++;
    }
    return NULL;
}

// Splits on top-level commas, in place.
static int split(char *s, char **out, int max, pos_t at) {
    int n = 0;
    if (!*skipc(s)) return 0;
    for (char *start = s;;) {
        const char *c = find_top(start, ',');
        if (n == max) die(at, fmt("more than %d comma-separated items", max));
        out[n++] = c ? trimdup(start, c) : trim(start);
        if (!c) break;
        start = (char *)c + 1;
    }
    return n;
}

// C string literal body for s.
static char *esc(const char *s) {
    sb_t b = {0};
    sb_add(&b, "%s", "");
    for (; *s; s++)
        if (*s == '\n') sb_add(&b, " ");
        else sb_add(&b, *s == '"' || *s == '\\' ? "\\%c" : "%c", *s);
    return b.s;
}

// --------------------------------------------------------------- options ----
static const char *cc = "cc", *cflags = "-std=c11 -O2 -Wall -Wextra", *cbmc = "cbmc";
static const char *srcdir = "src", *build = "build", *rtdir = ".", *self = "lawc";
static int unwind = 65;
static sb_t incs;  // -I flags

static int sh(const char *cmd) { fflush(stdout); return system(cmd); }

// .c files in srcdir except main.c, sorted.
static int cmp_str(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }
static int list_dir(const char *dir, const char *ext, char **out, int max) {
    int n = 0;
    DIR *d = opendir(dir);
    if (!d) return 0;
    for (struct dirent *e; (e = readdir(d));) {
        size_t l = strlen(e->d_name), x = strlen(ext);
        if (l <= x || strcmp(e->d_name + l - x, ext) || n == max) continue;
        out[n++] = fmt("%s/%s", dir, e->d_name);
    }
    closedir(d);
    qsort(out, n, sizeof *out, cmp_str);
    return n;
}

static char *src_files(void) {
    char *v[512];
    int n = list_dir(srcdir, ".c", v, 512);
    sb_t b = {0};
    sb_add(&b, "%s", "");
    for (int i = 0; i < n; i++) {
        const char *base = strrchr(v[i], '/');
        if (strcmp(base ? base + 1 : v[i], "main.c")) sb_add(&b, " %s", v[i]);
    }
    return b.s;
}

// ---------------------------------------------------------------- macros ----
typedef struct { char *name, *pn[16]; int pk[16], np; char *body; pos_t at; } macro_t;
static macro_t macros[256];
static int nmacros;

static macro_t *find_macro(const char *p) {
    size_t n = idlen(p);
    for (int i = 0; n && i < nmacros; i++)
        if (strlen(macros[i].name) == n && !strncmp(p, macros[i].name, n)) return &macros[i];
    return NULL;
}

// Replaces whole identifiers names[i] by vals[i]. kinds[i] != 0 wraps the
// value in ( ) so an expression argument keeps its meaning.
static char *subst(const char *p, int n, char **names, char **vals, const int *kinds) {
    sb_t b = {0};
    int pasted = 0;
    sb_add(&b, "%s", "");
    while (*p) {
        if (*p == '"' || *p == '\'') {
            const char *e = skip_lit(p);
            sb_add(&b, "%.*s", (int)(e - p), p); p = e; pasted = 0;
        } else if (isdigit((unsigned char)*p)) {
            while (isid(*p)) sb_add(&b, "%c", *p++);
            pasted = 0;
        } else if (isid(*p)) {
            size_t l = idlen(p);
            int i = 0;
            while (i < n && (strlen(names[i]) != l || strncmp(names[i], p, l))) i++;
            const char *after = p + l;
            while (*after == ' ') after++;
            int paste = pasted || (after[0] == '#' && after[1] == '#');
            if (i == n) sb_add(&b, "%.*s", (int)l, p);
            else if (kinds && kinds[i] && !paste) sb_add(&b, "(%s)", vals[i]);
            else sb_add(&b, "%s", vals[i]);
            p += l; pasted = 0;
        } else if (p[0] == '$' && p[1] == '(') {
            // $(param) splices the argument as written, so it can sit inside a name
            const char *q = p + 2;
            while (*q == ' ') q++;
            size_t l = idlen(q);
            const char *e = q + l;
            while (*e == ' ') e++;
            int i = 0;
            while (i < n && (strlen(names[i]) != l || strncmp(names[i], q, l))) i++;
            if (l && *e == ')' && i < n) { sb_add(&b, "%s", vals[i]); p = e + 1; }
            else { sb_add(&b, "$("); p += 2; }
            pasted = 0;
        } else if (p[0] == '#' && p[1] == '#') {
            while (b.n && b.s[b.n - 1] == ' ') b.s[--b.n] = 0;
            p += 2;
            while (*p == ' ') p++;
            pasted = 1;
        } else { sb_add(&b, "%c", *p++); pasted = 0; }
    }
    return b.s;
}

// ----------------------------------------------- compile-time execution ----
static sb_t ct_pre;        // C that compile-time code can see
static char *ct_objs;      // src/ compiled once, so compile-time code can call it
static struct { char *expr; long long v; } ct_cache[1024];
static int nct;

static void ct_prepare(void) {
    if (ct_objs) return;
    sh(fmt("mkdir -p %s", build));
    sb_t objs = {0};
    sb_add(&objs, "%s", "");
    int i = 0;
    for (char *f = strtok(src_files(), " "); f; f = strtok(NULL, " "), i++) {
        char *one = fmt("%s/ct_src_%d.o", build, i);
        if (sh(fmt("%s -w %s -c %s -o %s", cc, incs.s ? incs.s : "", f, one)))
            die((pos_t){f, 1}, "this source file does not compile, so compile-time code cannot use it\nthe compiler's message is above");
        sb_add(&objs, " %s", one);
    }
    ct_objs = objs.s;
}

static char *ct_program(const char *body, pos_t at, const char *what) {
    ct_prepare();
    char *c = fmt("%s/ct.c", build), *bin = fmt("%s/ct.bin", build), *out = fmt("%s/ct.out", build);
    FILE *f = fopen(c, "w");
    if (!f) die(at, fmt("cannot write %s", c));
    fprintf(f, "#include \"laws.h\"\n#include <string.h>\n%s\nint main(void) {\n#line %d \"%s\"\n%s\nreturn 0; }\n",
            ct_pre.s ? ct_pre.s : "", at.line, at.file, body);
    fclose(f);
    if (sh(fmt("%s -w %s -o %s %s %s", cc, incs.s ? incs.s : "", bin, c, ct_objs)))
        die(at, fmt("%s does not compile\nthe C compiler's message is just above\n"
                    "compile-time code is plain C; it can use the types, constants and functions\n"
                    "written in the .law files and in %s/", what, srcdir));
    if (sh(fmt("%s > %s", bin, out))) die(at, fmt("%s crashed or returned non-zero while running", what));
    char *r = read_file(out);
    return r ? r : sdup("");
}

static long long ct_eval(const char *expr, pos_t at) {
    for (int i = 0; i < nct; i++) if (!strcmp(ct_cache[i].expr, expr)) return ct_cache[i].v;
    char *r = ct_program(fmt("printf(\"%%lld\\n\", (long long)(%s));", expr), at,
                         fmt("the compile-time expression `%s`", expr));
    long long v = strtoll(r, NULL, 10);
    if (nct < 1024) { ct_cache[nct].expr = sdup(expr); ct_cache[nct++].v = v; }
    return v;
}

// Replaces every $(EXPR) by its value.
static char *splice(const char *t, pos_t at) {
    if (!strstr(t, "$(")) return (char *)t;
    sb_t b = {0};
    sb_add(&b, "%s", "");
    while (*t) {
        if (*t == '"' || *t == '\'') { const char *e = skip_lit(t); sb_add(&b, "%.*s", (int)(e - t), t); t = e; }
        else if (t[0] == '$' && t[1] == '(') {
            cur = at;
            const char *e = skip_group(t + 1);
            sb_add(&b, "%lld", ct_eval(trimdup(t + 2, e - 1), at));
            t = e;
        } else sb_add(&b, "%c", *t++);
    }
    return b.s;
}

// ----------------------------------------------------------------- items ----
enum { I_PREPROC, I_TYPE, I_DECL, I_FUNC, I_IMPORT, I_LAW, I_LEMMA, I_THEOREM, I_PROOF,
       I_VALID, I_SHOW, I_SAMPLE, I_MACRO, I_EACH, I_WHEN, I_RUN, I_CALL };
typedef struct { int k; pos_t at; char *text; int fixed, proof; } item_t;
typedef struct { item_t *v; int n, cap; } items_t;

static void add_item(items_t *l, item_t it) {
    if (l->n == l->cap) l->v = realloc(l->v, (l->cap = l->cap ? l->cap * 2 : 64) * sizeof *l->v);
    l->v[l->n++] = it;
}

static pos_t pos_in(const char *text, const char *p, pos_t base, int fixed) {
    return fixed ? base : (pos_t){base.file, base.line + lines_in(text, p)};
}

// p is after a block keyword and name; expects { and returns the char after its }.
static const char *block(const char *p, pos_t at, const char *what) {
    p = skipc(p);
    if (*p != '{') die(at, fmt("expected { to open the %s\nwrite: %s ... {\n           ...\n       }", what, what));
    cur = at;
    return skip_group(p);
}

static const char *semi(const char *p, pos_t at, const char *what) {
    cur = at;
    const char *e = find_top(p, ';');
    if (!e) die(at, fmt("this %s is missing its ;\nevery statement ends with ;", what));
    return e + 1;
}

// Splits source text into top-level items.
static void parse_items(const char *text, pos_t base, int fixed, int proof, items_t *out) {
    const char *p = text;
    for (;;) {
        p = skipc(p);
        if (!*p) break;
        pos_t at = pos_in(text, p, base, fixed);
        const char *s = p, *q;
        int k;
        cur = at;
        size_t l = idlen(p);
        q = skipc(p + l);
        if (*p == '#') {
            // one directive, or a whole #if ... #endif group kept together
            for (int d = 0;;) {
                const char *w = p + 1;
                while (*w == ' ' || *w == '\t') w++;
                if (!strncmp(w, "if", 2)) d++;
                else if (!strncmp(w, "endif", 5)) d--;
                while (*p && *p != '\n') { if (*p == '\\' && p[1] == '\n') p++; p++; }
                if (d <= 0) break;
                while (*p) {
                    if (*p == '\n') {
                        const char *n = p + 1;
                        while (*n == ' ' || *n == '\t') n++;
                        if (*n == '#') { p = n; break; }
                    }
                    p++;
                }
                if (!*p) break;
            }
            k = I_PREPROC;
        } else if (word_is(p, "import")) { p = semi(p, at, "import"); k = I_IMPORT; }
        else if (word_is(p, "law") && (isid(*q) || (q[0] == '$' && q[1] == '('))) {
            for (;;) {  // the name may contain $(...) pieces
                q += idlen(q);
                if (q[0] == '$' && q[1] == '(') q = skip_group(q + 1); else break;
            }
            q = skipc(q);
            p = *q == '=' ? semi(q, at, "law") : block(q, at, "law");
            k = I_LAW;
        } else if (word_is(p, "lemma") && isid(*q)) {
            q = skipc(q + idlen(q));
            if (*q != '(') die(at, "a lemma needs parameters\nwrite: lemma NAME(int x, int y) {");
            p = block(skip_group(q), at, "lemma");
            k = I_LEMMA;
        } else if ((word_is(p, "theorem") || word_is(p, "proof") || word_is(p, "sample")) && isid(*q)) {
            k = *p == 't' ? I_THEOREM : *p == 'p' ? I_PROOF : I_SAMPLE;
            p = block(q + idlen(q), at, k == I_THEOREM ? "theorem" : k == I_PROOF ? "proof" : "sample");
        } else if ((word_is(p, "valid") || word_is(p, "show")) && isid(*q)) {
            k = *p == 'v' ? I_VALID : I_SHOW;
            p = semi(p, at, k == I_VALID ? "valid rule" : "show rule");
        } else if (word_is(p, "macro") && isid(*q)) {
            q = skipc(q + idlen(q));
            if (*q != '(') die(at, "a macro needs a parameter list\nwrite: macro NAME(a, b) {   (use () for none)");
            p = block(skip_group(q), at, "macro");
            k = I_MACRO;
        } else if (word_is(p, "each") && isid(*q)) {
            const char *b = find_top(q, '{');
            if (!b) die(at, "an each needs a block\nwrite: each T in u8, u16, u32 {\n           ...\n       }");
            p = skip_group(b);
            k = I_EACH;
        } else if (word_is(p, "when") && *q == '(') {
            p = block(skip_group(q), at, "when");
            q = skipc(p);
            if (word_is(q, "else")) p = block(q + 4, at, "else");
            k = I_WHEN;
        } else if (word_is(p, "run") && *q == '{') { p = skip_group(q); k = I_RUN; }
        else if (find_macro(p) && *q == '(') {
            p = skip_group(q);
            q = skipc(p);
            if (*q == ';') p = q + 1;
            k = I_CALL;
        } else {
            // plain C: a declaration ends at ; and a function at the } of its body
            char last = 0;
            k = word_is(p, "typedef") ? I_TYPE : I_DECL;
            if (word_is(p, "struct") || word_is(p, "union") || word_is(p, "enum")) {
                const char *n = skipc(q + idlen(q));
                if (*n == '{' || *n == ';' || *q == '{') k = I_TYPE;
            }
            for (;;) {
                if (at_comment(p) || isspace((unsigned char)*p)) { p = skipc(p); continue; }
                if (!*p) die(at, "this declaration never ends\nadd the missing ;\n(every statement, including valid, show, import and macro calls, ends with ;)");
                if (*p == '}' || *p == ')' || *p == ']') die(pos_in(text, p, base, fixed), fmt("unexpected %c\nit closes nothing: a { or ( is missing earlier, or this one is extra", *p));
                if (*p == '"' || *p == '\'') { p = skip_lit(p); last = '"'; continue; }
                if (*p == '(' || *p == '[') { last = *p == '(' ? ')' : ']'; p = skip_group(p); continue; }
                if (*p == '{') {
                    int fn = last == ')';
                    p = skip_group(p);
                    last = '}';
                    if (fn) { k = I_FUNC; break; }
                    continue;
                }
                if (*p == ';') { p++; break; }
                last = *p++;
            }
        }
        add_item(out, (item_t){k, at, dupn(s, p - s), fixed, proof});
    }
}

// ------------------------------------------------------------- the program ----
typedef struct {
    char *name;
    int has_valid, has_sample, has_show;
    char *vx, *vexpr, *sbody, *shx, *shfmt;
    pos_t vat, sat, shat;
    int sfixed;
    sb_t sample;  // translated sample body
} type_t;

typedef struct {
    char *name, *params, *pn[16], *pt[16], *body, *uses[32];
    int np, nuses, fixed, mark;
    pos_t at, bat;
    sb_t out;
} lemma_t;

typedef struct {
    char *name, *body, *builder;
    int fixed;
    pos_t at, bat;
    sb_t out;
} law_t;

typedef struct {
    char *name, *T, *s, *init, *M, *m, *step, *body, *pbody;
    struct { char *e, *text; pos_t at; int inv; } c[48];
    int nc, fixed, pfixed, has_proof;
    pos_t at, bat, pat, pbat;
} theorem_t;

static type_t types[128];
static lemma_t lemmas[256];
static law_t laws[1024];
static theorem_t theorems[128];
static int ntypes, nlemmas, nlaws, ntheorems;
static items_t c_pre, c_types, c_decls, c_funcs;   // plain C, by kind
static items_t filetop;                            // items exactly as written, for compile-time code

static type_t *type_of(const char *name, int create, pos_t at) {
    for (int i = 0; i < ntypes; i++) if (!strcmp(types[i].name, name)) return &types[i];
    if (!create) return NULL;
    if (ntypes == 128) die(at, "more than 128 declared types");
    types[ntypes].name = sdup(name);
    return &types[ntypes++];
}

static lemma_t *lemma_of(const char *name) {
    for (int i = 0; i < nlemmas; i++) if (!strcmp(lemmas[i].name, name)) return &lemmas[i];
    return NULL;
}

static theorem_t *theorem_of(const char *name) {
    for (int i = 0; i < ntheorems; i++) if (!strcmp(theorems[i].name, name)) return &theorems[i];
    return NULL;
}

static void name_taken(const char *name, pos_t at) {
    for (int i = 0; i < nlaws; i++)
        if (!strcmp(laws[i].name, name)) die(at, fmt("there is already a law named `%s` (%s:%d)\nlaw names must be unique across all files", name, laws[i].at.file, laws[i].at.line));
    for (int i = 0; i < ntheorems; i++) {
        const char *t = theorems[i].name;
        if (!strcmp(t, name) || !strcmp(fmt("%s_init", t), name) || !strcmp(fmt("%s_step", t), name))
            die(at, fmt("the name `%s` is already used by theorem `%s` (%s:%d)", name, t, theorems[i].at.file, theorems[i].at.line));
    }
}

static char *ident(const char **p, pos_t at, const char *what) {
    *p = skipc(*p);
    size_t l = idlen(*p);
    if (!l) die(at, fmt("expected %s here, found `%.20s`", what, **p ? *p : "the end"));
    char *r = dupn(*p, l);
    *p = skipc(*p + l);
    return r;
}

// --- expansion: each / when / run / macro call -> source text chunks ---
typedef struct { char *text; pos_t at; int fixed; } chunk_t;
static int depth;

static int expand(const item_t *it, chunk_t *out, int max) {
    const char *p = it->text;
    pos_t at = it->at;
    int n = 0;
    if (++depth > 64) die(at, "macros nest more than 64 deep\na macro is probably calling itself through another macro");
    cur = at;
    if (it->k == I_EACH) {
        p += 4;
        char *x = ident(&p, at, "a name"), *items[256];
        if (!word_is(p, "in")) die(at, "an each needs a list\nwrite: each T in u8, u16, u32 {\n   or: each i in 0..7 {");
        const char *b = find_top(p, '{');
        char *list = trimdup(p + 2, b);
        const char *dots = strstr(list, "..");
        int ni;
        if (dots && !find_top(list, ',')) {
            long long lo = ct_eval(trimdup(list, dots), at), hi = ct_eval(trim(dots + 2), at);
            if (hi - lo >= 256) die(at, fmt("this each would repeat %lld times; the limit is 256", hi - lo + 1));
            for (ni = 0; lo + ni <= hi; ni++) items[ni] = fmt("%lld", lo + ni);
        } else ni = split(list, items, 256, at);
        if (!ni) die(at, "this each has nothing to repeat over\nwrite: each T in u8, u16, u32 {");
        const char *e = skip_group(b);
        char *body = dupn(b + 1, e - b - 2);
        pos_t bat = pos_in(it->text, b + 1, at, it->fixed);
        for (int i = 0; i < ni && n < max; i++)
            out[n++] = (chunk_t){subst(body, 1, &x, &items[i], NULL), bat, it->fixed};
    } else if (it->k == I_WHEN) {
        p = skipc(p + 4);
        const char *e = skip_group(p);
        long long v = ct_eval(trimdup(p + 1, e - 1), at);
        const char *b = skipc(e), *be = skip_group(b), *q = skipc(be);
        if (v) out[n++] = (chunk_t){dupn(b + 1, be - b - 2), pos_in(it->text, b + 1, at, it->fixed), it->fixed};
        else if (word_is(q, "else")) {
            b = skipc(q + 4); be = skip_group(b);
            out[n++] = (chunk_t){dupn(b + 1, be - b - 2), pos_in(it->text, b + 1, at, it->fixed), it->fixed};
        }
    } else if (it->k == I_RUN) {
        const char *b = skipc(p + 3), *e = skip_group(b);
        char *r = ct_program(dupn(b + 1, e - b - 2), pos_in(it->text, b + 1, at, it->fixed), "the code in this run block");
        if (!*skipc(r)) die(at, "this run block printed nothing\nprintf() the .law source you want generated");
        out[n++] = (chunk_t){r, at, 1};
    } else {
        macro_t *m = find_macro(p);
        const char *o = skipc(p + idlen(p)), *e = skip_group(o);
        char *args[16];
        int na = split(dupn(o + 1, e - o - 2), args, 16, at);
        if (na != m->np) die(at, fmt("macro `%s` takes %d argument%s, but this call gives %d\nit is defined at %s:%d",
                                     m->name, m->np, m->np == 1 ? "" : "s", na, m->at.file, m->at.line));
        out[n++] = (chunk_t){subst(m->body, m->np, m->pn, args, m->pk), at, 1};
    }
    return n;
}

static void define_macro(const item_t *it) {
    const char *p = it->text + 5;
    if (nmacros == 256) die(it->at, "more than 256 macros");
    macro_t *m = &macros[nmacros];
    m->name = ident(&p, it->at, "the macro's name");
    for (int i = 0; i < nmacros; i++)
        if (!strcmp(macros[i].name, m->name)) die(it->at, fmt("there is already a macro named `%s` (%s:%d)", m->name, macros[i].at.file, macros[i].at.line));
    cur = it->at;
    const char *e = skip_group(p);
    char *ps[16];
    m->np = split(dupn(p + 1, e - p - 2), ps, 16, it->at);
    for (int i = 0; i < m->np; i++) {
        char *colon = strchr(ps[i], ':');
        m->pk[i] = 0;
        if (colon) {
            char *kind = trim(colon + 1);
            *colon = 0;
            if (!strcmp(kind, "expr")) m->pk[i] = 1;
            else if (strcmp(kind, "type") && strcmp(kind, "name"))
                die(it->at, fmt("`%s` is not a parameter kind\nthe kinds are: expr (substituted inside parentheses), type, name", kind));
        }
        m->pn[i] = trim(ps[i]);
        if (!*m->pn[i] || idlen(m->pn[i]) != strlen(m->pn[i])) die(it->at, fmt("`%s` is not a parameter name", ps[i]));
    }
    const char *b = skipc(e), *be = skip_group(b);
    m->body = dupn(b + 1, be - b - 2);
    m->at = it->at;
    nmacros++;
}

// --- registering what the files declare (bodies are translated later) ---
static void collect(const item_t *it) {
    const char *p = it->text;
    pos_t at = it->at;
    if (it->proof && it->k != I_PROOF && it->k != I_LEMMA)
        die(at, "a .proof file may only hold `proof` and `lemma` blocks\n"
                "everything else belongs in the .law file, so that editing a proof\ncan never change what is being proved");
    switch (it->k) {
    case I_PREPROC: add_item(&c_pre, *it); break;
    case I_TYPE: case I_DECL: case I_FUNC: {
        item_t c = *it;
        c.text = splice(c.text, at);
        add_item(it->k == I_TYPE ? &c_types : it->k == I_DECL ? &c_decls : &c_funcs, c);
        break;
    }
    case I_IMPORT: case I_MACRO: break;
    case I_EACH: case I_WHEN: case I_RUN: case I_CALL: {
        chunk_t ch[256];
        int n = expand(it, ch, 256);
        for (int i = 0; i < n; i++) {
            items_t sub = {0};
            parse_items(ch[i].text, ch[i].at, ch[i].fixed, it->proof, &sub);
            for (int j = 0; j < sub.n; j++) {
                if (sub.v[j].k == I_MACRO || sub.v[j].k == I_IMPORT)
                    die(sub.v[j].at, "macros and imports cannot be generated by other macros\nwrite them at the top level of a .law file");
                collect(&sub.v[j]);
            }
        }
        depth--;
        break;
    }
    case I_LAW: {
        const char *b = find_top(p, '{'), *eq = find_top(p, '=');
        char *head = splice(dupn(p, (b && (!eq || b < eq) ? b : eq) - p), at);
        const char *h = head + 3;
        char *name = ident(&h, at, "the law's name");
        if (*h) die(at, fmt("unexpected `%s` after the law's name\nwrite: law %s {\n   or: law %s = builder(args);", h, name, name));
        name_taken(name, at);
        if (nlaws == 1024) die(at, "more than 1024 laws");
        law_t *l = &laws[nlaws++];
        l->name = name; l->at = at; l->fixed = it->fixed;
        if (b && (!eq || b < eq)) { l->body = dupn(b + 1, strlen(b) - 2); l->bat = pos_in(p, b + 1, at, it->fixed); }
        else l->builder = splice(trimdup(eq + 1, p + strlen(p) - 1), at);
        break;
    }
    case I_LEMMA: {
        p += 5;
        char *name = ident(&p, at, "the lemma's name");
        if (lemma_of(name)) die(at, fmt("there is already a lemma named `%s` (%s:%d)", name, lemma_of(name)->at.file, lemma_of(name)->at.line));
        if (nlemmas == 256) die(at, "more than 256 lemmas");
        lemma_t *l = &lemmas[nlemmas++];
        cur = at;
        const char *e = skip_group(p), *b = skipc(e);
        l->name = name; l->at = at; l->fixed = it->fixed;
        l->params = trimdup(p + 1, e - 1);
        char *ps[16];
        l->np = !strcmp(l->params, "void") ? 0 : split(sdup(l->params), ps, 16, at);
        for (int i = 0; i < l->np; i++) {  // parameter name = last identifier
            char *last = NULL;
            for (char *c = ps[i]; *c;) {
                if (isid(*c)) { if (!isdigit((unsigned char)*c)) last = c; c += idlen(c); } else c++;
            }
            if (!last || last == ps[i]) die(at, fmt("parameter `%s` needs a type and a name\nlemma parameters are written like C: int x, range_t r", ps[i]));
            l->pn[i] = dupn(last, idlen(last));
            l->pt[i] = trimdup(ps[i], last);
        }
        l->body = dupn(b + 1, strlen(b) - 2);
        l->bat = pos_in(it->text, b + 1, at, it->fixed);
        break;
    }
    case I_THEOREM: case I_PROOF: {
        int proof = it->k == I_PROOF;
        p += proof ? 5 : 7;
        char *name = ident(&p, at, "a theorem name");
        const char *b = p;
        theorem_t *t = theorem_of(name);
        if (!proof) {
            if (t && t->body) die(at, fmt("there is already a theorem named `%s` (%s:%d)", name, t->at.file, t->at.line));
            name_taken(name, at); name_taken(fmt("%s_init", name), at); name_taken(fmt("%s_step", name), at);
        }
        if (!t) {
            if (ntheorems == 128) die(at, "more than 128 theorems");
            t = &theorems[ntheorems++];
            t->name = name;
        }
        if (proof) {
            if (t->has_proof) die(at, fmt("theorem `%s` already has a proof (%s:%d)\nput all its invariants in one proof block", name, t->pat.file, t->pat.line));
            t->has_proof = 1; t->pat = at; t->pfixed = it->fixed;
            t->pbody = dupn(b + 1, strlen(b) - 2); t->pbat = pos_in(it->text, b + 1, at, it->fixed);
        } else {
            t->at = at; t->fixed = it->fixed;
            t->body = dupn(b + 1, strlen(b) - 2); t->bat = pos_in(it->text, b + 1, at, it->fixed);
        }
        break;
    }
    case I_VALID: case I_SHOW: {
        int show = it->k == I_SHOW;
        char *s = splice(dupn(p, strlen(p) - 1), at);
        const char *h = s + (show ? 4 : 5);
        char *t = ident(&h, at, "a type"), *x = ident(&h, at, "a name for the value");
        if (*h != ':') die(at, show ? fmt("expected `:` and a printf format\nwrite: show %s %s: \"[%%d, %%d]\", %s.lo, %s.hi;", t, x, x, x)
                                    : fmt("expected `:` and the condition\nwrite: valid %s %s: <condition on %s>;", t, x, x));
        char *rest = trim(h + 1);
        if (!*rest) die(at, "the part after `:` is missing");
        type_t *ty = type_of(t, 1, at);
        if (show) {
            if (ty->has_show) die(at, fmt("`%s` already has a show rule (%s:%d)", t, ty->shat.file, ty->shat.line));
            if (*rest != '"') die(at, fmt("a show rule starts with a printf format in quotes\nwrite: show %s %s: \"[%%d, %%d]\", %s.lo, %s.hi;", t, x, x, x));
            ty->has_show = 1; ty->shx = x; ty->shfmt = rest; ty->shat = at;
        } else {
            if (ty->has_valid) die(at, fmt("`%s` already has a valid rule (%s:%d)\ncombine them with `and`", t, ty->vat.file, ty->vat.line));
            ty->has_valid = 1; ty->vx = x; ty->vexpr = rest; ty->vat = at;
        }
        break;
    }
    case I_SAMPLE: {
        p += 6;
        char *t = ident(&p, at, "a type");
        type_t *ty = type_of(t, 1, at);
        if (ty->has_sample) die(at, fmt("`%s` already has a sample block (%s:%d)", t, ty->sat.file, ty->sat.line));
        ty->has_sample = 1; ty->sat = pos_in(it->text, p + 1, at, it->fixed); ty->sfixed = it->fixed;
        ty->sbody = dupn(p + 1, strlen(p) - 2);
        break;
    }
    }
}

// ----------------------------------------------------------- expressions ----
// and / or / not,  a => b,  a unless b.
static char *sugar(const char *e) {
    sb_t b = {0};
    sb_add(&b, "%s", "");
    for (const char *p = e; *p;) {
        if (*p == '"' || *p == '\'') { const char *q = skip_lit(p); sb_add(&b, "%.*s", (int)(q - p), p); p = q; }
        else if (isid(*p)) {
            size_t n = idlen(p);
            if (n == 3 && !strncmp(p, "and", 3)) sb_add(&b, "&&");
            else if (n == 2 && !strncmp(p, "or", 2)) sb_add(&b, "||");
            else if (n == 3 && !strncmp(p, "not", 3)) sb_add(&b, "!");
            else sb_add(&b, "%.*s", (int)n, p);
            p += n;
        } else sb_add(&b, "%c", *p++);
    }
    int d = 0;
    char *imp = NULL;
    for (char *p = b.s; *p; p++) {
        if (*p == '"' || *p == '\'') { p = (char *)skip_lit(p) - 1; continue; }
        if (*p == '(' || *p == '[' || *p == '{') d++;
        if (*p == ')' || *p == ']' || *p == '}') d--;
        if (d) continue;
        if (isid(*p) && (p == b.s || !isid(p[-1]))) {
            if (word_is(p, "unless")) { *p = 0; return fmt("(%s) || (%s)", sugar(p + 6), sugar(b.s)); }
            p += idlen(p) - 1;
        } else if (!imp && p[0] == '=' && p[1] == '>' && p > b.s && !strchr("=<>!", p[-1])) imp = p;
    }
    if (imp) { *imp = 0; return fmt("!(%s) || (%s)", trim(b.s), sugar(imp + 2)); }
    return trim(b.s);
}

// Does this statement compare (so it is a claim) or assign (so it is C)?
static void scan_ops(const char *p, int *cmp, int *assign) {
    int d = 0;
    *cmp = *assign = 0;
    for (const char *c = p; *c; c++) {
        if (*c == '"' || *c == '\'') { c = skip_lit(c) - 1; continue; }
        if (*c == '(' || *c == '[' || *c == '{') d++;
        if (*c == ')' || *c == ']' || *c == '}') d--;
        if (d) continue;
        if (isid(*c) && (c == p || !isid(c[-1]))) {
            if (word_is(c, "and") || word_is(c, "or") || word_is(c, "not") || word_is(c, "unless")) *cmp = 1;
            c += idlen(c) - 1;
        } else if ((c[0] == '=' || c[0] == '!' || c[0] == '<' || c[0] == '>') && c[1] == '=') { *cmp = 1; c++; }
        else if (c[0] == '=' && c[1] == '>') { *cmp = 1; c++; }
        else if ((c[0] == '&' && c[1] == '&') || (c[0] == '|' && c[1] == '|')) { *cmp = 1; c++; }
        else if ((c[0] == '<' && c[1] == '<') || (c[0] == '>' && c[1] == '>') || (c[0] == '-' && c[1] == '>')) {
            c++;
            if (c[1] == '=') { *assign = 1; c++; }
        } else if (*c == '<' || *c == '>') *cmp = 1;
        else if (*c == '=') *assign = 1;
        else if (strchr("+-*/%&|^", *c) && c[1] == '=') { *assign = 1; c++; }
    }
}

// ------------------------------------------------------------ translation ----
enum { C_LAW, C_LEMMA, C_SAMPLE, C_THEOREM, C_PROOF };

#define WHY_LAW    "These inputs break the claim. Either the code has a bug, or the law asks for more than intended."
#define WHY_LEMMA  "These arguments break the lemma. Either the code has a bug, or the lemma needs a stronger `given`."
#define WHY_INIT_A "The start state already breaks this. Check `start` and the `always` line."
#define WHY_INIT_I "The start state does not satisfy this invariant, so the proof cannot begin. The invariant is too strong: weaken it."
#define WHY_STEP_A "Not inductive: the state before satisfies every clause, yet one step later this is false. " \
                   "If the state before can really happen, the code has a bug. If it cannot, rule it out by adding an invariant to the proof of this theorem."
#define WHY_STEP_I "This invariant is not kept by a step: it holds before and is false after. " \
                   "It is either wrong or needs another invariant beside it. Fix the proof, not the law."
#define WHY_STEP_V "A step produced a state that breaks the type's `valid` rule."
#define WHY_WALK_A "Real bug: this state was reached by running the code from the start state."
#define WHY_WALK_I "This invariant is simply false: a state reached by running from the start breaks it. Fix the proof."

typedef struct {
    int kind, open, bits, nvars;
    struct { char *name; const char *type, *len; } vars[64];
    sb_t *out;
    lemma_t *lm;
    theorem_t *th;
} ctx_t;

static int scalar(const char *t) {
    static const char *s[] = {"u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "int", "bool",
                              "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t", "int16_t", "int32_t", "int64_t"};
    for (size_t i = 0; i < sizeof s / sizeof *s; i++) if (!strcmp(s[i], t)) return 1;
    return 0;
}

static int known(const char *t) {
    type_t *ty = type_of(t, 0, (pos_t){0});
    return scalar(t) || (ty && (ty->has_valid || ty->has_sample));
}

// A type can be quantified over only if lawc knows how to make one.
static void need_type(const char *t, pos_t at) {
    if (known(t)) return;
    die(at, fmt("lawc does not know how to produce values of type `%s`\n"
                "built in: u8 u16 u32 u64 i8 i16 i32 i64 int bool\n"
                "for your own type, declare one of these anywhere in a .law file:\n"
                "    valid %s x: <condition on x>;       any bits that satisfy the condition\n"
                "    sample %s { field in lo..hi; }      how to pick one at runtime", t, t, t));
}

static void bind(ctx_t *c, char *name, const char *type, const char *len, pos_t at) {
    for (int i = 0; i < c->nvars; i++)
        if (!strcmp(c->vars[i].name, name)) die(at, fmt("`%s` is already defined earlier in this law\npick another name", name));
    if (c->nvars == 64) die(at, "more than 64 variables in one law");
    c->vars[c->nvars].name = name; c->vars[c->nvars].type = type; c->vars[c->nvars++].len = len;
}

static void shows(ctx_t *c) {
    sb_t *o = c->out;
    if (!c->nvars) sb_add(o, "printf(\"      (no variables: the claim is false as written)\\n\")");
    for (int i = 0; i < c->nvars; i++) {
        const char *n = c->vars[i].name, *t = c->vars[i].type;
        if (i) sb_add(o, "; ");
        if (c->vars[i].len)
            sb_add(o, "for (size_t law_k = 0; law_k < (size_t)(%s); law_k++) { char law_nm[64]; "
                      "snprintf(law_nm, sizeof law_nm, \"%s[%%zu]\", law_k); %s_show(law_nm, %s[law_k]); }",
                   c->vars[i].len, n, t, n);
        else if (t) sb_add(o, "%s_show(\"%s\", %s)", t, n, n);
        else sb_add(o, "SHOW(%s)", n);
    }
}

static void line_at(sb_t *o, pos_t at) { sb_add(o, "\n#line %d \"%s\"\n", at.line, at.file); }

#define FOR_HELP "the forms are:\n" \
                 "    for a, b: int;                every int\n" \
                 "    for a: int (500 samples);     with 500 runtime samples\n" \
                 "    for a, b: u16 (all);          exhaustive at runtime\n" \
                 "    for buf: u8[16];              every array of 16\n" \
                 "    for i in 0..10;               every integer from 0 to 10\n" \
                 "(if this line looks right, the ; at the end of it may be missing)"

static void do_for(ctx_t *c, const char *p, pos_t at) {
    sb_t *o = c->out;
    char *names[16];
    int n = 0;
    names[n++] = ident(&p, at, "a variable name");
    if (word_is(p, "in")) {
        const char *dots = strstr(p, "..");
        if (!dots) die(at, "a range needs two bounds separated by ..\n" FOR_HELP);
        sb_add(o, "FORALL_RANGE(%s, %s, %s) {", names[0], sugar(trimdup(p + 2, dots)), sugar(trim(dots + 2)));
        bind(c, names[0], "int64_t", NULL, at);
    } else {
        while (*p == ',') { p++; if (n == 16) die(at, "more than 16 names in one for"); names[n++] = ident(&p, at, "a variable name"); }
        if (*p != ':') die(at, fmt("expected `:` and a type (or `in lo..hi`) after `%s`\n" FOR_HELP, names[n - 1]));
        p++;
        char *t = ident(&p, at, "a type"), *len = NULL, *count = NULL;
        int all = 0;
        cur = at;
        if (*p == '[') {
            const char *e = skip_group(p);
            len = trimdup(p + 1, e - 1);
            if (!*len) die(at, "the array needs a length\n" FOR_HELP);
            p = skipc(e);
        }
        if (*p == '(') {
            const char *e = skip_group(p);
            count = trimdup(p + 1, e - 1);
            char *w = strstr(count, "sample");
            if (w) { *w = 0; count = trim(count); }
            all = !strcmp(count, "all");
            if (!all && (!*count || !isdigit((unsigned char)*count))) die(at, fmt("`(%s)` is not a sample count\n" FOR_HELP, count));
            p = skipc(e);
        }
        if (*p) die(at, fmt("unexpected `%.30s` after the type\n" FOR_HELP, p));
        need_type(t, at);
        int w = !strcmp(t, "u8") || !strcmp(t, "uint8_t") ? 8 : !strcmp(t, "u16") || !strcmp(t, "uint16_t") ? 16 : 0;
        if (all && (!w || len)) die(at, "(all) only works for single u8 and u16 values\nother types have too many values to try one by one; `lawc prove` still covers them all");
        for (int i = 0; i < n; i++) {
            if (len) sb_add(o, "FORALL_ARRAY(%s, %s, %s, %s) ", t, names[i], len, count ? count : "100");
            // exhaustive while the whole law stays under 2^24 cases
            else if (w && (all || (!count && c->bits + w <= 24))) { sb_add(o, "FORALL_U%d(%s) ", w, names[i]); c->bits += w; }
            else sb_add(o, "FORALL(%s, %s, %s) ", t, names[i], count ? count : w ? "256" : "100");
            bind(c, names[i], t, len, at);
        }
        sb_add(o, "{");
    }
    c->open++;
}

static void clause(theorem_t *t, const char *text, pos_t at, int inv) {
    if (t->nc == 48) die(at, "more than 48 clauses in one theorem");
    if (!*text) die(at, "expected a condition here");
    t->c[t->nc].e = sugar(text); t->c[t->nc].text = esc(text);
    t->c[t->nc].inv = inv; t->c[t->nc++].at = at;
}

// One statement that is not an expansion or a C block. `s` has no trailing ;
static void leaf(ctx_t *c, const char *s, pos_t at) {
    sb_t *o = c->out;
    const char *p = s;
    if (c->kind == C_THEOREM) {
        theorem_t *t = c->th;
        if (word_is(p, "start")) {
            p += 5;
            t->s = ident(&p, at, "a name for the state");
            if (*p != ':') die(at, "expected `:` and the state's type\nwrite: start s: tank_t = tank_start();");
            p++;
            t->T = ident(&p, at, "the state's type");
            if (*p != '=') die(at, "the start state needs a value\nwrite: start s: tank_t = tank_start();");
            t->init = trim(p + 1);
            need_type(t->T, at);
        } else if (word_is(p, "step")) {
            p = skipc(p + 4);
            if (p[0] == '-' && p[1] == '>') { t->m = "_in"; t->M = "uint8_t"; }
            else {
                t->m = ident(&p, at, "a name for the step's input");
                if (*p != ':') die(at, "expected `:` and the input's type\nwrite: step demand: u8 -> tank_tick(s, demand);\nor, with no input: step -> next(s);");
                p++;
                t->M = ident(&p, at, "the input's type");
                if (p[0] != '-' || p[1] != '>') die(at, "expected `->` and the next state\nwrite: step demand: u8 -> tank_tick(s, demand);");
                need_type(t->M, at);
            }
            t->step = trim(p + 2);
            if (!*t->step) die(at, "expected the next state after `->`");
        } else if (word_is(p, "always")) clause(t, trim(p + 6), at, 0);
        else die(at, "a theorem holds only start, step and always\n"
                     "    start s: STATE = initial();\n"
                     "    step input: INPUT -> next(s, input);\n"
                     "    always <condition on s>;\n"
                     "invariants go in a separate  proof NAME { }  block");
        return;
    }
    if (c->kind == C_PROOF) {
        if (word_is(p, "start") || word_is(p, "step") || word_is(p, "always"))
            die(at, "start, step and always belong in the theorem, not its proof\na proof holds only invariants: one condition per statement");
        clause(c->th, word_is(p, "invariant") ? trim(p + 9) : s, at, 1);
        return;
    }
    line_at(o, at);
    if (c->kind == C_SAMPLE) {
        const char *e = p;
        while (isid(*e) || *e == '.' || *e == '[' || *e == ']') e++;
        const char *q = skipc(e), *dots = strstr(p, "..");
        if (e > p && isspace((unsigned char)*e) && word_is(q, "in") && dots) {
            char *f = dupn(p, e - p);
            sb_add(o, "%s%s = ANY_RANGE(%s, %s);", strcmp(f, "it") ? "it." : "", f, trimdup(q + 2, dots), trim(dots + 2));
        } else sb_add(o, "%s;", s);
        return;
    }
    if (word_is(p, "forall")) die(at, "`forall` is spelled `for`\nwrite: for a, b: int;");
    if (word_is(p, "holds")) die(at, "`holds` is not needed: a comparison on its own is a claim\nwrite: a + b == b + a;\nfor a claim that is not a comparison: claim is_sorted(buf);");
    if (word_is(p, "assume") || word_is(p, "require")) die(at, "`assume` and `require` are spelled `given`\nwrite: given lo <= hi;");
    if (word_is(p, "for")) do_for(c, p + 3, at);
    else if (word_is(p, "given") || word_is(p, "unless")) {
        int neg = *p == 'u';
        char *e = trim(p + (neg ? 6 : 5));
        if (!*e) die(at, fmt("`%s` needs a condition\nwrite: %s", neg ? "unless" : "given", neg ? "unless b == 0;" : "given lo <= hi;"));
        sb_add(o, "%s(%s(%s));", c->open ? "ASSUME" : "REQUIRE", neg ? "!" : "", sugar(e));
    } else if (word_is(p, "let")) {
        p += 3;
        char *name = ident(&p, at, "a name"), *type = NULL;
        if (*p == ':') {
            const char *eq = find_top(p, '=');
            if (!eq) die(at, fmt("`let %s` needs a value\nwrite: let %s: int = some_expression;", name, name));
            type = trimdup(p + 1, eq);
            p = eq;
        }
        if (*p != '=') die(at, fmt("`let %s` needs a value\nwrite: let %s = some_expression;", name, name));
        char *e = sugar(trim(p + 1));
        if (!*e) die(at, fmt("`let %s =` is missing its value", name));
        if (type) sb_add(o, "%s %s = (%s);", type, name, e);
        else sb_add(o, "LAW_LET(%s, %s);", name, e);
        bind(c, name, type && known(type) ? type : NULL, NULL, at);
    } else if (word_is(p, "use")) {
        p += 3;
        char *name = ident(&p, at, "a lemma name");
        if (*p != '(') die(at, fmt("`use %s` needs its arguments\nwrite: use %s(x, y);", name, name));
        lemma_t *l = lemma_of(name);
        if (!l) {
            sb_t names = {0};
            sb_add(&names, "%s", nlemmas ? "" : "(none)");
            for (int i = 0; i < nlemmas; i++) sb_add(&names, "%s%s", i ? ", " : "", lemmas[i].name);
            die(at, fmt("there is no lemma named `%s`\nlemmas that exist: %s", name, names.s));
        }
        if (c->lm == l) die(at, "a lemma cannot use itself\nthat would be a circular proof; for induction write a theorem instead");
        cur = at;
        const char *e = skip_group(p);
        char *args = trimdup(p + 1, e - 1), *av[16];
        int na = split(sdup(args), av, 16, at);
        if (na != l->np) die(at, fmt("lemma `%s` takes %d argument%s (%s), but this gives %d", name, l->np, l->np == 1 ? "" : "s", l->params, na));
        if (c->lm && c->lm->nuses < 32) c->lm->uses[c->lm->nuses++] = name;
        if (na) sb_add(o, "USE(%s, %s);", name, args); else sb_add(o, "USE0(%s);", name);
    } else {
        int cmp, assign, forced = word_is(p, "claim");
        if (forced) p = skipc(p + 5);
        scan_ops(p, &cmp, &assign);
        if (forced && assign) die(at, "a claim cannot assign with `=`\nto compare, use ==");
        if (!forced && (assign || !cmp)) { sb_add(o, "%s;", s); return; }  // plain C
        if (!*p) die(at, "`claim` needs a condition\nwrite: claim is_sorted(buf);");
        sb_add(o, "CLAIM((%s), \"%s\", \"%s\", ", sugar(p), esc(p), c->kind == C_LEMMA ? WHY_LEMMA : WHY_LAW);
        shows(c);
        sb_add(o, ");");
    }
}

// End of the C statement starting at p (if/while/for(...)/do/switch/{...}).
static const char *c_stmt_end(const char *p, pos_t at) {
    p = skipc(p);
    cur = at;
    if (*p == '{') return skip_group(p);
    if (word_is(p, "do")) {
        p = c_stmt_end(p + 2, at);
        return semi(p, at, "do ... while");
    }
    if (word_is(p, "else")) return c_stmt_end(p + 4, at);
    if (word_is(p, "if") || word_is(p, "while") || word_is(p, "for") || word_is(p, "switch")) {
        int is_if = *p == 'i';
        p = skipc(p + idlen(p));
        if (*p != '(') die(at, "expected ( after the C keyword");
        p = c_stmt_end(skip_group(p), at);
        const char *q = skipc(p);
        return is_if && word_is(q, "else") ? c_stmt_end(q + 4, at) : p;
    }
    return semi(p, at, "statement");
}

static void stmts(const char *text, pos_t base, int fixed, ctx_t *c) {
    const char *p = text;
    for (;;) {
        p = skipc(p);
        if (!*p) break;
        pos_t at = pos_in(text, p, base, fixed);
        const char *q = skipc(p + idlen(p)), *e;
        cur = at;
        int k = word_is(p, "each") && isid(*q) ? I_EACH : word_is(p, "when") && *q == '(' ? I_WHEN :
                word_is(p, "run") && *q == '{' ? I_RUN : find_macro(p) && *q == '(' ? I_CALL : -1;
        if (k >= 0) {
            if (k == I_EACH) { e = find_top(q, '{'); if (!e) die(at, "an each needs a block: each X in a, b { ... }"); e = skip_group(e); }
            else if (k == I_WHEN) {
                e = block(skip_group(q), at, "when");
                const char *n = skipc(e);
                if (word_is(n, "else")) e = block(n + 4, at, "else");
            } else if (k == I_RUN) e = skip_group(q);
            else { e = skip_group(q); if (*skipc(e) == ';') e = skipc(e) + 1; }
            item_t it = {k, at, dupn(p, e - p), fixed, 0};
            chunk_t ch[256];
            int n = expand(&it, ch, 256);
            for (int i = 0; i < n; i++) stmts(ch[i].text, ch[i].at, ch[i].fixed, c);
            depth--;
            p = e;
            continue;
        }
        int cblock = *p == '{' || word_is(p, "if") || word_is(p, "while") || word_is(p, "do") || word_is(p, "switch") ||
                     word_is(p, "else") || (word_is(p, "for") && *q == '(');
        if (cblock && (c->kind == C_LAW || c->kind == C_LEMMA || c->kind == C_SAMPLE)) {
            e = c_stmt_end(p, at);
            line_at(c->out, at);
            sb_add(c->out, "%s", splice(dupn(p, e - p), at));
            p = e;
            continue;
        }
        if (*p == '}' || *p == ')' || *p == ']') die(at, fmt("unexpected %c", *p));
        e = find_top(p, ';');
        if (!e) die(at, "this statement is missing its ;\nevery statement ends with ;   for example:\n    for a, b: int;\n    given a <= b;\n    a + b == b + a;");
        leaf(c, splice(trimdup(p, e), at), at);
        p = e + 1;
    }
}

// A theorem becomes two proof obligations (induction) and a runtime walk:
//   NAME_init  the first state satisfies every clause
//   NAME_step  any state satisfying them steps to one that still does
static void emit_theorem(sb_t *o, theorem_t *t) {
    if (!t->body) die(t->pat, fmt("there is no theorem named `%s` to prove", t->name));
    ctx_t c = {.kind = C_THEOREM, .th = t, .out = o};
    stmts(t->body, t->bat, t->fixed, &c);
    if (!t->T) die(t->at, fmt("theorem `%s` has no start state\nadd: start s: STATE_TYPE = initial_value();", t->name));
    if (!t->step) die(t->at, fmt("theorem `%s` has no step\nadd: step input: INPUT_TYPE -> next_state(s, input);\nor, with no input: step -> next_state(s);", t->name));
    if (!t->nc) die(t->at, fmt("theorem `%s` claims nothing\nadd: always <what must be true in every state>;", t->name));
    if (t->has_proof) { c.kind = C_PROOF; stmts(t->pbody, t->pbat, t->pfixed, &c); }
    const char *T = t->T, *s = t->s, *M = t->M, *m = t->m;
    line_at(o, t->at);
    sb_add(o, "LAW(%s_init) { %s %s = (%s);\n", t->name, T, s, t->init);
    sb_add(o, "CLAIM((%s_valid(%s)), \"the start state is a valid %s\", \"%s\", %s_show(\"%s\", %s));", T, s, T, WHY_INIT_A, T, s, s);
    for (int k = 0; k < t->nc; k++) {
        line_at(o, t->c[k].at);
        sb_add(o, "CLAIM((%s), \"%s\", \"%s\", %s_show(\"%s\", %s));", t->c[k].e, t->c[k].text, t->c[k].inv ? WHY_INIT_I : WHY_INIT_A, T, s, s);
    }
    sb_add(o, "\nreturn 0; }");
    sb_t sh = {0};
    sb_add(&sh, "%s_show(\"%s before\", %s_before); ", T, s, s);
    if (*m != '_') sb_add(&sh, "%s_show(\"%s\", %s); ", M, m, m);
    sb_add(&sh, "%s_show(\"%s after\", %s)", T, s, s);
    line_at(o, t->at);
    sb_add(o, "LAW(%s_step) { FORALL(%s, %s, 300) FORALL(%s, %s, 300) {\n", t->name, T, s, M, m);
    for (int k = 0; k < t->nc; k++) sb_add(o, "ASSUME((%s));\n", t->c[k].e);
    sb_add(o, "%s %s_before = %s; %s law_nx_ = (%s); (void)%s_before; (void)%s;\n{ %s %s = law_nx_;\n", T, s, s, T, t->step, s, m, T, s);
    sb_add(o, "CLAIM((%s_valid(%s)), \"the next state is a valid %s\", \"%s\", %s);", T, s, T, WHY_STEP_V, sh.s);
    for (int k = 0; k < t->nc; k++) {
        line_at(o, t->c[k].at);
        sb_add(o, "CLAIM((%s), \"%s\", \"%s\", %s);", t->c[k].e, t->c[k].text, t->c[k].inv ? WHY_STEP_I : WHY_STEP_A, sh.s);
    }
    sb_add(o, "\n} } return 0; }");
    line_at(o, t->at);
    sb_add(o, "WALK(%s) { for (int law_w = 0; law_w < 200; law_w++) { %s %s = (%s); "
              "for (int law_i_ = 0; law_i_ < 200; law_i_++) {", t->name, T, s, t->init);
    for (int k = 0; k < t->nc; k++) {
        line_at(o, t->c[k].at);
        sb_add(o, "CLAIM((%s), \"%s\", \"%s\", %s_show(\"%s\", %s));", t->c[k].e, t->c[k].text, t->c[k].inv ? WHY_WALK_I : WHY_WALK_A, T, s, s);
    }
    sb_add(o, "\n%s %s = %s_gen(); (void)%s; if (!%s_valid(%s)) continue; %s = (%s); } } return 0; }\n", M, m, M, m, M, m, s, t->step);
}

// --- ordering C so that order in the source does not matter ---
// Names a type item defines (typedef name, struct/union/enum tag).
static int type_names(const char *t, char **out) {
    int n = 0;
    const char *p = skipc(t);
    if (word_is(p, "typedef")) {
        const char *fp = strstr(p, "(*"), *e = p + strlen(p), *last = NULL;
        if (fp) { fp = skipc(fp + 2); out[n++] = dupn(fp, idlen(fp)); }
        else {
            for (const char *c = p; c < e;) {
                if (*c == '{' || *c == '[') { cur = (pos_t){0}; c = skip_group(c); continue; }
                if (isid(*c)) { if (!isdigit((unsigned char)*c)) last = c; c += idlen(c); } else c++;
            }
            if (last) out[n++] = dupn(last, idlen(last));
        }
        p = skipc(p + 7);
    }
    if (word_is(p, "struct") || word_is(p, "union") || word_is(p, "enum")) {
        p = skipc(p + idlen(p));
        if (idlen(p)) out[n++] = dupn(p, idlen(p));
    }
    return n;
}

static int mentions(const char *text, const char *name) {
    size_t l = strlen(name);
    for (const char *p = text; (p = strstr(p, name)); p += l)
        if ((p == text || !isid(p[-1])) && !isid(p[l])) return 1;
    return 0;
}

// Orders type definitions so each comes after the types it is built from.
static void sort_types(items_t *ts) {
    int n = ts->n;
    if (n < 2) return;
    char *(*names)[4] = calloc(n, sizeof *names);
    int *nn = calloc(n, sizeof *nn), *done = calloc(n, sizeof *done);
    item_t *out = malloc(n * sizeof *out);
    for (int i = 0; i < n; i++) nn[i] = type_names(ts->v[i].text, names[i]);
    for (int k = 0; k < n;) {
        int picked = -1;
        for (int i = 0; i < n && picked < 0; i++) {
            if (done[i]) continue;
            int blocked = 0;
            for (int j = 0; j < n && !blocked; j++) {
                if (j == i || done[j]) continue;
                for (int a = 0; a < nn[j] && !blocked; a++) {
                    int own = 0;
                    for (int b = 0; b < nn[i]; b++) own |= !strcmp(names[i][b], names[j][a]);
                    if (!own && mentions(ts->v[i].text, names[j][a])) blocked = 1;
                }
            }
            if (!blocked) picked = i;
        }
        if (picked < 0) for (int i = 0; i < n && picked < 0; i++) if (!done[i]) picked = i;  // a cycle: keep source order
        done[picked] = 1;
        out[k++] = ts->v[picked];
    }
    memcpy(ts->v, out, n * sizeof *out);
}

static char *prototype(const char *fn) {
    cur = (pos_t){0};
    const char *b = find_top(fn, '{');
    return fmt("%s;", trimdup(fn, b));
}

static void emit_c(sb_t *o, const items_t *l, int protos) {
    for (int i = 0; i < l->n; i++) {
        line_at(o, l->v[i].at);
        sb_add(o, "%s\n", protos ? prototype(l->v[i].text) : l->v[i].text);
    }
}

// What compile-time code can see: the C written directly in the files.
static void build_ct_pre(void) {
    items_t pre = {0}, ty = {0}, de = {0}, fn = {0};
    for (int i = 0; i < filetop.n; i++) {
        item_t *it = &filetop.v[i];
        if (it->proof || strstr(it->text, "$(")) continue;
        if (it->k == I_PREPROC) add_item(&pre, *it);
        if (it->k == I_TYPE) add_item(&ty, *it);
        if (it->k == I_DECL) add_item(&de, *it);
        if (it->k == I_FUNC) add_item(&fn, *it);
    }
    sort_types(&ty);
    emit_c(&ct_pre, &pre, 0); emit_c(&ct_pre, &ty, 0); emit_c(&ct_pre, &de, 0);
    emit_c(&ct_pre, &fn, 1); emit_c(&ct_pre, &fn, 0);
}

static void lemma_cycle(lemma_t *l, lemma_t *root, int d) {
    if (d > nlemmas) return;
    for (int i = 0; i < l->nuses; i++) {
        lemma_t *u = lemma_of(l->uses[i]);
        if (u == root) die(root->at, fmt("lemma `%s` depends on itself through `%s`\na lemma that is used as a fact while proving itself proves nothing; break the circle", root->name, l->name));
        lemma_cycle(u, root, d + 1);
    }
}

// --------------------------------------------------------------- loading ----
static void load(const char *path, int proof, pos_t from) {
    for (int i = 0; i < nfiles; i++) if (!strcmp(files[i].path, path)) return;
    char *text = read_file(path);
    if (!text) die(from, fmt("cannot open %s\ncheck the path; an import is relative to the file that imports it", path));
    if (nfiles == 512) die(from, "more than 512 files");
    files[nfiles++] = (file_t){sdup(path), text, proof};
    const char *slash = strrchr(path, '/');
    char *dir = slash ? dupn(path, slash - path) : sdup(".");
    if (!incs.s || !strstr(incs.s, fmt("-I%s ", dir))) sb_add(&incs, "-I%s ", dir);
    // first look: macros and imports only (calls to macros defined later are not known yet)
    items_t first = {0};
    parse_items(text, (pos_t){files[nfiles - 1].path, 1}, 0, proof, &first);
    for (int i = 0; i < first.n; i++) {
        item_t *it = &first.v[i];
        if (it->k == I_MACRO && !proof) define_macro(it);
        if (it->k == I_IMPORT) {
            if (proof) die(it->at, "a .proof file cannot import\nit is loaded together with the .law file of the same name");
            const char *q = strchr(it->text, '"'), *e = q ? strchr(q + 1, '"') : NULL;
            if (!e) die(it->at, "an import names a file in quotes\nwrite: import \"other.law\";");
            char *name = dupn(q + 1, e - q - 1);
            load(*name == '/' ? name : fmt("%s/%s", dir, name), 0, it->at);
        }
    }
    size_t l = strlen(path);
    if (!proof && l > 4 && !strcmp(path + l - 4, ".law")) {
        char *pf = fmt("%.*s.proof", (int)(l - 4), path);
        if (exists(pf)) load(pf, 1, from);
    }
}

static sb_t prove_fns;  // functions CBMC must prove, space separated
static int nprove;

// Loads the paths and returns the whole program as C.
static char *compile_unit(char **paths, int npaths) {
    for (int i = 0; i < npaths; i++) {
        char *v[512];
        int n = list_dir(paths[i], ".law", v, 512);
        if (!n && !exists(paths[i])) die((pos_t){0}, fmt("there is no file or directory `%s`\nusage: lawc check [file.law or directory]", paths[i]));
        if (!n && opendir(paths[i])) die((pos_t){0}, fmt("there are no .law files in `%s`", paths[i]));
        if (!n) load(paths[i], 0, (pos_t){0});
        for (int j = 0; j < n; j++) load(v[j], 0, (pos_t){0});
    }
    for (int i = 0; i < nfiles; i++) parse_items(files[i].text, (pos_t){files[i].path, 1}, 0, files[i].proof, &filetop);
    build_ct_pre();
    for (int i = 0; i < filetop.n; i++) collect(&filetop.v[i]);
    if (!nlaws && !ntheorems) die((pos_t){files[0].path, 1}, "these files contain no laws\nadd one:\n    law NAME {\n        for a, b: int;\n        a + b == b + a;\n    }");

    // translate bodies (everything is declared by now, so order is free)
    for (int i = 0; i < ntypes; i++) {
        type_t *t = &types[i];
        if (!t->has_sample) continue;
        ctx_t c = {.kind = C_SAMPLE, .out = &t->sample};
        stmts(t->sbody, t->sat, t->sfixed, &c);
    }
    for (int i = 0; i < nlemmas; i++) {
        lemma_t *l = &lemmas[i];
        ctx_t c = {.kind = C_LEMMA, .out = &l->out, .lm = l};
        for (int j = 0; j < l->np; j++) bind(&c, l->pn[j], known(l->pt[j]) ? l->pt[j] : NULL, NULL, l->at);
        stmts(l->body, l->bat, l->fixed, &c);
        while (c.open--) sb_add(&l->out, " }");
    }
    for (int i = 0; i < nlemmas; i++) lemma_cycle(&lemmas[i], &lemmas[i], 0);
    for (int i = 0; i < nlaws; i++) {
        law_t *l = &laws[i];
        if (l->builder) continue;
        ctx_t c = {.kind = C_LAW, .out = &l->out};
        stmts(l->body, l->bat, l->fixed, &c);
        while (c.open--) sb_add(&l->out, " }");
    }

    sb_t o = {0}, th = {0}, tab = {0};
    for (int i = 0; i < ntheorems; i++) emit_theorem(&th, &theorems[i]);
    sb_add(&o, "// Generated by lawc. Do not edit.\n#include \"laws.h\"\n");
    sort_types(&c_types);
    emit_c(&o, &c_pre, 0);
    emit_c(&o, &c_types, 0);
    for (int i = 0; i < ntypes; i++) if (types[i].has_valid || types[i].has_sample) sb_add(&o, "LAW_TYPE_DECL(%s)\n", types[i].name);
    emit_c(&o, &c_decls, 0);
    emit_c(&o, &c_funcs, 1);
    for (int i = 0; i < nlemmas; i++)
        sb_add(&o, lemmas[i].np ? "LEMMA(%s, %s);\n" : "LEMMA0(%s);\n", lemmas[i].name, lemmas[i].params);
    for (int i = 0; i < ntypes; i++) {
        type_t *t = &types[i];
        if (t->has_show) {
            line_at(&o, t->shat);
            sb_add(&o, "static inline void %s_show(const char *law_n, %s %s) { printf(\"      %%s = \", law_n); printf(%s); putchar('\\n'); }\n",
                   t->name, t->name, t->shx, t->shfmt);
        } else if (t->has_valid || t->has_sample) sb_add(&o, "SHOW_DEFAULT(%s)\n", t->name);
        if (t->has_valid) {
            line_at(&o, t->vat);
            sb_add(&o, "INVARIANT(%s, %s) { (void)%s; return %s; }\n", t->name, t->vx, t->vx, sugar(t->vexpr));
        } else if (t->has_sample) sb_add(&o, "INVARIANT(%s, it) { (void)it; return 1; }\n", t->name);
        if (t->has_sample) sb_add(&o, "GEN(%s) { %s it = {0}; LAW_ANY_BITS(it);%s\nreturn it; }\n", t->name, t->name, t->sample.s ? t->sample.s : "");
        else if (t->has_valid) sb_add(&o, "GEN_ANY(%s)\n", t->name);
    }
    emit_c(&o, &c_funcs, 0);
    for (int i = 0; i < nlemmas; i++) {
        lemma_t *l = &lemmas[i];
        line_at(&o, l->at);
        sb_add(&o, l->np ? "LEMMA(%s, %s) {" : "LEMMA0(%s) {", l->name, l->params);
        sb_add(&o, "%s\nreturn 0; }\n", l->out.s ? l->out.s : "");
        sb_add(&prove_fns, " lemma_%s", l->name); nprove++;
    }
    for (int i = 0; i < nlaws; i++) {
        law_t *l = &laws[i];
        line_at(&o, l->at);
        if (l->builder) {
            const char *b = l->builder, *open = strchr(b, '(');
            if (!open || b[strlen(b) - 1] != ')') die(l->at, "a builder needs its arguments\nwrite: law add_commutes = commutative(int, add, EQ);");
            char *name = trimdup(b, open);
            for (char *c = name; *c; c++) *c = (char)toupper((unsigned char)*c);
            sb_add(&o, "LAW_%s(%s, %.*s)\n", name, l->name, (int)(strlen(open) - 2), open + 1);
        } else sb_add(&o, "LAW(%s) {%s\nreturn 0; }\n", l->name, l->out.s ? l->out.s : "");
        sb_add(&tab, "    {\"%s\", law_%s},\n", l->name, l->name);
        sb_add(&prove_fns, " law_%s", l->name); nprove++;
    }
    sb_add(&o, "%s", th.s ? th.s : "");
    for (int i = 0; i < ntheorems; i++) {
        const char *n = theorems[i].name;
        sb_add(&tab, "    {\"%s_init\", law_%s_init},\n    {\"%s_step\", law_%s_step},\n    {\"%s\", law_%s},\n", n, n, n, n, n, n);
        sb_add(&prove_fns, " law_%s_init law_%s_step", n, n); nprove += 2;
    }
    sb_add(&o, "\n#if !defined(LAWS_PROVE) && !defined(__CPROVER__)\nstatic const law_t law_tab[] = {\n%s};\n"
               "int main(void) { return law_main(law_tab, (int)(sizeof law_tab / sizeof *law_tab)); }\n#endif\n", tab.s);
    return o.s;
}

// ---------------------------------------------------------------- driver ----
static char *write_unit(char **paths, int npaths) {
    char *c = compile_unit(paths, npaths), *path = fmt("%s/laws_gen.c", build);
    sh(fmt("mkdir -p %s", build));
    FILE *f = fopen(path, "w");
    if (!f) die((pos_t){0}, fmt("cannot write %s", path));
    fputs(c, f);
    fclose(f);
    return path;
}

static int cmd_check(char **paths, int npaths) {
    char *unit = write_unit(paths, npaths), *bin = fmt("%s/laws", build);
    if (sh(fmt("%s %s %s -o %s %s%s", cc, cflags, incs.s, bin, unit, src_files()))) {
        printf("\nThe generated C did not compile. The errors above point at lines of your .law\n"
               "files. Usual causes: a typo in a claim, a name that is not declared anywhere\n"
               "(missing #include?), or a C statement that lawc took for a claim or the reverse\n"
               "(a comparison is a claim; write `claim f(x);` for a claim that is not one).\n");
        return 1;
    }
    return sh(bin) ? 1 : 0;
}

static int has(const char *path, const char *needle) { char *t = read_file(path); return t && strstr(t, needle); }

static int cmd_prove(char **paths, int npaths) {
    sh(fmt("mkdir -p %s", build));
    if (sh(fmt("%s --version > %s/cbmc.version 2>&1", cbmc, build))) {
        printf("lawc prove needs CBMC, and `%s` was not found.\n"
               "  install: https://github.com/diffblue/cbmc/releases  (or: brew install cbmc)\n"
               "  then rerun, or point at it: lawc prove --cbmc /path/to/cbmc\n", cbmc);
        return 1;
    }
    char *unit = write_unit(paths, npaths), *srcs = src_files();
    // Loop contracts (LOOP_INVARIANT from proof.h) need CBMC's instrumentation pipeline.
    int contracts = has(unit, "LOOP_INVARIANT");
    for (char *f = strtok(sdup(srcs), " "); f && !contracts; f = strtok(NULL, " ")) contracts = has(f, "LOOP_INVARIANT");
    char *target[2];
    for (int v = 0; v < 2; v++) {
        const char *def = v ? "-DLAWS_PROVE -DLAWS_VACUITY" : "-DLAWS_PROVE";
        if (!contracts) { target[v] = fmt("%s %s %s%s", def, incs.s, unit, srcs); continue; }
        char *g = fmt("%s/unit%d.goto", build, v), *g2 = fmt("%s/unit%d.contracts.goto", build, v);
        if (sh(fmt("goto-cc %s %s %s%s -o %s > %s/goto-cc.log 2>&1", def, incs.s, unit, srcs, g, build)) ||
            sh(fmt("goto-instrument --apply-loop-contracts %s %s > %s/goto-instrument.log 2>&1", g, g2, build))) {
            printf("The code uses LOOP_INVARIANT, which needs goto-cc and goto-instrument (they ship with\n"
                   "CBMC), and that step failed. See %s/goto-cc.log and %s/goto-instrument.log.\n", build, build);
            return 1;
        }
        target[v] = g2;
    }
    int fail = 0;
    for (char *fn = strtok(sdup(prove_fns.s ? prove_fns.s : ""), " "); fn; fn = strtok(NULL, " ")) {
        char *log = fmt("%s/%s.cbmc", build, fn);
        char *run = fmt("%s %%s --function %s --unwind %d --unwinding-assertions", cbmc, fn, unwind);
        if (sh(fmt(fmt("%s --trace > %s 2>&1", run, log), target[0]))) {
            char *t = read_file(log);
            fail++;
            printf("\nFAIL  %s\n", fn);
            if (t && strstr(t, "unwinding assertion") && strstr(strstr(t, "unwinding assertion"), "FAILURE")) {
                printf("  a loop in the code can run more than %d times, so following it round by round\n"
                       "  cannot prove this. Choose one:\n"
                       "    - bound the input with a `given` (and raise the limit: --unwind 300)\n"
                       "    - annotate the loop with LOOP_INVARIANT from proof.h, which proves any number of rounds\n"
                       "    - state the behaviour as a theorem (start / step / always)\n", unwind);
            } else if (t && strstr(t, "FAILURE")) {
                printf("  CBMC found inputs that break these claims:\n");
                for (char *l = strtok(t, "\n"); l; l = strtok(NULL, "\n"))
                    if (strstr(l, "FAILURE") && strncmp(l, "VERIFICATION", 12)) printf("    %s\n", l);
                printf("  the exact values are in the trace: look for `Trace for` in %s\n"
                       "  (claims named e.g. `pointer` or `overflow` are C undefined behaviour in the code, not a law)\n", log);
            } else printf("  CBMC could not process this law; it did not get as far as checking it.\n  its output is in %s\n", log);
        } else if (!sh(fmt(fmt("%s > %s/%s.vacuity 2>&1", run, build, fn), target[1]))) {
            fail++;
            printf("\nFAIL  %s\n"
                   "  vacuous: the proof succeeded only because no claim can ever be reached.\n"
                   "  The `given` lines, `valid` rules or invariants contradict each other, so there\n"
                   "  is no case left to check. Loosen them.\n", fn);
        } else printf("proved  %s\n", fn);
    }
    if (!fail) printf("\nall %d laws and lemmas proved for every input\n", nprove);
    else printf("\nFAILED: %d of %d not proved\n", fail, nprove);
    return fail ? 1 : 0;
}

static int cmd_selftest(const char *mode) {
    static const char *dirs[] = {"good", "bad", "vacuous"};
    sh(fmt("mkdir -p %s", build));
    for (int i = 0; i < 3; i++) {
        int r = sh(fmt("%s %s selftest/%s --src %s --build %s/st-%s --cc \"%s\" --cbmc \"%s\" > %s/st-%s.log 2>&1",
                       self, mode, dirs[i], srcdir, build, dirs[i], cc, cbmc, build, dirs[i]));
        if ((r != 0) != (i != 0)) {
            if (i) printf("selftest FAILED: `lawc %s` accepted the %s laws in selftest/%s. Do not trust it.\n", mode, dirs[i], dirs[i]);
            else printf("selftest FAILED: `lawc %s` rejected the true laws in selftest/good.\n", mode);
            printf("  its output is in %s/st-%s.log\n", build, dirs[i]);
            return 1;
        }
    }
    printf("selftest ok: `lawc %s` accepts true laws and rejects false and vacuous ones\n", mode);
    // loops annotated with LOOP_INVARIANT use a separate CBMC pipeline; report it separately
    if (sh(fmt("%s %s selftest/loops --src %s --build %s/st-loops --cc \"%s\" --cbmc \"%s\" > %s/st-loops.log 2>&1",
               self, mode, srcdir, build, cc, cbmc, build))) {
        printf("but: the LOOP_INVARIANT example in selftest/loops was not accepted.\n"
               "  Everything else works; only loops annotated with proof.h are affected.\n"
               "  its output is in %s/st-loops.log\n", build);
        return 1;
    }
    printf("selftest ok: loops annotated with LOOP_INVARIANT are accepted too\n");
    return 0;
}

int main(int argc, char **argv) {
    static const char *usage =
        "usage: lawc check [paths]     run every law            (default path: laws/)\n"
        "       lawc prove [paths]     prove every law with CBMC\n"
        "       lawc emit  [paths]     print the generated C\n"
        "       lawc selftest | prove-selftest\n"
        "options: --src DIR (src)  --build DIR (build)  --cc CMD  --cbmc CMD  --unwind N (65)\n";
    char *paths[64], *deflt = "laws";
    int np = 0;
    const char *cmd = argc > 1 ? argv[1] : NULL;
    self = argv[0];
    if (getenv("CC")) cc = getenv("CC");
    if (getenv("CFLAGS")) cflags = getenv("CFLAGS");
    for (int i = 2; i < argc; i++) {
        const char **opt = !strcmp(argv[i], "--src") ? &srcdir : !strcmp(argv[i], "--build") ? &build :
                           !strcmp(argv[i], "--cc") ? &cc : !strcmp(argv[i], "--cbmc") ? &cbmc : NULL;
        if (opt || !strcmp(argv[i], "--unwind")) {
            if (i + 1 == argc) { fprintf(stderr, "lawc: %s needs a value\n%s", argv[i], usage); return 2; }
            if (opt) *opt = argv[++i]; else unwind = atoi(argv[++i]);
        } else if (argv[i][0] == '-') { fprintf(stderr, "lawc: unknown option %s\n%s", argv[i], usage); return 2; }
        else if (np < 64) paths[np++] = argv[i];
    }
    if (!np) paths[np++] = deflt;
    // laws.h lives next to lawc, or in the current directory
    const char *slash = strrchr(argv[0], '/');
    if (!exists("laws.h") && slash) rtdir = dupn(argv[0], slash - argv[0]);
    if (!exists(fmt("%s/laws.h", rtdir))) { fprintf(stderr, "lawc: cannot find laws.h (looked in . and next to lawc)\n"); return 1; }
    sb_add(&incs, "-I%s -I%s ", rtdir, srcdir);
    if (!cmd) { fputs(usage, stderr); return 2; }
    if (!strcmp(cmd, "check")) return cmd_check(paths, np);
    if (!strcmp(cmd, "prove")) return cmd_prove(paths, np);
    if (!strcmp(cmd, "emit")) { fputs(compile_unit(paths, np), stdout); return 0; }
    if (!strcmp(cmd, "selftest")) return cmd_selftest("check");
    if (!strcmp(cmd, "prove-selftest")) return cmd_selftest("prove");
    fprintf(stderr, "lawc: unknown command `%s`\n%s", cmd, usage);
    return 2;
}
