#set document(title: "Ranuncula 0.4 の仕様(実装者向け)")
#set page(paper: "a4", margin: 2.2cm, numbering: "1")
#set text(font: ("New Computer Modern", "Noto Serif CJK JP", "Noto Sans CJK JP"), lang: "ja", size: 10.5pt)
#set heading(numbering: "1.1")
#set par(justify: true, leading: 0.8em)
#show raw: set text(font: ("DejaVu Sans Mono", "Noto Sans CJK JP"))
#show raw.where(block: true): block.with(fill: luma(245), inset: 8pt, radius: 3pt, width: 100%)

#align(center)[
  #text(size: 18pt, weight: "bold")[Ranuncula 0.4 の仕様]

  #text(size: 10pt)[実装者向け。2026-12-10]
]

#outline(indent: auto)

= この文書について

+ この文書は、Ranuncula 0.4 の構文と、0.1 から変わる意味を定める。0.2 の構文の仕様(`ranuncula-0.2-syntax.typ`)を置き換える。0.3 は出さず、0.2 の次は 0.4 とする。
+ この文書に書いていないこと(数の意味、標準ライブラリの関数の意味、Unicode の規則、wasm の拡張の受け渡しの形、終了コードなど)は、Ranuncula リファレンス 0.1 に従う。0.1 の名前は「名前の移し替え」の章の規則で読み替える。
+ 括弧の中の `A1` などは議論で付けた議題の ID、`N88` などは実装からの問いの番号である。0.2 からの変更点は「0.2 からの変更」の章にまとめる。
+ 0.x の間は互換性を約束しない。0.4 は 0.2 の構文を読まない。
+ 診断の文面は英語で、番号を付ける。番号の割り当ては実装が決める。
+ 決めきれていない細部は、実装で決めてよい。決めたことは報告し、問いは N95 から番号を付ける。

= 設計の方針

+ 書きやすく、正確に、機械を隠す。計算をシンプルに書けることを優先する。
+ 書かなくてよいもの(メモリ管理など)は書かせない。書いていないことは勝手に実行しない。
+ 処理系は、整合性があればいくら複雑になってもよい。抑えるのは、OOP、場当たり的な構文、際限なく増える機能、テンプレート的な構文である。
+ 正確な有理数 `Num`、不変のデータ、クロージャ、例外を持たないこと、算術を前置で書くこと(`+ 1 2`)、遅延評価を保つ。

= 字句

== コメントと空白
+ `;` から行末まではコメントである。`;;;` で始まるコメントは、すぐ下の定義の説明として道具が拾う(A29)。
+ 先頭の `#!` の行と BOM は読み飛ばす。
+ 行頭の字下げに使えるのは空白だけで、行頭にタブがあればエラー(A44)。

== 名前
+ 小文字の名前: 小文字の英字か、ASCII でない文字で始まり、英数字、`-`、`?` を含んでよい(`even?`、`fold-left`、`fact-5`、`全`)(A28、N93)。値、関数、フィールド、型変数に使う。ASCII でない文字で始まる名前は、すべて小文字の名前である。
+ 大文字の名前: ASCII の大文字の英字で始まる。型、構成子、名前空間、効果に使う。
+ `_` で始まる名前は、外に見せない名前である(A25、A37)。値の名前(`_half`)、構成子と型の名前(`_Positive`)に使える。
+ 型の中の `_` と小文字の名前(`_a`、`_m`)は穴である(A8)。型の中で `_` の後が大文字なら、外に見せない型の名前である。
+ パターンと引数の `_` 単独は、何にでも合い、名前を付けない。
+ 記号の名前: `+`、`-`、`*`、`/`、`=`、`<`、`<=`、`>`、`>=`、`^`、`~`、`|>`、`>>` など。`:` は名前の一部にならない。
+ 完全な名前: 大文字の名前を `.` でつなぎ、最後に名前を続ける(`List.length`、`Geo.Shapes.area`)。

== 予約語
次の 15 個は、どこでも名前に使えない(A2、A43)。

```
type  alias  case  if  where  has
derive  deprecated  do  ns  project  extern
effect  handle  resume
```

`entry`、`spec` は `project { }` の中の項目名で、予約語ではない。

