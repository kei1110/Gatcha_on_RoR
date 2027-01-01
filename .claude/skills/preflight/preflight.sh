#!/bin/bash
# CI（.github/workflows/ci.yml）と同じ検査を、手元で並列に全件流す。何も直さない。1 つ落ちても残りを続ける。
# 変更範囲で検査を省かない（省いた検査だけが CI で落ちる見落としが続いたため）。
# RSpec は 2 組に分け、片方は使い捨ての DB で動かす（同じ DB を 2 つのプロセスで使うと互いに壊す）。
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 1

LOG=$(mktemp -d "${TMPDIR:-/tmp}/preflight.XXXXXX")
export RAILS_ENV=test
unset DATABASE_URL
SCRATCH_URL="postgres:///gatcha_test_preflight_$$"

cleanup() { DATABASE_URL="$SCRATCH_URL" bin/rails db:drop >"$LOG/cleanup.log" 2>&1 || echo "使い捨ての DB を消せませんでした: $SCRATCH_URL（$LOG/cleanup.log）"; }

# 終了コードを $LOG/名前.exit に残す。このファイルがない検査は、最後に失敗として数える
run() { local name=$1; shift; "$@" >"$LOG/$name.log" 2>&1; echo $? >"$LOG/$name.exit"; }

prepare() {
  bin/rails db:test:prepare || return 1
  DATABASE_URL="$SCRATCH_URL" bin/rails db:create db:schema:load
}

# dump は一時ファイルへ書く。作業ツリーの db/schema.rb を書き換えない
schema_drift() { SCHEMA="$LOG/schema.rb" bin/rails db:schema:dump && diff -u db/schema.rb "$LOG/schema.rb"; }

trap cleanup EXIT
if ! prepare >"$LOG/prepare.log" 2>&1; then
  echo "❌ テスト DB を用意できません"; tail -20 "$LOG/prepare.log"; exit 1
fi

# 組分けは実在するファイルから作り、どちらの組にも入らない spec を出さない
find spec -name '*_spec.rb' | sort >"$LOG/all"
grep -E '^spec/(requests|models)/' "$LOG/all" >"$LOG/group_a"
grep -vE '^spec/(requests|models)/' "$LOG/all" >"$LOG/group_b"

run rubocop bin/rubocop &
run brakeman bin/brakeman --no-pager &
run bundler-audit bin/bundler-audit check --update &
run importmap bin/importmap audit &
run rspec-a bundle exec rspec $(cat "$LOG/group_a") &
(export DATABASE_URL="$SCRATCH_URL"; run schema-drift schema_drift; run rspec-b bundle exec rspec $(cat "$LOG/group_b")) &
wait

failed=0
for name in rubocop brakeman bundler-audit importmap schema-drift rspec-a rspec-b; do
  detail=$(grep -hE 'files inspected|examples, ' "$LOG/$name.log" 2>/dev/null | tail -1)
  if [ "$(cat "$LOG/$name.exit" 2>/dev/null)" = 0 ]; then
    echo "✅ $name  $detail"
  else
    failed=1; echo "❌ $name  $detail"; tail -30 "$LOG/$name.log" | cut -c1-300
  fi
done
echo "spec ファイル: $(wc -l <"$LOG/all" | tr -d ' ')（$(wc -l <"$LOG/group_a" | tr -d ' ') + $(wc -l <"$LOG/group_b" | tr -d ' ')）／ログ: $LOG"
git status --short | sed 's/^/未コミット: /'
exit $failed
