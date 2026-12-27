#set document(title: "Ranuncula リファレンス 0.12")
#set page(paper: "a4", margin: 2.2cm, numbering: "1")
#set text(font: ("New Computer Modern", "Noto Serif CJK JP", "Noto Sans CJK JP"), lang: "ja", size: 10.5pt)
#set heading(numbering: "1.1")
#set par(justify: true, leading: 0.8em)
#show raw: set text(font: ("DejaVu Sans Mono", "Noto Sans CJK JP"))
#show raw.where(block: true): block.with(fill: luma(245), inset: 8pt, radius: 3pt, width: 100%)

#align(center)[
  #text(size: 18pt, weight: "bold")[Ranuncula リファレンス 0.12]

  #text(size: 10pt)[言語 Ranuncula と処理系 Rana の定義。2026-12-20]
]

#outline(indent: auto, depth: 2)

= 概要

== この文書について
+ この文書は、言語 Ranuncula と、その唯一の処理系 Rana の動きを定める。0.11 のリファレンスを置き換える。この文書だけで読めるように書く。
+ 言語の正式な名前は Ranuncula、処理系とツールの名前は Rana(コマンド `rana`)である。Rana は言語の略称にも使う。ソースのファイルの拡張子は `.rncl` である。
+ この文書の記述と Rana の動きが食い違った場合は、どちらかの誤りとして扱い、どちらを直すかをその都度決める。
+ 括弧の中の `A68` などは議論の議題の番号、`N133` などは実装からの問いの番号、`P10` などは Scala の実装を作ったときの問いの番号である。理由をたどるための印で、意味は持たない。
+ 「エラー」は検査の段階のエラー、「警告」は実行を止めない通知、「実行時の失敗」は実行の途中で止まることを指す(「診断」の章)。

== 版
+ Ranuncula と Rana は 1 つの版を共有する。版は `0.n.x` の形で、`n` は言語(この文書の内容)を変えるリリースで上げ、`x` は Rana だけの修正で上げる。この文書の版は `0.n` で表す。
+ 0.x の間は互換性を約束しない。
+ リリースには `v0.12.0` の形のタグを付ける。候補版は `v0.12.0-rc.1` の形で、プレリリースとして出す。
+ 1.0 以降の版の付け方は、1.0 の条件(A69)と合わせて決める。

== 処理系の作りと配り方
+ Rana は 0.12 から Scala 3 で書かれている(A73)。0.11 までの OCaml の実装は、ranuncula-lang/Ranuncula(アーカイブ)の `v0.11.1` のタグに残る。0.12 からのリポジトリは ranuncula-lang/Rana である。言語の意味は、実装の言語に依存しない。
+ ネイティブ版(コマンドとして動く Rana)は、Linux の x86_64 と aarch64、macOS の aarch64 向けに 2 つの形で配る。標準の形は GraalVM Native Image で作った実行ファイルである(0.16.3 から)。もう 1 つは、JVM の実行環境を同梱した JVM 版である。どちらも利用者の環境に JVM は要らず、同じプログラムに同じ結果を返す。
+ ブラウザ版は Scala.js の WebAssembly 出力で、WasmGC、末尾呼び出し、exnref の例外処理、js-string builtins を必要とする(Chrome 137、Firefox 134、Safari 26.2、Node.js 24.15 以降)。これらがない環境では読み込めない。
+ ライセンスは MPL-2.0 である。同梱物の通知は、配布物の `THIRD-PARTY-NOTICES.txt` にまとめる。

== Unicode の版
+ この文書が使う Unicode の版は 18.0 である。名前に使える文字の判定、見えない文字、書記素クラスタの区切り、大文字と小文字の対応は、18.0 のデータで決める。
+ 別の版のデータを持つ処理系は、18.0 と同じ結果にしなければならない。Unicode の版を上げることは、言語の変更にあたる。

== 設計の方針
+ 計算を書くための、型を中心にした関数型の言語である。コンピュータを操作するための言語ではない。
+ 書きやすく、正確に、機械を隠す。書かなくてよいもの(メモリの管理など)は書かせない。書いていないことは勝手に実行しない。
+ 構文の原則: その記号をプログラマが書くということは、そこに必要があるということ。書いても書かなくてもよい記号は作らない。
+ 診断の原則: 処理系として意味が通るものはエラーにしない。目的から外れた使い方で、プログラマの想定と違うかもしれないものは警告にする。
+ 意味は書いた形だけで決まる。推測は診断の案内にだけ使う。
+ 処理系は、整合性があればいくら複雑になってもよい。抑えるのは、オブジェクト指向、場当たり的な構文、際限なく増える機能、テンプレート的な構文である。
+ 正確な有理数 `Num`、不変のデータ、クロージャ、例外を持たないこと、算術を前置で書くこと(`+ 1 2`)、遅延評価を保つ。

== 用語
+ *束縛*: 名前に値、型注釈、型ごとの実装、名前空間を結び付けるもの。`名前: 右辺,` と書く。
+ *ブロック*: 中のものを `,` で終えて並べる場所。値のブロック、名前空間、`do`、`project`、`effect`、ファイルの直下がある(「並びの区切り」)。
+ *プレリュード*: 名前空間なしで使える、あらかじめ置かれた名前(`+`、`map`、`Maybe` など)。
+ *標準ライブラリ*: 名前空間付きで、宣言なしで使える名前(`List.take`、`Io.println` など)。
+ *初期環境*: プレリュードと標準ライブラリを合わせたもの。
+ *穴*: 型の中の `_a` のような名前。穴を含む型で宣言した名前は、型ごとに実装を持つ(「型ごとの実装」)。
+ *共通の名前*: 型をまたいで同じ名前で使える、プレリュードの穴を持つ名前(`map`、`length` など)。
+ *弱頭部正規形*: 値の一番外側の形が決まった状態。数と文字列は値そのもの、直和型の値は構成子まで、関数はそれ以上評価しない状態。

= 診断

+ 処理系が出す診断は、エラー、警告、実行時の失敗の 3 つである。
  - エラー: 実行の前に見つかる問題(字句、構文、型、`case` の漏れなど)。プログラムは実行しない。終了コードは 2。
  - 警告: 表示して実行を続ける。プログラムの意味に影響しない。非推奨の名前の使用の通知にも使う。
  - 実行時の失敗: 実行の途中で止まるもの(評価中の束縛の再要求、メモリの不足、拡張の中の失敗など)。終了コードは 3。
+ 診断の文面は英語で、番号を付ける(Rana では `E`、`W`、`R` と 4 桁の数)。番号の割り当てと文面は処理系が定める。この文書の中の文は説明のための例である。
+ 診断と試験の報告に出す、利用者に由来する文字列(引用するソースの行、名前、文字列の値、`deprecated` の説明、拡張や外部のエラーの文)は、制御文字を `inspect` と同じ形(`\u{1B}` など)にして出す。端末を操作する文字を、そのまま出してはならない(S5)。
+ 関連する位置に添える注記は、独立した診断ではないので番号を付けない(N116)。

== 処理系の限界
+ 処理系は、式の入れ子の深さ、ソースの大きさ、`case` のアームの数などに限界を持ってよい。限界を超えたプログラムは、異常終了ではなくエラーとして報告する。報告の後も、処理系は続けて別のプログラムを扱える状態を保つ。
+ 処理系の限界を超える計算(巨大な指数の累乗など)は、異常終了ではなく実行時の失敗にする。
+ どの道具も、実装の言語の例外やスタックのあふれで異常終了してはならない。

= 字句

== ソースの文字
+ ソースは UTF-8 で書く。UTF-8 として正しくないバイト列はエラーで、最初の正しくないバイトの位置で報告する。置き換え文字に直して読むことはしない。
+ ソースを UTF-16 の文字列として受け取る環境(ブラウザ)では、対になっていないサロゲートを同じくエラーとする。
+ 先頭の BOM(U+FEFF)は 1 つだけ読み飛ばす。位置は BOM を含めて数える。
+ 先頭(BOM の後)が `#!` で始まる行は、行末までをコメントとして読む。

== 空白とコメント
+ 空白の文字は、空白(U+0020)、タブ(U+0009)、改行(LF と CRLF)だけである。それ以外の空白の文字(U+3000、U+00A0 など)と、LF の続かない CR は、文字列とコメントの外ではエラー。
+ 改行と字下げは、どこでも空白と同じで、意味を持たない(A48)。
+ 文字列の外の `;` から行末までは、コメントである。`;` の数で意味は変わらない。`;;;` で始まるコメントは、すぐ下の定義の説明として道具(`rana doc`、LSP)が拾う(A29)。
+ 複数行のコメントの書き方はない。

== 見えない文字
+ 一般カテゴリが Cc、Cf、Zs、Zl、Zp の文字と、`Default_Ignorable_Code_Point` を持つ文字を、見えない文字とする。
+ 文字列とコメントの中では、見えない文字をすべて使える。
+ 名前の中で使えるのは、絵文字の列を作る部品だけである: 絵文字(`Extended_Pictographic`)の間のゼロ幅接合子 U+200D、絵文字の直後の異体字セレクタ U+FE0F、U+1F3F4 に続くタグ文字の列。
+ それ以外の見えない文字が文字列とコメントの外にあれば、エラーとし、コードポイントを示す。
+ 結合文字(U+3099 など)は見える文字として扱う。

== 名前
+ *小文字の名前*: 小文字の英字か ASCII でない文字で始まり、英数字、`-`、`?` を含んでよい(`even?`、`fold-left`、`fact-5`、`全`)(A28、N93)。値、関数、フィールド、型変数に使う。
+ *大文字の名前*: ASCII の大文字の英字で始まる。型、構成子、名前空間、効果に使う。
+ *外に見せない名前*: `_` で始まる名前(`_half`、`_Positive`)。`_` の後ろの最初の文字で、小文字の名前か大文字の名前かが決まる(A25、A37)。
+ *穴*: 型の中の `_` と小文字の名前(`_a`、`_m`)は穴である(A8)。
+ *`_` 単独*: パターンと引数では、何にでも合い、名前を付けない。それ以外の値の位置ではエラー。
+ *記号の名前*: 記号の文字(`+`、`-`、`*`、`/`、`=`、`<`、`>`、`^`、`~`、`|`、`&`、`!` など)の並び。`+`、`<=`、`|>` などがある。`:`、`,`、`.`、`\`、`@`、括弧、`"`、`;` は名前の一部にならない。
+ 名前は `!` で始まらない。ただし、`!` の直後が記号の文字なら、記号の名前の一部として読む(`!=`)。それ以外の位置の `!` は正格の印である(「正格なフィールド」)(N135)。
+ *完全な名前*: 大文字の名前を `.` でつなぎ、最後に名前を続けたもの(`List.take`、`Geo.Shapes.area`)。`.` の前後に空白を置かない。

== 予約語
次の 14 個は、どこでも名前に使えない(A2、A43、A50)。

```
type  alias  case  if  where  has  derive  deprecated
do  project  extern  effect  handle  resume
```

`entry`、`spec`、`libs` は `project { }` の中の項目名で、予約語ではない。

