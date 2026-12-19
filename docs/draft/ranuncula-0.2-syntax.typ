#set document(title: "Ranuncula 0.2 構文の仕様(実装者向け)")
#set page(paper: "a4", margin: 2.2cm, numbering: "1")
#set text(font: ("New Computer Modern", "Noto Serif CJK JP", "Noto Sans CJK JP"), lang: "ja", size: 10.5pt)
#set heading(numbering: "1.1")
#set par(justify: true, leading: 0.8em)
#show raw: set text(font: ("DejaVu Sans Mono", "Noto Sans CJK JP"))
#show raw.where(block: true): block.with(fill: luma(245), inset: 8pt, radius: 3pt, width: 100%)

#align(center)[
  #text(size: 18pt, weight: "bold")[Ranuncula 0.2 構文の仕様]

  #text(size: 10pt)[実装者向け。2026-12-09]
]

#outline(indent: auto)

= この文書について

+ この文書は、Ranuncula 0.2 で作り直す構文と、それに伴って変わる意味を定める。括弧の中の `A1` などは、議論で付けた議題の ID である。
+ この文書に書いていないこと(数の意味、標準ライブラリの関数の意味、入出力、Unicode の規則、wasm の拡張の受け渡しの形、終了コード、評価の規則など)は、Ranuncula リファレンス 0.1 に従う。0.1 の名前は「名前の移し替え」の章の規則で読み替える。
+ 0.2 は古い構文を読まない。変換の道具は作らない。試験、例、プレリュード、付録のサンプルは新しい構文で書き直す(A19)。
+ 診断の文面は英語で、番号を付ける。番号の割り当ては実装が決める。
+ この文書で決めきれていない細部は、実装で決めてよい。決めたことは報告し、問いは N88 から番号を付ける。

= 字句

== コメントと空白
+ `;` から行末まではコメントである。`;;;` で始まるコメントは、すぐ下の定義の説明として道具(`rana doc`、LSP)が拾う(A29)。
+ 文字列の外の `,` は空白として扱う(A9)。`,` は改行の代わりにはならない。
+ 先頭の `#!` の行と BOM は読み飛ばす(0.1 と同じ)。

== 名前
+ 小文字の名前: 小文字の英字(または 0.1 で識別子に使える文字)で始まり、英数字、`-`、`?` を含んでよい(`even?`、`fold-left`、`fact-5`)(A28)。値、関数、フィールド、型変数に使う。
+ 大文字の名前: 大文字の英字で始まる。型、構成子、名前空間に使う(A14、A15-1)。
+ `_` で始まる名前:
  - 値の位置の `_name` は、外に見せない名前である(A25)。
  - 型の中の `_a`(`_` と小文字の名前)は穴である(A8)。
  - パターンと引数の `_` 単独は、何にでも合い、名前を付けない。
+ 記号の名前: `+`、`-`、`*`、`/`、`=`、`<`、`<=`、`>`、`>=`、`^`、`~`、`|>`、`>>` など、0.1 と同じ記号の文字の並び。ただし、`:` は名前の一部にならない(`=:` は `=` と `:` の2つの字句である)。
+ 完全な名前: 大文字の名前を `.` でつないだ後に名前を続ける(`List.map`、`Geo.Shapes.area`、`People.User.greet`)。

== 予約語
次の 12 個は、どこでも名前に使えない(A2)。

```
type  alias  case  if  where  has
derive  deprecated  do  ns  project  extern
```

`entry`、`spec` は `project { }` の中の項目名であり、予約語ではない。

