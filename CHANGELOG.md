# 変更履歴

## 未リリース

- `skk-zenz-contextual-log-file` を追加した。有効にすると、文脈あり・なしの候補スコア、辞書順、確定語、取り消しを実験用の JSONL ファイルに記録する。
- `scripts/usage_report.py` に `--rerank-cases` を追加した。使用ログから、辞書候補を選び直した例や、同じ読みで複数の語を確定した例を探せる。

## 0.3.0 - 2026-12-10

辞書の並べ替えは既定で無効。v0.2.0 で並べ替えを有効にしていた場合は、更新すると、選び直した候補のスコアの差を学習する。`skk-zenz-rerank-method` を省略した場合の方式は引き続き `promote`。

### 追加

- 辞書の並べ替えに `contextual` を追加した。似た文脈で過去に確定した語を優先し、同じ読みで人名と一般語を使い分けられる。`skk-zenz-rerank-method` で選べる。履歴は従来の学習ファイルと分けて保存する。
- `skk-zenz.el`: 並べ替えの先頭ではない候補を確定すると、その語のスコアが zenz の最良の候補に届かなかった差を読みごとに覚える。次の並べ替えでは、覚えた差をその語のスコアに足す（`skk-zenz-rerank-learn`、既定で有効）。人名や好みの表記のように zenz が知らない語は、個人辞書の先頭にあっても並べ替えで毎回下がっていた。これを防ぐ。覚えた内容は `skk-zenz-rerank-learn-file` に保存する。並べ替えを使っていなければ動作は変わらない。
- 使用ログの `rerank` に、スコアの差を足した語（`boost`）を記録する。`scripts/usage_report.py` はその回数を集計する。
- `scripts/eval_rerank_learn.py`: zenz が知らない語を個人辞書に入れた状態で、スコアの差を覚える効果を評価する。

## 0.2.0 - 2026-10-04

### 追加

- `zenz-server`: llama.cpp で zenz v3.2 を読み込み、前後の文脈を使って読みを変換する。標準入出力で JSON Lines のプロトコル（バージョン 2）を提供する。単発で変換する `--convert` と、プロンプトを表示する `--prompt` も使える。
- `zenz-server`: 与えた候補それぞれに、文脈を踏まえた対数尤度を付ける `score` 操作を追加した。`--convert` と `--score` を組み合わせると単発でも試せる。
- ビーム探索で複数の候補を出す。プロンプトの計算結果（KV キャッシュ）はビーム間で共有する。
- `skk-zenz.el`: `skk-zenz-mode` で zenz を `skk-search-prog-list` に追加する。長い読みは辞書より先に、それ以外は辞書の候補のあとに zenz を使う。長い読みで確定した語は個人辞書に登録しない。それ以外の語は zenz の注釈を外して学習する（`skk-zenz-learn-fallback`）。
- `skk-zenz.el`: zenz の候補のうち、1位とのスコアの差が大きいものを捨てる（`skk-zenz-max-score-gap`）。崩れた文字列が候補に出にくくなる。
- `skk-zenz.el`: `skk-zenz-log-file` を設定すると、確定した変換ごとに使用ログを追記する。`scripts/usage_report.py` で集計できる。
- `make model` でモデルをダウンロードし、SHA-256 を検証する。
- `skk-zenz.el`: `skk-zenz-rerank` を有効にすると、辞書の候補を文脈に合わせて zenz で並べ替える（既定では無効）。`skk-zenz-mode` は辞書検索をまとめて `skk-zenz-rerank-search` に置き換え、モードを無効にすると元に戻す。送りありの読みも、語幹に送り仮名を付けた形で採点して並べ替える。
- `skk-zenz.el`: 左の文脈を集めるとき、かなや漢字を含まない行を飛ばし、その上の文章を使う（`skk-zenz-context-skip-non-japanese`）。Org の src ブロックやコードの中の日本語コメントで、文脈がコードで埋まらなくなる。
- `scripts/eval_rerank.py`: 手元の文章と SKK 辞書を使って、並べ替えの効果を評価する。
- `scripts/eval_convert.py`: 手元の文章や AJIMEE-Bench を使って、文脈の長さ、候補の数、読みの長さごとに変換の精度を評価する。
- `zenz-server`: `--version` で、サーバのバージョンとプロトコルのバージョンを表示する。モデルは読み込まない。起動時の hello 行にもバージョンを含める。
- `skk-zenz.el`: サーバやモデルが見つからないとき、最初に SKK を使うタイミングでダウンロードを提案する（`skk-zenz-auto-install`）。`M-x skk-zenz-install` でもダウンロードできる。ダウンロード先は `skk-zenz-install-directory`（既定は `~/.emacs.d/skk-zenz/`）で、SHA-256 を検証する。elpaca や `use-package` の `:vc` だけで導入できる。
- `skk-zenz.el`: `skk-zenz-server-program` と `skk-zenz-model-file` の既定値を `nil` にした。`nil` のときは、ソースのディレクトリ、ダウンロード先、`PATH`（モデルは `ZENZ_MODEL`）の順に探す。値を設定している場合は、これまでどおりその値を使う。
- `make dist` で、ほかのマシンでも動く `zenz-server` を配布用のアーカイブにまとめる。アーカイブには llama.cpp などのライセンス表示を含める。x86_64 では AVX2 が必要。
- `zenz-server`: `--max-context` で、前後の文脈を何文字まで使うかを変えられる（既定は 40 文字）。`skk-zenz-context-length` が 40 より大きいときは、`skk-zenz.el` がこのオプションを渡す。