== 記号
`\`、`.`、`->`、`<-`、`|`、`..`、`..=`、`@`、`!`、`:`、`,`、`( )`、`{ }`、`[ ]`、`%{`、`#record(`、`#copy(`、`#re(`。

== 数のリテラル
+ 10 進の整数 `[0-9]+` と小数 `[0-9]+.[0-9]+`。先頭の 0 は許す(`007` は 7)。
+ 16 進 `0xff`、2 進 `0b1010`。`x` と `b` は小文字だけ。
+ 指数表記 `1e10`、`1.5e-3`。`e` は小文字だけで、`+` は書けない。
+ 桁の区切り: 数字と数字の間に `_` を 1 つ置ける(`1_000_000`)。先頭、末尾、連続、`0x` の直後、小数点や `e` の隣はエラー。
+ 分数: 10 進の整数、`/`、10 進の整数を空白なしで続けたもの(`1/3`、`-22/7`)。分母が 0 ならエラー。`1 / 3` は関数 `/` の適用である。
+ 負の数: `-` の直後に空白なしで数字が続くトークン(`-5`、`-3.14`、`-1/3`)。`- 0 -3` は 3 である。`~3` の形のリテラルはない(A27)。
+ `f` を付けた 10 進の整数、小数、指数表記は `Float` のリテラルである(`0.1f`、`1f`、`-2.5e3f`)。最も近い `Float` に丸める(等距離なら偶数側)。大きすぎれば無限大、小さすぎれば非正規化数か 0 になる。
+ `f` のない数のリテラルは `Num` で、値をそのまま表す(`0.1` は 1/10、`1e3` は 1000)。
+ 数で始まるトークンは、全体がこれらのどれかの形でなければエラー(`1abc`、`1.`、`0x`)。数の規則は、名前の中の絵文字の部品の規則より優先する。
+ 数の後ろに `..` が続くとき、`.` を小数点として読まない(`1..5` は `1`、`..`、`5`)。
+ 指数の絶対値が 10000 以下の `Num` のリテラルは、処理系は必ず受け付ける。それを超えて値を持てないものは、処理系の限界として扱う。

== 文字列のリテラル
+ `"` から次の `"` までが `Text` のリテラルである。
+ エスケープは `\n`、`\t`、`\r`、`\"`、`\\`、`\u{...}`(1 から 6 桁の 16 進、Unicode のスカラー値だけ)。それ以外の `\` の組み合わせはエラー。
+ *埋め込み*(A52): `\(` から対応する `)` までは式 1 つで、その値を `display` で文字列にして前後とつなぐ。中の括弧の対応も数える。空の `\()` はエラー。文字として `\(` を書くときは `\\(` と書く。
+ 文字列の中の `{` と `}` は、ただの文字である。
+ 生の改行を書いてよい。CRLF でも LF でも、値には LF 1 文字として入る。CR を値に含めたいときは `\r` と書く。LF の続かない CR は、文字列の中でもエラー(S1、N122)。
+ 閉じていない文字列はエラー。

```
msg: "x is \(x), next is \(+ x 1)",
total: "total: \({ s: + a b, * s 2, })",
json: "{\"a\": 1}",
```

== 正規表現のリテラル
`#re("...")` は、検査済みの正規表現 `Regex` の値である。中は文字列のリテラルの規則で読む。正しくない正規表現はエラーとする(「正規表現」)。

= 並びの区切り(A48)

+ 次の場所を「ブロック」と呼ぶ: 値のブロック `{ }`、名前空間の `{ }`、`do { }`、`project { }`、`effect 名前 { }`、ファイルの直下。
+ ブロックの中のもの(束縛、`do` の行、値のブロックの最後の式、効果の操作、設定の項目)は、すべて `,` で終える。最後のものにも書く。
+ `,` が足りなければエラー。文面では、`,` を置く位置を案内する(改行の位置を手がかりにしてよい)。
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

= 束縛

== 形(A13)
+ 束縛は `名前: 右辺,` である。`:` の前の空白はあってもなくてもよく、`rana fmt` は `名前: 右辺` にそろえる。
+ 型注釈と値は、同じ名前の 2 つの束縛に分けて書く。値のブロックと `do` の中でも型注釈を書ける(A40)。
+ 左辺が大文字の名前のとき:
  - `名前: { ... },` は名前空間の束縛である(「名前空間」)。
  - `名前: 完全な名前,` で、右辺が名前空間を指すなら、名前空間の別名である。
  - 型の定義は `type`、効果の定義は `effect` で書く。
+ 左辺が `名前 @型` の形のときは、型ごとの実装である(「型ごとの実装」)。

== 右辺の判定(A13-2)
左辺が小文字の名前のとき、右辺が値か型注釈かを、次の順に書いた形だけで決める。
+ `\`、`case`、`do`、`{`、`extern`、`handle` で始まれば、値。
+ 右辺の全体が括弧で囲まれていれば、値。ただし、括弧の中が `has` で始まるなら型(`x: (has inspect),`)(N126)。
+ 括弧の外に `->` があれば、型注釈。
+ 先頭が型の名前なら、型注釈。
+ それ以外は、値。`x: _a,` も値で、`_a` は外に見せない値の名前として探す(A63)。

型注釈として読んで型にならなければエラーとし、近い名前の型か、構成子の適用の括弧を案内する。型と構成子が同じ名前(`Unit`、`Rect` など)で、型注釈として読んだ行が型として正しくないか、続く値がないためにエラーになったときは、値として読めば通る場合に限り、「値のつもりなら右辺を括弧で囲む」(`u: (Unit),`)と案内する(S4)。案内は元のエラーに添える注記で、番号は元のエラーのままである(N121)。

== 分解(A13-3、A23)
+ 左辺にパターンを書ける: `(Pair x y): p,`、`(User (name n)): u,`。
+ 分解できるのは、構成子が 1 つの型と `_` だけ。それ以外はエラーで、`case` を案内する。
+ 分解の束縛は、自分自身を参照しない。

== 値のブロック(A1、A1-2)
+ 値のブロック `{ }` は、0 個以上の束縛と、最後の 1 つの式からなる。値は最後の式の値である。
+ 中の束縛は、書いた順序に関係なく互いに見える。
+ 同じブロックで同じ名前を 2 回束縛するとエラー(型注釈と値の組は除く)。
+ 最後が束縛ならエラー。中身のない `{}` もエラー。
+ 途中に名前のない式があれば警告とし、その式は評価しないことと、`do { }` を案内する。
+ 束縛のない `{ e, }` は `(e)` と同じ意味で、警告とし、`( )` を案内する。
+ 値のブロックの中で、名前空間、型、効果は定義できない。型ごとの実装も書けない。

== 自分自身の参照(A35、N89)
+ 束縛が自分自身(または、互いに参照し合う束縛の集まり)を参照してよいのは、次のどちらかのときだけである。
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
+ 適用は前置で、左結合である(A5)。`f a b` は `(f a) b`。部分適用ができる。
+ 中置で書ける関数は `|>` だけである(A10-2)。`x |> f` は `f x` で、適用より弱く、左結合。
+ `>>` はない。書けばエラーとし、`|>` かラムダで書くよう案内する(`f >> g` は `\x. x |> f |> g`)。
+ 順序に意味のある演算(`-`、`/`、`cat` など)の部分適用(`map (- 1) xs` は 1 から引く)は、ラムダで書く慣習とする(A41)。

== ラムダ(A6、A24、A42)
```
add: \x y. + x y,
area: \(w Num) (h Num). * w h,
dist: \(Pair x y). + (* x x) (* y y),
const: \x _. x,
```
+ 引数の並びの後の `.` で本体が始まる。`\x y. e` は `\x. \y. e` である。
+ 括弧の中の先頭が小文字なら名前と型(`\(p (Pair Num Text)).`)、大文字なら構成子のパターンでの分解である。分解の制限は束縛での分解と同じ。

== リテラル(A10、A34)
```
xs: [1 2 3],
r1: [1 .. 5],          ; [1 2 3 4]
r2: [1 ..= 5],         ; [1 2 3 4 5]
m: %{"a" 1 "b" 2},
s: Set.of [1 2 3],
a: Array.of [1 2 3],
re: #re("a+"),
```
+ リスト `[a b c]` は `Cons a (Cons b (Cons c Nil))` である。
+ 範囲: 両端は `Num` の atom。`[a ..= b]` は `List.range a b`、`[a .. b]` は `List.range-until a b` に展開する。`[a .. a]` は `[]`、`[a ..= a]` は `[a]`、`b < a` ならどちらも `[]`(N100)。刻みと終わりのない範囲はない。
+ `%{k1 v1 k2 v2}` は `Map.of [(Pair k1 v1) (Pair k2 v2)]`。要素の数が奇数ならエラー。`%{}` は空の `Map`。
+ 展開に使う名前は、利用者が同じ名前を定義しても、常に初期環境のものを指す。

== `case`(A15、A16)
```
describe: \n. case n
  | 0 -> "zero"
  | 1 | 2 -> "small"
  | n if (< n 0) -> "negative"
  | n -> "other",
```
+ アームは `| パターン -> 本体`。`| p1 | p2 ->` は「または」で、両方のパターンは同じ名前を同じ型で束縛しなければならない。`| p if 式 ->` はガードである。
+ アームは上から順に試す。
+ `case` を入れ子にするときは、内側を括弧で囲む。
+ 漏れのある `case` はエラー。決して選ばれないアームは警告。
+ `if` 式、`when`、`unless` はない(A16、A36)。`Bool` で分けるときも `case` を使う。

== `do`(A18、A43-5、A43-8、N95)
```
add-texts: \a b. do {
  x <- Text.to-num a,
  y <- Text.to-num b,
  pure (+ x y),
},
```
+ 上から順に実行する。`x <- e,` は実行して結果を `x` に入れる。`x: e,` は普通の束縛で、前の行の名前だけを使える。名前のない行は実行して結果を捨てる。最後の行が全体の値である。
+ `do` は `then` の連鎖に展開する。`Maybe`、`Result e`、`List`、`Eff r` に使える。
+ `Maybe`、`Result e`、`List` の `do` では、型を混ぜられない。
+ `do` の型がほかから決まらなければ、`Eff` の `do` とする。`Eff` の `do` では、`<-` の右が `Result e a` なら `Fail e` の操作として扱う(Rust の `?` にあたる)。`Maybe` は自動では変えない(`Fail.from-maybe` を使う)。

== `#record` と `#copy`(A17)
```
u: #record(User (name "rei") (age 20)),
w: #copy(User u (age 21)),
n: User.name u,
```
+ `#record(構成子 (フィールド 値)...)` は、名前付きのフィールドを持つ構成子の値を作る。すべてのフィールドを、どの順でも書いてよい。足りない、重なる、ないフィールドはエラー。
+ `#copy(構成子 値 (フィールド 値)...)` は、値の一部のフィールドを替えた新しい値を作る。
+ 名前付きのフィールドを持つ構成子は、位置で並べて適用しても作れる(`User "rei" 20`)。

= パターン

+ リテラル(数、文字列)、`_`、小文字の名前(何にでも合い、名前を付ける)、構成子とその引数のパターン。
+ フィールドの名前での分解(A23): `User (name n)`。使わないフィールドは省ける。位置での分解と混ぜるとエラー。ないフィールドの名前はエラー。
+ リストのパターン(A22): `[]`、`[x]`、`[a b]`、`[x ..rest]`、`[a b ..rest]`、`[..init x]`、`[x ..mid y]`。`..` は 1 つのパターンに 1 回までで、後ろは名前か `_`。
  - 前から決まった数だけ取り出すもの(前のモード)は、その数だけたどる。
  - 後ろから取り出すもの(後ろのモード)は、リストを最後まで 1 回たどり、同じ `case` の後ろのモードのアームで共有する。`init` と `mid` は遅延して作る。長さに比例する時間がかかり、終わりのないリストに使うと終わらない。
+ リストのパターンは `List` の値にだけ使える。`Array` には使えない(A67)。
+ 外に見せない構成子は、その名前空間の外ではパターンにも書けない。
+ パターンに範囲は書けない。パターンに名前を付ける書き方(Haskell の `xs@(x:_)`)はない。

= プログラム

== ファイル(A14-4、N92、N105)
+ ファイルの直下は、すべての名前空間を含む最上位(root)である。名前空間の束縛、`project { }`、値の束縛を書ける。
+ ファイルの直下で束縛した名前空間(`Geo: { },`)は、最上位の名前空間である。
+ ファイルの直下の値の束縛(名前空間に入っていない束縛)は、名前空間 `Main` に入る。これを書けるのは、プログラムの中で 1 つのファイルだけである。2 つ以上のファイルにあればエラーとし、両方のファイル名を示して、名前空間で囲むよう案内する。
+ ファイルの直下の値の束縛と、明示した `Main: { },` の両方があれば、`Main` を 2 か所で束縛したことになり、エラー。
+ ファイルの名前と置き場所は、プログラムの意味に使わない。読んだファイルの境界は、読み込んだ時点で無視する(連結したのと同じ)。同じ名前の名前空間を 2 か所で束縛するとエラー。

== 読むファイル(A14-5)
+ フォルダを対象に起動したときは、その直下の `.rncl` をすべて読む。サブフォルダと、名前が `_` で始まるファイルは読まない。
+ ファイルを 1 つ指定して起動したときは、そのファイルだけを読む。そのファイルの `project { }` の `libs` は読む(N131)。

== `project { }`
```
project { entry: Main.main, spec: 0.12, libs: ["../geo-lib" "vendor/json"], },
```
+ プログラム全体で 1 つまで。どのファイルの直下に置いてもよい。
+ 項目は `entry`、`spec`、`libs` だけ。知らない項目と重複はエラー。中は評価しない。
+ `entry`: 完全な名前(`Main.main`)。短い形はない。
+ `spec`: 引用符のない版の形(`0.12`、`0.12.1`)。`project` の中の `spec` でだけ書ける。動かしている Rana の版と、最初の 2 つの数(1.0 以降は最初の 1 つ)を比べ、違えば警告。
+ `libs`(A60): ほかに読むフォルダを、文字列のリストで書く。
  - パスは、`project { }` を書いたファイルのあるフォルダから。
  - 書いたフォルダの直下の `.rncl` を読む(サブフォルダと `_` で始まるファイルは読まない)。
  - ライブラリのファイルの直下に置けるのは、名前空間の束縛だけ。`project { }`、`Main` に入る値の束縛、別名(`G: Geo,`)はエラー(N132)。別名はライブラリの名前空間の中に書く。
  - ライブラリの名前空間は最上位に置かれる。利用者やほかのライブラリの名前空間とぶつかればエラー。
  - ライブラリが別のライブラリを使う場合も、たどらない。使う側の `libs` にすべて並べる。
  - ないフォルダ、同じフォルダを 2 回書くことはエラー。書き方が違っても、実際に同じフォルダなら同じとみなす(N131)。
+ `entry` がなければ、`rana run` はエラーで、何も実行しない。`rana check`、`rana test`、`rana repl` は `entry` がなくても動く。

== `entry` の値(A20-1、A43-13、N88、N102)
+ 型が `Eff {Io} a`(`Io a`)なら、入出力を実行し、`a` は捨てる。
+ `Eff` で、`Io` 以外の効果が残っていれば、エラー(受け止められていない効果がある)。
+ `Eff` でなく `inspect` を持つ型なら、評価して `inspect` の形で表示する。
+ 型が決まらなければエラー(型注釈か `@` を案内する)。型が決まって `inspect` を持たなければ、別の番号のエラー。
+ 終了コード: 正常に終われば 0、`Io.exit n` なら n(「入出力」)、エラーなら 2、実行時の失敗なら 3。

== `-e` と REPL(N92、N101、N106、N111、S2)
+ `-e` に渡したものは、どのサブコマンドでも、REPL の 1 回の入力と同じに扱う。式なら評価して `inspect` の形で表示し、束縛なら定義する。`entry` は要らない。
+ `rana test -e` は、入力で定義した `Test` の束縛も集めて実行する。試験がなければ `tests: 0` と報告して終了コード 0 で終える。試験でない式は評価せず、警告を出す。
+ `-e` と REPL の入力は、式または束縛として単独で解析してから扱う。内部で包む形を、入力が閉じたり壊したりできてはならない。診断の位置は、利用者の書いた入力の中を指す。
+ REPL で入力が次の行に続くのは、括弧、文字列、埋め込みが閉じていないときだけ。空白だけの行は何もしない。前の入力をもう一度実行することはしない。
+ ブラウザ版の実行は、ファイルと同じに扱い、`entry` を求める。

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
+ 名前空間を束縛できるのは、名前空間の中(ファイルの直下を含む)だけである。
+ 名前空間の中の束縛は、書いた順序に関係なく互いに見える。
+ 名前の探し方: 内側の束縛、その名前空間、外側の名前空間、初期環境の順に探す。
+ 外に見せない名前(`_` で始まる名前)は、その名前空間とその内側からだけ見える。外から完全な名前で参照すればエラー。別名を通しても見えない。
+ 別名 `S: Geo.Shapes,` は、書いた名前空間の中で順序に関係なく使え、外には見えない。右辺は名前空間の名前だけである。
+ 同じ場所の `type X`(または `effect X`)と `X: { }` は、1 つの名前空間にまとめる(A14-2)。型の定義からできる名前(フィールドの取り出し関数)と中の名前がぶつかればエラー。
+ 核の型の名前(`Type`、`Num`、`Float`、`Text`、`Bytes`、`Array`、`Map`、`Set`、`Io`、`Eff`、`Regex`、`Seed`)は、型の名前にも名前空間の名前にも別名にも使えない(S3、N117)。
+ 初期環境の名前空間(`List` など)と同じ名前の名前空間を最上位に作れば、利用者のものが優先し、警告を出す。それでも、構文の展開とプレリュードの定義は初期環境のものを指し続ける。
+ 初期環境の名前(核の型を除く)を利用者が定義し直してもよい。名前空間の直下で隠せば警告を出す。

== 非推奨(A21)
```
hello: greet
  deprecated "use People.User.greet",
```
+ 束縛や型の定義の `,` の前に `deprecated "説明"` を書く。
+ その名前を、名前空間の外から参照すると警告を出す。同じ名前空間(とその内側)からの参照には出さない。意味は変えない。

= 型

== 型の書き方
+ `->` は中置で右結合: `Num -> Num -> Num` は `Num -> (Num -> Num)`(A3)。
+ 型の適用は前置: `List Num`、`Result Error Num`、`Map Text Num`。引数のある型を引数に渡すときは括弧で囲む(`List (Maybe Num)`)。
+ 型変数は小文字の名前(A30)。穴は `_a`、型の引数をとる穴は `_m a`(A8、A18-2)。
+ 効果の行(「効果」)は `{Io (Fail Error)}` のように書く。
+ 制約は型注釈の後ろに `where 型変数 has 名前...` と書く(A8-6)。名前は空白で並べる(記号の名前も同じ)。
+ 型の引数は、すべて渡さなければならない(`x: Maybe,` はエラー)。

```
id: a -> a,
show-all: List a -> Text where a has inspect,
eq-show: a -> a -> Text where a has inspect =,
```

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
+ `type 名前 型変数...: | 構成子 フィールド... | ...,`。すべての構成子の前に `|` を書く。構成子が 1 つでも書く(A49)。
+ 構成子の名前は大文字で、同じ名前空間の中で一意である。構成子は、フィールドを順に受け取る関数として使える(`Some`、`Point 1`)。
+ フィールドに名前を付けるときは `(名前 型)` の並びで書く。1 つの構成子の中で、名前のあるフィールドとないフィールドを混ぜるとエラー。
+ 名前付きのフィールドの取り出し関数 `型.フィールド` は、型と同じ名前の名前空間に作られる。すべての構成子に共通するフィールドだけが作られる。共通でないフィールドを使えばエラーで、`case` を案内する(A17-1)。名前が `_` で始まるフィールドの取り出し関数は外に見せない。
+ 型は名前で区別される(名目的)。中身の形が同じでも、別の名前の型は別の型である。
+ 同じ名前空間の型は、互いに参照してよい。
+ `alias 名前 型変数...: 型,` は別名で、使った場所で右辺に置き換える。自分自身を含む別名、互いを含む別名はエラー。
+ `derive` で作れる実装は `=`、`inspect`、`display`、`<`(`partial-compare` と `compare`)である(A53)。フィールドの型が同じ実装を持つことが条件で、持たなければエラー。外に見せない構成子の型にも `inspect` を作れて、中の形のまま表示する(A45)。
+ 組の型は `Pair` だけである(A38)。3 つ以上は名前のある型を定義する。

== 正格なフィールド(A62)
```
type Point: | Point !Num !Num,
type Acc: | Acc (count !Num) (items (List Num)),
type Box: | Box !(List Num),
```
+ 構成子のフィールドの型の前に `!` を書くと、正格なフィールドになる。名前付きのフィールドでは `(名前 !型)` と書く。`!` の後ろは型の atom で、適用は括弧で囲む。
+ 構成子の値が評価されて弱頭部正規形になるとき、`!` のフィールドも弱頭部正規形まで評価する。中身まで評価したいときは、中身の型にも `!` を付けるか `strict-deep` を使う。
+ 構成子の部分適用は、すべての引数がそろって評価されるまで、何も評価しない。`#record` と `#copy` で作る場合も同じ。
+ `!` のフィールドに終わりのない値(自分自身を参照する値を含む)を入れると、評価は止まらない。
+ `!` は値の意味(等しさ、`inspect`、パターン)を変えない。`inspect` の形に `!` は現れない。
+ `!` を書けるのは、型の定義の構成子のフィールドだけである。

== 推論と型注釈
+ 型は Hindley-Milner の方式で推論する。名前空間の中の型注釈のない定義は、互いに参照する定義のまとまり(強連結成分)ごとに推論し、まとまりごとに多相にする。
+ 型注釈のある定義は、注釈の型でほかの定義から参照される。そのため、互いに参照するまとまりの中でも多相に使える。
+ 注釈の型変数は、その定義の本体全体で同じものを指し、どの具体的な型とも一致しない固定の型(剛性型変数)として扱う。注釈に現れない小文字の名前は、その定義の中で推論される新しい型変数である。
+ 型注釈のある関数は、本体で自分自身を別の型で呼んでよい(多相再帰)。型注釈のない関数の多相再帰はエラー。
+ 値のブロックと `do` の中の束縛は、外側の型変数を使ってよいが、自分自身の新しい型変数で多相にはならない。1 つの補助関数を 2 つ以上の型で使うときは、名前空間の直下に定義する。
+ 処理系は、すべての定義を型注釈なしで推論できることは保証しない。最低限の保証: 名前空間の直下のすべての定義に型注釈がある、型の正しいプログラムは受理する。
+ 型検査の結果は、式を検査する順序に依存しない。

== 型ごとの実装(A8、A47、A58、A71)

=== 宣言と実装
```
area: _a -> Num,
area @Rect: \(Rect w h). * w h,
area @Circle: \(Circle r). * (* r r) 355/113,

parse: Text -> Maybe _a,          ; 結果にだけ穴があってよい(A8-4)
parse @Num: \s. Result.to-maybe (Text.to-num s),

then: (a -> _m b) -> _m a -> _m b,
then @(Result e): \f r. ...,      ; 引数のある型は括弧で囲む
inspect @(List a): \xs. ...,      ; 実装に要る制約は推論する
```
+ 穴を含む型注釈で、型ごとに実装を持つ名前を宣言する。同じ名前の穴は、同じ型を表す(A8-2)。
+ 実装は `名前 @型: 右辺,` と書く(A8-3)。`@型` のない実装はない。
+ 引数をとらない値の型ごとの実装(`zero: _a`)は作らない(A63)。
+ 実装の右辺は、宣言の型の穴に `@` の型を入れた型を持たなければならない。
+ `class`、`trait`、`impl` のような語は持たない。名前どうしの関係(「この名前を実装するには別の名前が要る」)と、既定の実装も持たない(A65)。共通の実装はふつうの関数として書き、実装の右辺に置く(`map @Parser: map-by-then,`)。
+ 型から別の型を決める対応(関連型)は持たない(A64)。

=== 置ける場所(孤児の規則、A8-5、A71)
+ 名前 N の型 T の実装を書けるのは、N を宣言した名前空間か、T の先頭の型の名前を定義した名前空間(どちらもその内側を含む)だけである。それ以外の場所に書けばエラー(孤児の実装)。先頭の型の名前とは、`List Color` なら `List`、`a -> b` なら `->` である。
+ 実装の左辺には、完全な名前を書ける(A71)。別の名前空間で宣言された名前(ライブラリの名前を含む)を、自分の型の名前空間で実装するときに使う。名前空間の別名も使える。
  ```
  Shapes: {
    G: Geo,
    type Hex: | Hex Num,
    Geo.area @Hex: \(Hex s). * s s,
    G.perimeter @Hex: \(Hex s). * 6 s,
  },
  ```
+ 完全な名前を左辺に書けるのは、`@` の付く実装の行だけである。ふつうの束縛と型注釈には書けない。
+ 修飾のない名前の実装は、その場所から見える名前(自分の名前空間、その外側、プレリュード)の実装である。
+ 初期環境で宣言された名前と型は、初期環境が定義した名前空間に属するとみなす。

=== 一貫性
+ 1 つの名前と 1 つの型の組の実装は、プログラム全体で 1 つだけである。2 つ以上あればエラー。
+ 2 つの実装の型が単一化できる(両方に合う型がある)場合は、重なり合う実装としてエラー(`List a` と `List Num` など)。
+ 実装はプログラム全体で 1 つの集まりとして登録され、書いた位置に依存しない。

=== 実装の選び方
+ 穴の型は、名前空間の直下の定義(または互いに参照し合う定義のまとまり)の推論が終わった時点で決める。
  - 具体的な型(先頭が型の名前か `->`)なら、実装を選ぶ。合う実装がなければエラー。
  - 定義の型に現れる型変数なら、制約として残し、多相のままにする(`where a has 名前` と同じ)。
  - どこにも現れない型変数なら、エラーとし、`@` を案内する。
+ `@型` は、推論で決まるときは省いてよい。使う場所で `@` を書けば、その型の実装を選ぶ(`pure @List 5`)。`@` は穴にだけ使える。型変数に `@` を使えばエラー。
+ 制約は、型注釈がなければ推論する。型注釈があれば注釈が正で、制約が足りなければエラー(A8-6)。
+ 実装の本体の中では、同じ名前をどの型で使ってもよい。同じ型での使用は、その実装自身の再帰である。
+ 実装の探索には深さの上限(64 以上で、処理系が定める)があり、超えればエラー。
+ 実装をどう渡すか(使う型ごとに写しを作る単相化か、実装の表を渡す辞書渡しか)は、処理系が決める。意味を変えない限り、一部だけを単相化してもよい。

=== 穴を 2 種類以上使う宣言(A58)
```
convert: _a -> _b,
convert @Num @Text: \n. display n,

s: Text,
s: convert 3,                       ; _a は Num、_b は Text
t: convert @Num @Text 3,
u: display (convert 3),             ; エラー: _b が決まらない
```
+ 宣言に、名前の違う穴を 2 つ以上書いてよい。
+ 実装には、すべての穴の型を `@` で書く。順序は、宣言の型で穴が初めて現れる順である。
+ 使う場所の `@` は、全部書くか、全部省く。一部だけ書けばエラー。
+ すべての穴の型が、上の時点で具体的な型に決まっていなければならない。1 つでも決まらなければエラーとし、引数の型注釈か `@` を案内する(N137)。2 種類以上の穴を持つ名前を、制約として残すことはできない(`\x. convert x` は、呼ぶ側で型が決まる場合でもエラー)。
+ 置ける場所は、穴に入るどれかの型を定義した名前空間か、名前を宣言した名前空間である。
+ ある穴の型からほかの穴の型を決める規則(関数従属)はない。

== できることでまとめる型 `(has …)`(A61)
```
xs: List (has inspect),
xs: [1 "a" True],
lines: map inspect xs,              ; ["1" "\"a\"" "True"]

shapes: List (has area),
shapes: [(Rect 2 3) (Circle 1)],
total: fold + 0 (map area shapes),
```
+ `(has 名前...)` は、「挙げた名前の実装をすべて持つ、何かの型」の値の型である。中身がどの型だったかは忘れ、挙げた操作だけを使える。Rust の `dyn Trait` にあたる。
+ 挙げられるのは、型ごとに実装を持つ名前のうち、宣言の型で穴が 1 種類だけで、1 つの引数の全体として 1 回だけ現れ、ほかの引数と結果に現れないものだけである(`inspect`、`display`、`length`、`empty?`、利用者の `area: _a -> Num` など)(N129)。`=`、`<`、算術、`_m` の名前(`map` など)、結果に穴がある名前(`reverse`)、2 種類以上の穴を持つ名前は挙げられない。
+ 値は、型注釈で `(has …)` を書いた場所でだけ包む。推論で勝手に `(has …)` にはしない。型注釈のない `[1 "a"]` は、今までどおりエラー。
+ 包む場所(N127): 型注釈のある束縛の右辺、`(has …)` と書いた引数(構成子のフィールドを含む)に渡す値、`List`、`Maybe`、`Result`、`Pair`、`Array`、`Map`、`Eff` の中身。利用者が定義した型の中身は包まない。
+ 包むときは、その値の型が挙げた名前の実装をすべて持っていなければならない。持っていなければエラー。
+ `(has A B)` の値は `(has A)` として使える。逆はエラー(N128)。挙げた名前の順序は型に影響しない。同じ名前を 2 回挙げるとエラー。型の表示では完全な名前を使う(N130)。
+ 包んだ値から元の型に戻す書き方はない。種類で分けたいときは、種類を答える操作を `has` に挙げるか、直和型を使う。
+ 違う失敗の型をまとめたいときは、`Result (has display) a` や `Fail (has display)` のように、型注釈で包む。失敗の型を自動でまとめることはしない(A56、A57)。
+ `(has …)` の値は、値とその型の実装の表を組にして持つ形で実装する。
+ `(has …)` の名前のまとまりに名前を付ける書き方はない。
+ `where a has 名前` は「ある 1 つの型 a」の条件、`(has 名前)` は「値ごとに違ってよい型」である。

= 評価

== 遅延評価
+ 評価は call-by-need の遅延評価である。引数と束縛の値は、必要になったときに一度だけ計算し、以後は共有する。
+ 実装の引数(辞書)を受け取る束縛(制約の付いた型変数のまま実装を使う束縛)は、受け取った実装ごとに評価する。
+ 名前空間の束縛と値のブロックの束縛は、まとまり全体が再帰的な束縛である(参照の制限は「自分自身の参照」)。
+ ある束縛の値を弱頭部正規形まで評価している途中で、同じ値が再び要求された場合は、実行時の失敗として止める。`ones: Cons 1 ones,` のように、構成子の形が決まった時点で評価が終わるものは、再要求にあたらない。
+ 終了の検査は行わない。
+ 特別形式はない。`and` と `or` も普通の関数で、遅延評価なので 2 つ目の引数は必要なときだけ評価する。

== 末尾の位置
末尾の位置の評価は、一定の大きさの記憶で行う。繰り返しの構文はないので、この保証が繰り返しの土台になる。末尾の位置とは次のものである。
+ ラムダの本体(束縛の連鎖の後の式)での関数の適用。自分自身でも、ほかの関数でもよい(相互再帰を含む)。
+ `case` で選ばれたアームの本体。
+ 末尾の位置で評価した関数の、本体の末尾の位置。

```
loop: \n acc. case n
  | 0 -> acc
  | _ -> strict acc (loop (- n 1) (+ acc 1)),

main: loop 1000000 0,      ; 一定の記憶で動く
```
累積の引数を評価しないまま渡すと、評価されていない計算が連なり、最後に深さに比例する記憶を使う。避けるには `strict` か正格なフィールドを使う。

== `strict` と `strict-deep`
+ `strict: a -> b -> b`。`strict a b` は `a` を弱頭部正規形まで評価してから `b` を返す(Haskell の `seq`)。
+ `strict-deep: a -> a`。値の全体(構成子のフィールドと、`Array`、`Map`、`Set` などの要素を含む)を評価してから返す(N108、N112)。関数の中身は評価しない。終わりのないデータに使うと止まらない。循環は見つけない(N110)。

== 再帰の深さ
+ 末尾の位置でない再帰は、深さに比例する記憶を使う。処理系は、その深さを、使える記憶以外の理由(OS のスタックの大きさなど)で制限してはならない。
+ 記憶が足りなくなったら、実行時の失敗(R0001)で止まる。落ちたり、間違った結果を返したりしてはならない。
+ 記憶の上限は利用者が変えられる(「資源の上限」)。

= 効果(A43)

== 効果のある計算の型(A51)
+ `Eff 行 a` は、行に挙げた効果を起こしうる、`a` を返す計算(手順)の型である。値を作った時点では何も起きない。
+ 行は効果の集まりで、空白で区切る: `{Io (Fail Error)}`。適用は括弧で囲む。順序に意味はなく、同じ効果を 2 つ含められない。
+ 残りの効果の変数は `..r`: `{(Fail e) ..r}`、`{..r}`。
+ `Io a` は `Eff {Io} a` の別名である。
+ 効果は `do` の中だけで起こる。純粋な計算の中で `Eff` の値を実行する方法は、ハンドラと `Eff.run` だけである。

== 推論と型注釈(A43-7、N96)
+ 効果の行は推論する。型注釈に書いた閉じた行は「この効果だけを起こす」の意味である。起こしうる効果が少ない計算は、多い計算が求められる場所に置ける。
+ 型を表示するときは、正の位置に 1 回だけ現れる行の変数を閉じてよい。行の効果は `Io` を先頭に、残りを名前の順に並べる。

== 効果の宣言(A43-3)
```
effect Ask a { ask: Unit -> a, },
```
+ `effect 名前 型変数... { 操作: 型, ... },`。操作は `名前.操作` で呼び、`Ask.ask x` の型は `Eff {(Ask a) ..r} a` である。
+ 効果と同じ名前の名前空間(`Ask: { ... },`)は、型と同じくまとめられる。

== ハンドラ(A43-4、A43-9、A43-10、N97、N98)
```
greet: do {
  name <- Ask.ask Unit,
  pure "hello, \(name)",
},

with-name: \v c. handle c
  | Ask.ask _ -> resume v,

r: Eff.run (with-name "rei" greet),     ; "hello, rei"
```
+ `handle 計算` の後に、`| 効果.操作 引数のパターン -> 本体` のアームを並べる。`| pure x -> 本体` で、最後まで進んだときの値を変えられる。
+ アームに書かなかった操作は、外側に任せる。ある効果の操作をすべて扱ったときだけ、その効果を行から外す。
+ アームの本体の型は `Eff {..r} b`。本体が `Eff` でなければ `pure` で包む。
+ `resume v` は、`v` を操作の結果として、止まった計算を続ける(深いハンドラ)。続けた計算の中で同じ効果が起これば、同じハンドラが受け止める。
+ `resume` はアームの中で 1 回まで。2 回目は実行時の失敗。同じアームの中で明らかに 2 回使っていれば、警告を出す。`resume` を使わなければ、残りの計算は捨てる。
+ 入れ子の `handle` では、内側が先に受け止める。
+ `Eff.run: Eff {} a -> a`。

== 標準の効果と、純粋との境界(A43-2、A43-11)
+ `Io`: 処理系の外とのやりとり。1 つの効果である。`Io` の操作もハンドラで受け止められる。`entry` まで残った操作は、Rana の実行系が行う。
+ `Fail e`: 失敗を起こす効果。操作は `Fail.fail: e -> a`。
+ `Random`: 乱数(「乱数」)。
+ 引数だけで結果が決まる関数は、失敗を値(`Result`、`Maybe`)で返す。外とやりとりする関数は `Io` を起こし、その失敗は `Fail Error` で起こす。入力の終わりのような正常な結果は値で返す(`Io.read-line: Io (Maybe Text)`)。

= 標準ライブラリ

== 方針
+ 名前空間は大文字で始める: `List`、`Array`、`Map`、`Set`、`Text`、`Bytes`、`Num`、`Float`、`Math`、`Maybe`、`Result`、`Pair`、`Io`、`Path`、`Regex`、`Random`、`Fail`、`Eff`、`Debug`、`Test`。
+ 処理の対象(リストや文字列)は最後の引数に置く(`|>` で渡しやすくするため)。位置は 0 から数える。
+ 型をまたいで同じ働きをする関数は、共通の名前(プレリュード)にまとめ、名前空間には同じ関数を置かない(A47、A59、A68-1)。共通の名前と働きが違う関数は、名前空間に残す(`Map.filter-with-key` など、N133)。
+ リストから作る関数は `X.of` である。
+ Rana の独自の名前(道具に関わるもの)は、名前空間 `Rana` に置く。
+ プレリュードと標準ライブラリの名前を、処理系の内部で作るか、Ranuncula で書くか、wasm のモジュールで配るかは処理系が選ぶ。ただし、正規表現は標準の拡張のモジュールを使う。

== プレリュードの型
```
type Bool: | True | False,                    ; derive = inspect <
type Unit: | Unit,                            ; derive = inspect <
type Order: | Lt | Eq | Gt,                   ; derive = inspect <
type Maybe a: | None | Some a,                ; derive = inspect
type Result e a: | Ok a | Err e,              ; derive = inspect(型の引数は失敗の型が先、A18-3)
type List a: | Nil | Cons a (List a),         ; = と inspect は手書き
type Pair a b: | Pair (first a) (second b),   ; derive = inspect <(A68-16)
type Run: | Run (code Num) (out Text) (err Text),   ; derive = inspect
type Test: | Pass | Failure Text,             ; derive = inspect
type Error:                                   ; derive = inspect
  | InvalidNumber | OutOfRange | DivisionByZero
  | FileNotFound Text | PermissionDenied Text | IoError Text
  | InvalidRegex Text | InvalidUtf8,
effect Fail e { fail: e -> a, },
```
+ 組み込みの型(構成子を持たない): `Num`、`Float`、`Text`、`Bytes`、`Array a`、`Map k v`、`Set a`、`Regex`、`Seed`、`Eff r a`。`Io a` は `Eff {Io} a`。
+ `Bool` の順序は `False` < `True`。`Order` は `Lt` < `Eq` < `Gt`。
+ `Error` の構成子を足すのは、プレリュードと標準の拡張に限る。
+ `Error` は `=` と `inspect` を持つ。`Run` と `Test` も `=` と `inspect` を持つ(N139)。この 3 つは `<`(`partial-compare` と `compare`)を持たない。

== 演算と比較(プレリュード)
```
+: _a -> _a -> _a,          ; Num Float
-: _a -> _a -> _a,          ; Num Float
*: _a -> _a -> _a,          ; Num Float
/: _a -> _a -> _a,          ; Num Float
^: _a -> _a -> _a,          ; Num Float
mod: _a -> _a -> _a,        ; Num Float
~: _a -> _a,                ; Num Float(符号の反転)
=: _a -> _a -> Bool,
partial-compare: _a -> _a -> Maybe Order,
compare: _a -> _a -> Order,
<: a -> a -> Bool where a has partial-compare,   ; > <= >= も同じ
min: a -> a -> a where a has compare,            ; max も同じ
and: Bool -> Bool -> Bool,
or: Bool -> Bool -> Bool,
not: Bool -> Bool,
|>: a -> (a -> b) -> b,
strict: a -> b -> b,
strict-deep: a -> a,
inspect: _a -> Text,
display: _a -> Text,
```
+ `+` は数だけを足す。文字列をつなぐのは `cat` である(A68-27)。
+ `=` の実装: `Num`、`Float`、`Text`、`Bytes`、`Regex`、`Array a`、`Map k v`、`Set a`、`List a`、derive した型。型の引数を持つ型は、要素の `=` を使う。関数と `Eff` は持たない。
+ `partial-compare` は比べられない組に `None` を返してよい。`compare` は必ず比べられる型だけが持つ(Rust の `PartialOrd` と `Ord`)。`Num`、`Text`、`Bytes`、`Bool`、`Order`、`Unit` は両方を、`Float` は `partial-compare` だけを持つ。`nan` が絡む組は `None` で、`< nan 1.0f` と `>= nan 1.0f` はどちらも `False` になる。
+ `<`、`>`、`<=`、`>=` は `partial-compare` を、`min` と `max` は `compare` を使う普通の関数である。等しいとき、`min` と `max` は 1 つ目の引数を返す。
+ `partial-compare`、`compare`、`=` の実装が食い違わないようにするのは、実装を書く側の責任である。derive した実装は食い違わない。食い違っても処理系は止まらず値を返す(並べ替えは元の要素を並べ替えたものを、`Map` と `Set` は要素を失わない)。

== 共通の名前(A47、A59、A68)
```
map: (a -> b) -> _m a -> _m b,
fold: (b -> a -> b) -> b -> _m a -> b,
then: (a -> _m b) -> _m a -> _m b,
pure: a -> _m a,
filter: (a -> Bool) -> _m a -> _m a,
flatten: _m (_m a) -> _m a,
collect: List (_m a) -> _m (List a),
to-list: _m a -> List a,
get-or: a -> _m a -> a,
length: _a -> Num,
empty?: _a -> Bool,
reverse: _a -> _a,
cat: _a -> _a -> _a,
```
実装する型:
+ `map`: `List`、`Array`、`Maybe`、`Result e`、`Map k`(値)、`Eff r`。`Set` は持たない(結果の要素に比べる条件が要るため。`Set.map` を使う。A66)。
+ `fold`: `List`、`Array`、`Maybe`、`Set`(小さい順)、`Map k`(値をキーの順に)。前から順に `f 途中の値 要素` を積み重ね、1 段ごとに途中の値を弱頭部正規形まで評価する。最初の値は、`f` が使うまで評価しない。
+ `then`、`pure`: `List`、`Maybe`、`Result e`、`Eff r`。
+ `filter`: `List`、`Array`、`Maybe`、`Set`、`Map k`(値で絞り、キーは残す)。順序を保つ。
+ `flatten`: `List`、`Array`、`Maybe`、`Result e`、`Eff r`。`then (\x. x)` と同じ(A68-3)。
+ `collect`: `Maybe`、`Result e`、`Eff r`。リストの計算を前から順に行い、結果をリストに集める。`Maybe` と `Result` は最初の `None`、`Err` で止まる(A68-22)。
+ `to-list`: `List`(そのまま)、`Array`、`Set`(小さい順)、`Maybe`(`[]` か `[x]`)、`Map k`(値をキーの順に)。
+ `get-or`: `Maybe`、`Result e`。中身がなければ 1 つ目の引数を返す(A68-12)。
+ `length`: `List a`、`Array a`、`Set a`、`Map k v`(組の数)、`Text`(書記素クラスタの数)、`Bytes`。
+ `empty?`: `List a`、`Array a`、`Set a`、`Map k v`、`Text`、`Bytes`、`Maybe a`(A68-2)。
+ `reverse`: `List a`、`Array a`、`Text`(書記素の並びを逆にする)(A68-20)。
+ `cat`: `List a`、`Array a`、`Text`、`Bytes`。`cat a b` は a の後に b をつないだもの(A68-6)。

`length`、`empty?` は `(has …)` に挙げられる。

== List
```
List.range: Num -> Num -> List Num              ; 始まり、終わり(終わりを含む)
List.range-until: Num -> Num -> List Num        ; 終わりを含まない
List.range-by: Num -> Num -> Num -> List Num    ; 刻み、始まり、終わり
List.indices: List a -> List Num
List.repeat: Num -> a -> List a
List.iterate: (a -> a) -> a -> List a           ; 終わりのないリスト
List.head: List a -> Maybe a
List.last: List a -> Maybe a
List.get: Num -> List a -> Maybe a
List.find: (a -> Bool) -> List a -> Maybe a
List.contains?: a -> List a -> Bool where a has =
List.any?: (a -> Bool) -> List a -> Bool
List.all?: (a -> Bool) -> List a -> Bool
List.count: (a -> Bool) -> List a -> Num
List.map-with-index: (Num -> a -> b) -> List a -> List b
List.filter-map: (a -> Maybe b) -> List a -> List b
List.take: Num -> List a -> List a
List.drop: Num -> List a -> List a
List.take-while: (a -> Bool) -> List a -> List a
List.drop-while: (a -> Bool) -> List a -> List a
List.split-at: Num -> List a -> Pair (List a) (List a)
List.partition: (a -> Bool) -> List a -> Pair (List a) (List a)
List.zip: List a -> List b -> List (Pair a b)
List.zip-with: (a -> b -> c) -> List a -> List b -> List c
List.unzip: List (Pair a b) -> Pair (List a) (List b)
List.intersperse: a -> List a -> List a
List.unique: List a -> List a where a has compare
List.chunk: Num -> List a -> List (List a)
List.sort: List a -> List a where a has compare
List.sort-by: (a -> a -> Order) -> List a -> List a
List.sort-on: (a -> b) -> List a -> List a where b has compare
List.fold-right: (a -> b -> b) -> b -> List a -> b
List.sum: List _a -> _a                         ; Num Float
List.product: List _a -> _a                     ; Num Float
List.maximum: List a -> Maybe a where a has compare
List.minimum: List a -> Maybe a where a has compare
```
+ `List.range a b` は a から 1 ずつ足した数を、b を越えない範囲で並べる。a > b なら空。整数でない値もそのまま扱う(`List.range 1/2 2` は `[1/2 3/2]`)。`List.range-until` は b を含まない。
+ `List.range-by step a b` は a、a + step、... を b を越えない範囲で並べる。step が正なら a > b で空、負なら a < b で空、0 なら空。
+ `List.indices xs` は 0 から長さ − 1 まで。`List.repeat n x` は x を n 個(n が 0 以下なら空)。
+ `List.iterate f x` は x、f x、f (f x)、... と終わりなく続く。すべての要素を見る関数(`length`、`fold`、`List.last` など)に渡すと終わらない。
+ `head`、`last`、`get`、`find`、`maximum`、`minimum` は、該当がなければ `None`。
+ `take n`、`drop n` は、n が 0 以下ならそれぞれ空と元のリスト、n が長さ以上なら元のリストと空。`split-at n xs` は `Pair (take n xs) (drop n xs)`。
+ `partition p xs` は `Pair 真の側 偽の側` で、順序を保つ。`zip` と `zip-with` は短い方で終わる。
+ `unique` は、`compare` で等しい要素の 2 つ目以降を除く(最初のものを残し、順序を保つ)。
+ `chunk n xs` は前から n 個ずつに分ける。最後は n 個より少なくてよい。n が 0 以下なら空。
+ `sort`、`sort-by`、`sort-on` は安定な並べ替えで、小さい順に並べる(A68-7)。`Float` のリストは `List.sort-by Float.total-compare` で並べる。
+ `fold-right` は後ろから積み重ね、途中の値を遅延のままにする(途中で打ち切る使い方ができる)。
+ `sum` と `product` は `+` と `*` で前から畳む。空なら `0`(`0.0f`)と `1`(`1.0f`)(A68-4)。
+ `maximum` と `minimum` は、等しい要素が複数あれば最初のものを返す。
+ 整数でなければならない引数: 位置(`get` など)に整数でない値を渡せば範囲の外(`None`)。回数、個数、長さ、幅、桁数(`take`、`drop`、`repeat`、`chunk`、`split-at`、`Text.repeat`、`Text.pad-start`、`Num.to-fixed` など)は、0 の方向に切り捨てて整数として扱う。

== Array
+ 永続ベクタで、更新は新しい配列を返す。結果を変えない範囲で、その場で書き換える最適化をしてよい。
+ `List` の関数のうち `List.iterate` を除くすべてを、同じ名前と同じ意味で `Array.*` として持つ(型の中の `List` を `Array` に置き換える。例 `Array.range: Num -> Num -> Array Num`)(A68-11)。
+ `Array` だけの関数:
```
Array.of: List a -> Array a
Array.empty: Array a
Array.push: a -> Array a -> Array a                 ; 末尾に足す
Array.set: Num -> a -> Array a -> Maybe (Array a)
```
+ `Array.get` と `Array.set` は、`0 <= i < 長さ` でなければ `None`。

== Map
```
Map.of: List (Pair k v) -> Map k v where k has compare
Map.of-with: (v -> v -> v) -> List (Pair k v) -> Map k v where k has compare
Map.empty: Map k v
Map.singleton: k -> v -> Map k v
Map.insert: k -> v -> Map k v -> Map k v where k has compare
Map.insert-with: (v -> v -> v) -> k -> v -> Map k v -> Map k v where k has compare
Map.remove: k -> Map k v -> Map k v where k has compare
Map.update: (Maybe v -> Maybe v) -> k -> Map k v -> Map k v where k has compare
Map.get: k -> Map k v -> Maybe v where k has compare
Map.contains-key?: k -> Map k v -> Bool where k has compare
Map.keys: Map k v -> List k
Map.to-pairs: Map k v -> List (Pair k v)
Map.map-with-key: (k -> v -> w) -> Map k v -> Map k w
Map.filter-with-key: (k -> v -> Bool) -> Map k v -> Map k v
Map.fold-with-key: (b -> k -> v -> b) -> b -> Map k v -> b
Map.union-with: (v -> v -> v) -> Map k v -> Map k v -> Map k v where k has compare
```
+ 中身の形は公開しない(`case` で分けられない)。値を足しても元の `Map` は変わらない。
+ 列挙(`keys`、`to-pairs`、`fold`、`to-list`、`inspect` など)は、キーの小さい順に行う。
+ キーは入れる時点で弱頭部正規形まで評価する。値は遅延のままである。
+ 計算量: `get`、`contains-key?`、`insert`、`insert-with`、`remove`、`update` は `compare` を高々 log n に比例する回数呼ぶ。`length` は一定の時間。`of` と `of-with` は n log n、列挙は n に比例する。
+ `of`: 同じキーは後のものが勝つ。`insert`: キーがあれば値を置き換える。`insert-with f k v m`: キーがあれば値を `f v 古い値` にする。`of-with f xs`: 空の `Map` に前から `insert-with f` で入れたもの。`remove`: キーがなければそのまま。`update f k m`: `f` に今の値(なければ `None`)を渡し、`Some v` なら入れ、`None` ならキーを消す。`union-with f a b`: 両方にあるキーは `f (a の値) (b の値)`。
+ `=` はキーと値が `=` を持てば持つ。`Map` は `partial-compare` と `compare` を持たない。

== Set
```
Set.of: List a -> Set a where a has compare
Set.empty: Set a
Set.singleton: a -> Set a
Set.insert: a -> Set a -> Set a where a has compare
Set.remove: a -> Set a -> Set a where a has compare
Set.contains?: a -> Set a -> Bool where a has compare
Set.union: Set a -> Set a -> Set a where a has compare
Set.intersection: Set a -> Set a -> Set a where a has compare
Set.difference: Set a -> Set a -> Set a where a has compare   ; 1 つ目にあって 2 つ目にないもの
Set.subset?: Set a -> Set a -> Bool where a has compare       ; 1 つ目が 2 つ目に含まれるか
Set.map: (a -> b) -> Set a -> Set b where b has compare
```
+ 中身の形は公開しない。要素は入れる時点で弱頭部正規形まで評価する。列挙は小さい順。
+ 計算量: `insert`、`remove`、`contains?` は `compare` を高々 log n に比例する回数呼ぶ。`length` は一定の時間。
+ `Set` は `partial-compare` と `compare` を持たない。

== Maybe と Result(A46、A68-13)
```
Maybe.to-result: e -> Maybe a -> Result e a
Maybe.or-else: Maybe a -> Maybe a -> Maybe a       ; 代わり、データ
Result.map-err: (e -> f) -> Result e a -> Result f a
Result.to-maybe: Result e a -> Maybe a
```
+ `Maybe.or-else alt m` は、`m` が `Some` なら `m`、`None` なら `alt` を返す。
+ 中身の有無を調べる関数は置かない(`case` で分ける)。

== Pair
`Pair.first: Pair a b -> a`、`Pair.second: Pair a b -> b`(A68-16)。

== Fail と Eff(N140)
```
Fail.fail: e -> Eff {(Fail e) ..r} a                          ; 効果 Fail の操作
Fail.catch: (e -> a) -> Eff {(Fail e) ..r} a -> Eff {..r} a
Fail.to-result: Eff {(Fail e) ..r} a -> Eff {..r} (Result e a)
Fail.from-result: Result e a -> Eff {(Fail e)} a
Fail.from-maybe: e -> Maybe a -> Eff {(Fail e)} a
Eff.run: Eff {} a -> a
```
+ `Fail.catch h c` は、`c` が `Fail.fail e` を起こせば `h e` を、起こさなければ `c` の結果を返す。
+ `Fail.to-result c` は、`c` が `Fail.fail e` を起こせば `Err e` を、起こさなければ `Ok` に包んだ結果を返す。
+ `Fail.from-result r` は、`Ok x` なら `x` を返し、`Err e` なら `Fail.fail e` を起こす。`Fail.from-maybe e m` は、`Some x` なら `x` を返し、`None` なら `Fail.fail e` を起こす。
+ `Eff.run c` は、操作の残っていない計算 `c` の結果を返す。

== 数(Num、Float、Math)

=== 型
+ `Num`: 正確な有理数。分子と分母の大きさに上限はない。処理系は、小さい値を機械の整数で持つなど、結果を変えない範囲で持ち方を選んでよい。
+ `Float`: IEEE 754 倍精度の浮動小数点数。
+ `Num` と `Float` の暗黙の変換はしない。`Num.to-float` と `Float.to-num` で明示する。

```
Num.quot: Num -> Num -> Num                  ; ユークリッド除算の商
Num.checked-div: Num -> Num -> Result Error Num
Num.checked-mod: Num -> Num -> Result Error Num
Num.integer?: Num -> Bool
Num.numerator: Num -> Num
Num.denominator: Num -> Num
Num.to-fixed: Num -> Num -> Text             ; 小数点以下の桁数、値
Num.to-float: Num -> Float
Float.to-num: Float -> Num
Float.to-fixed: Num -> Float -> Text
Float.total-compare: Float -> Float -> Order
Float.inf: Float                             ; 正の無限大(A68-29)
Float.nan: Float                             ; 符号が正の非数
Math.abs: _a -> _a                           ; Num Float(floor ceil round round-away も)
Math.sqrt: _a -> Float                       ; Num Float(exp log sin cos tan も)
Math.pow: Float -> Float -> Float
Math.pi: Float
Math.e: Float
```

=== `Num` の演算の規則
+ `+`、`-`、`*`、`/` の結果は、丸めのない正確な値である(`+ 0.1 0.2` は `0.3` に等しい。`/ 6 4` は `3/2`)。
+ 0 で割った場合、`/`、`mod`、`Num.quot` は `0` を返す(A68-19)。`Result` を返す版が `Num.checked-div` と `Num.checked-mod` で、0 で割れば `Err DivisionByZero`。
+ `Num.quot a b` は、b ≠ 0 のとき `a = b * (Num.quot a b) + (mod a b)` かつ `0 <= mod a b < |b|` を満たす整数(`Num.quot 6 4` は `1`)。`mod` はこの式の剰余で、整数でなくてもよい(`mod 7/2 1` は `1/2`)。
+ `^ b e` は、指数 e を 0 の方向に切り捨てて整数として扱う。負なら `/ 1 (^ b (~ e))`。`^ 0 0` は `1`、`^ 0 -1` は `0`。結果の分子と分母のビット数の合計が 2 の 20 乗以下なら必ず計算する。それを超える累乗は、処理系の限界として実行時の失敗にしてよい。指数に整数でないリテラルを書いたら警告を出してよい。
+ `~ x` は符号を反転した値。関数 `-` は引き算だけである。
+ `Num.integer?` は分母が 1 かを返す。`Num.numerator` と `Num.denominator` は約分した形の分子と分母(分母は正)。
+ `Num.to-fixed n x` は、x を小数点以下 n 桁の 10 進の文字列にする(最も近い桁に丸め、ちょうど中間なら偶数側)。指数表記は使わない。丸めた結果が 0 なら `-` を付けない。n は 0 の方向に切り捨て、負なら 0。

=== `Float` の演算の規則
+ IEEE 754 に従う。0 での割り算は無限大か NaN、`= Float.nan Float.nan` は `False`。`^` は IEEE 754 の `pow`。
+ `mod a b` は `a - |b| * floor(a / |b|)` を IEEE 754 の演算で順に計算した値。0 での剰余は NaN。
+ 結果が NaN になる演算は、符号が正の NaN を返す。`~` と `Math.abs` は符号だけを変える。
+ `Float.to-num` は有限の値を正確に変換し、NaN と無限大は `0` にする。`Num.to-float` は最も近い `Float`(中間なら偶数)で、範囲を超えれば無限大。
+ `Float.to-fixed` は `Float` の正確な 2 進の値を同じ規則で丸める。NaN は `"nan"`、無限大は `"inf"` と `"-inf"`。
+ `Float.total-compare` は IEEE 754 の totalOrder(負の NaN < 負の無限大 < 負の数 < 負のゼロ < 正のゼロ < 正の数 < 無限大 < 正の NaN)。

=== `Math`
+ `Math.floor` と `Math.ceil` は、x 以下の最大の整数、x 以上の最小の整数を、同じ型で返す。`Math.round` は最も近い整数で、中間は偶数(`5/2` は `2`)。`Math.round-away` は中間を 0 から遠い方に丸める(`5/2` は `3`、`-5/2` は `-3`)。`Float` の丸めは NaN、無限大、整数をそのまま返す。
+ `Math.sqrt`、`exp`、`log`、三角関数(ラジアン)、`pow` は `Float` を返す。`Num` を受け取れば `Num.to-float` で変換してから計算する。`Math.sqrt` は正しく丸める。それ以外の精度は処理系が定め、ネイティブ版とブラウザ版で最後の桁が違うことがある。

== Text
+ `Text` は Unicode のスカラー値の並びで、正しい UTF-8 の文字列しか持てない。
+ 長さと位置は、書記素クラスタ(UAX \#29 の拡張書記素クラスタ)の単位で数える。比較はコードポイントの並びの辞書順で、正規化はしない。
```
Text.graphemes: Text -> List Text               ; 書記素ごとに分ける(A64)
Text.code-points: Text -> List Num
Text.get: Num -> Text -> Maybe Text             ; i 番目の書記素
Text.slice: Num -> Num -> Text -> Maybe Text    ; [start, end)
Text.to-num: Text -> Result Error Num
Text.join: Text -> List Text -> Text            ; 区切り、並び
Text.split: Text -> Text -> List Text           ; 区切り、対象
Text.lines: Text -> List Text
Text.words: Text -> List Text
Text.trim: Text -> Text                         ; trim-start trim-end も
Text.upper: Text -> Text                        ; lower も
Text.starts-with?: Text -> Text -> Bool         ; 探す文字列、対象(ends-with? contains? も)
Text.index-of: Text -> Text -> Maybe Num
Text.replace: Text -> Text -> Text -> Text      ; 探す文字列、置き換え先、対象
Text.repeat: Num -> Text -> Text
Text.pad-start: Num -> Text -> Text -> Text     ; 幅、埋める文字列、対象(pad-end も)
```
+ `Text.get` は範囲の外で `None`。`Text.slice start end s` は `0 <= start <= end <= 長さ` のときだけ `Some`。
+ `Text.split sep s` は sep の現れるところで分ける。sep が空なら `Text.graphemes s` と同じ。s が空なら `[""]`。`Text.join sep (Text.split sep s)` は s に戻る。
+ `Text.lines` は `\n` と `\r\n` で分け、最後の改行の後ろの空の行は含めない(空の文字列には `[]`)。`Text.words` は空白(スペース、タブ、LF、CR)の並びで分け、空の要素を含めない。`trim` 系は前後の同じ空白を除く。
+ `Text.upper` と `Text.lower` は、Unicode 18.0 の単純な対応(1 文字を 1 文字に)を使う。
+ 探す関数(`starts-with?`、`ends-with?`、`contains?`、`index-of`、`replace`、`split`)は、一致の両端が書記素の境目にあるものだけを一致とする(`Text.contains? "e" "e\u{301}"` は `False`)。空の文字列を探せば、`contains?` などは `True`、`index-of` は `Some 0`。
+ `Text.replace from to s` は重ならない from を前から順にすべて置き換える。from が空なら s のまま。`Text.repeat n s` は n が 0 以下なら空。
+ `Text.pad-start w fill s` は、長さが w になるまで前に fill を繰り返して足す(最後は途中で切る)。長さが w 以上か fill が空なら s のまま。足した文字が隣と合わさって 1 つの書記素になることがあるので、結果の長さが w になるとは限らない。
+ `Text.to-num` は、`f` のない数のリテラルの形(負の数は `-` で始まる)だけを受け付ける。前後の空白は受け付けない。それ以外は `Err InvalidNumber`。形は正しいが処理系が扱えない大きさなら `Err OutOfRange`(指数の絶対値が 10000 以下なら必ず `Ok`)。`Text.to-num (display n)` は常に `Ok n` である。

== Bytes
```
Bytes.of: List Num -> Bytes                  ; A68-21
Bytes.to-nums: Bytes -> List Num
Bytes.get: Num -> Bytes -> Maybe Num
Bytes.slice: Num -> Num -> Bytes -> Maybe Bytes
Bytes.of-text: Text -> Bytes                 ; UTF-8 にする
Bytes.to-text: Bytes -> Result Error Text    ; UTF-8 として読む
Bytes.to-hex: Bytes -> Text                  ; 小文字の 16 進
Bytes.of-hex: Text -> Result Error Bytes
```
+ 0 以上 255 以下の整数の、不変の並び。UTF-8 として正しい必要はない。
+ `Bytes.of` は各要素を 0 の方向に切り捨てて、256 で割った余り(0 以上)にする。
+ `get` と `slice` の位置の扱いは `Text` と同じ。`Bytes.to-text` は正しくなければ `Err InvalidUtf8`。`Bytes.of-hex` は大文字も受け付け、奇数の長さや 16 進でない文字は `Err InvalidNumber`。
+ `=` と `compare`(辞書順)を持つ。

== 乱数(A68-26)
```
effect Random { int: Num -> Num -> Num, float: Unit -> Float, },
Random.seed-of: Num -> Seed
Random.with-seed: Seed -> Eff {Random ..r} a -> Eff {..r} a
Random.with-io: Eff {Random ..r} a -> Eff {Io ..r} a

roll2: do {
  a <- Random.int 1 6,
  b <- Random.int 1 6,
  pure (Pair a b),
},
x: Eff.run (Random.with-seed (Random.seed-of 42) roll2),   ; 同じ種なら同じ結果
```
+ 乱数は効果 `Random` で起こす。`Random.int lo hi` は lo 以上 hi 以下の整数を偏りなく返す(lo と hi は 0 の方向に切り捨て、lo > hi なら入れ替える)。`Random.float Unit` は 0.0f 以上 1.0f 未満を返す。
+ `Random.with-seed` は種から決まる並びで受け止める。同じ種からは、どの処理系でも同じ並びが出る。`Random.with-io` は、処理系が OS などから得た種で受け止める。
+ `Seed` は生成器の状態を表す組み込みの型で、`=` と `inspect` を持たない。
+ 生成器は xoshiro256\*\* である。`Random.seed-of n` は、n を 0 の方向に切り捨てた整数を 2 の 64 乗で割った剰余(0 以上)を SplitMix64 に与え、状態の 4 つの 64 ビットの値を順に作る。
+ `Random.int lo hi` の手順: n = hi − lo + 1 とし、n を表すビット数を 64 で割って切り上げた数を k とする。生成器から 64 ビットの値を k 個取り出し、最初のものを上位として並べた整数を x とする。x が 2 の 64k 乗以下で最大の n の倍数より小さければ `lo + (x mod n)` を返し、そうでなければ取り出し直す。
+ `Random.float` は、64 ビットの値の上位 53 ビットを 2 の 53 乗で割った値である。

== 入出力(Io)
```
Io.print: Text -> Io Unit                    ; 標準出力(改行なし)
Io.println: Text -> Io Unit                  ; 標準出力(最後に改行)
Io.eprint: Text -> Io Unit                   ; 標準エラー出力(改行なし)(A68-23)
Io.eprintln: Text -> Io Unit                 ; 標準エラー出力(最後に改行)
Io.read-line: Io (Maybe Text)                ; 入力の終わりなら None
Io.read-lines: Io (List Text)
Io.read-all: Io Text
Io.read-all-bytes: Io Bytes
Io.read-file: Text -> Eff {Io (Fail Error)} Text
Io.write-file: Text -> Text -> Eff {Io (Fail Error)} Unit     ; パス、内容
Io.read-bytes: Text -> Eff {Io (Fail Error)} Bytes
Io.write-bytes: Text -> Bytes -> Eff {Io (Fail Error)} Unit
Io.list-dir: Text -> Eff {Io (Fail Error)} (List Text)
Io.make-dir: Text -> Eff {Io (Fail Error)} Unit
Io.remove-file: Text -> Eff {Io (Fail Error)} Unit
Io.real-path: Text -> Eff {Io (Fail Error)} Text
Io.glob: Text -> Eff {Io (Fail Error)} (List Text)
Io.exists?: Text -> Io Bool                  ; file? dir? も
Io.current-dir: Io Text
Io.args: Io (List Text)
Io.env: Text -> Io (Maybe Text)
Io.now: Io Num                               ; 1970-01-01T00:00:00Z からのミリ秒(A68-24)
Io.monotonic: Io Num                         ; 単調な時計(ミリ秒)
Io.exit: Num -> Io a
Io.run: Text -> List Text -> Text -> Eff {Io (Fail Error)} Run
```
+ 入出力が起きる順序は、`do` でつないだ順であり、純粋な計算がいつ評価されるかに依存しない。
+ `Io.now` と `Io.monotonic` はミリ秒で、`Num` なのでミリ秒未満は端数で表せる。`Io.monotonic` は同じ実行の中で減らない。起点は処理系が定め、差だけに意味がある。
+ `Io.read-line` は行の終わりの `\n` と `\r\n` を取り除く。改行のない最後の行も `Some` で返す。`\n` の続かない `\r` は中身に残す。
+ 標準入力、引数が UTF-8 として正しくなければ、正しくない部分を置き換え文字(U+FFFD)にする(`Text` を返す関数は失敗を返せないため)。UTF-16 で受け取る環境では、対になっていないサロゲート 1 つを置き換え文字 1 つにする。`Io.env` は正しくない値に `None` を返す。
+ `Io.read-file` は UTF-8 として読み、正しくなければ `IoError`。ない、許可がない場合は `FileNotFound パス`、`PermissionDenied パス` で失敗する。`Io.write-file` はファイルを作るか中身を置き換える。親がなければ `FileNotFound`、パスがフォルダなら `IoError`。`read-bytes` と `write-bytes` は中身をそのままのバイト列として扱う。
+ `Io.list-dir` は項目の名前(パスではない)をコードポイントの辞書順で返す。`.` と `..` は含めない。名前が UTF-8 として正しくなければ `IoError`。
+ `Io.make-dir` はフォルダを 1 つ作る(途中は作らない)。同じ名前のフォルダがあれば成功、ファイルがあれば `IoError`。`Io.remove-file` はファイルを 1 つ消す(フォルダは消さない)。
+ `Io.exists?` はファイルかフォルダがあるか、`Io.file?` は通常のファイルか、`Io.dir?` はフォルダかを返す。シンボリックリンクはたどった先で判断する。
+ `Io.real-path` はリンクをたどり、`.` と `..` を除いた絶対パスを返す。`Io.current-dir` は起動したフォルダの絶対パスで、相対パスの基準である。
+ `Io.glob` はパターンに合うパスを辞書順で返す。`*` は `/` を含まない並び、`**` は 0 個以上のフォルダの並び(末尾の `**` はファイルも含む)に合う。`*` と `**` は `.` で始まる名前に合わない(パターンの部分が `.` で始まる場合を除く)。`**` はシンボリックリンクのフォルダに入らない。`*` を含まないパターンは、あれば 1 件、なければ空。
+ `Io.args` は、処理系自身への指定とソースのパスを含まない、プログラムへの引数を渡された順に返す。
+ `Io.exit n` は、その時点でプログラムを終える。0 から 255 の整数でなければ終了コードは 1。`Io.exit 2` と `3` は処理系のエラーと区別できないので、プログラムが選ぶ終了コードには 1 と 4 以上を勧める。
+ `Io.run プログラム 引数 標準入力` は別のプログラムを起動し、終わりを待って `Run` を返す。起動できなければ失敗。シグナルで終われば `code` は 128 + シグナルの番号。

== デバッグ
+ `Debug.trace: Text -> a -> a`。評価されたときに文字列と改行を標準エラー出力に書き、2 つ目の引数を返す。
+ 純粋な計算の中で出力を起こす、ただ 1 つの例外である。出力が起きるか、何回、どの順で起きるかは保証しない。プログラムの結果は、`Debug.trace` を取り除いた場合と同じでなければならない。

== パス
```
Path.join: Text -> Text -> Text              ; 基準、続き
Path.join-all: List Text -> Text
Path.split: Text -> List Text
Path.parent: Text -> Maybe Text
Path.name: Text -> Maybe Text
Path.stem: Text -> Maybe Text
Path.extension: Text -> Maybe Text
Path.with-name: Text -> Text -> Text         ; 新しい名前、パス(with-stem with-extension も)
Path.absolute?: Text -> Bool
Path.normalize: Text -> Text
Path.relative-to: Text -> Text -> Maybe Text ; 基準、パス
Path.under?: Text -> Text -> Bool            ; 基準、パス
```
+ パスを文字列のまま扱う純粋な関数で、ファイルシステムは見ない。区切りは `/` で、`/` で始まるパスが絶対パスである。
+ パスの部分は、区切りで分けた空でない文字列である。`.` の部分はないものとして扱い、`..` は残す(打ち消すのは `Path.normalize`)。
+ `Path.join a b`: b が絶対パスなら b、a が空なら b、それ以外は区切り 1 つでつなぐ。`Path.split "/usr/bin"` は `["/" "usr" "bin"]`。`Path.join-all` はその逆。
+ `Path.parent`: 最後の部分を除いたパス(絶対パスの部分が 1 つなら `Some "/"`、相対パスの部分が 1 つ、`""`、`"/"` なら `None`)。`Path.name`: 最後の部分(なければ、または `..` なら `None`)。`Path.extension`: 名前の最後の `.` より後ろ(`.` がない、先頭だけ、最後にある場合は `None`)。`Path.stem`: 名前から拡張子を除いたもの。
+ `Path.with-extension e p` は拡張子を e に替える(なければ足す、e の先頭の `.` は 1 つ除く、e が空なら消す)。名前がなければ p のまま。
+ `Path.normalize` は重なった区切りを 1 つにし、`.` を除き、`..` を直前の部分と打ち消し、末尾の区切りを除く。相対パスの先頭の `..` は残し、絶対パスの `/..` は `/`。結果が空なら `"."`。
+ `Path.relative-to base p`: 両方を正規化し、p が base の下にあれば base からの相対パス(同じなら `Some "."`)、なければ `None`。部分の単位で比べる。`Path.under?` はそれが `Some` かを返す。

== 正規表現
```
Regex.compile: Text -> Result Error Regex
Regex.matches?: Regex -> Text -> Bool                         ; 全体が合うか
Regex.find: Regex -> Text -> Maybe Text                       ; 最初に合った部分
Regex.find-all: Regex -> Text -> List Text                    ; 重ならない一致をすべて
Regex.groups: Regex -> Text -> Maybe (List (Maybe Text))      ; 最初の一致のグループ
Regex.named-groups: Regex -> Text -> Maybe (Map Text Text)
Regex.replace: Regex -> Text -> Text -> Text                  ; 正規表現、置き換え先、対象
Regex.split: Regex -> Text -> List Text
```
+ 照合は標準の拡張のモジュールが行う(「標準の拡張」)。バックトラックを使わず、どの入力でも長さに比例する時間で終わる。後方参照と先読み、後読みは使えない。
+ `.` や文字クラスはコードポイントの単位で合わせる。結果は位置ではなく、合った部分の文字列で返す。
+ `Regex.groups` の最初の要素は一致全体で、合わなかったグループは `None`。置き換え先では `$1` や `${name}` でグループを参照できる。大文字と小文字を区別しない指定は `(?i)` のようにパターンに書く。
+ `Regex` は `=`(パターンの文字列で比べる)と `inspect`(`#re("...")` の形)を持つ。

== `inspect` と `display`(A32、A53)
`inspect` は、そのまま貼り付ければ同じ値になる形の文字列を返す。`display` は人に見せる形の文字列を返す。

```
42   0.25   1/3   -3   0.5f   Float.nan   Float.inf   (~ Float.inf)
"a\n{b}\\(c"
True   Some 120   Some (Some 1)   Some -3   Pair 1 "a"   Unit
[1 2 3]   %{"apple" 120 "pear" 90}   Set.of [1 2 3]   Array.of [1 2 3]
Bytes.of [0 255]   #re("a+")   #record(People.User (name "rei") (age 20))
```
+ `Num`: 分母が 1 なら整数の形。分母の素因数が 2 と 5 だけなら正確な小数の形(`1.5`、`-0.125`)。それ以外は分数の形(`1/3`)。指数表記は使わない。
+ `Float`: 元の値に戻せる最短の桁数に `f` を付ける(候補が複数なら最も近いもの、等しければ最後の桁が偶数のもの)。絶対値が `1e21` 以上か `1e-7` 未満(0 を除く)なら指数表記(`1.0e21f`)、それ以外は小数の形(`5.0f`)。非数は `Float.nan`、無限大は `Float.inf` と `(~ Float.inf)`(A68-29)。
+ `Text`: 引用符とエスケープ付き。`"` は `\"`、`\` は `\\`、`\(` は `\\(`、改行は `\n`、タブは `\t`、CR は `\r`。そのほかの制御文字(C0 と U+007F と C1)と見えない文字(U+0020 を除く)は `\u{...}`(16 進は大文字、先頭の 0 なし)。絵文字の列の部品はそのまま出す(N119)。
+ 構成子の値: 構成子の名前の後に、各フィールドの `inspect` を空白で区切って並べる。名前付きのフィールドを持つ構成子は `#record(構成子 (フィールド 値)...)` の形。プレリュードの構成子(`True`、`Some` など)は名前だけ、それ以外は最上位からの完全な名前で出す(`Geo.Rect 2 3`)。外に見せない構成子も、中の形のまま出す(A45)。
+ プレリュードの構成子は、名前付きのフィールドを持っていても位置の形で出す(`Pair 1 "a"`、`Run 0 "" ""`)(N138)。
+ 括弧の規則: フィールドや要素の `inspect` の結果が 1 つの atom として読めるなら括弧で囲まず、そうでなければ囲む(`Some (Some 1)`、`[(Some 1) None]`)。数(分数、負の数を含む)、文字列、リストなどのリテラル、引数のない構成子、`#record(...)` は atom である。
+ `List` は `[...]`、`Array` は `Array.of [...]`、`Set` は `Set.of [...]`(小さい順)、`Map` は `%{k v ...}`(キーの小さい順)、`Bytes` は `Bytes.of [...]`。括弧の中に `,` は入れない。
+ `display` は、`Text` を引用符なしでそのまま返す。`Float` は `inspect` から末尾の `f` を除いた形で、非数は `nan`、無限大は `inf` と `-inf`。それ以外は `inspect` と同じ(要素の中の `Text` は引用符付き)。
+ 関数、`Eff`、`Seed` は `inspect` と `display` を持たない。
+ プレリュードの型と組み込みの型では、`inspect` を持つ型すべてが `display` を持つ(N139)。それ以外の型の `display` は、`derive display` か手書きの実装で作る。

= 拡張(wasm)

== 宣言(A14-6)
```
Crypto: {
  sha256: Text -> Text,
  sha256: extern "ext/hash.wasm" "sha256",
},
```
+ 型注釈と、右辺の `extern "ファイル" "関数名"` に分けて書く。型注釈は必須で、具体的な型でなければならない。`extern` は右辺の全体にだけ書ける。
+ パスは、宣言を書いたファイルのフォルダから(ファイルのないソースでは起動したフォルダから)。
+ 型は関数型か、関数でない `Io a` である。引数と結果に使えるのは `Num`、`Float`、`Text`、`Bytes` と、`type` で定義した型(`Bool`、`Maybe`、`List`、利用者の型などを含む)の値だけ。関数、`Array`、`Map`、`Set` を含む型はエラー。`Io` は結果の一番外側にだけ置ける。関数でない `Io a` で宣言すれば、その `Io` を実行した時点で、空の引数で呼ぶ。
+ 宣言した関数はカリー化された普通の関数で、すべての引数がそろい結果が要求された時点で呼ぶ。`Io` の関数は、その `Io` を実行した時点で呼ぶ。

== 純粋さと import
+ import を持たないモジュールの関数は、`Io` のない型で宣言できる。この場合、呼ぶたびにモジュールの状態を読み込んだ直後(`_initialize` を呼んだ後)に戻すので、同じ引数には同じ結果を返す。処理系は結果を再利用してよい。
+ import を持つモジュールの関数は、`Io` のある型で宣言しなければならない。読み込みの段階で import の一覧を見て確かめる。
+ 処理系は、少なくとも WASI 0.1(preview1)の import を用意する。用意できない import を持つモジュールはエラー。ブラウザ版では、import を持つモジュールは読み込めない。
+ WASI には、`Io.env` と `Io.args` と同じ環境変数と引数を渡す。argv[0] はモジュールのファイルのパスである。
+ 標準入力は、プログラムと拡張で 1 つを分け合う。プログラムが読んだ分は拡張から見えず、残りを拡張が読める(P10)。
+ `Io` で宣言した関数は、モジュールのファイルごとに 1 つのインスタンスを実行の間使い続ける。`Io` なしの呼び出しには、毎回戻す別のインスタンスを使う。
+ モジュールの中で `proc_exit` が呼ばれたら、`Io.exit` と同じくプログラムを終える。

== 失敗
+ モジュールの実行が止まった場合(trap)と、返されたバイト列が宣言の型に合わない場合は、実行時の失敗である。失敗しうる処理は `Result` を返すように作ることを勧める。

== 受け渡しの形(版 2)
+ モジュールは 32 ビットの wasm で、`ranuncula_abi_version: () -> i32`(2 を返す)、`memory`、`alloc: (i32) -> i32` を公開する。`dealloc: (i32, i32) -> ()` は任意で、公開していれば処理系が読み終えた場所に対して呼ぶ。版の関数がないか、知らない版を返すモジュールはエラー。
+ 処理系は引数を下の形で順に並べたバイト列を `alloc` の場所に書き、関数を `(i32 位置, i32 長さ) -> i32` として呼ぶ。関数は、結果の位置(u32)と長さ(u32)を並べた 8 バイトの場所の位置を返す。
+ 値の形(リトルエンディアン):
  - `Num`: 符号の 1 バイト(0 は 0 以上、1 は負)、分子の絶対値のバイト数(u32)とバイト列(下位から)、分母のバイト数(u32)とバイト列。処理系は約分し、余分なゼロのバイトを置かない形で渡す。受け取るときは正しい形に直す。分母が 0 なら型に合わない結果とする。
  - `Float`: IEEE 754 倍精度の 8 バイト。
  - `Text`: バイト数(u32)と UTF-8 のバイト列。`Bytes`: バイト数(u32)とバイト列。
  - `type` で定義した型の値: 構成子の番号(u32、定義の順に 0 から)と、各フィールドの値を順に並べたもの。`List` は `Cons` の連なりとして並べる。

== 標準の拡張
+ 標準の拡張は、Rana が持つ wasm のモジュールで、この版では正規表現を含む。import を持たず、中身は Rust の `regex` を薄く包んだものである。ソースはリポジトリの `stdext/` にある。
+ 正規表現の拡張が公開する関数は `compile`、`matches`、`find`、`find_all`、`groups`、`named_groups`、`replace`、`split`。`Regex` はパターンの `Text` として渡す。`compile` は `Result Text Unit` 相当を返し、処理系は失敗を `InvalidRegex 説明` にする。`named_groups` は組のリストを返し、処理系が `Map` にする。
+ 照合の結果は、Rana と同じ版の標準の拡張のモジュールが定める。モジュールを変えて結果が変わるときは、言語を変えるリリースとして扱う。
+ 標準の拡張は、上の関数のほかに処理系だけが使う内部の関数を持ってよい(コンパイル済みのパターンを番号で使う関数など)(P7)。
+ 標準の拡張は、呼ぶたびに読み込んだ直後の状態に戻す決まり(「純粋さと import」)の外にあり、結果を変えない範囲で状態を保ってよい。処理系は `Regex` の値にコンパイル済みのパターンを結び付けて使い回してよい(P3)。
+ Rana は、標準の拡張を別のファイルとして配らず、本体に組み込んでよい(ネイティブ版もブラウザ版も)。

= 試験(A20-2、A43-14、N99)

```
fact-5: Test.eq "fact 5" (fact 5) 120,
empty-sum: Test.check "sum of []" (= (List.sum []) 0),
greet-test: Test.eq "greet"
  (Test.run-io ["rei"] greet)
  (Pair ["hello, rei"] Unit),
```
```
Test.check: Text -> Bool -> Test
Test.eq: Text -> a -> a -> Test where a has = inspect
Test.run-io: List Text -> Eff {Io} a -> Pair (List Text) a
```
+ 試験は、名前空間の直下の、型が `Test` の束縛である。構文は足さない。
+ `Test.check 説明 b` は b が `True` なら `Pass`、そうでなければ `Failure 説明`。`Test.eq 説明 実際 期待` は `=` で比べ、違えば説明と両方の `inspect` を含む `Failure` を返す。
+ `Test.run-io 入力の行 計算` は、標準入出力の操作だけを差し替えて計算を実行し、出力の行と結果の組を返す。組み込みの標準入出力の操作だけを扱い、それ以外の `Io` の操作に出会えば実行時の失敗とする。許すかどうかは操作そのもので判定し、名前では判定しない。`extern` の関数は扱わない。
+ `rana test` は、すべての名前空間(入れ子と、`_` で始まる名前を含む)の直下の `Test` の束縛を評価し、最上位からの完全な名前とともに報告する。値のブロックの中は集めない。プレリュードの定義と、型の定義から作られた名前は集めない。
+ `rana test` も、プログラム全体を型検査する。`entry` は評価しない。`entry` がなくてもよい。
+ 1 つの試験で実行時の失敗が起きたら、その試験の失敗として報告し、ほかの試験を続ける。終了コードは、すべて成功(試験がない場合を含む)なら 0、失敗があれば 1、エラーなら 2、実行時の失敗があれば 3。
+ 通常の実行では、試験の束縛は使われなければ評価されない。

= 道具

== コマンド
+ `rana run`、`rana check`、`rana test`、`rana repl`、`rana fmt`、`rana doc`、`rana lsp`、`rana --version`。細部の使い方は処理系の文書が定める。
+ `rana check` の型の出力は `Name: Type` の形。
+ `rana check` の出力は宣言の順に並べる。型の定義から作る名前(構成子、フィールドの関数)と、効果の宣言から作る操作も、宣言の順に並べる。

== `rana fmt`
+ `名前: 値`、`\x. 本体`、ブロックの中のものの後ろの `,`、字下げは 2 ずつ(字下げは見た目のためだけ)。`!` の後に空白を入れない。改行は足さない。`,` が足りないソースは整形しない。東アジアの文字の幅を数える。

== LSP とそのほか
+ LSP: 診断(番号付き)、ホバー、定義へ移動、補完、整形。`,` の足りない場所に、改行の位置を手がかりにした直し方を出す。不正なメッセージには -32700 で返して続ける。
+ `rana doc` は `;;;` のコメントを、すぐ下の定義の説明として出す。
+ ブラウザ版の Rana(playground、rana.rei78.cc)と、tree-sitter-ranuncula を、言語の版に合わせる。
+ 非推奨の名前の使用は警告(W)。

== 資源の上限(S6)
+ `--max-memory` に書けるのは、正の 10 進の整数と単位 `K`、`M`、`G`(大文字だけ)、または上限をなくす `none` だけ。1K より小さい値、`0`、負の値、あふれる値、16 進、小文字の単位は E0802(N118)。
+ 環境変数 `RANA_MAX_MEMORY` も同じ書き方で、不正なら E0802。検査するのは、上限が効くサブコマンド(評価するもの)で、`--max-memory` で上書きされていないときだけ(N123、N124)。
+ 上限は、一度に大きく確保する場合(`Text.repeat`、巨大な累乗など)にも効く。確保の前に大きさを見積もり、超えるなら R0001。
+ 長い型を表示するときの省略の仕方は、処理系が決める(N120)。
+ 深い入れ子は E0601 で報告する。

= 0.12 の変更(0.11 から)
+ 処理系を Scala 3 の実装に替えた(A73)。言語の意味は変えていない。配り方とブラウザ版の要件を「処理系の作りと配り方」に書いた。ライセンスを MPL-2.0 にした。
+ 標準入力をプログラムと拡張で分け合うことを明記した(P10)。
+ 標準の拡張が内部の関数を持ち、結果を変えない範囲で状態を保ってよいことを明記した(P3、P7)。
+ 0.11.1 での修正(下の節)を含む。

= 0.11 の変更(0.10 から)

+ この文書を、差分ではない全文のリファレンスにした。0.1 のリファレンスと 0.2〜0.10 の仕様を置き換える。
+ 型ごとの実装の左辺に完全な名前を書けるようにした(`Geo.area @Hex:`)(A71)。
+ 標準ライブラリを見直した(A68)。
  - 共通の名前に `empty?`、`flatten`、`collect`、`get-or`、`reverse`、`cat` を足した。
  - 消した: `List.concat-map`、`List.concat`、`List.append`、`List.empty?`、`List.reverse`、`List.of`、`Array` の同じ関数、`Maybe.flatten`、`Maybe.get-or`、`Result.flatten`、`Result.get-or`、`Text.concat`、`Text.empty?`、`Text.reverse`、`Bytes.concat`、`Bytes.length`、`Io.all`、`Io.seed`、`Num` と `Float` と `Text` の演算子と同じ働きの関数(`add`、`sub`、`mul`、`div`、`mod`、`pow`、`neg`、`eq?`、`lt?`、`gt?`、`le?`、`ge?`)、`Num.to-text`、`Float.to-text`、`+` の `Text` の実装、`List.sum` の `Text` の実装、名前空間のない `inf`、`-inf`、`nan`。
  - 改名: `has?` を `contains?`(`Map` は `contains-key?`)、`map-index` を `map-with-index`、`Map.to-list` を `Map.to-pairs`、`Pair.fst` と `Pair.snd` を `Pair.first` と `Pair.second`、`Bytes.to-list` を `Bytes.to-nums`、`inf` と `nan` を `Float.inf` と `Float.nan`。
  - 足した: `List.sort-on`、`List.unzip`、`Maybe.or-else`、`Map.map-with-key`、`Map.fold-with-key`、`Map.filter-with-key`、`Set.map`、`Math.pi`、`Math.e`、`Io.eprintln`、`length` と `empty?` の `Bytes` の実装、`Array.range-until`。
  - `Io.eprint` は改行を付けない。`Io.now` と `Io.monotonic` はどちらもミリ秒。
  - 乱数を効果 `Random` にした(`Random.with-seed`、`Random.with-io`)。
+ 名前は `!` で始まらないことを明記した(N135)。
+ 0.10 の問いへの答え(N133〜N137)を入れた。

== 0.11.1 での修正
+ プレリュードの構成子は、名前付きのフィールドを持っていても `inspect` で位置の形で出すことを明記した(N138)。
+ `Error`、`Run`、`Test` の持つ実装と、`display` を持つ型を明記した(N139)。
+ 標準ライブラリに「Fail と Eff」の節を足した(N140、書き漏らし)。
+ `rana check` の出力を宣言の順に並べることを明記した。

= 決めていないこと
+ ネットワーク(A72)。言語の側の形は決めてあり、次の版で入れる。
+ 1.0 の条件(A69)。
+ 起動時間と、ブラウザ版の本体の大きさを詰めること(言語の意味には影響しない)。

