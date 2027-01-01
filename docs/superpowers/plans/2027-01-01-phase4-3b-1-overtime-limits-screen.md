# Phase 4-3b-1 36 協定と月 60 時間の判定・一覧 Implementation Plan

作成: 2027-01-01 ／ 設計の正本: `docs/superpowers/specs/2027-01-01-phase4-3b-overtime-limits-design.md`（§3・§4・§6）

**目的:** 社員ごと・締め期間ごとに、時間外の上限を超えたかを 3 通りで示す画面を作る。

**変わらないもの:** 締めが保存する値、CSV、打刻、締めの動作。migration・バッチ・通知はない（4-3b-2）。

**構成:**

```
OvertimeLimitsController ─→ Compliance::OvertimeLimits（読む期・対象者・50 人ずつの読み込み）
                                ├→ MonthlySummaries::PeriodFigures（1 人 1 期の値）─→ Calculate
                                └→ Compliance::OvertimeJudgement（7 つの判定・DB を読まない）
```

主エージェントが直接実装するので、コードの全文は載せない。

## 制約

- 法定値は `Compliance::LegalLimits`。`OrganizationSetting` を読まない（鉄則 5）
- `Calculate` の既存の入口と結果は変えない。足すのは、読み込み済みの記録を渡す引数だけ
- `OvertimeLimits`・`PeriodFigures` は自分で `with_tenant` しない。文脈がなければ `NoTenantSet`
- 読み込んだ勤怠は書き換えない。時間の差し替えは別の値で行う
- 新しい規則が要ると分かったら、その部分は実装せずに報告する

## Task

- [x] **1. `Calculate` に記録を渡す**: 渡されたら、文脈・社員・記録の組織を `initialize` で確かめる。読むときの確認は残す
- [x] **2. `PeriodFigures`**: 確定値・漏れを足した値・休憩を引かない値を、2 系統それぞれで返す。フレックスの総枠、期末の週、期初の週、申請のない法定休日、混在、未割当
- [x] **3. `Compliance::OvertimeJudgement`**: 7 つの判定・理由・数値。境界（直前・ちょうど・直後）と 2〜6 か月の窓
- [x] **4. `Compliance::OvertimeLimits`**: 対象者、読む期、勤務中、計算の失敗、クエリ数。設計 §6 の 35 行をここで spec にする
- [x] **5. 画面**: ポリシー・コントローラ・ビュー・メニュー。request spec
- [x] **6. 守りを 1 つずつ壊し、spec が落ちることを確かめる**
- [x] **7. 速さを設計 §4.3 と同じ条件で測る**
- [x] **8. ブラウザで見る**（使い捨ての DB・PC と狭い幅）
- [x] **9. 文書**: SPEC・ROADMAP・社労士確認・RAILS_GOTCHAS・RULE_CHANGE_LOG
- [x] **10. `/preflight` と全件の rspec、レビュー、直した差分の再レビュー**