== 記号
`\`、`.`、`->`、`<-`、`|`、`..`、`..=`、`@`、`:`、`,`、`( )`、`{ }`、`[ ]`、`%{`、`#record(`、`#copy(`、`#re(`。

== 数のリテラル
+ 10 進の整数と小数、指数表記、`0x` と `0b`、桁の区切り `_`、分数 `1/3`(空白を含まない)、`f` を付けた `Float`(`0.5f`)、負の数 `-3`。
+ 数の後ろに `..` が続くとき、`.` を小数点として読まない(`1..5` は `1`、`..`、`5`)。
+ `~3` の形のリテラルはない(A27)。`~` は符号を反転する関数である。

== 文字列
+ エスケープは `\n`、`\t`、`\r`、`\"`、`\\`、`\u{...}`、`\{`(A26)。
+ 文字列の中の `{` から対応する `}` までは埋め込みである。中身は普通の `{ }` と同じ規則の式のブロックで、その値を `display` で文字列にして前後とつなぐ。埋め込みの中の改行はコードの改行で、文字列には入らない。
+ 埋め込みの外の `}` は、ただの文字である。

= 並びの区切り(A44)

== ブロックと字下げ
+ 次の場所を「ブロック」と呼ぶ: `{ }`、`ns 名前 { }`、`do { }`、`project { }`、`effect 名前 { }`、ファイルの直下。
+ ブロックの中には、束縛、`do` の行、最後の式などの「もの」が並ぶ。1 つ目のものが始まる列を、そのブロックの列とする。
+ 次の行が、ブロックの列より深く始まれば、前のものの続きである。
+ ブロックの列と同じ列で始まれば、新しいものの始まりである。
+ ブロックの列より浅く始まれば(閉じる `}` を除き)、エラー。
+ 1 行に複数のものを並べるときは `,` で区切る。`,` は「同じ列での改行」と同じ意味である。ものの後ろに `,` を置いてもよい(最後のものの後ろでもよい)。
+ ブロックの始まりと終わりは `{ }`(ファイルの直下ではファイルの始まりと終わり)で決まる。字下げで決めるのは、中の区切りだけである。

== 括弧の中
+ `( )`、`[ ]`、`%{ }`、`#record( )` などの中では、改行と字下げは空白と同じである。
+ 括弧の中の `,` はエラー。要素は空白で区切り、適用は括弧で囲む。

```
total: xs
  |> map (\x. * x x)
  |> fold + 0

area @Circle: \(Circle r).
  * (* r r) 355/113

describe: \n. case n
  | 0 -> "zero"
  | n -> "other"

small: { a: 1, b: 2, + a b }
```

= プログラムの形

== ファイル(A14-4、N92)
+ ファイルの直下には、`ns 名前 { }`、`project { }`、束縛を書ける。
+ `ns` の外に書いた束縛は、`ns Main { }` の中身として扱う。ファイルの境界は読み込んだ時点で無視し、連結したのと同じに扱う。
+ `ns` の外に束縛を書けるのは、プログラムの中で 1 つのファイルだけ。2 つ以上のファイルにあればエラーとし、両方のファイル名を示して、`ns` で囲むよう案内する。
+ ファイルの名前と置き場所は、プログラムの意味に使わない。同じ名前の `ns` を 2 か所に書くとエラー。

== 読むファイル(A14-5)
+ フォルダを対象に起動したときは、その直下の `.rncl` をすべて読む。サブフォルダと、名前が `_` で始まるファイルは読まない。
+ ファイルを 1 つ指定して起動したときは、そのファイルだけを読む。

== `-e` と REPL(N92)
+ `rana -e` に渡したものは、REPL の 1 回の入力と同じに扱う。式なら評価して `show` の形で表示し、束縛なら定義する。`entry` は要らない。
+ `rana repl` は 0.2 と同じ。
+ ブラウザ版の実行は、ファイルと同じに扱い、`entry` を求める。

== `project { }`(A14-5)
```
project {
  entry: Main.main
  spec: 0.4
}
```
+ プログラム全体で 1 つまで。どのファイルに置いてもよい。
+ 項目は `entry` と `spec` だけ。知らない項目、重複はエラー。中は評価しない。
+ `entry`: 完全な名前。
+ `spec`: 引用符のない版の形(`0.4`、`0.4.1`)。`project` の中の `spec` でだけ書ける。動かしている Rana の版と最初の 2 つの数(1.0 以降は最初の 1 つ)を比べ、違えば警告。
+ `entry` がなければ、`rana run` はエラーで、何も実行しない。`rana check`、`rana test`、`rana repl` は `entry` がなくても動く。

== `entry` の値(A20-1、A43-13、N88)
+ 型が `Eff {Io} a`(`Io a`)なら、入出力を実行し、`a` は捨てる。
+ `Eff` で、`Io` 以外の効果が残っていれば、検査の段階のエラー(受け止められていない効果がある)。
+ `Eff` でなく `show` を持つ型なら、評価して表示する。
+ どちらでもなければ、または型が決まらなければ、検査の段階のエラー。型注釈か `@` を案内する。
+ 終了コードは 0.1 と同じ。

= 束縛

== 形(A13)
+ 束縛は `名前: 右辺`。`:` の前後の空白は任意で、`rana fmt` は `名前: 右辺` にそろえる。
+ 型注釈と実装は、同じ名前の 2 つの束縛に分けて書く。`{ }` と `do` の中でも型注釈を書ける(A40)。

== 右辺の判定(A13-2)
次の順に判定する。
+ 右辺が `\`、`case`、`do`、`{`、`extern`、`handle` で始まれば、値の束縛。
+ 右辺全体が括弧で囲まれていれば、値の束縛。
+ 括弧の外に `->` があれば、型注釈。
+ 先頭が型の名前なら、型注釈。
+ それ以外は、値の束縛(`x: _a` も値の束縛で、`_a` は値の名前として探す。N90)。

型注釈として読んで型にならなければエラーとし、近い名前の型か、構成子の適用の括弧を案内する。

== 分解(A13-3)
+ 左辺にパターンを書ける: `(Pair x y): p`、`(User (name n)): u`。
+ 分解できるのは、構成子が 1 つの型と `_` だけ。それ以外はエラーで、`case` を案内する。

== `{ }` のブロック(A1、A1-2)
+ `{ }` は、0 個以上の束縛と、最後の 1 つの式からなる。値は最後の式の値。
+ 中の束縛は、書いた順序に関係なく、互いに見える。
+ 同じ `{ }` の中で同じ名前を 2 回束縛するとエラー(型注釈と実装の組、型ごとの実装は除く)。
+ 最後が束縛ならエラー。中身のない `{}` もエラー。
+ 途中に名前のない式があれば警告とし、その式は評価しないことと、`do { }` を案内する。
+ `{ e }` は `(e)` と同じ。

== 自分自身の参照(A35、N89)
+ 束縛が自分自身(または、互いに参照し合う束縛の集まり)を参照してよいのは、次のどちらかのときだけ。
  - 右辺が `\` で始まる。
  - 右辺の先頭が構成子の適用かリストのリテラルで、参照がその引数の中にある。
+ 判定は型ではなく、書いた形で行う。

```
ones: Cons 1 ones                       ; よい
fibs: Cons 0 (Cons 1 (List.zip-with + fibs (List.drop 1 fibs)))   ; よい
go: \n. + n (go (- n 1))                ; よい
f: Maybe.get-or (\x. x) (Some f)        ; エラー
x: + x 1                                ; エラー
```

構成子の中でも止まらない定義(`xs: Cons (List.head xs) Nil` など)は、実行時の失敗(0.1 と同じ評価中の再要求)になる。

= 式

== 適用と演算
+ 適用は前置で左結合(A5)。部分適用ができる。
+ 中置で書ける関数は `|>` と `>>` だけ(A10-2)。適用が最も強く、次が `>>`、最も弱いのが `|>`。どちらも左結合。
+ 順序が意味を持つ演算の部分適用(`map (- 1) xs` は 1 から引く)は、ラムダで書く慣習とし、リファレンスに注意を書く(A41)。

== ラムダ(A6、A24、A42)
```
add: \x y. + x y
area: \(w Num) (h Num). * w h          ; 括弧の中の先頭が小文字: 名前と型
swap: \(p (Pair Num Text)). ...        ; 名前 p、型 Pair Num Text
dist: \(Pair x y). + (* x x) (* y y)   ; 先頭が大文字: 分解
const: \x _. x
```
+ 引数の並びの後の `.` で本体が始まる。`rana fmt` は `.` の後に空白を 1 つ入れる。
+ `\x y. e` は `\x. \y. e`。
+ 本体は、並びの区切り(A44)か閉じ括弧まで続く。次の行を深く字下げすれば、本体を続けられる。
+ 引数での分解は、束縛での分解と同じ制限。

== リテラル(A10、A34)
```
xs: [1 2 3]
e: []
r1: [1 .. 5]           ; [1 2 3 4]
r2: [1 ..= 5]          ; [1 2 3 4 5]
m: %{"a" 1 "b" 2}
s: Set.of [1 2 3]
a: Array.of [1 2 3]
b: Bytes.of [0 255]
re: #re("a+")
```
+ 範囲: 両端は `Num` の atom。`[a ..= b]` は `List.range a b`、`[a .. b]` は `List.range-until a b` に展開する。始まりが終わり以上なら空。刻みと終わりのない範囲はない。パターンに範囲は書けない。
+ `%{k1 v1 k2 v2}` は `Map.of [(Pair k1 v1) (Pair k2 v2)]`。要素の数が奇数ならエラー。同じ値のリテラルのキーが 2 つあればエラー。
+ 展開に使う名前は、常にプレリュードのものを指す。

== `case`(A15、A16)
```
describe: \n. case n
  | 0 -> "zero"
  | 1 | 2 -> "small"
  | n if (< n 0) -> "negative"
  | n -> "other"
```
+ アームは `| パターン -> 本体`。`| p1 | p2 ->` は「または」(両側で同じ名前を同じ型で束縛する)。`| p if 式 ->` はガード。
+ `case` を入れ子にするときは、内側を括弧か `{ }` で囲む。
+ `if` 式、`when`、`unless` はない。`Bool` の分岐も `case` で書く(A36)。

== `do`(A18、A43-5、A43-8)
```
add-texts: \a b. do {
  x <- Text.to-num a
  y <- Text.to-num b
  pure (+ x y)
}
```
+ 上から順に実行する。`x <- e` は実行して結果を `x` に入れる。`x: e` は普通の束縛で、前の行の名前だけを使える。名前のない行は実行して結果を捨てる。最後の行が全体の値。
+ `do` は `then` の連鎖に展開する。`then`、`pure` の実装を持つ型(`Maybe`、`Result e`、`List`、`Eff r`)に使える。
+ `Maybe`、`Result e`、`List` の `do` では、1 つの `do` の中で型を混ぜられない。
+ `Eff r` の `do` では、`<-` の右が `Result e a` なら、`Fail e` の操作として扱う(`Err e` なら `Fail.fail e` を起こす)。`Maybe` は自動では変えない。
+ 上の `add-texts` は、`Eff {Fail Error} Num` と推論される。`Result` で返したいときは `Fail.to-result` で包むか、`Result` の `do` として `Ok (+ x y)` で終える(型注釈で `Result Error Num` を書けば、`Result` の `do` になる)。

== `#record` と `#copy`(A17)
```
type User: User (name Text) (age Num)
u: #record(User (name "rei") (age 20))
v: (User "rei" 20)
w: #copy(User u (age 21))
n: User.name u
```

= パターン

+ リテラル(数、文字列)、`_`、小文字の名前、構成子と引数のパターン。
+ フィールドの名前での分解(A23): `User (name n)`。括弧の中の先頭が小文字ならフィールドの名前。位置と名前を混ぜるのはエラー。
+ リストのパターン(A22): `[]`、`[x]`、`[a b]`、`[x ..rest]`、`[a b ..rest]`、`[..init x]`、`[x ..mid y]`。`..` は 1 回まで、後ろは名前か `_`。前のモードと後ろのモードに分けて実装する(0.2 と同じ)。
+ 外に見せない構成子は、その名前空間の外ではパターンにも書けない。

= 型

== 型の書き方
+ `->` は中置で右結合。型の適用は前置(`List Num`、`Result Error Num`、`Eff {Io} Num`)。
+ 型変数は小文字の名前(A30)。穴は `_a`、型の引数をとる穴は `_m a`。
+ 制約は `where 型変数 has 名前...`(A8-6)。

== 型の定義(A11、A17、A37)
```
type Maybe a: | None | Some a
type Color:
  | Red
  | Green
  derive show =
type Point: Point Num Num
type User: User (name Text) (age Num)
type Positive: _Positive Num          ; 外に見せない構成子
alias Pos: Pair Num Num
```
+ `derive` と `deprecated` は、型の定義の続き(深く字下げした行)に書く。
+ `derive` で作れる実装は `=`、`show`、`display`、`<`。外に見せない構成子の型にも `show` を作れて、中の形のまま表示する(A45)。
+ フィールドの取り出し関数 `型.フィールド` は、すべての構成子に共通するフィールドだけ作られる。名前が `_` で始まるフィールドの取り出し関数は外に見せない。
+ 組は `Pair` だけ(A38)。

== 型ごとの実装(A8、A47)
```
area: _a -> Num
area @Rect: \(Rect w h). * w h
then @(Result e): \f r. case r
  | Ok x -> f x
  | Err e -> Err e
n: fold + 0 (pure @List 5)
```
+ 0.2 と同じ。穴の型は、名前空間の直下の定義(または互いに参照し合う定義の集まり)の推論が終わった時点で、具体的な型なら実装を選び、定義の型に現れる型変数なら制約として残し、どこにも現れなければエラー(`@` を案内)。
+ 孤児の実装はエラー。

= 効果(A43)

== 効果のある計算の型
+ `Eff 行 a` は、行に挙げた効果を起こしうる、`a` を返す計算(手順)の型である。値を作った時点では何も起きない。
+ 行は効果の集まり `{Io, Fail Error}` で、順序に意味はない。同じ効果を 2 つ含められない(A43-6)。
+ 残りの効果を表す変数は `..r` と書く: `{Fail e ..r}`、`{..r}`。
+ `Io a` は `Eff {Io} a` の別名である。

== 推論と型注釈(A43-7)
+ 効果の行は推論する。型注釈を書かなければ、行も書かなくてよい。
+ 型注釈に書いた閉じた行(`..r` のない行)は「この効果だけを起こす」という意味である。実装がそれ以外の効果を起こせばエラー。
+ 起こしうる効果が少ない計算は、多い計算が求められる場所に置ける(`Eff {Io} a` を `Eff {Io, Fail Error}` の `do` の中で使える)。

== 効果の宣言(A43-1、A43-3)
```
effect Ask a {
  ask: Unit -> a
}

effect Fail e {
  fail: e -> a
}
```
+ `effect 名前 型の引数 { 操作: 型 ... }`。操作は `名前.操作` で呼び、呼んだ結果は `Eff {名前 引数 ..r} 結果の型` の計算である(`Ask.ask Unit: Eff {Ask a} a`)。
+ 効果の名前は大文字。名前空間と同じく、型と同じ名前の `ns` とまとめられる(A14-2 と同じ規則)。
+ 操作の型の中の、効果の引数にない型変数(`fail` の `a`)は、呼ぶたびに決まる。

== ハンドラ(A43-4、A43-9、A43-10)
```
r: Eff.run (handle greet
  | Ask.ask _ -> resume "rei")

Fail.catch: (e -> a) -> Eff {Fail e ..r} a -> Eff {..r} a
Fail.catch: \h c. handle c
  | Fail.fail e -> h e
```
+ `handle 計算` の後に、`| 効果.操作 引数のパターン -> 本体` のアームを並べる。`| pure x -> 本体` で、計算が最後まで進んだときの値を変えられる(書かなければそのまま返す)。
+ アームに書かなかった操作は、外側に任せる。
+ `handle c` の型: `c: Eff {E ..r} a` で `E` の操作をすべて扱うなら、結果は `Eff {..r} b`(`pure` のアームがなければ `b = a`)。アームの本体の型は `Eff {..r} b`。本体の型が `Eff` でなければ、`pure` で包んだものとして扱う。
+ アームの中で `resume v` と書くと、`v` を操作の結果として、止まった計算を続ける。`resume v` の値は、続けた計算を同じハンドラで扱った結果(型 `Eff {..r} b`)である(深いハンドラ)。
+ `resume` はアームの中だけで、1 回まで使える。2 回以上使えばエラー。`resume` を使わなければ、残りの計算は捨てる。
+ 入れ子の `handle` では、内側が先に受け止める。
+ アームの中の値と `resume` に渡す値は、0.1 と同じ遅延の規則で評価する。効果は `do` で並べた手順の中でだけ起きる。
+ `Eff.run: Eff {} a -> a`。

== 標準の効果
+ `Io`: 処理系の外とのやりとり(入出力、ファイル、時刻、環境変数、OS から得る種、プロセスの起動、終了)。1 つの効果とし、分けない(A43-11)。`Io` の操作もハンドラで受け止められる。`entry` まで残った `Io` の操作は、Rana の実行系が行う。
+ `Fail e`: 失敗。`Fail.fail`、`Fail.from-result: Result e a -> Eff {Fail e} a`、`Fail.from-maybe: e -> Maybe a -> Eff {Fail e} a`、`Fail.catch`、`Fail.to-result: Eff {Fail e ..r} a -> Eff {..r} (Result e a)`。

== 純粋と効果の境界(A43-2)
+ 引数だけで結果が決まる関数は純粋で、失敗を値(`Result`、`Maybe`)で返す(`Text.to-num: Text -> Result Error Num`)。
+ 処理系の外とやりとりする関数は `Io` を起こし、その失敗は `Fail Error` で起こす(`Io.read-file: Text -> Eff {Io, Fail Error} Text`)。入力の終わりは失敗ではなく値で返す(`Io.read-line: Eff {Io} (Maybe Text)`)。
+ 乱数は、純粋な生成器と種のまま。OS から種を得る `Io.seed` だけが `Io`。
+ `Debug.trace` は 0.1 と同じ(効果にしない)。
+ 0.1 の `io.*` の関数の型は、この規則で移し替える。決まらないものは実装で決めて報告する。

= 名前空間

== `ns`(A14、A14-1)
+ `ns 名前 { }` で作る。値ではない。名前の探し方は 0.1 と同じ。`_` で始まる名前は、その名前空間とその内側からだけ見える。

== 型や効果と同じ名前の `ns`(A14-2)
+ 同じ場所の `type X`(または `effect X`)と `ns X { }` は、1 つの名前空間にまとめる。型の定義からできる名前と `ns` の中の名前がぶつかればエラー。同じ場所に `ns X { }` を 2 つ書くとエラー。

== 別名(A14-3)
+ `ns S: Geo.Shapes`。束縛の 1 つで、書いた `ns` か `{ }` の中で順序に関係なく使え、外には見えない。

== 非推奨(A21)
+ 束縛や型の定義の続き(深く字下げした行)に `deprecated "説明"` を書く。名前空間の外からの参照で、説明付きの警告(W)を出す。

= wasm の拡張(A14-6)
```
ns Crypto {
  sha256: Text -> Text
  sha256: extern "ext/hash.wasm" "sha256"
}
```
+ 型注釈は必須。`extern` は右辺の全体にだけ書ける。パスは宣言を書いたファイルのフォルダから。
+ `Io` を起こす関数を宣言するときは、型を `Eff {Io} a` で書く。受け渡しの形は 0.1 と同じ(版 2)。

= 試験(A20-2、A43-14)
```
fact-5: Test.eq "fact 5" (fact 5) 120
greet-test: Test.eq "greet" (Test.run-io ["rei"] greet) (Pair ["hello, rei"] Unit)
```
+ 試験は、名前空間の直下の `Test` 型の束縛。`Test.eq`、`Test.check` は 0.2 と同じ。
+ `Test.run-io: List Text -> Eff {Io} a -> Pair (List Text) a`。入力の行を与え、出力した行と結果を返す。標準入出力の操作だけを扱い、それ以外の `Io` の操作に出会えば試験は失敗する。ほかの操作を差し替えたいときは、利用者が `handle` で書く。

= 標準ライブラリとプレリュード

== 名前の移し替え
+ 名前空間は大文字で始める(`List`、`Text`、`Num`、`Float`、`Array`、`Map`、`Set`、`Bytes`、`Io`、`Path`、`Math`、`Regex`、`Random`、`Debug`、`Test`、`Maybe`、`Result`、`Fail`、`Eff`、`Rana`)。
+ 関数の名前と、データを最後に受け取る引数の順序は変えない。リストから作る関数は `X.of`(`List.of`、`Array.of`、`Set.of`、`Bytes.of`、`Map.of`)。
+ 構成子は大文字(`True`、`False`、`None`、`Some`、`Ok`、`Err`、`Pair`、`Cons`、`Nil`、`Unit`、`Pass`、`Failure` など)。
+ 試験の型は `type Test: | Pass | Failure Text`。効果 `Fail` と紛れないように、0.2 の構成子 `Fail` を `Failure` に改める。

== 共通の名前(A47)
```
map: (a -> b) -> _m a -> _m b
fold: (b -> a -> b) -> b -> _m a -> b
then: (a -> _m b) -> _m a -> _m b
pure: a -> _m a
```
+ `map`: `List`、`Array`、`Maybe`、`Result e`、`Map k`(値)、`Eff r`。
+ `fold`(左から、正格): `List`、`Array`、`Maybe`、`Set`、`Map k`(値)。
+ `then`、`pure`: `List`、`Maybe`、`Result e`、`Eff r`。
+ 名前空間の同じ関数(`List.map`、`Array.map`、`Map.map`、`List.fold` など)は置かない。`Text.map`、`Set.map` は残す。

== `Maybe` と `Result`(A46)
```
Maybe.get-or: a -> Maybe a -> a
Maybe.flatten: Maybe (Maybe a) -> Maybe a
Maybe.to-result: e -> Maybe a -> Result e a
Result.map-err: (e -> f) -> Result e a -> Result f a
Result.get-or: a -> Result e a -> a
Result.flatten: Result e (Result e a) -> Result e a
Result.to-maybe: Result e a -> Maybe a
```

== `Error`(A33)
```
type Error:
  | InvalidNumber
  | OutOfRange
  | DivisionByZero
  | FileNotFound Text
  | PermissionDenied Text
  | IoError Text
  | InvalidRegex Text
  | InvalidUtf8
  derive show =
```

== そのほか
+ `Result e a`(失敗の型が先)。
+ `Io.read-line: Eff {Io} (Maybe Text)`、`Io.read-lines: Eff {Io} (List Text)`(A31)。
+ `List.range-until` を置く(A34)。
+ 0.2 にあった `Io.or-exit` は置かない(A43-12)。

== `show` の形(A32)
```
42   0.25   1/3   -3   0.5f   nan   inf   -inf
"a\n\{b}"
True   Some 120   Some (Some 1)   Some -3   Pair 1 "a"
[1 2 3]
%{"apple" 120 "pear" 90}
Set.of [1 2 3]   Array.of [1 2 3]   Bytes.of [0 255]
#record(User (name "rei") (age 20))
Some (_Positive 5)
```
+ そのまま貼り付ければ同じ値になる形(外に見せない構成子は、その名前空間の中で)。括弧の中に `,` は入れない。
+ `display` は、`Text` を引用符なしで返し、それ以外は `show` と同じ。
+ 関数や `Eff` の値は `show` を持たない。

= 道具
+ `rana fmt`: `名前: 値`、ラムダの `\x. 本体`、字下げは 2 ずつ、ブロックの中のものはブロックの列にそろえる。改行は足さない。細部は実装が決めて報告する。
+ `rana check` の型の出力は `Name: Type` の形にする。
+ `rana lsp`、`rana doc`、`rana repl`、ブラウザ版、tree-sitter-ranuncula(文法と 4 つのクエリ)を 0.4 に合わせる。
+ 非推奨の名前の使用は警告(W)にする(0.2 では E の番号だった)。

= 0.2 からの変更
+ ラムダの区切りを `->` から `.` にした(A42)。`->` は型と `case` のアームに残る。
+ 並びの区切りを字下げで決める(A44)。続きの行として読む語の一覧はなくした。1 行に並べるときは `,`。括弧の中の `,` はエラー。
+ `ns` の外の束縛は、1 つのファイルだけに書け、`Main` に入る。単独のソースという特別扱いはなくした。`-e` は REPL の 1 回の入力(N92)。
+ 自分自身の参照を、書いた形で判定する(A35)。
+ `_` で始まる構成子と型の名前は外に見せない(A37、A45)。
+ 共通の名前 `map`、`fold` を置き、名前空間の同じ関数をなくした(A47)。`Maybe`、`Result` の関数の一覧を決めた(A46)。
+ 効果(A43)を入れた。`effect`、`handle`、`resume`、`Eff`、`Fail`。`Io` は `Eff {Io}` の別名。`Io` を起こす関数の失敗は `Fail Error` で起こす。`Io.or-exit` はなくした。`Test.run-io` を置いた。
+ Map の `show` から `,` をなくした。
+ 問いへの答え: N88(`entry` の型が決まらなければエラー)、N89(A35 で解決)、N90(`x: _a` は値の束縛)、N91(フォルダの扱いは N92 の規則で置き換え)、N92(上のとおり)、N93(ASCII でない文字で始まる名前はすべて小文字の名前)、N94(`,` で 1 行に並べられる)。

= 例

```
; main.rncl(ns の外に束縛を書く唯一のファイル)
project { entry: Main.main }

;;; Area of a circle, using 355/113 as pi.
circle-area: \r. * (* r r) 355/113

fact: Num -> Num
fact: \n. case n
  | 0 -> 1
  | n if (< 0 n) -> * n (fact (- n 1))
  | _ -> 0

squares: [1 ..= 4]
  |> map (\x. * x x)
  |> fold + 0

ones: Cons 1 ones

read-number: do {
  line <- Io.read-line
  s <- Fail.from-maybe (IoError "no input") line
  n <- Text.to-num s
  pure (* n 2)
}

main: do {
  n <- Fail.catch (\e. 0) read-number
  Io.println "double: {n}, fact: {fact 5}, squares: {squares}"
}

fact-5: Test.eq "fact 5" (fact 5) 120
first-three: Test.eq "ones" (List.take 3 ones) [1 1 1]
read-test: Test.eq "read"
  (Test.run-io ["21"] (Fail.to-result read-number))
  (Pair [] (Ok 42))
```

`read-number` の型は `Eff {Io, Fail Error} Num` と推論される。独自の失敗を混ぜるときは、下の `errors.rncl` のように失敗の型をそろえる。

```
; geo.rncl
ns Geo {
  type Rect: Rect (w Num) (h Num)
  type Circle: Circle (r Num)

  area: _a -> Num
  area @Rect: \(Rect w h). * w h
  area @Circle: \(Circle r).
    * (* r r) 355/113

  total-area: List a -> Num where a has area
  total-area: \xs. xs
    |> map area
    |> fold + 0
}
```

```
; pos.rncl
ns Pos {
  type Positive: _Positive Num
    derive show =

  make: Num -> Maybe Positive
  make: \n. case n
    | n if (< 0 n) -> Some (_Positive n)
    | _ -> None

  value: \(_Positive n). n
}
```

```
; people.rncl
ns People {
  type User: User (name Text) (age Num)
    derive =

  ns User {
    adult?: \(User (age a)). <= 20 a
    greet: \u. "hello, {User.name u}"
    hello: greet
      deprecated "use People.User.greet"
  }

  _default-age: 20
  make: \n. #record(User (name n) (age _default-age))
}
```

```
; ask.rncl(利用者の効果)
ns Greet {
  effect Ask a {
    ask: Unit -> a
  }

  greet: do {
    name <- Ask.ask Unit
    pure "hello, {name}"
  }

  with-name: \v c. handle c
    | Ask.ask _ -> resume v

  r: Eff.run (with-name "rei" greet)     ; "hello, rei"
}
```

```
; errors.rncl(失敗の型をそろえる)
ns App {
  type AppError:
    | NoInput
    | Bad Error
    derive show =

  read-number: do {
    line <- Io.read-line
    s <- Fail.from-maybe NoInput line
    n <- Result.map-err Bad (Text.to-num s)
    pure (* n 2)
  }
}
```

= 保留
+ A12 値の型の和。
+ 穴を 2 種類以上使う宣言。
+ 穴だけの型注釈(`zero: _a`)。
+ `Array` へのリストのパターン。
+ `map`、`fold` 以外の共通の名前(`filter`、`length` など)。
