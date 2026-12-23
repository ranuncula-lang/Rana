#!/usr/bin/env python3
"""Runs programs that use a lot of memory under many limits: a run has to end by itself, with a result or with an error
(R0001 or R0016), never with a signal or a panic. Linux only (`ulimit -v` stands for a computer without more memory).

usage: test-memory.py RANA [PREFIX]  (VERBOSE=1 shows each run)"""
import concurrent.futures, os, re, resource, subprocess, sys, tempfile, time

rana, prefix = os.path.abspath(sys.argv[1]), sys.argv[2] if len(sys.argv) > 2 else ""
MB = 1 << 20
# --max-memory and the address space
LIMITS = [(None, 900), (None, 400), ("4G", 1200), ("4G", 700), ("4G", 150), ("400M", 3000), ("100M", 3000), ("200M", 250),
          ("30M", 3000), ("3M", 3000), ("1K", 3000)]
SECONDS = 60

long_text = 'long: Text.repeat 20000000 "ab c",\n'
doubled = "grow: \\f n x. case (= n 0) | True -> x | False -> grow f (- n 1) (f x),\n"
# the name, and the program without its entry; `main` is a value whose text is written
PROGRAMS = {
    "recursion": "f: \\n. + 1 (f (+ n 1)),\nmain: f 0,",
    "recursion-text": 'f: \\n. Text.join "" [(f (+ n 1))],\nmain: f 0,',
    "recursion-million": "f: \\n. case n | 0 -> 0 | n -> + 1 (f (- n 1)),\nmain: f 1000000,",
    "list-kept": "xs: List.range 1 100000000,\nmain: + (length xs) (List.sum xs),",
    "list-shown": "main: List.range 1 10000000,",
    "list-infinite": "main: length (List.iterate (\\n. + n 1) 0),",
    "list-sorted": "main: List.sum (List.sort (map (\\n. mod 7919 n) (List.range 1 1000000))),",
    "list-reversed": "main: length (reverse (List.range 1 20000000)),",
    "text-repeated": long_text + "main: length long,",
    "text-doubled": doubled + 'main: length (grow (\\t. cat t t) 40 "abcdefgh"),',
    "text-joined": doubled + 'main: length (grow (\\t. Text.join t (List.repeat 9 t)) 12 "ab"),',
    "text-padded": 'main: length (Text.pad-start 100000000 "ab" "x"),',
    "text-replaced": doubled + 'main: length (grow (\\t. Text.replace "a" "aa" t) 40 "a"),',
    "text-split": long_text + 'main: length (Text.split " " long),',
    "text-graphemes": long_text + "main: length (Text.graphemes long),",
    "text-code-points": long_text + "main: length (Text.code-points long),",
    "text-reversed": long_text + "main: length (reverse long),",
    "text-upper": long_text + "main: length (Text.upper long),",
    "text-shown": long_text + "main: long,",
    "text-shown-often": long_text + "main: List.repeat 20 long,",
    "bytes": long_text + "main: length (Bytes.to-nums (Bytes.of-text long)),",
    "bytes-hex": long_text + "main: length (Bytes.to-hex (Bytes.of-text long)),",
    "integer-squared": doubled + "main: grow (\\n. * n n) 22 3,",
    "integer-power": "main: mod 7 (^ 2 1000000000),",
    "integer-list": "x: ^ 2 200000000,\nxs: map (\\k. + k x) (List.range 1 1000),\nmain: + (length xs) (List.sum (map (mod 7) xs)),",
    "integer-text": "main: length (display (^ 7 2000000)),",
    "fraction-squared": doubled + "main: grow (\\n. * n n) 15 (/ 3 7),",
    "array": "main: length (Array.range 1 50000000),",
    "array-doubled": doubled + "main: length (grow (\\a. cat a a) 40 (Array.of [1 2 3])),",
    "map": "main: length (fold (\\m n. Map.insert n n m) Map.empty (List.range 1 300000)),",
    "map-listed": "main: length (Map.to-pairs (Map.of (map (\\n. Pair n n) (List.range 1 300000)))),",
    "json-written": "main: length (Json.write (Json.Array (List.repeat 20000000 (Json.Number 12345)))),",
    "json-doubled": doubled + "main: length (Json.write (grow (\\j. Json.Array [j j]) 40 Json.Null)),",
    "json-parsed": 'main: map (\\_. 1) (Json.parse (cat "[" (cat (Text.repeat 20000000 "1,") "1]"))),',
    "json-nested": 'main: map (\\_. 1) (Json.parse (Text.repeat 30000000 "[")),',
    "regex-all": long_text + 'main: length (Regex.find-all #re("[a-c]") long),',
    "regex-replaced": long_text + 'main: length (Regex.replace #re("[a-c]") "xyzxyz" long),',
    "strict-deep": "main: length (strict-deep (map (\\n. [n n]) (List.range 1 20000000))),",
    "shared-shown": "type T: | L | N T T derive = inspect,\ng: Num -> T -> T,\ng: \\n t. case n | 0 -> t | n -> g (- n 1) (N t t),\nmain: g 40 L,",
    # the frames up to the handler are copied for each operation, so the depth is not large
    "effect-deep": "effect Ask { ask: Unit -> Num, },\n"
                   "first: \\n. case n | 0 -> pure 0 | n -> do { t <- pure (Text.repeat 1000000 (display n)), y <- first (- n 1), "
                   "z <- Ask.ask Unit, pure (+ (+ y z) (length t)), },\n"
                   "main: Eff.run (handle (first 1000) | Ask.ask _ -> resume 1),",
    "effect-deep-handled": "effect Ask { ask: Unit -> Num, },\n"
                   "down: \\n. case n | 0 -> Ask.ask Unit | n -> do { y <- down (- n 1), z <- Ask.ask Unit, pure (+ y z), },\n"
                   "main: Eff.run (handle (down 10000) | Ask.ask _ -> resume 1),",
    "io-all": "main: do { xs <- collect (map (\\n. pure n) (List.range 1 5000000)), Io.println (display (List.sum xs)), },",
    "io-run": long_text + 'main: length (display (Test.run-io [] (do { Io.print long, Io.print long, Io.print long, Io.print long, Io.print long, Io.print long, }))),',
    "io-loop": 'loop: Unit -> Eff {Io} Unit,\nloop: \\u. do { Io.print "0123456789012345678901234567890123456789", loop u, },\nmain: length (display (Test.run-io [] (loop Unit))),',
}


