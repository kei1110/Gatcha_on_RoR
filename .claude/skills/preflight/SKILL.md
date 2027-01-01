---
name: preflight
description: push / PR 作成前に local で CI と同じ検査をまとめて回し、CI 往復を減らしたいときに使う。TRIGGER - push / gh pr create 直前 / ユーザーが「preflight」「push 前」「CI 前検証」「lint まとめて」に言及。DO NOT TRIGGER - docs only commit（*.md のみ） / WIP commit を細かく重ねている最中。
---

# preflight — push / PR 作成前に、CI と同じ検査を手元で流す

```bash
.claude/skills/preflight/preflight.sh
```

約 20 秒（2027-01-01 実測・1,749 例）。結果の一覧と、落ちた検査のログの末尾を出し、1 つでも落ちれば終了コード 1 を返す。

## 決まり

- **直さない。** 結果を伝えるだけにする。直すかどうかは結果を見て決める
- **変更範囲で検査を省かない。** 以前は省いていたが、最後のコミットしか見ずに rubocop と brakeman が抜け得た。依存を触らない PR で脆弱性の検査が抜け、CI だけが落ちることも続いた
- **流している間は、作業ツリーを編集しない。** spec の途中でコードが変わると、結果が当てにならない
- **未コミットの変更が一覧に出たら、確かめる。** 手元では通っても、push した内容には入っていない
- **通っても CI の成功は保証しない。** 環境の差や脆弱性の公表の時期で変わり得る。CI は spec を 1 つのプロセスで流すので、組をまたぐ順序の問題は手元では見えない

## CI との対応（`.github/workflows/ci.yml` が正。変えたらスクリプトも直す）

| CI | スクリプト | 違い |
|---|---|---|
| `bin/rubocop` | rubocop | なし |
| `bin/brakeman --no-pager` | brakeman | なし |
| `bin/bundler-audit check --update` | bundler-audit | なし |
| `bin/importmap audit` | importmap | なし |
| `db:schema:dump` と `git diff` | schema-drift | 使い捨ての DB から一時ファイルへ書き出して比べる。作業ツリーの `db/schema.rb` は書き換えない |
| `bundle exec rspec` | rspec-a・rspec-b | requests と models、それ以外の 2 組に分け、DB も分けて並列に流す |

使い捨ての DB（`gatcha_test_preflight_<番号>`）は、終わると消す。強制終了などで残ったときは、ほかの preflight が動いていないことを確かめてから消す。

<!-- Last verified: 2027-01-01（書式・DB 定義のずれ・失敗する spec を混ぜ、3 つとも検出することを確かめた） -->
