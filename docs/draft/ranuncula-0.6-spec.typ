#set document(title: "Ranuncula 0.6 の仕様(実装者向け)")
#set page(paper: "a4", margin: 2.2cm, numbering: "1")
#set text(font: ("New Computer Modern", "Noto Serif CJK JP", "Noto Sans CJK JP"), lang: "ja", size: 10.5pt)
#set heading(numbering: "1.1")
#set par(justify: true, leading: 0.8em)
#show raw: set text(font: ("DejaVu Sans Mono", "Noto Sans CJK JP"))
#show raw.where(block: true): block.with(fill: luma(245), inset: 8pt, radius: 3pt, width: 100%)

#align(center)[
  #text(size: 18pt, weight: "bold")[Ranuncula 0.6 の仕様]

  #text(size: 10pt)[実装者向け。2026-12-11]
]

#outline(indent: auto)

= この文書について

+ この文書は、Ranuncula 0.6 の構文と、0.1 から変わる意味を定める。0.5 の仕様(`ranuncula-0.5-spec.typ`)を置き換える。
+ この文書に書いていないこと(数の意味、標準ライブラリの関数の意味、Unicode の規則、wasm の拡張の受け渡しの形、終了コードなど)は、Ranuncula リファレンス 0.1 に従う。0.1 の名前は「名前の移し替え」の章の規則で読み替える。
+ 括弧の中の `A1` などは議論で付けた議題の ID、`N88` などは実装からの問いの番号である。版ごとの変更は「変更履歴」の章にまとめる。
+ 0.x の間は互換性を約束しない。
+ 診断の文面は英語で、番号を付ける。番号の割り当ては実装が決める。
+ 決めきれていない細部は、実装で決めてよい。決めたことは報告し、問いは N110 から番号を付ける。

= 設計の方針

+ 書きやすく、正確に、機械を隠す。計算をシンプルに書けることを優先する。
+ 書かなくてよいもの(メモリ管理など)は書かせない。書いていないことは勝手に実行しない。
+ 処理系は、整合性があればいくら複雑になってもよい。抑えるのは、OOP、場当たり的な構文、際限なく増える機能、テンプレート的な構文である。
+ 構文の原則: その記号をプログラマが書くということは、そこに必要があるということ。書いても書かなくてもよい記号は作らない。
+ 診断の原則: 処理系として意味が通るものはエラーにしない。目的から外れた使い方で、プログラマの想定と違うかもしれないものは警告にする。
+ 正確な有理数 `Num`、不変のデータ、クロージャ、例外を持たないこと、算術を前置で書くこと(`+ 1 2`)、遅延評価を保つ。

= 字句

== 空白とコメント
+ 空白の文字は、空白(U+0020)、タブ、改行(LF、CRLF)だけ。それ以外の空白の文字(U+3000、U+00A0 など)は、文字列とコメントの外ではエラー。
+ 改行と字下げは、どこでも空白と同じで、意味を持たない(A48)。
+ `;` から行末まではコメントである。`;;;` で始まるコメントは、すぐ下の定義の説明として道具が拾う(A29)。
+ 先頭の `#!` の行と BOM は読み飛ばす。

== 名前
+ 小文字の名前: 小文字の英字か、ASCII でない文字で始まり、英数字、`-`、`?` を含んでよい(`even?`、`fold-left`、`fact-5`、`全`)(A28、N93)。値、関数、フィールド、型変数に使う。
+ 大文字の名前: ASCII の大文字の英字で始まる。型、構成子、名前空間、効果に使う。
+ `_` で始まる名前は、外に見せない名前である(A25、A37)。`_half`、`_Positive`、`_Cache` のように使う。
+ 型の中の `_` と小文字の名前(`_a`、`_m`)は穴である(A8)。
+ パターンと引数の `_` 単独は、何にでも合い、名前を付けない。
+ 記号の名前: `+`、`-`、`*`、`/`、`=`、`<`、`<=`、`>`、`>=`、`^`、`~`、`|>`、`>>` など。`:` と `,` は名前の一部にならない。
+ 完全な名前: 大文字の名前を `.` でつなぎ、最後に名前を続ける(`List.length`、`Geo.Shapes.area`)。