def run(work, name, limit):
    most, space = limit
    command = [rana, "run", *(["--max-memory", most] if most else []), f"{work}/{name}.rana"]
    start = time.time()
    try:
        limits = lambda: resource.setrlimit(resource.RLIMIT_AS, (space * MB, space * MB))
        r = subprocess.run(command, preexec_fn=limits, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=SECONDS)
        size, errors, code = len(r.stdout), r.stderr.decode("utf-8", "replace"), r.returncode
    except subprocess.TimeoutExpired:
        return name, limit, time.time() - start, "still runs", True
    found = re.search(r"R\d{4}", errors)
    is_good = code == 0 and not errors or code == 3 and found is not None and found[0] in ("R0001", "R0016")
    said = f"{size} bytes" if code == 0 else f"exit code {code}: {errors.strip()[:300]}"
    return name, limit, time.time() - start, said, not is_good


with tempfile.TemporaryDirectory() as work:
    names = [n for n in PROGRAMS if n.startswith(prefix)]
    for n in names:
        with open(f"{work}/{n}.rana", "w") as f:
            f.write("project { entry: Main.main, },\n" + PROGRAMS[n] + "\n")
    # a run takes up to a gigabyte
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        results = list(pool.map(lambda r: run(work, *r), [(n, l) for n in names for l in LIMITS]))
bad = 0
for name, (most, space), seconds, said, is_bad in results:
    bad += is_bad
    if is_bad or os.environ.get("VERBOSE"):
        print(f"{'FAIL' if is_bad else 'ok  '} {name} --max-memory {most} with {space} MB: {seconds:.2f} s, {said}")
print(f"{len(results) - bad}/{len(results)} runs ended by themselves, the longest took {max(r[2] for r in results):.1f} s")
sys.exit(bad > 0)
