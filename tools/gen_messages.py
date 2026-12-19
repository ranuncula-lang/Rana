#!/usr/bin/env python3
"""Generate docs/errors.md from docs/messages.tsv, and check the table against the Scala sources.

The table (code, text, category) is the list of diagnostics and runtime failures (reference D65; texts are English
only). The sources write a code as a string literal followed by its text, as in err(pos, "E0108", s"malformed
number literal `$s`"). The checks:
- the code format ([EWR] and 4 digits, or a code and .note) and duplicates;
- every code the sources report is in the table and is not retired, and every code of the table that is not
  retired is reported somewhere (except the ones in NOT_REPORTED);
- the text after a code in the sources matches the table: the parts the table fills in (%s, %d, %c, %04X, %02X) may be
  anything there, and the rest must be the same;
- the text of every note (code.note) is in the sources.
A literal that only lists codes (Set("E0296", "E0451", ...)) is not a report.

Run at the repository root:
  python3 tools/gen_messages.py           checks, then writes docs/errors.md
  python3 tools/gen_messages.py --check   checks, and that docs/errors.md is up to date (writes nothing)"""
import glob, re, sys

TABLE = 'docs/messages.tsv'
OUT = 'docs/errors.md'
SOURCES = [f for d in ('rana/shared/src/main/scala', 'rana/jvm/src/main/scala', 'rana/js/src/main/scala')
           for f in glob.glob(d + '/**/*.scala', recursive=True)
           # the test runner writes its own short texts for what it reports (no entry, nesting, host stack)
           if not f.endswith('/CaseRunner.scala')]
# codes of the table that this implementation has no place to report
NOT_REPORTED = {
    'E0999': 'an internal error of the OCaml checker',
    'R0006': 'an internal failure of the OCaml evaluator (a sum type value that called no arm)',
}

rows = []
for line in open(TABLE, encoding='utf-8'):
    if line.startswith('#') or not line.strip():
        continue
    code, text, cat = line.rstrip('\n').split('\t')
    rows.append((code, text, cat))

def retired(cat):
    return cat.startswith('retired')

errors = []
table = {}
for code, text, cat in rows:
    if code in table: errors.append(f'{code}: duplicate code')
    if not re.fullmatch(r'[EWR]\d{4}(\.note)?', code): errors.append(f'{code}: malformed code')
    if code.endswith('.note') and code[:-5] not in table:
        errors.append(f'{code}: the note comes before its diagnostic or has none')
    table[code] = (text, cat)

def unescape(t):
    out, i = [], 0
    while i < len(t):
        if t[i] == '\\' and i + 1 < len(t):
            out.append({'n': '\n', 't': '\t'}.get(t[i + 1], t[i + 1])); i += 2
        else:
            out.append(t[i]); i += 1
    return ''.join(out)

HOLE = '\x00'

def table_pattern(text):
    """the table's text as a regular expression: what is filled in matches anything"""
    parts = re.split(r'%(?:0?\d+)?[sdXc]', unescape(text))
    return re.compile('.*'.join(re.escape(p.replace('%%', '%')) for p in parts), re.S)

def string_literal(s, i):
    """the Scala string literal at s[i] (with an s or f prefix): (prefix, contents), or None"""
    prefix = None
    if s[i] in 'sf':
        prefix = s[i]; i += 1
    if s.startswith('"""', i) or s[i] != '"':
        return None
    i += 1; start = i
    while True:
        c = s[i]
        if c == '\\': i += 2; continue
        if c == '\n': return None
        if c == '"': return prefix, s[start:i]
        if prefix and s.startswith('${', i):
            depth = 0
            while True:
                if s[i] == '{': depth += 1
                elif s[i] == '}':
                    depth -= 1
                    if depth == 0: break
                elif s[i] == '"':
                    i += 1
                    while s[i] != '"': i += 2 if s[i] == '\\' else 1
                i += 1
        i += 1

def shown(prefix, t):
    """the text a literal shows, with HOLE for each interpolated part"""
    t = unescape(t)
    if not prefix:
        return t
    out, i = [], 0
    while i < len(t):
        if t[i] != '$':
            out.append(t[i]); i += 1; continue
        if t.startswith('$$', i):
            out.append('$'); i += 2; continue
        if t.startswith('${', i):
            depth, j = 0, i + 1
            while True:
                if t[j] == '"':
                    j += 1
                    while t[j] != '"': j += 1
                elif t[j] == '{': depth += 1
                elif t[j] == '}':
                    depth -= 1
                    if depth == 0: break
                j += 1
            i = j + 1
        else:
            i += re.match(r'\$[A-Za-z_][A-Za-z0-9_]*', t[i:]).end()
        if prefix == 'f':
            m = re.match(r'%(?:0?\d+)?[sdXc]', t[i:])
            if m: i += m.end()
        out.append(HOLE)
    return ''.join(out)

