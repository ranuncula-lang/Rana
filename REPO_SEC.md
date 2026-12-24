Rana 0.16.1(JVM 版と公式ブラウザ版)を試験し、**バグ 20 件と仕様質問 5 件**を確認しました。処理系のコードは変更していません。環境は 4 コア・メモリ 16GB です。時間には JVM の起動も含み、他の試験と並列に測ったものもあるため、目安です。

`main:` だけの例は `rana -e '式'` で再現できます。複数行の例には `project { entry: Main.main, },` を付けてください(サーバの例は `Main.handler`)。

## A. 誤答・クラッシュ

**1. `^` の指数が 32 ビットに切り詰められる(最重要)**
```
^ 2 4294967297     ; → 2(誤答、rc=0)
^ 2 2147483648     ; → ArithmeticException のスタックトレース、rc=1。REPL も終了する
```
- 本来: 両方とも R0001。ブラウザ版はそうなります。原因は `Num.scala:205` 付近の `toInt` です。

**2. `extern` のパスに NUL があると `check` が落ちる**
```
f: Num -> Num,
f: extern "a\u{0}b" "f",
main: f 1,
```
- 結果: `InvalidPathException` のスタックトレース、rc=1。
- 本来: E0704、rc=2。

**3. `rana fmt` が不正な UTF-8 で落ちる**
- 再現: `printf 'main: "\xff",\n' > bad.rana; rana fmt bad.rana`
- 結果: `Exception in thread "main" rana.Diag$Error`、rc=1。
- 本来: `check` と同じ E0104 の診断、rc=2。

## B. `rana serve`

**4. 終わらない要求がコア数だけ来ると、全体が止まる**
```
f: Num -> Num,
f: \n. f (+ n 1),
handler: Request -> Eff {} Response,
handler: \req. case Request.url req
  | "/f" -> pure (Response (f 0) [] (Bytes.of-text ""))
  | _ -> pure (Response 200 [] (Bytes.of-text "ok")),
```
- 結果: `/f` を 4 回送ると `/` も応答しなくなります。クライアントが切断しても計算は続きます。
- 本来: 時間制限や切断で計算を打ち切り、他の要求には応答し続ける。

**5. ハンドラにメモリ上限が効かない**
```
from: Num -> List Num,
from: \n. Cons n (from (+ n 1)),
nats: List Num,
nats: from 0,
sum: Num -> List Num -> Num,
sum: \acc xs. case xs | [] -> acc | Cons x r -> sum (+ acc x) r,
handler: Request -> Eff {} Response,
handler: \req. pure (Response (sum 0 nats) [] (Bytes.of-text "")),
```
- 結果: 1 要求で RSS が約 3.3GB に張り付きます。40 秒たっても R0001 にならず、別経路の `/` も 15 秒以内に応答しませんでした。
- 本来: 上限を超えた要求だけ R0001 で 500 を返す。

**6. 要求本文の大きさに上限がない**
- 再現: `Content-Length: 1000000000` の POST を 16 本張り、それぞれ最大 300MB 送る。
- 結果: `Serve.scala:100` の `readAllBytes` で `OutOfMemoryError` のスタックトレースが出ます。サーバ自体は生き残りました。
- 本来: 上限を設けて 413 を返す。

**7. 不正な応答ヘッダで、応答もログもなく接続が切れる**
```
handler: \req. pure (Response 200 [(Pair "x" "a\nb")] (Bytes.of-text "ok")),
```
- 結果: クライアントには 0 バイトが返り、標準エラーにも何も出ません。値が日本語でも同じです。ヘッダ注入は成立しませんでした。
- 関連: ヘッダ名 `"x a:b"` や `""` は検査されず、`X a:b: 1` や `: 1` がそのまま送られます。
- 本来: 500 を返し、理由をログに出す。

## C. 情報漏えい

**8. `Http.send` が別オリジンへのリダイレクトにも認証情報を送る**
```
Http.send (Request "GET" "http://127.0.0.1:A/" [(Pair "authorization" "Bearer SECRET") (Pair "cookie" "sid=1")] (Bytes.of []))
```
- 結果: A が `http://localhost:B/` へ 302 を返すと、B に `authorization` と `Cookie` が届きます。
- 本来: オリジンが変わったら落とす。README にこの点の記載はありません。

## D. 止まらない・異常に重い

**9. 網羅性検査が指数時間**
```
type T: | A | B | C,
type R: | R T T T T T T T T T T T,
f: \r. case r
  | R A B _ _ _ _ _ _ _ _ _ -> 0
  | R _ A B _ _ _ _ _ _ _ _ -> 1
  ; 同様に A B を 1 列ずつずらし、最後は R _ … _ A
  | _ -> 9,
main: 1,
```
- 結果: 10 列で 4.3 秒、11 列で 10.3 秒(1GB)、12 列は 14 秒で終わらず 1.8GB でした。
- 本来: 上限を設け、専用の診断で止める。

**10. 約 1KB の JSON で数秒かかる**
```
case Json.parse (cat "[" (cat (Text.join "," (List.repeat 100 "1e1000000")) "]")) | Ok _ -> 1 | Err _ -> 2
```
- 結果: 6.8 秒。200 個では 8 秒以内に終わりません。
- 本来: 指数の上限を下げるか、展開を遅らせる。