== 記号
`\`、`->`、`<-`、`|`、`..`、`@`、`:`、`( )`、`{ }`、`[ ]`、`%{`、`#record(`、`#copy(`、`#re(`。

== 数のリテラル
+ 0.1 と同じ: 10 進の整数と小数、指数表記、`0x` と `0b`、桁の区切り `_`、分数 `1/3`(空白を含まない)、`f` を付けた `Float`(`0.5f`)、負の数 `-3`。
+ `~3` の形のリテラルはなくす(A27)。`~` は符号を反転する関数であり、`~3` は `~` を `3` に適用した式として読む。パターンには `-3` を書く。

== 文字列
+ エスケープは `\n`、`\t`、`\r`、`\"`、`\\`、`\u{...}`、`\{`(A26)。
+ 文字列の中の `{` から対応する `}` までは埋め込みである。中身は普通の `{ }` と同じ規則の式のブロックで(束縛、改行を書ける)、その値を `display` で文字列にして、前後とつなぐ(A26)。埋め込みの中の改行はコードの改行であり、文字列には入らない。
+ 埋め込みの外の `}` は、ただの文字である。

```
msg: "x is {x}, next is {+ x 1}"
lit: "braces: \{ and }"
```

= 行と続き

== 束縛の区切り
+ 括弧 `( )`、`[ ]`、`%{ }`、`#record( )` などの中では、改行は空白と同じである。
+ `{ }` の直下、`ns` の直下、ファイルの直下、`do { }` の直下では、改行が束縛(または行)の区切りである(A1-1)。
+ 次の語や記号で始まる行は、前の行の続きとして読む: `where`、`derive`、`deprecated`、`|>`、`>>`、`|`(A1-1、A21)。

```
total: xs
  |> List.map (+ 1)
  |> List.sum

describe: \n -> case n
  | 0 -> "zero"
  | n -> "other"
```

= プログラムの形

== ファイルと名前空間(A14-4)
+ 複数のファイルからなるプログラムでは、ファイルの直下に置けるのは `ns 名前 { }` と `project { }` だけである。
+ ファイルの名前と置き場所は、プログラムの意味に使わない。
+ 同じ名前の `ns` を複数のファイルに書くとエラー。
+ ファイルが1つだけのとき(単独のソース。ファイル1つの指定、`-e`、REPL、ブラウザ)は、束縛を並べてよい。並べた束縛は `ns Main { }` の中身として扱う。`project { }` も置ける。

== 読むファイル(A14-5)
+ フォルダを対象に起動したときは、その直下の `.rncl` をすべて読む。サブフォルダと、名前が `_` で始まるファイルは読まない。
+ ファイルを1つ指定して起動したときは、そのファイルだけを読む。

== `project { }`(A14-5)
```
project {
  entry: Main.main
  spec: 0.2
}
```
+ プログラム全体で1つまで。どのファイルに置いてもよい。2つあればエラー。
+ 中は評価しない設定の並びで、項目は `entry` と `spec` だけ。知らない項目、重複はエラー。
+ `entry`: 完全な名前(短い形は作らない)。
+ `spec`: 引用符のない版の形 `0.2` または `0.2.1`。この形は `project` の中の `spec` でだけ書ける。動かしている Rana の版と最初の2つの数(1.0 以降は最初の1つ)を比べ、違えば警告。
+ `entry` がなければ、`rana run` はエラーで、何も実行しない。`rana check`、`rana test`、`rana repl` は `entry` がなくても動く。

== `entry` の値(A20-1)
+ 型が `Io a` なら入出力を実行し、`a` は捨てる。
+ `Io` でなく `show` を持つ型なら、評価して `show` の形で表示する。
+ どちらでもなければ、検査の段階のエラー。
+ 終了コードは 0.1 と同じ。

= 束縛

== 形(A13)
+ 束縛は `名前: 右辺` である。`:` の前後の空白は任意で、`rana fmt` は `名前: 右辺` にそろえる。
+ 型注釈と実装は、同じ名前の2つの束縛に分けて書く。

```
add: Num -> Num -> Num
add: \x y -> + x y
```

== 右辺の判定(A13-2)
次の順に判定する。
+ 右辺が `\`、`case`、`do`、`{`、`extern` で始まれば、値の束縛。
+ 右辺全体が括弧で囲まれていれば、値の束縛。
+ 括弧の外に `->` があれば、型注釈。
+ 先頭が型の名前(大文字の名前で、型として定義されているもの)なら、型注釈。
+ それ以外は、値の束縛。

```
type Point: Point Num Num
origin: Point              ; 型注釈
p: (Point 0 0)             ; 値。構成子が型と同じ名前なので括弧が要る
c: Red                     ; 値(Red は構成子で、型ではない)
xs: List Num               ; 型注釈
ys: List.of [1 2]          ; 値
```

型注釈として読んで型にならなければエラーとし、近い名前の型を案内する。構成子の適用で括弧を忘れたと思われるときは、括弧を案内する。

== 分解(A13-3)
+ 左辺にパターンを書ける: `(Pair x y): p`、`(User (name n)): u`。
+ 分解できるのは、構成子が1つの型と `_` だけ。構成子が2つ以上の型(`Maybe` など)や、合わないことがあるリストのパターンはエラーで、`case` を案内する。

== `{ }` のブロック(A1、A1-2)
```
len2: \p -> {
  total: + (sq x) (+ (sq y) (sq z))
  sq: \n -> * n n
  (Three x y z): p
  total
}
```
+ `{ }` は、0 個以上の束縛と、最後の1行の式からなる。値は最後の行の値。
+ 中の束縛は、書いた順序に関係なく、互いに見える。
+ 同じ `{ }` の中で同じ名前を2回束縛するとエラー(型注釈と実装の組、型ごとの実装は除く)。隠したいときは内側に `{ }` を作る。
+ `rec` はない。関数でない値が自分自身を(直接または他の束縛を通して)参照したら、型検査でエラー。
+ 最後の行が束縛ならエラー。中身のない `{}` もエラー。
+ 途中に名前のない式の行があれば警告とし、その行は評価しないことと、`do { }` を案内する。
+ `{ e }` は `(e)` と同じ。

== 名前空間の直下
名前空間の直下の束縛も、順序に関係なく互いに見える。最後の式は置かない。

= 式

== 適用と演算
+ 適用は前置で左結合: `f a b` は `(f a) b`(A5)。
+ 部分適用ができる: `inc: + 1`。
+ 中置で書ける関数は `|>` と `>>` だけ(A10-2)。どちらもプレリュードの普通の関数である。
  - `a |> f` は `|> a f`。`f >> g` は `>> f g`。
  - 適用が最も強く結びつき、次が `>>`、最も弱いのが `|>`。どちらも左結合。
  - `\` の本体は、できるだけ右まで(行の終わり、または閉じ括弧まで)伸びる。

```
|>: a -> (a -> b) -> b
|>: \x f -> f x
>>: (a -> b) -> (b -> c) -> a -> c
>>: \f g x -> g (f x)
```

== ラムダ(A6、A24)
```
twice: \f x -> f (f x)
area: \(w Num) (h Num) -> * w h       ; 括弧の中の先頭が小文字: 名前と型
swap: \(p (Pair Num Text)) -> ...     ; 名前 p、型 Pair Num Text
dist: \(Pair x y) -> + (* x x) (* y y) ; 先頭が大文字: 分解
const: \x _ -> x                      ; _ は使わない引数
```
+ `\x y -> e` は `\x -> \y -> e`。
+ 引数での分解は、束縛での分解と同じ制限(構成子が1つの型と `_` だけ)。
+ `%1` などの位置による参照、`\ 型 ,` の形、`#( )` は廃止。

== リテラル(A10)
```
xs: [1 2 3]                 ; List
e: []                       ; 空の List
m: %{"a" 1, "b" 2}          ; Map。キーと値を交互に並べる
s: Set.of [1 2 3]
a: Array.of [1 2 3]
b: Bytes.of [0 255]
r: #re("a+")                ; 正規表現。パターンの誤りは検査の段階のエラー
```
+ `%{k1 v1 k2 v2}` は `Map.of [(Pair k1 v1) (Pair k2 v2)]` に展開する。要素の数が奇数ならエラーで、括弧を案内する。同じ値のリテラルのキーが2つあればエラー(0.1 の `#map` と同じ)。
+ 展開に使う名前(`Map.of`、`Pair`、`Cons`、`Nil`、`display`、`Text.concat`、`then`、`pure` など)は、常にプレリュードのものを指す。

== `case`(A15、A6-1、A16)
```
describe: \n -> case n
  | 0 -> "zero"
  | 1 | 2 -> "small"
  | n if (< n 0) -> "negative"
  | n -> "other"
```
+ `case 式` の後に、`| パターン -> 本体` のアームを続きの行として並べる。
+ `| p1 | p2 ->` は「または」のパターン。どちらの側も同じ名前を同じ型で束縛しなければならない。
+ `| p if 式 ->` はガード。式の型は `Bool`。
+ 本体が複数行なら `{ }` で囲む。
+ `case` を入れ子にするときは、内側を括弧か `{ }` で囲む(囲まないと、続きの行の `|` は外側の `case` のアームとして読む)。
+ `if` 式、`when`、`unless` はない。`if` はガードの中だけで使う。
+ 網羅性の検査は 0.1 と同じ。

== `do`(A18、A18-1)
```
add-texts: \a b -> do {
  x <- Text.to-num a
  y <- Text.to-num b
  Ok (+ x y)
}

main: do {
  line <- Io.read-line
  name: Maybe.get-or "nobody" line
  Io.println "hello, {name}"
}
```
+ 上から順に実行する。`{ }` と違い、順序に意味がある。
+ `x <- e` は、`e` を実行して結果を `x` に入れる。失敗(`None`、`Err`)ならそこで止まる。
+ `x: e` は普通の束縛。前の行の名前だけを使える。
+ 名前のない行は実行して結果を捨てる。最後の行が全体の値。
+ `do` は `then` の連鎖に展開する。`x <- e` の残りは `then (\x -> 残り) e`、名前のない行は `then (\_ -> 残り) e`。
+ 1つの `do` の中で、型(`Maybe`、`Result e`、`Io`)は混ぜられない(A18-4)。`Result` の `do` では失敗の型がそろっている必要がある(A18-5)。
+ `#then`、`#io`、`#pipe`、`#pipef` は廃止。

== `#record` と `#copy`(A17)
```
type User: User (name Text) (age Num)
u: #record(User (name "rei") (age 20))   ; 名前で作る。すべてのフィールドが要る
v: (User "rei" 20)                        ; 位置でも作れる
w: #copy(User u (age 21))                 ; 一部を変えた写し
n: User.name u                            ; 取り出す
```

= パターン

+ リテラル(数、文字列)、`_`、小文字の名前(新しく束縛する)、構成子と引数のパターン(`Some x`、`Pair a (Some b)`)。
+ フィールドの名前での分解(A23): `User (name n)`。括弧の中の先頭が小文字ならフィールドの名前。使わないフィールドは省ける。位置と名前を混ぜるのはエラー。ない名前はエラー。
+ パターンに名前を付ける書き方(`xs@(x:_)` にあたるもの)は作らない。
+ リストのパターン(A22):
  ```
  | [] -> ...
  | [x] -> ...
  | [a b] -> ...
  | [x ..rest] -> ...
  | [a b ..rest] -> ...
  | [..init x] -> ...
  | [x ..mid y] -> ...
  ```
  - 1つのパターンに `..` は1回まで。`..` の後ろは名前か `_`。
  - 前のモード(`..` が最後にあるか、`..` がない)は、先頭から決まった数だけたどる。
  - 後ろのモード(`..` の後ろに要素がある)は、リストを最後まで1回たどる。同じ `case` の後ろのモードのアームでは、たどる処理を共有する。`init` と `mid` は遅延で作る。リファレンスには、後ろのモードが長さに比例すること、終わりのないリストでは終わらないことを書く。
  - 要素の中身は評価しない。骨組みは必要な分だけ評価する。

= 型

== 型の書き方
+ `->` は中置で右結合: `Num -> Num -> Num` は `Num -> (Num -> Num)`(A3)。
+ 型の適用は前置: `List Num`、`Result Error Num`、`Map Text Num`。
+ 型変数は小文字の名前(A30)。穴は `_a`(A8)。型の引数をとる穴は `_m a`(A18-2)。
+ 制約は型注釈の後ろに `where 型変数 has 名前...` で書く(A8-6)。記号の名前も空白で並べる。

```
id: a -> a
show-all: List a -> Text where a has show
eq-show: a -> a -> Text
  where a has show =
```

== 型の定義(A11、A11-1、A17)
```
type Maybe a: | None | Some a
type Color:
  | Red
  | Green
  derive show =
type Point: Point Num Num        ; 構成子が1つなら | を省ける
type User: User (name Text) (age Num)
alias Pos: Pair Num Num
```
+ 構成子の名前は大文字。同じ名前空間の中で一意。
+ フィールドに名前のある構成子は、`(名前 型)` の並びで書く。1つの構成子の中で、名前のあるフィールドとないフィールドを混ぜるのはエラー。
+ フィールドの取り出し関数 `型の名前.フィールド` は、型の定義から作られ、型と同じ名前の名前空間に置かれる。すべての構成子に共通するフィールドだけが作られる(A17-1)。共通でないフィールドを使えばエラーで、`case` を案内する。
+ 核の `Sum`、`Fields` は表面から見えない。
+ `derive` の行(A8-1)で作れる実装は `=`、`show`、`display`、`<`(0.1 と同じ)。
+ `deprecated "説明"` の行を続けられる(A21)。

== 型ごとの実装(A8)
```
mul: _a -> Num -> Num           ; 穴 _a: 型ごとに実装を書く
mul @Num: \x y -> * x y
mul @Text: \x y -> ...

=: _a -> _a -> Bool             ; 同じ名前の穴は同じ型(A8-2)

parse: Text -> Maybe _a         ; 返り値にだけ穴があってよい(A8-4)
parse @Num: \s -> ...
n: parse @Num "1"               ; 呼ぶ側で型を指定する
x: + (parse "1") 2              ; 推論で決まれば @ は不要

then: (a -> _m b) -> _m a -> _m b
then @Maybe: \f m -> case m
  | None -> None
  | Some x -> f x
then @(Result e): \f r -> ...   ; 引数のある型は括弧で囲む
show @(List a): \xs -> ...      ; 実装の制約は推論する
```
+ 穴を含む型注釈で、型ごとに実装を持つ名前を宣言する。穴を2種類以上使う宣言(`_a -> _b`)はエラー(保留中)。
+ 実装は `名前 @型: 右辺` と書く(A8-3)。`@型` のない実装はエラー。
+ `@` は穴にだけ使える。型変数に `@` を使えばエラー。
+ 型が決まらず実装を選べないときはエラーとし、`@` を案内する。
+ 孤児の実装はエラー(A8-5): 実装は、型を定義した名前空間か、名前を宣言した名前空間(どちらもその内側を含む)にだけ書ける。
+ 制約は、型注釈がなければ推論する。型注釈があれば注釈が正で、制約が足りなければエラー(A8-6)。
+ `class`、`trait`、`impl` のような語は持たない。

= 名前空間

== `ns`(A14、A14-1)
```
ns Math {
  sq: \x -> * x x
  _half: \x -> / x 2       ; 外に見せない
  ns Stats {
    mean: \xs -> ...
  }
}
a: Math.sq 3
b: Math.Stats.mean [1 2 3]
```
+ 名前空間は値ではない。関数に渡したり返したりできない。
+ 名前の探し方は 0.1 と同じ(内側の束縛、その名前空間、外側の名前空間、初期環境の順)。
+ `_` で始まる名前は、その名前空間とその内側からだけ見える。

== 型と同じ名前の `ns`(A14-2)
```
ns People {
  type User: User (name Text) (age Num)
  ns User {
    adult?: \(User (age a)) -> <= 20 a
    show @User: \u -> ...
  }
}
```
+ 同じ場所(同じ `ns` か `{ }` の直下)の `type X` と `ns X { }` は、1つの名前空間にまとめる。
+ 型の定義からできる名前(フィールドの取り出し)と `ns` の中の名前がぶつかればエラー。
+ 同じ場所に `ns X { }` を2つ書くとエラー。
+ 構成子 `X` と名前空間 `X` はぶつからない。名前空間の名前は `X.` の形でだけ使う。
+ `ns X` は型を定義した名前空間の内側なので、`X` の型ごとの実装を置ける。

== 別名(A14-3)
```
ns Main {
  ns S: Geo.Shapes
  a: S.area s
}
```
+ 別名は束縛の1つで、書いた `ns` か `{ }` の中で、順序に関係なく使える。外には見えない。
+ 右辺は名前空間の完全な名前だけ。別名を通しても `_` で始まる名前は見えない。

== 非推奨(A21)
```
ns Util {
  fold: Util.fold-left
    deprecated "use Util.fold-left"
}
```
+ 束縛や型の定義の後ろに、続きの行 `deprecated "説明"` を書く。1つの名前に1回まで。
+ 名前空間の外からの参照で、説明付きの警告を出す。意味は変わらない。構成子だけを非推奨にする書き方はない。

= wasm の拡張(A14-6)
```
ns Crypto {
  sha256: Text -> Text
  sha256: extern "ext/hash.wasm" "sha256"
}
```
+ 型注釈は必須。`extern` は右辺の全体にだけ書ける。
+ パスは、宣言を書いたファイルのあるフォルダから。ファイルのないソースでは起動したフォルダから。
+ 受け渡しの形は 0.1 と同じ(版 2)。

= 試験(A20-2)
```
ns Main {
  fact-5: Test.eq "fact 5" (fact 5) 120
  sum-empty: Test.check "empty sum is 0" (= (List.sum []) 0)
}
```
+ `type Test: | Pass | Fail Text`。`Test.eq 説明 実際 期待`、`Test.check 説明 Bool`。
+ `rana test` は、すべての名前空間の直下の `Test` 型の束縛を集めて評価し、完全な名前とともに報告する。`{ }` の中は集めない。`_` で始まる名前は集める。
+ 終了コードと、試験が純粋であることは 0.1 と同じ。

= 標準ライブラリとプレリュード

== 名前の移し替え
+ 名前空間の名前は大文字で始める: `list.*` → `List.*`、`text.*` → `Text.*`、`num.*` → `Num.*`、`float.*` → `Float.*`、`array.*` → `Array.*`、`map.*` → `Map.*`、`set.*` → `Set.*`、`bytes.*` → `Bytes.*`、`io.*` → `Io.*`、`path.*` → `Path.*`、`math.*` → `Math.*`、`regex.*` → `Regex.*`、`random.*` → `Random.*`、`debug.*` → `Debug.*`、`test.*` → `Test.*`、`rana.*` → `Rana.*`。`maybe`、`result` の関数があれば `Maybe.*`、`Result.*`。
+ 関数の名前(`map`、`fold-left`、`to-num` など)と、データを最後に受け取る引数の順序は変えない。
+ リストから作る関数は `X.of` にそろえる(`Array.of`、`Set.of`、`Bytes.of`、`Map.of`)。
+ 構成子は大文字にする: `True`、`False`、`None`、`Some`、`Ok`、`Err`、`Pair`、`Cons`、`Nil`、`Unit`、`Pass`、`Fail` など。
+ 名前空間に入っていないプレリュードの名前(`+`、`=`、`<`、`show`、`display`、`and` など)はそのまま。
+ 移し替えで名前が決まらないものは、実装で決めて報告する。

== 型と関数の変更
+ `Result e a`: 失敗の型が先(A18-3)。`Ok a`、`Err e`。
+ `Error`(A33):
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
  標準ライブラリの失敗はすべて `Error` で返す(`Text.to-num: Text -> Result Error Num`)。
+ `then: (a -> _m b) -> _m a -> _m b`、`pure: a -> _m a` をプレリュードに置き、`Maybe`、`Result e`、`Io` の実装を持つ(A18-2)。
+ `Io.read-line: Io (Maybe Text)` はそのまま。`Io.read-lines: Io (List Text)` を足す。`Maybe.get-or: a -> Maybe a -> a` を置く(A31)。
+ `Debug.trace` は 0.1 と同じ。

== `show` の形(A32)
`show` は、そのまま貼り付ければ同じ値になる形を返す。

```
42   0.25   1/3   -3   0.5f   nan   inf   -inf
"a\n\{b}"
True   Some 120   Some (Some 1)   Some -3   Pair 1 "a"
[1 2 3]
%{"apple" 120, "pear" 90}
Set.of [1 2 3]   Array.of [1 2 3]   Bytes.of [0 255]
#record(User (name "rei") (age 20))
```
+ `Num` は整数、有限の小数、分数の順に選ぶ(0.1 と同じ)。
+ 引数が構成子の適用なら括弧で囲む。負の数のリテラルは囲まない。
+ Map はキーの順、Set は要素の順。
+ フィールドに名前のある構成子は `#record(...)` の形。
+ `display` は、`Text` を引用符なしでそのまま返し、それ以外は `show` と同じ。

= 道具
+ `rana fmt`: `名前: 値`(`:` の前に空白なし)、`,` は書いたとおり残して前の空白を消し後ろを空白1つ、続きの行の字下げ、並列の要素のそろえ。細部は実装が決めて報告する。
+ tree-sitter: 新しい構文の文法と、highlights、indents、textobjects、locals のクエリ。
+ LSP: 新しい構文に合わせる。
+ playground: 0.2 の Rana に合わせる(別のスレッド)。

= 廃止するもの
`#ns`、`#sum`、`#case`、`#list`、`#array`、`#map`、`#set`、`#bytes`、`#fmt`、`#pipe`、`#pipef`、`#then`、`#io`、`#as`、`#new`(`#record` に改名)、`#derive`(`derive` の行に)、`#deprecated`(`deprecated` の行に)、`#extern`(`extern` に)、`#project`(`project { }` に)、`#( )`、`%n`、`\ 型 ,`、式の中の `,` による束縛、`~3` のリテラル、`{{` による `{` の書き方。

= 例

```
; calc.rncl(単独のソース)
project {
  entry: Main.main
}

;;; Area of a circle, using 355/113 as pi.
circle-area: \r -> * (* r r) 355/113

fact: Num -> Num
fact: \n -> case n
  | 0 -> 1
  | n if (< 0 n) -> * n (fact (- n 1))
  | _ -> 0

squares: [1 2 3 4]
  |> List.map (\x -> * x x)
  |> List.sum

main: {
  a: fact 10
  b: circle-area 2
  + a (+ b squares)
}
```

```
; geo.rncl
ns Geo {
  type Rect: Rect (w Num) (h Num)
  type Circle: Circle (r Num)

  area: _a -> Num
  area @Rect: \(Rect w h) -> * w h
  area @Circle: \(Circle r) -> * (* r r) 355/113

  total-area: List a -> Num where a has area
  total-area: \xs -> xs |> List.map area |> List.sum
}
```

```
; people.rncl
ns People {
  type User: User (name Text) (age Num)
    derive =

  ns User {
    adult?: \(User (age a)) -> <= 20 a
    greet: \u -> "hello, {User.name u}"
    hello: greet
      deprecated "use People.User.greet"
  }

  show @User: \(User (name n) (age a)) -> "{n} ({a})"

  _default-age: 20
  make: \n -> #record(User (name n) (age _default-age))
  birthday: \u -> #copy(User u (age (+ (User.age u) 1)))
}
```

```
; lists.rncl
ns Lists {
  describe: List Num -> Text
  describe: \xs -> case xs
    | [] -> "empty"
    | [x] -> "one: {x}"
    | [a b] -> "two: {a} and {b}"
    | [first ..mid last] -> "{first} to {last}, {List.length mid} between"

  sum-pairs: List Num -> List Num
  sum-pairs: \xs -> case xs
    | [a b ..rest] -> Cons (+ a b) (sum-pairs rest)
    | rest -> rest
}
```

```
; main.rncl
project {
  entry: Main.main
}

ns Main {
  ns U: People.User

  prices: %{"apple" 120, "pear" 90}

  add-texts: Text -> Text -> Result Error Num
  add-texts: \a b -> do {
    x <- Text.to-num a
    y <- Text.to-num b
    Ok (+ x y)
  }

  report: \r -> case r
    | Ok n -> Io.println "sum: {n}"
    | Err e -> Io.println "error: {e}"

  main: do {
    rei: People.make "rei"
    Io.println (U.greet rei)
    Io.println (show (Map.get "apple" prices))
    report (add-texts "1/3" "2/3")
  }

  rect-area: Test.eq "rect" (Geo.area (Geo.Rect 2 3)) 6
  adult: Test.check "rei is adult" (U.adult? (People.make "rei"))
  pairs: Test.eq "pairs" (Lists.sum-pairs [1 2 3 4 5]) [3 7 5]
}
```

`rana run` は `hello, rei`、`Some 120`、`sum: 1` を表示する。`rana test` は3つの試験を報告する。

= 保留(0.2 では作らない)
+ A12 値の型の和(`Num | Text`)と、失敗の型の自動の和。
+ 穴を2種類以上使う宣言(`convert: _a -> _b`)。
+ `Array` へのリストのパターンの適用。