CODE = re.compile(r'"([EWR]\d{4})"')
used = set()
compared = set()
all_sources = ''
for f in sorted(SOURCES):
    s = open(f, encoding='utf-8').read()
    all_sources += s
    found = list(CODE.finditer(s))
    for k, m in enumerate(found):
        code = m.group(1)
        before = s[:m.start()].rstrip().rstrip(',').rstrip()
        after = s[m.end():].lstrip()
        listed = (k > 0 and before.endswith(found[k - 1].group(0))) or after.lstrip(',').lstrip().startswith('"E') \
            or after.lstrip(',').lstrip().startswith('"W') or after.lstrip(',').lstrip().startswith('"R')
        if listed:
            continue
        # a comparison with a code (e.code != "E0119") is not a report
        if re.search(r'(==|!=)\s*$', s[:m.start()]) or re.search(r'^\s*(==|!=)', s[m.end():]) or \
           re.search(r'Str\($', s[:m.start()]):
            continue
        used.add(code)
        where = f'{f}:{s.count(chr(10), 0, m.start()) + 1}'
        if code not in table:
            errors.append(f'{where}: {code} is not in {TABLE}'); continue
        if retired(table[code][1]):
            errors.append(f'{where}: {code} is a retired code')
        if after.startswith(','):
            rest = after[1:].lstrip()
            j = m.end() + (len(s[m.end():]) - len(rest))
            lit = string_literal(s, j) if rest[:1] in ('"', 's', 'f') else None
            if lit:
                compared.add(code)
                text = shown(*lit)
                # an interpolated part (HOLE) can only stand where the table fills something in
                if not table_pattern(table[code][0]).fullmatch(text):
                    errors.append(f'{where}: the text of {code} differs from the table: {text.replace(HOLE, "...")}')

for code, (text, cat) in table.items():
    if code.endswith('.note'):
        longest = max(re.split(r'%(?:0?\d+)?[sdXc]', unescape(text)), key=len)
        if longest and longest not in all_sources:
            errors.append(f'{code}: the note is not in the sources ({longest[:50]})')
    elif not retired(cat) and code not in used and code not in NOT_REPORTED:
        errors.append(f'{code}: not reported by the sources')
for code in NOT_REPORTED:
    if code in used: errors.append(f'{code} is reported now: take it out of NOT_REPORTED')

def md(s):
    s = s.replace('\\"', '"').replace('\\\\', '\\').replace('\\n', ' ').replace('%%', '%')
    return s.replace('|', '\\|')

kinds = {'E': 'check errors (exit code 2)', 'W': 'warnings', 'R': 'runtime failures (exit code 3)'}
lines = ['# Codes of diagnostics and runtime failures\n\n',
         'The list of diagnostics (check errors and warnings) and runtime failures that Rana reports (reference D65; '
         'the texts are implementation-defined). This file is generated by `tools/gen_messages.py` from '
         '`docs/messages.tsv`.\n\n',
         '- The first letter of a code is its kind: `E` is a check error (lexical, syntax, type, name, loading), '
         '`W` a warning, `R` a runtime failure.\n',
         '- A code never changes meaning once assigned. A code no longer used is kept as "retired" and never reused '
         'for another meaning.\n',
         '- Texts are English only (0.27.1). The output form is `file:line:column: kind [code]: text`, where kind is '
         'one of `syntax error`, `type error`, `runtime error` and `warning`.\n',
         '- Names, types, numbers and so on are filled in at `%s` and `%d`.\n',
         '- A row `code.note` is the note shown at a related position of the diagnostic `code` (N116). Notes have no '
         'code of their own.\n',
         '- ' + ', '.join(f'{c}' for c in NOT_REPORTED) + ' are kept for their meaning; this implementation has no '
         'place that reports them.\n\n']
for k in 'EWR':
    lines.append(f'## {k}: {kinds[k]}\n\n| Code | Text | Category |\n|---|---|---|\n')
    for code, text, cat in rows:
        if code.startswith(k):
            lines.append(f'| {code} | {md(text)} | {md(cat)} |\n')
    lines.append('\n')
out = ''.join(lines)

if errors:
    print('\n'.join(errors), file=sys.stderr)
    sys.exit(1)
if '--check' in sys.argv[1:]:
    if open(OUT, encoding='utf-8').read() != out:
        print(f'{OUT} is not up to date: run python3 tools/gen_messages.py', file=sys.stderr)
        sys.exit(1)
else:
    open(OUT, 'w', encoding='utf-8').write(out)
codes = sum(1 for r in rows if not r[0].endswith('.note'))
print(f'messages: {codes} codes ({sum(1 for r in rows if retired(r[2]))} retired), '
      f'{sum(1 for r in rows if r[0].endswith(".note"))} notes; {len(used)} reported by the sources, '
      f'{len(compared)} with their text compared')
