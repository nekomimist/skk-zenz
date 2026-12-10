# skk-zenz

[DDSKK](https://github.com/skk-dev/ddskk) に、言語モデル
[zenz v3.2](https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf) によるかな漢字変換を追加します。
モデルは [llama.cpp](https://github.com/azooKey/llama.cpp) を使って手元の CPU で動くため、
入力した文章は外部に送られず、API の利用料もかかりません。

- 長い読み（既定では 10 文字以上）は、辞書より先に zenz で変換します。
- それ以外の読みでは、辞書の候補を出し尽くしたあとに zenz の候補を出します。辞書登録モードに入るのは、その候補も尽きたときです。
- zenz は変換対象の前後の文章を文脈として使います。同じ読みでも文脈によって変換結果が変わります（試験問題の**解答**、電子レンジで**解凍**）。
- 長い読みで zenz の候補を確定しても、個人辞書には登録しません。それ以外で zenz の候補を確定したときは、辞書の候補と同じように個人辞書に学習します。
- zenz で辞書の候補を並べ替え、文脈に合うものを先に出すこともできます（`skk-zenz-rerank`、既定では無効）。

開発中のソフトウェアです。動作確認は Linux x86_64 上の Emacs 29.4 と 31.1 で行っています。

## 必要なもの

- Linux x86_64 または ARM64（ARM64 は CI でのみ動作を確認しています）
- Emacs 29.1 以降と DDSKK
- curl と tar（サーバとモデルのダウンロードに使います）
- サーバ用のメモリ約 100 MB

配布しているサーバは、x86_64 では AVX2 に対応した CPU（2013 年の Haswell 以降）でだけ動きます。
それより古い CPU では、サーバをソースからビルドしてください。

## インストール

elpaca を使う場合は次のように書きます。
elpaca は DDSKK の依存パッケージのバージョンを満たしていないと判定して、DDSKK のビルドを止めます。
そのため、DDSKK はバージョンの検査を外して入れます。

```elisp
(use-package ddskk
  :ensure (:build (:not elpaca-check-version)))

(use-package skk-zenz
  :ensure (:host github :repo "nekomimist/skk-zenz")
  :config
  (skk-zenz-mode 1))
```

Emacs 30 以降では、`use-package` の `:vc` でも入れられます。

```elisp
(use-package skk-zenz
  :vc (:url "https://github.com/nekomimist/skk-zenz")
  :config
  (skk-zenz-mode 1))
```

Emacs 29 では、まず `M-x package-vc-install` に `https://github.com/nekomimist/skk-zenz` を指定して入れます。
そのあと、`(require 'skk-zenz)` と `(skk-zenz-mode 1)` を設定してください。

`skk-zenz-mode` を有効にして最初に SKK を使うと、サーバ（`zenz-server`）とモデル（70 MB）を
ダウンロードしてよいか尋ねます。`y` と答えると、`~/.emacs.d/skk-zenz/` にバックグラウンドでダウンロードします。
ダウンロードしたファイルは、SHA-256 で検証してから使います。
ダウンロードが終わるまでは、zenz を使わずに辞書だけで変換します。
`M-x skk-zenz-install` を実行しても、同じようにダウンロードできます。

ダウンロードするサーバは、skk-zenz のバージョンと同じリリースのものです。
skk-zenz を更新してバージョンが変わると、新しいサーバをダウンロードしてよいか、次に SKK を使うときに尋ねます。

## ソースからビルドする

サーバをソースからビルドするには、CMake 3.16 以降、C++17 コンパイラ、git が必要です。

```sh
git clone --recurse-submodules --shallow-submodules https://github.com/nekomimist/skk-zenz.git
cd skk-zenz
make build   # build/zenz-server をビルドする
make model   # モデル（70 MB）を models/ にダウンロードし、SHA-256 を検証する
```

`--recurse-submodules` を付けずに clone した場合は、先に
`git submodule update --init --depth 1` を実行してください。

コマンドラインでサーバの動作を確認できます。

```sh
$ build/zenz-server --model models/zenz-v3.2-small-Q5_K_M.gguf \
    --convert かいとう --left 試験問題の -n 3
解答
回答
解凍
```

## Emacs の設定

ソースから使う場合は、次のように設定します。

```elisp
(add-to-list 'load-path "/path/to/skk-zenz")
(require 'skk-zenz)
(skk-zenz-mode 1)
```

`skk-zenz-mode` は、`skk-search-prog-list` を設定したあとで有効にしてください。
有効にすると、リストの先頭に `(skk-zenz-search :long)` を、末尾に
`(skk-zenz-search :fallback)` を追加します。無効にすると、この 2 つを取り除いてサーバを止めます。

サーバとモデルは、次の順に探します。

1. `skk-zenz-server-program` と `skk-zenz-model-file` に設定したファイル
2. skk-zenz を読み込んだディレクトリの `build/zenz-server` と `models/zenz-v3.2-small-Q5_K_M.gguf`
3. `skk-zenz-install-directory`（既定は `~/.emacs.d/skk-zenz/`）にダウンロードしたもの
4. サーバは `PATH` 上の `zenz-server`、モデルは環境変数 `ZENZ_MODEL` が指すファイル

1 か 2 でサーバが見つかったときは、サーバをダウンロードしません。

### 辞書の候補の並べ替え

`skk-zenz-rerank` を `t` にしてから `skk-zenz-mode` を有効にすると、辞書の候補を文脈に合わせて並べ替えます。

```elisp
(setq skk-zenz-rerank t)
(skk-zenz-mode 1)
```

`skk-zenz-mode` は、`skk-search-prog-list` のうち最初に連続して並ぶ辞書検索をまとめます。
まとめた部分は 1 つの `(skk-zenz-rerank-search '(...))` になります。対象になる検索関数は `skk-zenz-rerank-programs` で決まります。
まとめた辞書は一度にすべて引き、候補を重複なく合わせてから、zenz が求めた「この文脈でこの表記になる確率」で並べ替えます。
モードを無効にすると、元の辞書検索に戻します。
`skk-search-prog-list` に `skk-zenz-rerank-search` を自分で書いてもかまいません。この場合、モードはリストを書き換えません。

- 既定の `promote` は、zenz のスコアが最も高い候補を先頭に移します。ただし、そのスコアが先頭の候補を `skk-zenz-rerank-threshold` より大きく上回るときだけです。ほかの候補は辞書の順のままです。
- `mix` は、zenz のスコアから辞書での順位の分（`skk-zenz-rerank-weight` × log(1 + 順位)）を引いた値で、すべての候補を並べ替えます。
- `contextual` は、似た文脈で以前確定した語を優先します。使い方は下の「文脈別の学習」を参照してください。
- 個人辞書の学習はこれまでどおりです。最後に確定した語は辞書の先頭に来るので、並べ替えのときにも優先されます。
- `promote` と `mix` は、読みごとにスコアの差を学習します。人名や好みの表記（「稼働」ではなく「稼動」など）には、zenz の知らない語もあります。こうした語は、個人辞書の先頭にあっても、並べ替えで毎回 2 番目以下に下がってしまいます。そこで、並べ替えの結果の先頭ではない候補を確定すると、その語のスコアが zenz の最良の候補に届かなかった差を、読みごとに覚えます（`skk-zenz-rerank-learn`）。次に同じ読みを変換するときは、覚えた差をその語のスコアに足してから並べ替えます。
  - 同じような文脈なら、その語が先頭に残ります。ほかの語がもっと強く合う文脈では、これまでどおりほかの語が先頭に来ます。
  - 覚える語は読みごとに 1 つです。並べ替えの先頭の候補を確定したときは何も変えません。先頭ではない別の候補を確定すると、その候補に覚え直すか、覚えた差を忘れます。
  - 覚えた内容は `skk-zenz-rerank-learn-file`（既定は `~/.emacs.d/skk-zenz-rerank.eld`）に保存します。
- 送りありの読みも並べ替えます。語幹に送り仮名を付けた形（「書く」「描く」）で採点するので、「手紙を」のあとなら「書く」、「絵を」のあとなら「描く」が先頭に来ます。
- 前後の文脈を使った採点が時間切れになると、辞書の順で候補を出します。

同じ読みの候補が複数ある語で試すと、先頭の候補の正解率は 89.4% から 98.6% に上がりました（作者のブログ記事で評価）。
zenz が知らない語を個人辞書に入れた 11 の読みで試すと、その語が先頭に来た割合は、並べ替えだけでは 13/53 でした。差を覚える場合は 34/53 です。ほかの語が合う文脈でほかの語が先頭に来た割合は、10/10 から 9/10 に下がっただけでした（`scripts/eval_rerank_learn.py`）。
並べ替えにかかる時間は、候補 20 個で約 40 ms です。

#### 文脈別の学習

同じ読みで人名と一般語を使い分けたいときは、次のように設定します。

```elisp
(setq skk-zenz-rerank t
      skk-zenz-rerank-method 'contextual)
(skk-zenz-mode 1)
```

たとえば「ゆうき」を「結希」で確定すると、似た文脈では「結希」が先頭に上がりやすくなります。
別の文脈で「勇気」を選んでも、「結希」の履歴は残ります。
読みと送り仮名ごとに、先頭での確定を含む直近32件を使います。`M-x skk-undo-kakutei` で確定を取り消すと、その1件を履歴から除きます。

保存するのは確定語と、その場で各候補に付いた点数の分布です。前後の文章は保存しません。
保存先は `skk-zenz-rerank-learn-file` の末尾に `.contextual` を付けたファイルです。
この変数が `nil` なら履歴はメモリだけに保持します。`skk-zenz-rerank-learn` を `nil` にすると、履歴の参照と記録を停止します。
`skk-zenz-rerank-method` を `promote` に戻すと、以前の学習ファイルを再び使えます。

この方式では、文脈を空にした場合の点数も調べます。サーバの起動中はその点数を再利用します。
追加の採点が時間切れになった回は、先に取得した文脈ありの点数で先頭を決めます。

### 設定項目

| 変数 | 既定値 | 意味 |
|---|---|---|
| `skk-zenz-min-length` | `10` | この文字数以上の読みは、辞書より先に zenz で変換する。`nil` にすると、zenz は辞書の候補のあとにだけ使う。 |
| `skk-zenz-long-candidates` | `5` | 長い読みで zenz に求める候補の数。 |
| `skk-zenz-fallback-candidates` | `5` | 辞書の候補のあとに zenz に求める候補の数。 |
| `skk-zenz-max-score-gap` | `8.0` | zenz の候補のうち、1位とのスコア（対数確率）の差がこの値より大きいものを捨てて、崩れた文字列を除く。`nil` にするとすべて残す。 |
| `skk-zenz-context-length` | `40` | 文脈として前後それぞれに送る最大文字数。`0` にすると文脈を送らない。40 より大きい値は、サーバの起動時に渡す。変更後は `M-x skk-zenz-restart` で反映される。 |
| `skk-zenz-context-skip-non-japanese` | `t` | 左の文脈を集めるとき、かなや漢字を含まない行（コードなど）を飛ばし、さらに上の行から拾う。変換する行は常に使う。`nil` にすると、変換位置の直前の文字をそのまま送る。 |
| `skk-zenz-annotation` | `"zenz"` | zenz の候補に付ける注釈。`nil` にすると注釈を付けない。 |
| `skk-zenz-learn-fallback` | `t` | 辞書の候補のあとに出した zenz の候補を確定したとき、個人辞書に学習するかどうか。 |
| `skk-zenz-timeout` | `1.0` | 変換結果を待つ秒数。 |
| `skk-zenz-server-args` | `nil` | サーバに渡す追加の引数。例: `("--threads" "8")` |
| `skk-zenz-server-program` | `nil` | サーバの実行ファイル。`nil` なら自動で探す。 |
| `skk-zenz-model-file` | `nil` | モデルのファイル。`nil` なら自動で探す。 |
| `skk-zenz-install-directory` | `~/.emacs.d/skk-zenz/` | サーバとモデルのダウンロード先。 |
| `skk-zenz-auto-install` | `ask` | サーバやモデルが足りないとき、ダウンロードの前に尋ねる。`t` なら尋ねずにダウンロードし、`nil` ならダウンロードしない。 |
| `skk-zenz-reading-regexp` | ひらがな・ー・、。・！？ | zenz に送る読みを表す正規表現。 |
| `skk-zenz-rerank` | `nil` | `t` なら、`skk-zenz-mode` が辞書の候補を zenz で並べ替える。設定はモードの有効化より前に行う。 |
| `skk-zenz-rerank-method` | `promote` | 並べ替えの方法。`promote`、`mix`、`contextual` から選ぶ。 |
| `skk-zenz-rerank-threshold` | `1.0` | `promote` で候補を先頭へ移すための、スコアの差（対数確率）の下限。`contextual` では辞書の先頭候補への加点。 |
| `skk-zenz-rerank-weight` | `1.0` | `mix` で、辞書での順位をどれだけ重視するか。 |
| `skk-zenz-rerank-limit` | `20` | 採点する候補数。`contextual` は履歴にある辞書語にも枠を割り当てる。 |
| `skk-zenz-rerank-timeout` | `0.3` | サーバ起動後に採点を待つ秒数。`contextual` の追加採点もこの時間に含む。 |
| `skk-zenz-rerank-learn` | `t` | `promote` と `mix` はスコアの差を、`contextual` は文脈別の確定履歴を学習に使う。 |
| `skk-zenz-rerank-learn-file` | `~/.emacs.d/skk-zenz-rerank.eld` | `skk-zenz-rerank-learn` で覚えた内容を保存するファイル。`nil` なら保存せず、Emacs を終了すると忘れる。 |
| `skk-zenz-log-file` | `nil` | 使用ログを追記するファイル。`nil` なら記録しない。 |
| `skk-zenz-contextual-log-file` | `nil` | `contextual` の実験ログの保存先。`t` で標準の保存先を使う。ファイル名も指定できる。 |

最近の x86_64 CPU で 4 スレッドを使う場合、変換にかかる時間は短い読みで約 20 ms、20 文字程度の読みで 60〜130 ms です。
候補の数を増やすほど時間がかかります。

### 使用ログ

`skk-zenz-log-file` にファイル名を設定すると、変換を確定するたびに 1 行の JSON を追記します。
記録する内容は次のとおりです。

- 読みと確定した語
- 確定した語の出どころ（辞書、zenz、辞書登録）
- zenz の候補と、その中での確定した語の順位
- 並べ替えの前後での確定した語の順位と、スコアの差を足した語
- 応答時間

前後の文脈は記録しません。ファイルは手元に残るだけで、どこにも送りません。

```elisp
(setq skk-zenz-log-file "~/.skk-zenz-usage.jsonl")
```

たまったログは `scripts/usage_report.py` で集計できます。
集計する項目は次のとおりです。

- 読みの長さごとの、確定した語の出どころ
- zenz の候補のうち何番目で確定したか
- 並べ替えで先頭の候補が直った回数と崩れた回数、覚えた差を使った回数
- タイムアウトの回数

```sh
python3 scripts/usage_report.py ~/.skk-zenz-usage.jsonl --examples
```

`--examples` を付けると、zenz の 1 番目の候補で確定しなかった変換を一覧にします。

`contextual` で選び直した語や、同じ読みで複数の語を使い分けた例は、次のコマンドで探せます。

```sh
python3 scripts/usage_report.py ~/.skk-zenz-usage.jsonl --rerank-cases contextual
```

読みと送り仮名ごとに、先頭候補、確定語、並べ替え前後の順位（1 位から）、確定回数を表示します。
`contextual` は文脈なしの採点にも成功した変換に絞ります。
以前のログやほかの方式も含めるには、`--rerank-cases all` を指定してください。

### 文脈別の並べ替えを検証する

`contextual` を使っているとき、次の設定で実験ログを有効にできます。

```elisp
(setq skk-zenz-contextual-log-file t)
```

Emacs の設定ディレクトリ（`user-emacs-directory`）に `skk-zenz-contextual.jsonl` ができます。
収集を止めるには `nil` を指定します。使用ログと学習辞書はそれぞれ独立しています。

並べ替えのたびに、読み、辞書順、各候補の文脈あり・なしのスコア、先頭に出した語を記録します。
確定語と確定の取り消しは、対応する並べ替えと同じ ID で記録します。
前後の文章は保存しません。記録済みの候補について、モデルを起動せずに別の計算式を試せます。

### うまく動かないとき

- サーバやモデルが見つからないときや、サーバのプロトコルのバージョンが合わないときは、`M-x skk-zenz-install` でダウンロードしてください。ソースからビルドしたサーバを使っている場合は、`make build` でビルドし直してください。
- サーバの問題はエコーエリアに表示されます。失敗したあとは、`skk-zenz-retry-interval`（30 秒）が過ぎるまでサーバを再起動しません。すぐに再起動するには `M-x skk-zenz-restart` を実行してください。
- サーバの標準エラー出力は、バッファ ` *zenz-server stderr*` で確認できます。
- `skk-zenz-debug` を `t` にすると、サーバとのやりとりを `*Messages*` に記録します。

## 開発

```sh
make test
```

`make test` は、サーバのビルド、C++ のテスト、`skk-zenz.el` のバイトコンパイル、ERT のテストを順に実行します。
初回は DDSKK を `build/deps/ddskk` に clone します。インストール済みの DDSKK を使うには `DDSKK_DIR` を指定してください。
モデルが必要なテストは、モデルファイルがあるときだけ実行し、ないときはスキップします。
モデルファイルは `models/zenz-v3.2-small-Q5_K_M.gguf`、または `ZENZ_MODEL` が指すファイルです。

`make dist` は、ほかのマシンでも動くサーバをビルドし、配布用のアーカイブを `dist/` に作ります。

サーバの応答時間は `scripts/bench_server.py` で計測できます。
候補の並べ替えの効果は `scripts/eval_rerank.py` で評価できます。
zenz が知らない語で、スコアの差を覚える効果は `scripts/eval_rerank_learn.py` で評価できます。
変換の精度と、設定値（文脈の長さ、候補の数、`skk-zenz-min-length`）による違いは `scripts/eval_convert.py` で評価できます。
使い方はそれぞれのスクリプトの先頭を参照してください（`uv` が必要）。設計は
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)、今後の計画は [docs/ROADMAP.md](docs/ROADMAP.md) にあります（どちらも英語）。

## ライセンス

MIT License です。[LICENSE](LICENSE) を参照してください。

## 利用しているもの

- llama.cpp（[azooKey のフォーク](https://github.com/azooKey/llama.cpp)、ブランチ `azookey/b9637-compat`）: MIT License。本家の llama.cpp は zenz のトークナイザを読み込めないため、フォークが必要です。
- Miwa-Keita 氏の zenz-v3.2-small モデル: Apache License 2.0。このリポジトリには含めていません。`M-x skk-zenz-install` または `make model` で Hugging Face からダウンロードします。
- プロンプトの形式と前処理は [AzooKeyKanaKanjiConverter](https://github.com/azooKey/AzooKeyKanaKanjiConverter) に従っています。AzooKeyKanaKanjiConverter は MIT License です（Copyright (c) 2023 Miwa / Ensan）。

配布しているサーバのアーカイブには、llama.cpp などのライセンス表示を `THIRD-PARTY-NOTICES` として同梱しています。