== 予約語
次の 14 個は、どこでも名前に使えない(A2、A43、A50)。

```
type  alias  case  if  where  has  derive  deprecated
do  project  extern  effect  handle  resume
```

`entry`、`spec` は `project { }` の中の項目名で、予約語ではない。

== 記号
`\`、`.`、`->`、`<-`、`|`、`..`、`..=`、`@`、`:`、`,`、`( )`、`{ }`、`[ ]`、`%{`、`#record(`、`#copy(`、`#re(`。

== 数のリテラル
+ 10 進の整数と小数、指数表記、`0x` と `0b`、桁の区切り `_`、分数 `1/3`(空白を含まない)、`f` を付けた `Float`(`0.5f`)、負の数 `-3`。
+ 数の後ろに `..` が続くとき、`.` を小数点として読まない(`1..5` は `1`、`..`、`5`)。
+ `~3` の形のリテラルはない(A27)。`~` は符号を反転する関数である。

== 文字列(A52)
+ エスケープは `\n`、`\t`、`\r`、`\"`、`\\`、`\u{...}`。
+ `\(` から対応する `)` までは埋め込みである。中身は式 1 つで、その値を `display` で文字列にして前後とつなぐ。中の括弧の対応も数える。空の `\()` はエラー。
+ 文字列の中の `{` と `}` は、ただの文字である。
+ 文字として `\(` を書くときは `\\(`。

```
msg: "x is \(x), next is \(+ x 1)",
total: "total: \({ s: + a b, * s 2, })",
json: "{\"a\": 1}",
```

= 並びの区切り(A48)

+ 次の場所を「ブロック」と呼ぶ: 値のブロック `{ }`、名前空間の `{ }`、`do { }`、`project { }`、`effect 名前 { }`、ファイルの直下。
+ ブロックの中のもの(束縛、`do` の行、値のブロックの最後の式、効果の操作、設定の項目)は、すべて `,` で終える。最後のものにも書く。
+ `,` が足りなければエラー。エラーの文面では、`,` の位置を案内する(改行の位置を手がかりにしてよい)。
+ 括弧 `( )`、`[ ]`、`%{ }`、`#record( )` などの中と、型の中の効果の行 `{ }` の中では、`,` はエラー。要素は空白で区切り、適用は括弧で囲む。
+ ラムダの本体、`case` と `handle` のアームの本体は、次の `,` か閉じ括弧まで続く。
+ `derive`、`deprecated`、`where` は、その定義の `,` の前に書く。

```
total: xs
  |> map (\x. * x x)
  |> fold + 0,

describe: \n. case n
  | 0 -> "zero"
  | n -> "other",

small: { a: 1, b: 2, + a b, },
```

= プログラムの形

== ファイル(A14-4、N92、A50)
+ ファイルの直下は、すべての名前空間を含む最上位(root)である。名前空間の束縛、`project { }`、値の束縛を書ける(N105)。
+ ファイルの直下で束縛した名前空間(`Geo: { },`)は、最上位の名前空間である。`Main: { },` と書けば、最上位の `Main` になる。
+ ファイルの直下の値の束縛(名前空間に入っていない束縛)は、名前空間 `Main` に入る。これを書けるのは、プログラムの中で 1 つのファイルだけ。2 つ以上のファイルにあればエラーとし、両方のファイル名を示して、名前空間で囲むよう案内する。
+ ファイルの直下の値の束縛と、明示的な `Main: { },` の両方があれば、`Main` を 2 か所で束縛したことになり、エラー。
+ ファイルの名前と置き場所は、プログラムの意味に使わない。同じ名前の名前空間を 2 か所で束縛するとエラー。

== 読むファイル(A14-5)
+ フォルダを対象に起動したときは、その直下の `.rncl` をすべて読む。サブフォルダと、名前が `_` で始まるファイルは読まない。
+ ファイルを 1 つ指定して起動したときは、そのファイルだけを読む。

== `-e` と REPL(N92、N101)
+ `-e` に渡したものは、どのサブコマンドでも、REPL の 1 回の入力と同じに扱う。式なら評価して `inspect` の形で表示し、束縛なら定義する。`entry` は要らない。ファイルを渡すときは `-e` を付けない。
+ `rana test -e` は、入力で定義した `Test` 型の束縛も集めて実行する(N106)。
+ ブラウザ版の実行は、ファイルと同じに扱い、`entry` を求める。

== `project { }`(A14-5)
```
project { entry: Main.main, spec: 0.6, },
```
+ プログラム全体で 1 つまで。どのファイルの直下に置いてもよい。
+ 項目は `entry` と `spec` だけ。知らない項目、重複はエラー。中は評価しない。
+ `entry`: 完全な名前。
+ `spec`: 引用符のない版の形(`0.6`、`0.6.1`)。`project` の中の `spec` でだけ書ける。動かしている Rana の版と最初の 2 つの数(1.0 以降は最初の 1 つ)を比べ、違えば警告。
+ `entry` がなければ、`rana run` はエラーで、何も実行しない。`rana check`、`rana test`、`rana repl` は `entry` がなくても動く。

== `entry` の値(A20-1、A43-13、N88、N102)
+ 型が `Eff {Io} a`(`Io a`)なら、入出力を実行し、`a` は捨てる。
+ `Eff` で、`Io` 以外の効果が残っていれば、検査の段階のエラー(受け止められていない効果がある)。
+ `Eff` でなく `inspect` を持つ型なら、評価して `inspect` の形で表示する。
+ 型が決まらなければ、検査の段階のエラー(型注釈か `@` を案内する)。
+ 型が決まって `inspect` を持たなければ、検査の段階のエラー。上とは別の番号を付ける。
+ 終了コードは 0.1 と同じ。

= 束縛

== 形(A13)
+ 束縛は `名前: 右辺`。`:` の前後の空白は任意で、`rana fmt` は `名前: 右辺` にそろえる。
+ 型注釈と実装は、同じ名前の 2 つの束縛に分けて書く。値のブロックと `do` の中でも型注釈を書ける(A40)。

== 左辺が大文字の名前のとき(A50)
+ `名前: { ... }` は名前空間の束縛である(「名前空間」の章)。
+ `名前: 完全な名前` で、右辺が名前空間を指すなら、名前空間の別名である。
+ 型の定義は `type`、効果の定義は `effect` で書く。

== 右辺の判定(A13-2)
左辺が小文字の名前のとき、次の順に判定する。
+ 右辺が `\`、`case`、`do`、`{`、`extern`、`handle` で始まれば、値の束縛。
+ 右辺全体が括弧で囲まれていれば、値の束縛。
+ 括弧の外に `->` があれば、型注釈。
+ 先頭が型の名前なら、型注釈。
+ それ以外は、値の束縛(`x: _a` も値の束縛で、`_a` は値の名前として探す。N90)。

型注釈として読んで型にならなければエラーとし、近い名前の型か、構成子の適用の括弧を案内する。

== 分解(A13-3)
+ 左辺にパターンを書ける: `(Pair x y): p,`、`(User (name n)): u,`。
+ 分解できるのは、構成子が 1 つの型と `_` だけ。それ以外はエラーで、`case` を案内する。

== 値のブロック(A1、A1-2)
+ 値のブロック `{ }` は、0 個以上の束縛と、最後の 1 つの式からなる。値は最後の式の値。
+ 中の束縛は、書いた順序に関係なく、互いに見える。
+ 同じブロックの中で同じ名前を 2 回束縛するとエラー(型注釈と実装の組、型ごとの実装は除く)。
+ 最後が束縛ならエラー。中身のない `{}` もエラー。
+ 途中に名前のない式があれば警告とし、その式は評価しないことと、`do { }` を案内する。
+ 束縛のない `{ e, }` は `(e)` と同じ意味で、警告とし、`( )` を案内する。
+ 値のブロックの中で名前空間を束縛することはできない。

== 自分自身の参照(A35、N89)
+ 束縛が自分自身(または、互いに参照し合う束縛の集まり)を参照してよいのは、次のどちらかのときだけ。
  - 右辺が `\` で始まる。
  - 右辺の先頭が構成子の適用かリストのリテラルで、参照がその引数の中にある。
+ 判定は型ではなく、書いた形で行う。

```
ones: Cons 1 ones,                     ; よい
go: \n. + n (go (- n 1)),              ; よい
f: Maybe.get-or (\x. x) (Some f),      ; エラー
x: + x 1,                              ; エラー
```

= 式

== 適用と演算
+ 適用は前置で左結合(A5)。部分適用ができる。
+ 中置で書ける関数は `|>` と `>>` だけ(A10-2)。適用が最も強く、次が `>>`、最も弱いのが `|>`。どちらも左結合。
+ 順序が意味を持つ演算の部分適用(`map (- 1) xs` は 1 から引く)は、ラムダで書く慣習とし、リファレンスに注意を書く(A41)。

== ラムダ(A6、A24、A42)
```
add: \x y. + x y,
area: \(w Num) (h Num). * w h,
dist: \(Pair x y). + (* x x) (* y y),
const: \x _. x,
```
+ 引数の並びの後の `.` で本体が始まる。`rana fmt` は `.` の後に空白を 1 つ入れる。
+ 括弧の中の先頭が小文字なら名前と型(`\(p (Pair Num Text)).`)、大文字なら構成子のパターン(分解)。
+ `\x y. e` は `\x. \y. e`。引数での分解は、束縛での分解と同じ制限。

== リテラル(A10、A34)
```
xs: [1 2 3],
r1: [1 .. 5],          ; [1 2 3 4]
r2: [1 ..= 5],         ; [1 2 3 4 5]
m: %{"a" 1 "b" 2},
s: Set.of [1 2 3],
re: #re("a+"),
```
+ 範囲: 両端は `Num` の atom。`[a ..= b]` は `List.range a b`、`[a .. b]` は `List.range-until a b` に展開する。`[a .. a]` は `[]`、`[a ..= a]` は `[a]`、`b < a` ならどちらも `[]`(N100)。刻みと終わりのない範囲はない。パターンに範囲は書けない。
+ `%{k1 v1 k2 v2}` は `Map.of [(Pair k1 v1) (Pair k2 v2)]`。要素の数が奇数ならエラー。
+ 展開に使う名前は、常にプレリュードのものを指す。

== `case`(A15、A16)
```
describe: \n. case n
  | 0 -> "zero"
  | 1 | 2 -> "small"
  | n if (< n 0) -> "negative"
  | n -> "other",
```
+ アームは `| パターン -> 本体`。`| p1 | p2 ->` は「または」、`| p if 式 ->` はガード。
+ `case` を入れ子にするときは、内側を括弧で囲む。
+ `if` 式、`when`、`unless` はない(A36)。

== `do`(A18、A43-5、A43-8、N95)
```
add-texts: \a b. do {
  x <- Text.to-num a,
  y <- Text.to-num b,
  pure (+ x y),
},
```
+ 上から順に実行する。`x <- e,` は実行して結果を `x` に入れる。`x: e,` は普通の束縛で、前の行の名前だけを使える。名前のない行は実行して結果を捨てる。最後の行が全体の値。
+ `do` は `then` の連鎖に展開する。`Maybe`、`Result e`、`List`、`Eff r` に使える。
+ `Maybe`、`Result e`、`List` の `do` では、型を混ぜられない。
+ `do` の型がほかから決まらなければ、`Eff` の `do` とする。`Eff` の `do` では、`<-` の右が `Result e a` なら `Fail e` の操作として扱う。`Maybe` は自動では変えない。

== `#record` と `#copy`(A17)
```
u: #record(User (name "rei") (age 20)),
w: #copy(User u (age 21)),
n: User.name u,
```

= パターン

+ リテラル、`_`、小文字の名前、構成子と引数のパターン。
+ フィールドの名前での分解(A23): `User (name n)`。
+ リストのパターン(A22): `[]`、`[x]`、`[a b]`、`[x ..rest]`、`[a b ..rest]`、`[..init x]`、`[x ..mid y]`。`..` は 1 回まで。前のモードと後ろのモードに分けて実装する。
+ 外に見せない構成子は、その名前空間の外ではパターンにも書けない。

= 型

== 型の書き方
+ `->` は中置で右結合。型の適用は前置。
+ 型変数は小文字の名前(A30)。穴は `_a`、型の引数をとる穴は `_m a`。
+ 制約は `where 型変数 has 名前...`(A8-6)。

== 型の定義(A11、A17、A37、A49)
```
type Maybe a: | None | Some a,
type Color:
  | Red
  | Green
  derive inspect =,
type Point: | Point Num Num,
type User: | User (name Text) (age Num),
type Positive: | _Positive Num,
alias Pos: Pair Num Num,
```
+ すべての構成子の前に `|` を書く。構成子が 1 つでも書く。
+ `derive` で作れる実装は `=`、`inspect`、`display`、`<`(A53)。外に見せない構成子の型にも `inspect` を作れて、中の形のまま表示する(A45)。
+ フィールドの取り出し関数 `型.フィールド` は、すべての構成子に共通するフィールドだけ作られる。名前が `_` で始まるフィールドの取り出し関数は外に見せない。
+ 組は `Pair` だけ(A38)。

== 型ごとの実装(A8、A47)
```
area: _a -> Num,
area @Rect: \(Rect w h). * w h,
n: fold + 0 (pure @List 5),
```
+ 穴の型は、名前空間の直下の定義(または互いに参照し合う定義の集まり)の推論が終わった時点で、具体的な型なら実装を選び、定義の型に現れる型変数なら制約として残し、どこにも現れなければエラー(`@` を案内)。
+ `@型` は、推論で決まるときは省いてよい。
+ 孤児の実装はエラー。

= 効果(A43)

== 効果のある計算の型(A51)
+ `Eff 行 a` は、行に挙げた効果を起こしうる、`a` を返す計算(手順)の型である。値を作った時点では何も起きない。
+ 行は効果の集まりで、空白で区切る: `{Io (Fail Error)}`。適用は括弧で囲む。順序に意味はなく、同じ効果を 2 つ含められない。
+ 残りの効果の変数は `..r`: `{(Fail e) ..r}`、`{..r}`。
+ `Io a` は `Eff {Io} a` の別名。

== 推論と型注釈(A43-7、N96)
+ 効果の行は推論する。型注釈に書いた閉じた行は「この効果だけを起こす」の意味。起こしうる効果が少ない計算は、多い計算が求められる場所に置ける。
+ 型を表示するときは、正の位置に 1 回だけ現れる行の変数を閉じてよい。行の効果は `Io` を先頭に、残りを名前の順に並べる。

== 効果の宣言(A43-3)
```
effect Ask a { ask: Unit -> a, },
effect Fail e { fail: e -> a, },
```
+ 操作は `名前.操作` で呼び、呼んだ結果は `Eff {(名前 引数) ..r} 結果の型`。
+ 効果と同じ名前の名前空間(`Ask: { ... },`)は、型と同じくまとめられる。

== ハンドラ(A43-4、A43-9、A43-10、N97、N98)
```
r: Eff.run (handle greet
  | Ask.ask _ -> resume "rei"),

Fail.catch: (e -> a) -> Eff {(Fail e) ..r} a -> Eff {..r} a,
Fail.catch: \h c. handle c
  | Fail.fail e -> h e,
```
+ `handle 計算` の後に、`| 効果.操作 引数のパターン -> 本体` のアームを並べる。`| pure x -> 本体` で、最後まで進んだときの値を変えられる。
+ アームに書かなかった操作は、外側に任せる。ある効果の操作をすべて扱ったときだけ、その効果を行から外す。
+ アームの本体の型は `Eff {..r} b`。本体の型が `Eff` でなければ、`pure` で包む。
+ `resume v` は、`v` を操作の結果として、止まった計算を続ける(深いハンドラ)。アームの中で 1 回まで。2 回目は実行時のエラー。同じアームの中で明らかに 2 回使っているときは、検査の段階で警告。`resume` を使わなければ、残りは捨てる。
+ 入れ子の `handle` では、内側が先に受け止める。
+ `Eff.run: Eff {} a -> a`。

== 標準の効果と、純粋との境界(A43-2、A43-11)
+ `Io`: 処理系の外とのやりとり。1 つの効果。`Io` の操作もハンドラで受け止められる。`entry` まで残った操作は、Rana の実行系が行う。
+ `Fail e`: `Fail.fail`、`Fail.from-result`、`Fail.from-maybe`、`Fail.catch`、`Fail.to-result`。
+ 引数だけで結果が決まる関数は、失敗を値(`Result`、`Maybe`)で返す。外とやりとりする関数は `Io` を起こし、その失敗は `Fail Error` で起こす(`Io.read-file: Text -> Eff {Io (Fail Error)} Text`)。入力の終わりは値で返す(`Io.read-line: Eff {Io} (Maybe Text)`)。
+ 乱数は純粋な生成器と種のまま。`Debug.trace` は 0.1 と同じ。

= 名前空間(A14、A50)

```
Geo: {
  type Rect: | Rect (w Num) (h Num),
  area: \(Rect w h). * w h,
  _helper: 1,
  Shapes: {
    unit: (Rect 1 1),          ; 構成子が型と同じ名前なので括弧が要る(N104)
  },
},

Main: {
  S: Geo.Shapes,
  main: Io.println "\(Geo.area S.unit)",
},
```
+ 大文字の名前に `{ }` を束縛すると、名前空間になる。名前空間の `{ }` に最後の式は置けない。
+ 名前空間は値ではない。関数に渡したり返したりできない。
+ 名前空間を束縛できるのは、名前空間の中(ファイルの直下を含む)だけ。
+ 別名 `S: Geo.Shapes,` は、書いた名前空間の中で順序に関係なく使え、外には見えない。別名を通しても `_` で始まる名前は見えない。
+ 名前の探し方は 0.1 と同じ。`_` で始まる名前は、その名前空間とその内側からだけ見える。
+ 同じ場所の `type X`(または `effect X`)と `X: { }` は、1 つの名前空間にまとめる。型の定義からできる名前と中の名前がぶつかればエラー。
+ 非推奨(A21): 定義の `,` の前に `deprecated "説明"` を書く。名前空間の外からの参照で警告(W)。

= wasm の拡張(A14-6)
```
Crypto: {
  sha256: Text -> Text,
  sha256: extern "ext/hash.wasm" "sha256",
},
```
+ 型注釈は必須。`Io` を起こす関数は `Eff {Io} a` で書く。受け渡しの形は 0.1 と同じ(版 2)。

= 試験(A20-2、A43-14、N99)
```
fact-5: Test.eq "fact 5" (fact 5) 120,
greet-test: Test.eq "greet" (Test.run-io ["rei"] greet) (Pair ["hello, rei"] Unit),
```
+ 試験は、名前空間の直下の `Test` 型の束縛。`type Test: | Pass | Failure Text`。
+ `Test.run-io: List Text -> Eff {Io} a -> Pair (List Text) a`。標準入出力の操作だけを扱い、それ以外の `Io` の操作に出会えば実行時の失敗とする。
+ 1 つの試験の中で実行時の失敗が起きたら、その試験の失敗として報告し、ほかの試験を続ける。実行時の失敗があれば、終了コードは 3。

= 標準ライブラリとプレリュード

== 名前の移し替え
+ 名前空間は大文字で始める(`List`、`Text`、`Num`、`Float`、`Array`、`Map`、`Set`、`Bytes`、`Io`、`Path`、`Math`、`Regex`、`Random`、`Debug`、`Test`、`Maybe`、`Result`、`Fail`、`Eff`、`Rana`)。
+ 関数の名前と、データを最後に受け取る引数の順序は変えない。リストから作る関数は `X.of`。
+ 構成子は大文字。

== 共通の名前(A47)
```
map: (a -> b) -> _m a -> _m b,
fold: (b -> a -> b) -> b -> _m a -> b,
then: (a -> _m b) -> _m a -> _m b,
pure: a -> _m a,
```
+ `map`: `List`、`Array`、`Maybe`、`Result e`、`Map k`、`Eff r`。`fold`: `List`、`Array`、`Maybe`、`Set`、`Map k`。`then`、`pure`: `List`、`Maybe`、`Result e`、`Eff r`。
+ 名前空間の同じ関数は置かない。`Text.map`、`Set.map` は残す。

== `Maybe`、`Result`、`Error`(A33、A46)
+ `Maybe.get-or`、`Maybe.flatten`、`Maybe.to-result`、`Result.map-err`、`Result.get-or`、`Result.flatten`、`Result.to-maybe`。
+ `Result e a`(失敗の型が先)。
+ `type Error: | InvalidNumber | OutOfRange | DivisionByZero | FileNotFound Text | PermissionDenied Text | IoError Text | InvalidRegex Text | InvalidUtf8 derive inspect =,`
+ `Io.read-lines`、`List.range-until` を置く。`Io.or-exit` は置かない。
+ `strict-deep: a -> a` を置く(N108)。値の全体(構成子の中のフィールドを含む)を評価してから返す。0.1 の `strict` は外側の構成子までしか評価しない。終わりのないデータ(`ones` など)に使うと止まらないことを、リファレンスに書く。関数の中身は評価しない。

== `inspect` と `display`(A32、A53)
`inspect`(0.2 までの `show`)は、そのまま貼り付ければ同じ値になる形を返す。

```
42   0.25   1/3   -3   0.5f   nan   inf   -inf
"a\n{b}\\(c"
True   Some 120   Some (Some 1)   Some -3   Pair 1 "a"
[1 2 3]   %{"apple" 120 "pear" 90}   Set.of [1 2 3]
#record(User (name "rei") (age 20))   Some (_Positive 5)
```
+ 括弧の中に `,` は入れない。
+ `display` は、`Text` を引用符なしで返し、それ以外は `inspect` と同じ。
+ 関数や `Eff` の値は `inspect` を持たない。

= 道具
+ `rana fmt`: `名前: 値`、`\x. 本体`、ブロックの中のものの後ろの `,`、字下げは 2 ずつ(字下げは見た目のためだけ)。改行は足さない。`,` が足りないソースは整形しない。
+ `rana check` の型の出力は `Name: Type`。
+ LSP: `,` の足りない場所に、改行の位置を手がかりにした直し方(クイックフィックス)を出す。
+ `rana lsp`、`rana doc`、`rana repl`、ブラウザ版、tree-sitter-ranuncula を合わせる。
+ 非推奨の名前の使用は警告(W)。

= 変更履歴

== 0.6
+ `strict-deep` を置いた(N108)。
+ ファイルの直下の名前空間は最上位で、値の束縛だけが `Main` に入ることを明確にした(N105)。
+ `rana test -e` は入力の試験も実行する(N106)。
+ 名前空間の例の `unit: Rect 1 1` を `unit: (Rect 1 1)` に直した(N104)。
+ 診断の番号の範囲は実装が決める(N107)。プレリュードを定義の順に検査するのは実装の詳細(N109)。

== 0.5(0.4 からの変更)
+ 並びの区切りを、字下げ(A44)から終端の `,`(A48)に改めた。改行と字下げは意味を持たない。
+ 空白の文字を、空白、タブ、改行に限った。
+ 型の定義で、すべての構成子の前に `|` を書く(A49)。
+ 名前空間を、大文字の名前に `{ }` を束縛して作る(A50)。予約語 `ns` をなくした。別名は `S: Geo.Shapes,`。
+ 効果の行を空白で区切る(A51)。
+ 文字列の埋め込みを `\(式)` に改めた(A52)。`\{` のエスケープはなくした。
+ `show` を `inspect` に改名した(A53)。
+ 束縛のない値の `{ e }` は警告。
+ N95 から N103 への答えを入れた(N95 `do` の型が決まらなければ `Eff`、N96 表示、N97 `resume`、N98 行から外す条件、N99 試験の失敗、N100 範囲の端、N101 `-e`、N102 `entry` のエラーの番号を分ける、N103 は A52 で解消)。

= 例

```
; main.rncl
project { entry: Main.main, },

;;; Area of a circle, using 355/113 as pi.
circle-area: \r. * (* r r) 355/113,

fact: Num -> Num,
fact: \n. case n
  | 0 -> 1
  | n if (< 0 n) -> * n (fact (- n 1))
  | _ -> 0,

squares: [1 ..= 4]
  |> map (\x. * x x)
  |> fold + 0,

ones: Cons 1 ones,

read-number: do {
  line <- Io.read-line,
  s <- Fail.from-maybe (IoError "no input") line,
  n <- Text.to-num s,
  pure (* n 2),
},

main: do {
  n <- Fail.catch (\e. 0) read-number,
  Io.println "double: \(n), fact: \(fact 5), squares: \(squares)",
},

fact-5: Test.eq "fact 5" (fact 5) 120,
first-three: Test.eq "ones" (List.take 3 ones) [1 1 1],
read-test: Test.eq "read"
  (Test.run-io ["21"] (Fail.to-result read-number))
  (Pair [] (Ok 42)),
```

```
; geo.rncl
Geo: {
  type Rect: | Rect (w Num) (h Num),
  type Circle: | Circle (r Num),

  area: _a -> Num,
  area @Rect: \(Rect w h). * w h,
  area @Circle: \(Circle r). * (* r r) 355/113,

  total-area: List a -> Num where a has area,
  total-area: \xs. xs
    |> map area
    |> fold + 0,
},
```

```
; pos.rncl
Pos: {
  type Positive: | _Positive Num
    derive inspect =,

  make: Num -> Maybe Positive,
  make: \n. case n
    | n if (< 0 n) -> Some (_Positive n)
    | _ -> None,

  value: \(_Positive n). n,
},
```

```
; people.rncl
People: {
  type User: | User (name Text) (age Num)
    derive =,

  User: {
    adult?: \(User (age a)). <= 20 a,
    greet: \u. "hello, \(User.name u)",
    hello: greet
      deprecated "use People.User.greet",
  },

  _default-age: 20,
  make: \n. #record(User (name n) (age _default-age)),
},
```

```
; greet.rncl(利用者の効果)
Greet: {
  effect Ask a { ask: Unit -> a, },

  greet: do {
    name <- Ask.ask Unit,
    pure "hello, \(name)",
  },

  with-name: \v c. handle c
    | Ask.ask _ -> resume v,

  r: Eff.run (with-name "rei" greet),
},
```

```
; app.rncl(失敗の型をそろえる)
App: {
  type AppError:
    | NoInput
    | Bad Error
    derive inspect =,

  read-number: do {
    line <- Io.read-line,
    s <- Fail.from-maybe NoInput line,
    n <- Result.map-err Bad (Text.to-num s),
    pure (* n 2),
  },
},
```

= 保留
+ A12 値の型の和。
+ 穴を 2 種類以上使う宣言。
+ 穴だけの型注釈(`zero: _a`)。
+ `Array` へのリストのパターン。
+ `map`、`fold` 以外の共通の名前。