**11. 桁数の多い数の読み取りが二次時間**
- 再現: `case Json.parse (Text.repeat 1000000 "9") | Ok _ -> 1 | Err _ -> 2`
- 結果: 30 万桁で 2.8 秒、100 万桁で 16.6 秒。ソース中の 100 万桁リテラルも `check` に 15.8 秒かかります。
- 本来: 準二次の変換を使うか、桁数に上限を設ける。

**12. 2 の負べきの表示が重い**
- 再現: `length (inspect (^ 2 -200000))`
- 結果: 15.7 秒(-100000 では 2.8 秒)。2 で 1 回ずつ割っています。
- 本来: 末尾のゼロビット数を使い、一度に割る。

**13. 入れ子の値の `inspect` が二次時間**
```
type T: | L | N T derive inspect,
go: Num -> T -> T,
go: \n t. case n | 0 -> t | n -> go (- n 1) (N t),
main: length (inspect (go 8000 L)),
```
- 結果: 4000 段で 4.7 秒、8000 段で 20.4 秒。各段で文字列全体を字句解析し直しています。
- 本来: 出力の長さに比例する時間。

**14. `strict-deep` が共有された値を何度もたどる**
```
type T: | L | B T T,
dup: \x. B x x,
t: Num -> T,
t: \n. case n | 0 -> L | n -> dup (t (- n 1)),
main: case strict-deep (t 60) | L -> 1 | _ -> 2,
```
- 結果: 60 段分の節点しかないのに 2^60 回たどり、終わりません。
- 本来: 訪問済みの節点を飛ばす。

**15. `Regex.find-all` が二次時間**
- 再現: `length (Regex.find-all #re("a*?b|a") (Text.repeat 20000 "a"))`
- 結果: 5000 字で 2.1 秒、1 万字で 5.0 秒、2 万字で 15 秒超。`^(a+)+$` 型の ReDoS は起きません。
- 本来: 計算量の上限を設けるか、文書に書く。

**16. `rana check` が `extern "/dev/zero"` を読み続ける**
- 再現: 2 番のパスを `"/dev/zero"` に変え、`rana check` か `rana doc` を実行する。
- 結果: 約 1.5 秒で 1.5GB を超えたため、私の計測側の上限で止めました。
- 本来: 通常ファイル以外と巨大ファイルを E0704 にする。

## E. 判定・版の違い

**17. 組み込み関数をまたぐ再帰の失敗が、別のエラーとして報告される**
```
f: Num -> Text,
f: \n. case n | 0 -> "" | n -> Text.join "" [(f (- n 1))],
main: f 3000,
```
- 結果: JVM 版は RSS 約 100MB で「out of memory」。ブラウザ版は 1000 段で「syntax error [E0601]」、exitCode 2 になりますが、`check` は通ります。
- 本来: 両版とも、深さの超過を示す実行時エラー(rc=3)。

**18. `Json.parse` が全角やアラビア数字の `\u` を受け付ける**
- 再現: `Json.parse "\"\\u００４１\""`
- 結果: `Ok (Json.String "A")`(両版)。
- 本来: `InvalidJson`。

**19. `Json.of-float` が最短表記にならない**
- 再現: `Json.write (Json.of-float 5e-324f)`
- 結果: JVM 版は `4.9e-324`、ブラウザ版は `5e-324`。`1e-323f` も JVM 版では `9.9e-324` です。
- 本来: README の「最短の十進表記」のとおり `5e-324`。

**20. 標準出力への書き込み失敗を無視する**
- 再現: `rana -e 'Io.println "x"' > /dev/full; echo $?`
- 結果: 0。無限に出力するプログラムは、`| head -1` でパイプが閉じた後も CPU を使い続けます。
- 本来: 失敗を検出し、非 0 で終了する。

## 仕様質問

1. **`--max-memory` の範囲**: README が挙げる一括確保の対象は `Text.repeat` とべきだけです。`--max-memory 50M` でも、`Text.replace` は 500MB、`Json.write` は 951MB まで使って成功しました。`cat`、`Text.pad-start`、`Regex.replace` も上限を超えます。意図どおりですか。
2. **`Url.write` の検査**: `Url.Url "http" "good.com/@evil" None "/" [] None` は `http://good.com/@evil/` になり、読み戻すとホストが変わるはずです。prelude の「同じ意味の URL として読み戻せる」は、不正なホストやスキームにも適用されますか。
3. **`rana doc` の制御文字**: `;;;` コメント中の ESC がそのまま端末に出ます。無害化の規則(S5)は `doc` にも及びますか。
4. **状態 205 の本文**: `rana serve` は本文を送りますが、Worker 版のコードは落とします。どちらが正しいですか。
5. **遅いクライアント**: 時間制限はコード中に見当たりません。ヘッダ途中の接続 3500 本を保持したままでも `/` には応答しました。制限を設ける予定はありますか。

## 壊れなかったもの

- 括弧・`case`・補間など 12 種の 10^5 段の入れ子は、`check`・`fmt`・`doc`・ブラウザ版のどれでも異常終了しませんでした。
- LSP への不正入力 16 種と、補間から外側の文字列を破る書き方も問題ありませんでした。
- prelude の名前の上書きは、警告かエラーになりました。`resume` の二重使用と、`Test.run-io` 内の extern 呼び出しも拒否されました。
- 前回の指摘のうち、glob の指数時間、型の倍々連鎖、`do` の二次時間は再現しませんでした。

## 試していない範囲

- `rana bundle` で作った Worker の実機動作
- WASI 拡張のファイル権限の境界
- `Random` の予測可能性(シードに `SecureRandom` を使うことをコードで見ただけ)
