# Phase 4-3b-2 残業の上限の週次の通知 Implementation Plan

作成: 2027-01-02 ／ 設計の正本: `docs/superpowers/specs/2027-01-01-phase4-3b-overtime-limits-design.md`（§5・§6・§13）

**目的:** 時間外の上限を超えた人を、週に 1 回、上長と人事へ知らせる。同じ超過は 1 回だけ知らせる。

**変わらないもの:** 判定の規則、画面の区分、締め、CSV、打刻。

**構成:**

```
WeeklyAttendanceJob ─→ WeeklyAttendanceTenantJob（with_tenant）
                          └→ Compliance::NotifyOvertimeLimits（当期と直後の期）
                                ├→ Compliance::OvertimeLimits（1 本目）
                                ├→ Compliance::OvertimeNoticeText（題と本文）
                                ├→ Notifier
                                └→ ComplianceNotice（知らせた記録）
```

主エージェントが直接実装するので、コードの全文は載せない。

## 制約

- 画面と通知で同じ文を使う。注記の文は `Compliance::OvertimeText` に移し、ヘルパーからも呼ぶ
- 順序は 通知 → 記録。外側のトランザクションで包まない
- 新しい規則が要ると分かったら、その部分は実装せずに報告する

## Task

- [ ] **1. `OvertimeJudgement`**: 確定値＋期末の週の値と、それで超えるか（S1）。平均の窓の選び方（S2）
- [ ] **2. `Notifier`**: 保存したあとの失敗を受け止める（S3）
- [ ] **3. `compliance_notices`**: migration・モデル・`source_type`
- [ ] **4. 文**: 注記の文の移動と、`OvertimeNoticeText`（S8〜S10）
- [ ] **5. `NotifyOvertimeLimits`**: 送る条件・相手・記録・失敗（S4〜S7・S11）。設計 §6 の通知の列と記録の表を spec にする
- [ ] **6. ジョブと `recurring.yml`**
- [ ] **7. 守りを 1 つずつ壊し、spec が落ちることを確かめる**
- [ ] **8. 使い捨ての DB で、通知の全文とメールを出して見る**
- [ ] **9. 文書**: SPEC・ROADMAP・RULE_CHANGE_LOG・RAILS_GOTCHAS
- [ ] **10. `/preflight`、レビュー、直した差分の再レビュー**
