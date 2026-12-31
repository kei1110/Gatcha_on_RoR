# Phase 4-3a コンプライアンス判定の土台 Implementation Plan

> 手順はチェックボックスで進める。サブエージェントに渡すときは、該当する Task の節だけを読ませる（docs/DEVELOPMENT_WORKFLOW.md「サブエージェントへのディスパッチ規約」）。

作成: 2026-12-31 ／ 設計の正本: `docs/superpowers/specs/2026-12-27-phase4-3a-compliance-foundation-design.md`（§13 の見直しを含む）

**目的:** 36 協定・60 時間・面接指導の判定（4-3b〜4-3d）が使う数値を、締めの状態によらず打刻から計算できるようにする。あわせて法定値をコードの定数に集める。

**変わらないもの:** 締めが保存する値、画面、通知、CSV。migration・ルート・画面の変更はない。

**構成:** `Aggregate` の計算を `Calculate` へ移し、`Aggregate` は保存だけにする。`PeriodFigures` が `Calculate` から判定用の 3 つの値を作る。法定値は `Compliance::LegalLimits`、面接指導の算定式は `Compliance::OverFortyHours`。

```
Aggregate（保存） ─┐
current_overtime_hours（締めの照合） ─┼→ Calculate ─→ WeeklyOvertimeCalculator ─→ Compliance::LegalLimits
PreviousPeriodGaps（前の期の漏れ） ─┤
PeriodFigures（判定の読み口・新規） ─┴→ Compliance::OverFortyHours（新規） ─→ Compliance::LegalLimits
```

## 計画の確かめ方

この計画のコードは、使い捨ての作業フォルダで Task 1〜6 の順に適用し、各 Task の終わりで関連する spec が通ることを確かめた（2026-12-31・main `ea2d0fc` 相当）。全 Task 適用後の全件は **1,685 examples, 0 failures, 1 pending**（元は 1,645。保留 1 件は以前から）、rubocop 17 ファイル指摘 0、brakeman 警告 0。Task 7 の置換も同じ場所で最後まで通した。値が違うときは、main が進んだか転記の誤りなので、直す前に原因を確かめる。

## 全 Task に共通する制約

- 既存の spec は変更しない。例外は `aggregate_spec.rb` への追加（Task 1）と、`WORKED_STATUSES` の参照先（Task 3）だけ。ほかの既存の例が落ちたら、期待値を合わせずに止まって報告する
- 法定値は定数。`OrganizationSetting` から読まない（鉄則 5）
- `day_types` は `fetch` で読む。欠けた日を「法定休日でない」と扱わない
- スコープ付きモデルは `with_tenant` の中で触れる（鉄則 3）
- `db/schema.rb`・`Gemfile.lock` に触れない（鉄則 1）
- rubocop は `git diff --name-only main | grep '\.rb$' | xargs bundle exec rubocop --force-exclusion`。`Inspecting N files` の N を確かめる（鉄則 2）。新規ファイルは `git add` してから数える
- RAILS_GOTCHAS の関係する項目: 「`Clockings::Recalculate` は `work_pattern` か `clock_out` が nil だと黙って no-op」（本計画の spec は計算列を直接入れる）、「設定行のない組織を先読みすると…」、「bootsnap の ISeq cache が…stale 化」（わざと壊す確認では、壊す前と文字数を変える）

---

### Task 1: 移設の前に、保存値のテストを足す

**ファイル:** `spec/services/monthly_summaries/aggregate_spec.rb`

現行の `Aggregate` は、`weekly_day` の 2 つの条件を外しても `aggregate_spec.rb` が全部通る。先に 3 例を足し、移設で落とした条件を検出できるようにする。

- [ ] **3 例を足す**

```diff
--- a/spec/services/monthly_summaries/aggregate_spec.rb
+++ b/spec/services/monthly_summaries/aggregate_spec.rb
@@ -10,14 +10,14 @@ RSpec.describe MonthlySummaries::Aggregate do
   def period(year_month) = AttendancePeriod.new(organization: org, year_month:)
 
   # 計算済み（clocked_out）の出勤日を 1 件作る helper。calc 8 列を明示。
-  def worked(date, actual:, legal_ot: 0, deep_night: 0, late: false, early: false, holiday_work: false, status: :clocked_out)
+  def worked(date, actual:, legal_ot: 0, deep_night: 0, late: false, early: false, holiday_work: false, status: :clocked_out, **attrs)
     create(:attendance_record, user:, work_date: date, status:,
            clock_in: Time.utc(date.year, date.month, date.day, 0),
            clock_out: Time.utc(date.year, date.month, date.day, 9),
            is_holiday_work: holiday_work,
            actual_work_hours: actual, legal_overtime_hours: legal_ot, scheduled_overtime_hours: 0,
            deep_night_hours: deep_night, is_late: late, late_minutes: 0,
-           is_early_leave: early, early_leave_minutes: 0)
+           is_early_leave: early, early_leave_minutes: 0, **attrs)
   end
 
   describe "締め期間（closing_day≠31）" do
@@ -172,6 +172,32 @@ RSpec.describe MonthlySummaries::Aggregate do
     end
   end
 
+  # 期待値はどれも 0。週 40h から除く条件が 1 つでも抜けると正の値になる
+  describe "週 40h に数えない日（保存する値で確かめる）" do
+    it "フレックスの勤務は、週 48h でも週次の時間外にしない" do
+      org.setting.update!(closing_day: 31)
+      flex = create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
+      (2..7).each { |d| worked(Date.new(2026, 3, d), actual: 8, work_pattern: flex) }
+      expect(described_class.call(user:, period: period("2026-03")).total_overtime_hours).to eq(0)
+    end
+
+    it "承認済みの法定休日労働 10h は、平日 35h の週に足さない" do
+      org.setting.update!(closing_day: 31)
+      create(:company_calendar, date: Date.new(2026, 3, 1), day_type: :legal_holiday)
+      worked(Date.new(2026, 3, 1), actual: 10, legal_ot: 2, holiday_work: true)
+      (2..6).each { |d| worked(Date.new(2026, 3, d), actual: 7) }
+      expect(described_class.call(user:, period: period("2026-03")).total_overtime_hours).to eq(0)
+    end
+
+    it "前の期の末尾（期の外・期初の週の中）にある法定休日労働も足さない" do
+      org.setting.update!(closing_day: 25)
+      create(:company_calendar, date: Date.new(2026, 2, 22), day_type: :legal_holiday)
+      worked(Date.new(2026, 2, 22), actual: 10, legal_ot: 2, holiday_work: true)
+      (23..27).each { |d| worked(Date.new(2026, 2, d), actual: 7) }
+      expect(described_class.call(user:, period: period("2026-03")).total_overtime_hours).to eq(0)
+    end
+  end
+
   describe "60h 境界 3 点" do
     it "total_overtime 59.99/60.00/60.01 → over_60 0/0/0.01" do
       org.setting.update!(closing_day: 31)
```

- [ ] **現行のコードで通ることを確かめる**: `bundle exec rspec spec/services/monthly_summaries/aggregate_spec.rb` → 27 examples, 0 failures
- [ ] **壊して落ちることを確かめる**: `app/services/monthly_summaries/aggregate.rb` の `weekly_day` を 1 か所ずつ変え、そのつど戻す
  - `legal_holiday_work: holiday_work?(record, day_types)` → `legal_holiday_work: false`: 2 件失敗（法定休日の 2 例）
  - `flextime: record.work_pattern&.flextime? || false` → `flextime: false`: 1 件失敗（フレックスの例）
  - `git diff --stat` に `aggregate.rb` が残っていないこと
- [ ] **コミット**

```bash
git add spec/services/monthly_summaries/aggregate_spec.rb
git commit -m "test(4-3a): 週 40h に数えない日を、保存する値で確かめる" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 2: 法定値の定数と、週 40 時間を超えた時間

**ファイル:** 新規 `app/calculators/compliance/legal_limits.rb`・`over_forty_hours.rb` と spec。変更 `app/calculators/weekly_overtime_calculator.rb`

- [ ] **spec を書く**

`spec/calculators/compliance/legal_limits_spec.rb`（全文）

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Compliance::LegalLimits do
  # 期待値はリテラルで書く（定数どうしを比べると、値の誤りを検出できない）
  {
    WEEKLY_HOURS: "40", PREMIUM_THRESHOLD_HOURS: "60", MONTHLY_OVERTIME_HOURS: "45",
    ANNUAL_OVERTIME_HOURS: "360", ANNUAL_SPECIAL_OVERTIME_HOURS: "720", MONTHLY_COMBINED_HOURS: "100",
    MULTI_MONTH_AVERAGE_HOURS: "80", MEDICAL_GUIDANCE_HOURS: "80"
  }.each do |name, hours|
    it "#{name} は #{hours} 時間" do
      expect(described_class.const_get(name)).to be_a(BigDecimal).and eq(BigDecimal(hours))
    end
  end

  it "月 45 時間超の回数は年 6 回" do
    expect(described_class::MONTHS_OVER_45_PER_YEAR).to be_an(Integer).and eq(6)
  end
end
```

`spec/calculators/compliance/over_forty_hours_spec.rb`（全文）

```ruby
# frozen_string_literal: true

require "rails_helper"

RSpec.describe Compliance::OverFortyHours do
  def call(hours, days) = described_class.call(total_work_hours: BigDecimal(hours), calendar_days: days)

  it "28 日で 240 時間なら 80 ちょうど" do
    expect(call("240", 28)).to eq(80)
  end

  # 30 日: 240 − 30 × 40 ÷ 7 = 68.571…、31 日: 259 − 177.142… = 81.857…、245 − 177.142… = 67.857…
  { [ "240", 30 ] => "68.57", [ "259", 31 ] => "81.86", [ "245", 31 ] => "67.86" }.each do |(hours, days), expected|
    it "#{days} 日で #{hours} 時間なら #{expected}（小数 2 桁に丸めて比べる）" do
      expect(call(hours, days).round(2)).to eq(BigDecimal(expected))
    end
  end

  it "結果は丸めない" do
    expect(call("259", 31)).not_to eq(call("259", 31).round(2))
  end

  it "総枠ちょうどなら 0、下回っても負にしない" do
    expect(call("160", 28)).to eq(0)
    expect(call("159.99", 28)).to eq(0)
  end
end
```

- [ ] **落ちることを確かめる**: `bundle exec rspec spec/calculators/compliance` → `NameError`（`Compliance` がない）
- [ ] **実装する**

`app/calculators/compliance/legal_limits.rb`（全文）

```ruby
# frozen_string_literal: true

require "bigdecimal"

module Compliance
  # 労働時間の法定の上限（SPEC §8・4-3a 設計 §3.1）。テナントの設定では変えられない（鉄則 5）。
  # 行末の「超」「以上」は、抵触する側の比較。100 時間だけが「以上」
  module LegalLimits
    WEEKLY_HOURS                  = BigDecimal("40")  # 超。労基法 32 条 1 項
    PREMIUM_THRESHOLD_HOURS       = BigDecimal("60")  # 超。労基法 37 条 1 項ただし書
    MONTHLY_OVERTIME_HOURS        = BigDecimal("45")  # 超。労基法 36 条 4 項
    ANNUAL_OVERTIME_HOURS         = BigDecimal("360") # 超。労基法 36 条 4 項
    ANNUAL_SPECIAL_OVERTIME_HOURS = BigDecimal("720") # 超。労基法 36 条 5 項
    MONTHS_OVER_45_PER_YEAR       = 6                 # 超（回数）。労基法 36 条 5 項
    MONTHLY_COMBINED_HOURS        = BigDecimal("100") # 以上。労基法 36 条 6 項 2 号（「百時間未満であること」）
    # 次の 2 つは、同じ 80 でも根拠と母数が違うので共用しない
    MULTI_MONTH_AVERAGE_HOURS     = BigDecimal("80")  # 超。労基法 36 条 6 項 3 号
    MEDICAL_GUIDANCE_HOURS        = BigDecimal("80")  # 超。安衛則 52 条の 2 第 1 項
  end
end
```

`app/calculators/compliance/over_forty_hours.rb`（全文）

```ruby
# frozen_string_literal: true

require "bigdecimal"

module Compliance
  # 面接指導の対象を決める「週 40 時間を超えた時間」（安衛則 52 条の 2・SPEC §8.7・4-3a 設計 D4）。
  # 総労働時間 −（計算期間の総暦日数 ÷ 7）× 40（平成 18 年 2 月 24 日 基発第 0224003 号）。
  # 36 協定の時間外（日次 8h 超 + 週 40h 超）とは別の数値で、大小はどちらにもなる。互いに代用しない。
  # calendar_days は締め期間全体の日数。経過日数で割ると、月初に数日働いただけで過大になる。丸めは表示する側で行う
  module OverFortyHours
    def self.call(total_work_hours:, calendar_days:)
      # 先に 7 で割ると整数除算になる
      [ total_work_hours - LegalLimits::WEEKLY_HOURS * calendar_days / 7, BigDecimal("0") ].max
    end
  end
end
```

```diff
--- a/app/calculators/weekly_overtime_calculator.rb
+++ b/app/calculators/weekly_overtime_calculator.rb
@@ -7,8 +7,6 @@ require "bigdecimal"
 #   ＝§2.2-1 の分単位中間計算規約からの明示的逸脱。将来「分へ揃える」手戻りを防ぐため本コメントを残す。
 # 週は暦週（日曜起算・労基法 32 条 1 項／昭 63.1.1 基発 1 号）。期間帰属・法定休日/flextime 除外・重複控除を内包。
 class WeeklyOvertimeCalculator
-  WEEKLY_LEGAL_HOURS = BigDecimal("40") # 労基法 32 条 1 項・法定値固定（テナント改変不可）
-
   # 週 40h に数える日か。法定休日労働とフレックスは別に扱う
   def self.countable?(day) = !day[:legal_holiday_work] && !day[:flextime]
 
@@ -22,7 +20,7 @@ class WeeklyOvertimeCalculator
       countable = week_days.select { |d| countable?(d) }
       actual = countable.sum(BigDecimal("0")) { |d| d[:actual_hours] }
       daily  = countable.sum(BigDecimal("0")) { |d| d[:daily_legal_overtime_hours] }
-      [ actual - WEEKLY_LEGAL_HOURS - daily, BigDecimal("0") ].max
+      [ actual - Compliance::LegalLimits::WEEKLY_HOURS - daily, BigDecimal("0") ].max
     end
   end
 end
```

- [ ] **通ることを確かめる**: `bundle exec rspec spec/calculators spec/services/monthly_summaries` → 245 examples, 0 failures
- [ ] **コミット**

```bash
git add app/calculators spec/calculators
git commit -m "feat(4-3a): 法定値の定数と、週 40h を超えた時間の算定式を足す" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 3: 集計の母数の定義を `AttendanceRecord` に集める

**ファイル:** `app/models/attendance_record.rb`・`app/services/monthly_summaries/aggregate.rb`・`app/services/monthly_summaries/previous_period_gaps.rb`・`app/services/leave_requests/withdraw.rb`（コメント）・`spec/services/leave_requests/withdraw_spec.rb`

`WORKED_STATUSES` の値はシンボルから文字列に変わる（`WORKING_STATUSES` に合わせる）。`where(status:)` の結果は同じ。

- [ ] **置き換える**

```diff
--- a/app/models/attendance_record.rb
+++ b/app/models/attendance_record.rb
@@ -25,6 +25,9 @@ class AttendanceRecord < ApplicationRecord
   # 出勤打刻があり退勤が未入力なら「勤務中」とみなす status。status だけでは決まらない（半休は打刻の前後で変わらない）
   WORKING_STATUSES = (%w[working] + HALF_DAY_STATUSES).freeze
 
+  # 月次の集計に入り得る status。全休・欠勤は入らない（3-1 設計 D10）
+  WORKED_STATUSES = (WORKING_STATUSES + %w[clocked_out]).freeze
+
   # 「打刻なし」状態群 = 休暇 + 欠勤（4-2）。clock_in presence 検証のスキップ対象。
   # leave_type は休暇のみ（absent は leave_type なし）ゆえ LEAVE_STATUSES と別概念。
   NO_CLOCK_STATUSES = (LEAVE_STATUSES + %w[absent]).freeze
@@ -67,9 +70,13 @@ class AttendanceRecord < ApplicationRecord
   # `where(is_late: false)` は SQL 3 値論理で NULL（未計算）行を黙って落とす（1-2 設計 R9）
   scope :calculated, -> { where.not(actual_work_hours: nil) }
 
+  # 月次の集計（日次・週次とも）の母数。未計算の行を入れると「出勤日 +1・時間 0」の水増しになる。
+  # 出勤したのに、ここに入らない記録は uncounted（status が対象外の日はどちらにも入らない・社労士確認 #28）
+  scope :counted_in_summary, -> { where(status: WORKED_STATUSES).calculated }
+
   # 出勤したのに、労働時間が計算されていない記録。月次の集計に入らない（退勤が未入力・勤務パターンが未割当・計算の失敗）
   scope :uncounted, -> {
-    where(status: WORKING_STATUSES + %w[clocked_out], actual_work_hours: nil).where.not(clock_in: nil)
+    where(status: WORKED_STATUSES, actual_work_hours: nil).where.not(clock_in: nil)
   }
 
   validates :work_date, presence: true
--- a/app/services/leave_requests/withdraw.rb
+++ b/app/services/leave_requests/withdraw.rb
@@ -128,7 +128,7 @@ module LeaveRequests
     # AR の帰属（leave_type_id）を生存 LR へ揃える。
     #
     # **status を変えるのは未打刻日に限る**（labor-law レビュー C1）。打刻のある日を全休へ
-    # 再分類すると `MonthlySummaries::Aggregate::WORKED_STATUSES` から外れ、打刻列が行に残ったまま
+    # 再分類すると `AttendanceRecord::WORKED_STATUSES` から外れ、打刻列が行に残ったまま
     # その日の実労働が総労働時間・時間外・60h 超の母数から消える。分岐②「実打刻がある →
     # 実労働を欠勤として記録しない」と同じ原則を、撤回経路にも通す。
     #
--- a/app/services/monthly_summaries/aggregate.rb
+++ b/app/services/monthly_summaries/aggregate.rb
@@ -8,9 +8,6 @@ module MonthlySummaries
   # 集計の期間は締め期間（AttendancePeriod・closing_day 基準）。判定（§8 コンプラ）はしない＝素材保存のみ。
   # 無条件上書き（F1）: status は見ない純関数。submitted/finalized を上書きしないゲートは呼び出し側責務（3-2/4-2）。
   class Aggregate
-    # AR 由来集計の母数（D10）。on_leave（#104 stale 含む）は除外。
-    WORKED_STATUSES = %i[working clocked_out morning_half afternoon_half].freeze
-
     def self.call(user:, period:, day_types: nil) = new(user:, period:, day_types:).call
 
     # 現在の勤怠から数えた時間外（60h 超はここから決まる）。保存しない — 締めた行との照合に使う
@@ -77,8 +74,8 @@ module MonthlySummaries
     # 母数に乗ると「出勤日 +1・時間 0」の水増しが永久サマリへ焼き付く。未計算の除外はこのスコープ経由が不変条件。
     def worked_records
       @worked_records ||= AttendanceRecord
-        .where(user: @user, work_date: @period.week_window, status: WORKED_STATUSES)
-        .calculated
+        .counted_in_summary
+        .where(user: @user, work_date: @period.week_window)
         .includes(:work_pattern).to_a
     end
 
--- a/app/services/monthly_summaries/previous_period_gaps.rb
+++ b/app/services/monthly_summaries/previous_period_gaps.rb
@@ -52,7 +52,7 @@ module MonthlySummaries
       return {} if user_ids.empty?
 
       scope = AttendanceRecord.where(user_id: user_ids, work_date: weeks.map { first_week(_1) })
-      scope.merge(AttendanceRecord.uncounted).or(scope.where(status: Aggregate::WORKED_STATUSES).calculated)
+      scope.merge(AttendanceRecord.uncounted).or(scope.counted_in_summary)
            .includes(:work_pattern).order(:work_date).group_by(&:user_id)
     end
 
--- a/spec/services/leave_requests/withdraw_spec.rb
+++ b/spec/services/leave_requests/withdraw_spec.rb
@@ -196,7 +196,7 @@ RSpec.describe LeaveRequests::Withdraw do
         expect(history.note).to include(surviving.id.to_s) # その日を「今どの申請が所有するか」
       end
 
-      # 打刻のある日を全休へ再分類すると Aggregate の WORKED_STATUSES から外れ、実労働が
+      # 打刻のある日を全休へ再分類すると AttendanceRecord::WORKED_STATUSES から外れ、実労働が
       # 総労働時間・時間外・60h 超の母数から丸ごと消える（打刻列は行に残るのに集計から落ちる）。
       # 同 service の分岐②「実打刻がある → 実労働を欠勤として記録しない」と同じ原則を守り、
       # status の変更は未打刻日に限る。帰属（leave_type_id）は常に直す（labor-law レビュー C1）
@@ -212,7 +212,7 @@ RSpec.describe LeaveRequests::Withdraw do
 
         record.reload
         expect(record.status).to eq("afternoon_half")                      # 集計母数に残り続ける
-        expect(MonthlySummaries::Aggregate::WORKED_STATUSES).to include(:afternoon_half)
+        expect(AttendanceRecord::WORKED_STATUSES).to include("afternoon_half")
         expect(record.leave_type_id).to eq(paid_type.id)                   # 帰属だけ直る
         expect(record.late_minutes).to eq(30)                              # 計算列も動かさない
       end
```

- [ ] **参照が残っていないことを確かめる**: `grep -rn "Aggregate::WORKED_STATUSES" app spec` → 0 件
- [ ] **通ることを確かめる**: `bundle exec rspec spec/models spec/services` → 1046 examples, 0 failures, 1 pending
- [ ] **コミット**

```bash
git add app/models/attendance_record.rb app/services spec/services/leave_requests/withdraw_spec.rb
git commit -m "refactor(4-3a): 集計の母数の条件を AttendanceRecord にまとめる" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 4: `Calculate` を切り出す

**ファイル:** 新規 `app/services/monthly_summaries/calculate.rb` と spec。変更 `app/services/monthly_summaries/aggregate.rb`・`app/services/monthly_summaries/previous_period_gaps.rb`・`app/models/monthly_attendance_summary.rb`

- [ ] **spec を書く**

`spec/services/monthly_summaries/calculate_spec.rb`（全文）

```ruby
# frozen_string_literal: true

require "rails_helper"

# 期間は 2026-03（3/1 が日曜・week_window は 3/1〜3/31）
RSpec.describe MonthlySummaries::Calculate do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:period) { AttendancePeriod.new(organization: org, year_month: "2026-03") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def worked(day, actual:, legal_ot: 0, **attrs)
    date = Date.new(2026, 3, day)
    create(:attendance_record, :done, user:, work_date: date, clock_in: Time.utc(2026, 3, day, 0),
           actual_work_hours: actual, legal_overtime_hours: legal_ot, scheduled_overtime_hours: 0, deep_night_hours: 0,
           is_late: false, late_minutes: 0, is_early_leave: false, early_leave_minutes: 0, **attrs)
  end

  describe ".call" do
    # 3/1（法定休日・承認済み）10h。3/2〜3/7 は 12h + 9h × 5 = 57h・日次の時間外 4 + 1 × 5 = 9h
    # 週次 = 57 − 40 − 9 = 8h。時間外 = 9 + 8 = 17h
    it "9 列を計算し、締めの行は作らない" do
      create(:company_calendar, date: Date.new(2026, 3, 1), day_type: :legal_holiday)
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: true)
      worked(2, actual: 12, legal_ot: 4, deep_night_hours: 1.5, is_late: true)
      worked(3, actual: 9, legal_ot: 1, is_early_leave: true)
      (4..7).each { worked(_1, actual: 9, legal_ot: 1) }

      result = nil
      expect { result = described_class.call(user:, period:) }.not_to change(MonthlyAttendanceSummary, :count)
      expect(result).to eq(scheduled_work_days: 22, work_days: 7, total_work_hours: 67, total_deep_night_hours: 1.5,
                           holiday_work_hours: 10, total_overtime_hours: 17, overtime_hours_over_60: 0,
                           late_days: 1, early_leave_days: 1)
    end

    it "既にある締めの行を書き換えない" do
      summary = create(:monthly_attendance_summary, user:, year_month: "2026-03", total_work_hours: 99)
      worked(2, actual: 8)
      described_class.call(user:, period:)
      expect(summary.reload.total_work_hours).to eq(99)
    end

    it "返すキーは、サマリの集計列と同じ" do
      expect(described_class.call(user:, period:).keys).to match_array(MonthlyAttendanceSummary::AGGREGATE_COLUMNS)
    end

    # 欠けた日を、黙って「法定休日でない」「勤務日でない」と扱わない
    describe "day_types に欠けた日があるとき" do
      let(:partial) { (Date.new(2026, 3, 1)..Date.new(2026, 3, 31)).index_with { :weekday }.except(Date.new(2026, 3, 2)) }

      it "記録のない日でも、所定日数の計算で失敗する" do
        expect { described_class.call(user:, period:, day_types: partial) }.to raise_error(KeyError)
      end

      it "記録のある日なら、時間外の計算で失敗する" do
        worked(2, actual: 8)
        expect { described_class.new(user:, period:, day_types: partial).total_overtime_hours }.to raise_error(KeyError)
      end
    end
  end

  describe "holiday_basis" do
    before { create(:company_calendar, date: Date.new(2026, 3, 1), day_type: :legal_holiday) }

    # 3/1（法定休日・申請なし）10h + 3/2〜3/5 各 8h = 42h
    it "申請のない法定休日労働は、approved では時間外、calendar では休日労働に入る" do
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: false)
      (2..5).each { worked(_1, actual: 8) }
      calculate = described_class.new(user:, period:)
      expect(calculate.total_overtime_hours).to eq(2) # 日次 2・週次 42 − 40 − 2 = 0
      expect(calculate.holiday_work_hours).to eq(0)
      expect(calculate.total_overtime_hours(holiday_basis: :calendar)).to eq(0)
      expect(calculate.holiday_work_hours(holiday_basis: :calendar)).to eq(10)
    end

    # 3/1 10h + 3/2〜3/6 各 7h = 45h。3/1 を週に数えると週次 45 − 40 − 2 = 3h
    it "週次の時間外にも同じ基準を使う" do
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: false)
      (2..6).each { worked(_1, actual: 7) }
      calculate = described_class.new(user:, period:)
      expect(calculate.total_overtime_hours).to eq(5)
      expect(calculate.total_overtime_hours(holiday_basis: :calendar)).to eq(0)
    end

    it "法定休日でない日は、休日出勤が承認されていても休日労働にしない" do
      worked(7, actual: 8, is_holiday_work: true)
      calculate = described_class.new(user:, period:)
      expect(described_class::HOLIDAY_BASES.map { calculate.holiday_work_hours(holiday_basis: _1) }).to eq([ 0, 0 ])
    end

    it "知らない基準は受け付けない" do
      worked(2, actual: 8)
      expect { described_class.new(user:, period:).total_overtime_hours(holiday_basis: :other) }.to raise_error(ArgumentError)
    end
  end
end
```

- [ ] **落ちることを確かめる**: `bundle exec rspec spec/services/monthly_summaries/calculate_spec.rb` → `NameError`
- [ ] **実装する**

`app/services/monthly_summaries/calculate.rb`（全文）

```ruby
# frozen_string_literal: true

require "bigdecimal"

module MonthlySummaries
  # 締め期間の数値を、打刻と会社カレンダーから計算する（SPEC §4.13/§5.2・4-3a 設計 §3.2）。勤怠と締めの行は書かない。
  # 保存は Aggregate、コンプライアンス判定の読み口は PeriodFigures。
  # user の組織の with_tenant 内で使うこと。period は user の組織から作ること（AttendancePeriod は組織を公開せず、違っても検出できない）
  class Calculate
    # 休日労働とみなす条件（4-3a 設計 D8）。
    # approved: 承認済みの休日出勤 かつ 法定休日（保存値・給与・時間外だけの判定） / calendar: 法定休日なら申請の有無によらない（合算の判定）
    HOLIDAY_BASES = %i[approved calendar].freeze

    # 保存する 9 列（MonthlyAttendanceSummary::AGGREGATE_COLUMNS）
    def self.call(user:, period:, day_types: nil)
      ActsAsTenant.with_tenant(user.organization) { new(user:, period:, day_types:).attributes }
    end

    # 現在の勤怠から数えた時間外（60h 超はここから決まる）。締めた行との照合に使う
    def self.overtime_hours(user:, period:)
      ActsAsTenant.with_tenant(user.organization) { new(user:, period:).total_overtime_hours }
    end

    # WeeklyOvertimeCalculator に渡す 1 日分の値。週 40h に数えない日の条件を PreviousPeriodGaps と共有する
    def self.weekly_day(record, day_types, holiday_basis: :approved)
      { date: record.work_date,
        actual_hours: record.actual_work_hours || 0,
        daily_legal_overtime_hours: record.legal_overtime_hours || 0,
        legal_holiday_work: holiday_work?(record, day_types, holiday_basis:),
        flextime: record.work_pattern&.flextime? || false } # 3-1 設計 D7・未割当は false
    end

    # 日の区分が渡されていなければ KeyError にする（黙って「法定休日でない」と扱わない）
    def self.holiday_work?(record, day_types, holiday_basis: :approved)
      raise ArgumentError, "unknown holiday_basis: #{holiday_basis.inspect}" unless HOLIDAY_BASES.include?(holiday_basis)

      legal_holiday = day_types.fetch(record.work_date) == :legal_holiday
      legal_holiday && (holiday_basis == :calendar || record.is_holiday_work)
    end

    # day_types を渡すときは period.week_window の全日を含めること
    def initialize(user:, period:, day_types: nil)
      @user = user
      @period = period
      @day_types = day_types
    end

    def attributes
      {
        scheduled_work_days:    @period.range.count { day_types.fetch(_1) == :weekday },
        work_days:              in_period.size,
        total_work_hours:       total_work_hours,
        total_deep_night_hours: sum_hours(in_period, :deep_night_hours),
        holiday_work_hours:     holiday_work_hours,
        total_overtime_hours:   total_overtime_hours,
        overtime_hours_over_60: [ total_overtime_hours - Compliance::LegalLimits::PREMIUM_THRESHOLD_HOURS, BigDecimal("0") ].max,
        late_days:              in_period.count(&:is_late),
        early_leave_days:       in_period.count(&:is_early_leave)
      }
    end

    def total_work_hours = sum_hours(in_period, :actual_work_hours)

    def holiday_work_hours(holiday_basis: :approved)
      sum_hours(in_period.select { holiday_work?(_1, holiday_basis) }, :actual_work_hours)
    end

    # 日次 legal OT 寄与（period.range 内・法定休日除く）＋ 週次 extra（週末土曜が period.range 内）。
    # 日次=各日の属する締め期間／週次=土曜の属する締め期間（二重の帰属軸・3-1 設計 §3.3）。
    def total_overtime_hours(holiday_basis: :approved)
      sum_hours(in_period.reject { holiday_work?(_1, holiday_basis) }, :legal_overtime_hours) + weekly_overtime_hours(holiday_basis)
    end

    private

    # 記録を calculator が食える値配列へ写すだけ。分配は WeeklyOvertimeCalculator（3-1 設計 D8）。
    def weekly_overtime_hours(holiday_basis)
      WeeklyOvertimeCalculator.call(period_range: @period.range,
                                    days: records.map { self.class.weekly_day(_1, day_types, holiday_basis:) })
    end

    # 窓は week_window（期初の週の、前の期の側を含む）
    def records
      @records ||= AttendanceRecord.counted_in_summary.where(user: @user, work_date: @period.week_window)
                                   .includes(:work_pattern).to_a
    end

    # 日次集計の母数 = period.range 内の出勤行
    def in_period
      @in_period ||= records.select { @period.range.cover?(_1.work_date) }
    end

    def day_types
      @day_types ||= CompanyCalendarResolver.new(organization: @user.organization)
                                            .day_types(@period.week_window.first, @period.week_window.last)
    end

    def holiday_work?(record, holiday_basis) = self.class.holiday_work?(record, day_types, holiday_basis:)

    def sum_hours(records, attr)
      records.sum(BigDecimal("0")) { _1.public_send(attr) || 0 }
    end
  end
end
```

`app/services/monthly_summaries/aggregate.rb` は次の全文に置き換える。計算とクラスメソッド（`overtime_hours`・`weekly_day`・`holiday_work?`）は残さない。

```ruby
# frozen_string_literal: true

module MonthlySummaries
  # 月次（締め期間）集計（SPEC §4.13/§5.2/§6.4/§8・3-1 設計 §3）。
  # Calculate の結果に休暇とインターバル違反の件数を足し、MonthlyAttendanceSummary（永久保持）へ per-user・冪等に upsert。
  # 集計の期間は締め期間（AttendancePeriod・closing_day 基準）。判定（§8 コンプラ）はしない＝素材保存のみ。
  # 無条件上書き（F1）: status は見ない純関数。submitted/finalized を上書きしないゲートは呼び出し側責務（3-2/4-2）。
  class Aggregate
    def self.call(user:, period:, day_types: nil) = new(user:, period:, day_types:).call

    def initialize(user:, period:, day_types: nil)
      @user = user
      @period = period
      @day_types = day_types
    end

    def call
      ActsAsTenant.with_tenant(@user.organization) do
        summary = MonthlyAttendanceSummary.find_or_initialize_by(user: @user, year_month: @period.label)
        summary.update!(attributes)
        summary
      end
    end

    private

    def attributes
      Calculate.call(user: @user, period: @period, day_types: @day_types)
               .merge(interval_violation_count:)
               .merge(LeaveAggregator.call(user: @user, period: @period))
    end

    # §6.9/§8.4: 違反回数の SSOT は AttendanceHistory(interval_shortage)（1 違反 = 1 イベント・
    # event_date = 当日 work_date）。締め時派生で月中の MAS 行生成・AttendancePeriod.label 再現を
    # 不要化する（設計 §13① — clock_in 経路は MAS に触れない）
    def interval_violation_count
      AttendanceHistory.where(user: @user, event_type: :interval_shortage,
                              event_date: @period.range).count
    end
  end
end
```

```diff
--- a/app/models/monthly_attendance_summary.rb
+++ b/app/models/monthly_attendance_summary.rb
@@ -55,7 +55,7 @@ class MonthlyAttendanceSummary < ApplicationRecord
     closed? && previous.present? && !previous.closed? && period.week_window.first < period.range.first
   end
 
-  def current_overtime_hours = MonthlySummaries::Aggregate.overtime_hours(user:, period:)
+  def current_overtime_hours = MonthlySummaries::Calculate.overtime_hours(user:, period:)
 
   private
 
--- a/app/services/monthly_summaries/previous_period_gaps.rb
+++ b/app/services/monthly_summaries/previous_period_gaps.rb
@@ -65,7 +65,7 @@ module MonthlySummaries
     end
 
     def day(record)
-      day = Aggregate.weekly_day(record, @day_types)
+      day = Calculate.weekly_day(record, @day_types)
       uncounted?(record) ? day.merge(actual_hours: ASSUMED_HOURS) : day
     end
 
```

- [ ] **通ることを確かめる**: `bundle exec rspec spec/models spec/services spec/requests` → 1412 examples, 0 failures, 1 pending。`check_outdated_spec.rb`・`previous_period_gaps_spec.rb` を変更せずに通すこと
- [ ] **古い参照が残っていないことを確かめる**: `grep -rnE "Aggregate\.(overtime_hours|weekly_day|holiday_work)" app spec` → 0 件
- [ ] **コミット**

```bash
git add app spec
git commit -m "refactor(4-3a): 集計の計算を保存から分ける（Calculate）" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 5: `PeriodFigures`（判定側の読み口）

**ファイル:** 新規 `app/services/monthly_summaries/period_figures.rb` と spec

- [ ] **spec を書く**

`spec/services/monthly_summaries/period_figures_spec.rb`（全文）

```ruby
# frozen_string_literal: true

require "rails_helper"

# 期間は 2026-03（31 日・3/1 が日曜）。週 40h の総枠は 31 × 40 ÷ 7 = 177.142…h
RSpec.describe MonthlySummaries::PeriodFigures do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:period) { AttendancePeriod.new(organization: org, year_month: "2026-03") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def figures(**) = described_class.call(user:, period:, **)

  def worked(day, actual:, legal_ot: [ actual - 8, 0 ].max, **attrs)
    create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, day), clock_in: Time.utc(2026, 3, day, 0),
           actual_work_hours: actual, legal_overtime_hours: legal_ot, scheduled_overtime_hours: 0, deep_night_hours: 0,
           is_late: false, late_minutes: 0, is_early_leave: false, early_leave_minutes: 0, **attrs)
  end

  def legal_holiday(day) = create(:company_calendar, date: Date.new(2026, 3, day), day_type: :legal_holiday)

  it "確定した締めの値ではなく、打刻から計算する" do
    worked(2, actual: 11)
    create(:monthly_attendance_summary, user:, year_month: "2026-03", status: :finalized,
           total_overtime_hours: 50, holiday_work_hours: 40, total_work_hours: 300)
    expect(figures).to have_attributes(total_overtime_hours: 3, overtime_and_holiday_hours: 3, over_forty_hours: 0)

    worked(3, actual: 10) # 締めた後に増えた打刻も入る
    expect(figures.total_overtime_hours).to eq(5)
  end

  it "承認済みの法定休日労働は、時間外には入らず、合算に入る" do
    legal_holiday(1)
    worked(1, actual: 10, is_holiday_work: true)
    worked(2, actual: 9)
    expect(figures).to have_attributes(total_overtime_hours: 1, overtime_and_holiday_hours: 11)
  end

  # 設計 D8 の例。休日労働を足すだけの実装では 2 になる
  it "申請のない法定休日労働も合算に全部入り、時間外は保存値と同じ基準のまま" do
    legal_holiday(1)
    worked(1, actual: 10, is_holiday_work: false)
    (2..5).each { worked(_1, actual: 8) }
    expect(figures).to have_attributes(total_overtime_hours: 2, overtime_and_holiday_hours: 10)
    expect(figures.total_overtime_hours).to eq(MonthlySummaries::Aggregate.call(user:, period:).total_overtime_hours)
  end

  # 11h × 26 日 = 286h。286 − 177.142… = 108.857…。時間外は日次だけで 3 × 26 = 78h（社労士確認 #18）
  it "フレックスの社員でも、週 40h を超えた時間が出る" do
    flex = create(:work_pattern, organization: org, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
    (1..26).each { worked(_1, actual: 11, work_pattern: flex) }
    expect(figures.total_overtime_hours).to eq(78)
    expect(figures.over_forty_hours.round(2)).to eq(BigDecimal("108.86"))
  end

  it "管理監督者も除かない（判定する側で分ける）" do
    user.update!(exempt_from_overtime: true)
    worked(2, actual: 11)
    expect(figures.total_overtime_hours).to eq(3)
  end

  it "集計に入っていない日は、全項目から抜ける" do
    worked(2, actual: 11)
    create(:attendance_record, user:, work_date: Date.new(2026, 3, 3), clock_in: Time.utc(2026, 3, 3, 0))
    expect(figures.total_overtime_hours).to eq(3)
  end

  it "打刻は 1 回だけ読む。day_types を渡せばカレンダーは読まない" do
    worked(2, actual: 8)
    day_types = (Date.new(2026, 3, 1)..Date.new(2026, 3, 31)).index_with { :weekday }
    tables = []
    callback = ->(*, payload) { tables << payload[:sql][/FROM "(\w+)"/, 1] unless payload[:cached] || payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { figures(day_types:) }
    expect(tables.count("attendance_records")).to eq(1)
    expect(tables).not_to include("company_calendars")
  end

  describe "テナント" do
    it "テナントが未設定の文脈から呼んでも計算する" do
      worked(2, actual: 11)
      ActsAsTenant.current_tenant = nil
      expect(figures.total_overtime_hours).to eq(3)
    end

    it "他社が同じ日に登録した法定休日の影響を受けない" do
      other = create(:organization)
      ActsAsTenant.with_tenant(other) { create(:company_calendar, organization: other, date: Date.new(2026, 3, 2), day_type: :legal_holiday) }
      worked(2, actual: 10)
      expect(figures).to have_attributes(total_overtime_hours: 2, overtime_and_holiday_hours: 2)
    end
  end
end
```

- [ ] **落ちることを確かめる**: `bundle exec rspec spec/services/monthly_summaries/period_figures_spec.rb` → `NameError`
- [ ] **実装する**

`app/services/monthly_summaries/period_figures.rb`（全文）

```ruby
# frozen_string_literal: true

module MonthlySummaries
  # コンプライアンス判定（SPEC §8）が使う締め期間の数値（4-3a 設計 §3.3）。
  # 締めの状態によらず、常に現在の打刻から計算する。MonthlyAttendanceSummary の保存値は使わない（同 D2）。
  # 集計に入っていない日（AttendanceRecord.uncounted）は全項目から抜ける。漏れがある期間の値は下限の値。
  # 管理監督者（exempt_from_overtime）はここでは除かない。面接指導の対象には含むため、判定する側で分ける
  class PeriodFigures
    # total_overtime_hours       : 時間外（承認済みの法定休日労働を除く）。月 45h・年 360h・年 720h・年 6 回・月 60h に使う
    # overtime_and_holiday_hours : 時間外 + 法定休日労働（申請の有無によらない）。単月 100h・複数月平均 80h に使う。
    #                              休日労働の基準が違うため、total_overtime_hours に休日労働を足した値とは限らない
    # over_forty_hours           : 週 40h を超えた時間（通達の算定式）。面接指導に使う
    Figures = Data.define(:total_overtime_hours, :overtime_and_holiday_hours, :over_forty_hours)

    # day_types を渡すときは period.week_window の全日を含めること
    def self.call(user:, period:, day_types: nil)
      ActsAsTenant.with_tenant(user.organization) do
        calculate = Calculate.new(user:, period:, day_types:)
        Figures.new(
          total_overtime_hours: calculate.total_overtime_hours,
          overtime_and_holiday_hours: calculate.total_overtime_hours(holiday_basis: :calendar) +
                                      calculate.holiday_work_hours(holiday_basis: :calendar),
          over_forty_hours: Compliance::OverFortyHours.call(total_work_hours: calculate.total_work_hours,
                                                            calendar_days: period.range.count)
        )
      end
    end
  end
end
```

- [ ] **通ることを確かめる**: `bundle exec rspec spec/services/monthly_summaries` → 185 examples, 0 failures
- [ ] **コミット**

```bash
git add app/services/monthly_summaries/period_figures.rb spec/services/monthly_summaries/period_figures_spec.rb
git commit -m "feat(4-3a): 判定に使う締め期間の数値を、打刻から計算する（PeriodFigures）" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 6: 組織設定を読まないことのガード spec

**ファイル:** 新規 `spec/config/compliance_settings_guard_spec.rb`

- [ ] **spec を書く**

`spec/config/compliance_settings_guard_spec.rb`（全文）

```ruby
# frozen_string_literal: true

require "rails_helper"

# 法定値の判定と計算が、テナントの設定を読まないこと（鉄則 5・SPEC §4.15）。
# 静的な検査なので、別名を経由した参照は見つけられない。値そのものは legal_limits_spec が確かめる。
# AttendancePeriod が締め日を読むのは対象外（期間の区切りであり、法定値ではない）
RSpec.describe "コンプライアンス判定と組織設定の分離" do
  forbidden = /OrganizationSetting|organization_setting|\.setting\b|overtime_calc_base/

  def code_without_comments(path)
    source = File.binread(path)
    Prism.parse_comments(source).reverse_each { |c| source[c.location.start_offset...c.location.end_offset] = "" }
    source.force_encoding(Encoding::UTF_8)
  end

  [
    "app/**/compliance/**/*.rb",
    "app/calculators/**/*.rb",
    "app/services/monthly_summaries/calculate.rb",
    "app/services/monthly_summaries/period_figures.rb"
  ].each do |pattern|
    it "#{pattern} は組織設定を参照しない" do
      files = Rails.root.glob(pattern)
      expect(files).not_to be_empty # 対象が 0 件のまま緑にしない
      expect(files.select { code_without_comments(_1).match?(forbidden) }).to be_empty
    end
  end
end
```

- [ ] **通ることを確かめる**: `bundle exec rspec spec/config` → 8 examples, 0 failures
- [ ] **壊して落ちることを確かめる**: `weekly_overtime_calculator.rb` の `Compliance::LegalLimits::WEEKLY_HOURS` を `OrganizationSetting.first.closing_day` に変えると、`app/calculators/**/*.rb` の例が落ちる。戻す
- [ ] **コミット**

```bash
git add spec/config/compliance_settings_guard_spec.rb
git commit -m "test(4-3a): 法定値の判定と計算が組織設定を読まないことを検査する" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 7: 文書

**ファイル:** `docs/SPEC.md`・`docs/LABOR_LAW_REVIEW_NOTES.md`・`docs/ROADMAP.md`

設計 §6 の訂正を、次のスクリプトで当てる。置換元がちょうど 1 か所でなければ止まる。止まったら、その箇所だけ今の文面に合わせる。

- [ ] **スクラッチに保存し、リポジトリの直下で `python3 <保存先>` を 1 回だけ実行する**

```python
import re,subprocess
def load(p): return open(p).read()
def sub(p,*prs):
    s=load(p)
    for a,b in prs:
        assert s.count(a)==1,(p,s.count(a),a[:80]); s=s.replace(a,b)
    open(p,'w').write(s)
SP='docs/SPEC.md'
s=load(SP)
# §4.15 の表から 4 行を外す
for c in ('annual_overtime_limit','annual_overtime_special_limit','multi_month_average_limit','monthly_over45h_limit_count'):
    m=re.findall(r'^\| '+c+r' \|.*\n',s,re.M); assert len(m)==1,c; s=s.replace(m[0],'')
i=s.index('> **法定値は設定にしない（重要）:**'); j=s.index('\n',i)
s=s[:i]+'> **法定値は設定にしない（重要）:** 36 協定の上限と割増判定の基準は**法定値であり、コード内の定数**（`Compliance::LegalLimits`）とする（テナントが 720→800 等に改変できてはならない）。同名の参考閾値の列も置かない（4-3a 設計 D7）。判定と計算のコードが本テーブルを読まないことは、`spec/config/compliance_settings_guard_spec.rb` が検査する。`overtime_calc_base` は表示専用（§8 冒頭）。`daily_batch_hour` 等の運用値や v1 で誰も変えない項目は定数化 or 既定固定で足り、v1 の設定 UI からは絞ってよい（YAGNI）。'+s[j:]
i=s.index('36 協定系 4 カラムは Phase 4-3 で'); j=s.index('設定行の読み取りは **`Organization#setting`',i)
s=s[:i]+s[j:]
# §8.2 の擬似コード
i=s.index('月次（締め提出・確定時にも再検証）:'); j=s.index('退勤時即時（既存 3 段階',i)
s=s[:i]+'''月次（締め提出・確定時にも再検証）: 年度内の各締め期間の値を、締めの状態によらず打刻から計算する（PeriodFigures）
  yearly_total   = Σ total_overtime_hours
  months_over_45 = COUNT(total_overtime_hours > MONTHLY_OVERTIME_HOURS)
  a. yearly_total > ANNUAL_OVERTIME_HOURS(360)         → 管理者アラート
  b. yearly_total > ANNUAL_SPECIAL_OVERTIME_HOURS(720) → 管理者+人事エスカレーション（違法状態）
  c. months_over_45 > MONTHS_OVER_45_PER_YEAR(6)       → 管理者アラート

複数月平均（月次バッチ。年度の境目で区切らない）:
  for n in 2..6: avg = 直近 n ヶ月平均(overtime_and_holiday_hours)
    if avg > MULTI_MONTH_AVERAGE_HOURS(80) → 管理者+人事エスカレーション

'''+s[j:]
open(SP,'w').write(s)
sub(SP,
('| 月残業 80h 超で自動セット |','| 週 40h を超えた時間が月 80h を超えたら自動セット（§8.7 の算定式） |'),
('永久保持で長期参照の基点 |','永久保持で長期参照の基点（§8 の判定は打刻から計算する） |'),
('│   └── leave_days_calculator.rb','│   ├── leave_days_calculator.rb\n│   ├── weekly_overtime_calculator.rb\n│   └── compliance/                # 法定値の定数・面接指導の「週 40h を超えた時間」（§8）'),
('（`AttendanceRecord` はアーカイブで消えうるが本モデルは永久保持）。','（`AttendanceRecord` はアーカイブで消えうるが本モデルは永久保持）。対象は、打刻の保持期間を越える集計とトレンド。§8 の判定は、締めの状態によらず打刻から計算し（`MonthlySummaries::PeriodFigures`）、本モデルの保存値を使わない。未提出・差戻し中の月には保存値がなく、締めた値が現在の記録と違うこともある（§6.6）。'),
('長期は必ずサマリ経由。','長期は必ずサマリ経由（§8 の判定を除く・§4.13）。'),
('§8 の全コンプラ判定（60h・36 協定・産業医面談）は**法定残業（日次の 8h 超 + 週 40h 超・§5.2）基準**で行い、表示用の `overtime_calc_base`（legal/scheduled）には依存しない。36 協定の上限値・割増基準は法定値の**定数**（§4.15）','60h と 36 協定は**法定残業（日次の 8h 超 + 週 40h 超・§5.2）基準**、産業医面談は**週 40h を超えた時間の算定式**（§8.7）で判定する。どれも表示用の `overtime_calc_base`（legal/scheduled）には依存しない。上限値・割増基準は法定値の**定数**（`Compliance::LegalLimits`・§4.15）'),
('  当月累積（法定休日労働を含む） + 本日見込み >= 100h','  当月の overtime_and_holiday_hours + 本日見込み >= MONTHLY_COMBINED_HOURS(100)'),
('`total_overtime_hours`（legal・法定休日除く）と `holiday_work_hours` を別々に保持しているので両系統を算出できる。単一指標で全判定すると 80h 平均・100h を過少評価する。**社労士確認必須**。','''`PeriodFigures` が両系統を別の項目で返す。単一指標で全判定すると 80h 平均・100h を過少評価する。
>
> **法定休日労働の基準は系統ごとに違う（社労士確認 #30）:** 「時間外だけ」の系統では、承認済みの休日出勤だけを休日労働として除く（給与用の保存値と同じ）。「合算」の系統では、会社カレンダーの法定休日の労働を、申請の承認の有無によらず休日労働とする。どちらも判定値が大きくなるほうを採っている。このため、合算の値は `total_overtime_hours` に休日労働を足した値とは限らない。

**v1 の制約:**

- 36 協定の対象期間は会社の年度と一致するものとみなす。起算日が違う会社では、年 360h・720h・6 回の数え方がずれる（社労士確認 #13）
- 条文の「一箇月」は締め期間で近似する。締め日が月末でない会社では、**100h と複数月平均の違反を見落とし得る**（例: 20 日締めで、4/11〜20 と 4/21〜30 に 50h ずつ時間外があると、4 月は 100h でも 50h ずつに分かれる）
- 自社の協定で定めた時間は持たない。比べるのは法定の上限だけで、協定の時間を超えた違反は判定しない
- フレックス勤務者の時間外は日次 8h 超だけを数えるため、**過少になり得る**（社労士確認 #18）
- 集計に入っていない日は値から抜ける。前の期の末尾の漏れも、当期の時間外を少なくし得る（§6.4）
- 無申請の法定休日労働がある月は、時間外だけの判定が過大になり得る。未登録の日曜は法定休日と判定されず、その日の労働は時間外の側で数える（社労士確認 #11）
- 日次の秒の切り捨て（社労士確認 #16）と小数 2 桁の丸め（同 #20）で、ちょうど 100h が 99.94h などになり得る
- 年度終了月を変えると、過去の年度の区切りも変わる
- 他の事業場・出向元での労働と、利用開始前の月の労働は含まない
- 1 年単位の変形労働時間制の上限（36 条 4 項かっこ書）、研究開発業務の適用除外（同 11 項）、有害業務の 1 日 2 時間（同 6 項 1 号）、適用の特例がある事業・業務は判定しない'''),
('とは異なる（§5.2 の週 40h 算出を使う）。80h は','とは異なる。**総労働時間 −（締め期間の総暦日数 ÷ 7）× 40** で計算する（平成 18 年 2 月 24 日 基発第 0224003 号 <https://www.mhlw.go.jp/web/t_doc?dataId=00tb3028&dataType=1&pageNo=1>・`Compliance::OverFortyHours`）。§5.2 の週次時間外とは別の数値で、大小はどちらにもなる。フレックス勤務者も同じ式で計算する。期の途中で入社・退職した社員は、締め期間全体の暦日数を使うため過少になる。80h は'),
)
# LABOR_LAW_REVIEW_NOTES
N='docs/LABOR_LAW_REVIEW_NOTES.md'
s=load(N)
def row(s,n,text):
    m=re.findall(r'^\| '+n+r' \| .*\|$',s,re.M); assert m,n; a=m[0]; assert s.count(a)==1
    return s.replace(a,a[:-2].rstrip()+' '+text+' |')
s=row(s,'3','**【4-3a】** 週 40h 超は「総労働時間 −（計算期間の総暦日数 ÷ 7）× 40」で計算する（平成 18.2.24 基発第 0224003 号 Ⅳ 第 2 の 12 (1) ア）。計算期間は締め期間とする（同通達は算定の期日の例に賃金締切日を挙げる）。この扱いでよいか')
s=row(s,'12','**【4-3a での再判断】** 暫定の値を確定値と混ぜない。漏れた日を除いた値と、出勤から退勤までの拘束時間を足した値の両方で判定し、結果が分かれれば「要確認」とする（判定は 4-3b）。退勤がない日は上限を出せないので常に「要確認」。拘束時間を上限とする見方でよいか')
s=row(s,'13','**【4-3a】** 上の「流用しない設計とする予定」は v1 では変更し、締め期間で近似する。協定の起算日をシステムが持たないため。対象期間も会社の年度とみなす。締め日が月末でない会社では 100h・複数月平均の違反を見落とし得る（SPEC §8.2「v1 の制約」）。この近似で運用してよいか')
s=row(s,'18','**【4-3a】** v1 の判定値は過少になり得る（31 日の月に 11h × 26 日 = 286h なら、総枠を超えるのは 108.86h だが判定値は 78h）。総枠を超えた時間は #3 の算定式と同じ形になる。清算期間が締め期間と違う場合と、1 か月を超える場合の扱いも確認する')
a='`MonthlySummaries::Aggregate` の WORKED_STATUSES'; assert s.count(a)==1; s=s.replace(a,'`AttendanceRecord::WORKED_STATUSES`')
i=s.index('> #30 は Phase 4-3a（無申請'); j=s.index('\n\n',i)+2; s=s[:i]+s[j:]
a='### #31 休憩を取れなかった日にも'; assert s.count(a)==1
s=s.replace(a,'''### #30 申請のない法定休日労働

**状況**: 締めの集計は、承認済みの休日出勤申請があり、かつ会社カレンダーで法定休日の日だけを休日労働とする。申請なしで法定休日に働いた時間は、時間外の側で数える。36 協定の判定では系統ごとに基準を分け、時間外だけの判定（月 45h・年 360h・年 720h・年 6 回・月 60h）は集計と同じ基準、合算の判定（単月 100h・複数月平均 80h）は会社カレンダーだけの基準を使う（SPEC §8.2）。どちらも判定値が大きくなるほうを採っている。

**確認したいこと**:
- (a) 系統ごとに基準を分ける扱いでよいか
- (b) 会社カレンダーでは法定休日でも、事前の振替で休日労働にあたらない日を、どう区別するか
- (c) 保存値と給与用 CSV の 35% 割増の対象時間にも、申請のない法定休日労働を入れるべきか

**関連条文**: 労基法 35 条・36 条 6 項 2 号・3 号・37 条 1 項 <https://laws.e-gov.go.jp/law/322AC0000000049>

'''+a)
a='## 運用メモ'; assert s.count(a)==1
s=s.replace(a,'''### #38 有給 5 日の取得期限の数え方

**状況**: SPEC §8.6 は取得期限を `granted_on` + 365 日としている。平年では、2026-04-01 付与の期限が 2027-04-01 になる。

**現時点の読み方**: 民法 140 条ただし書（午前零時から始まる期間は初日を算入）と 143 条 2 項（起算日に応当する日の前日に満了）を当てはめると、期限は 2027-03-31 である。応当日がない 2 月 29 日付与は、同項ただし書により月の末日とする。基発 1228 第 15 号 第 3 の問 9 も、4 月 1 日から 1 年の終期を 3 月 31 日とする例を示す。短いほうを採るので安全側になる。実装は 4-3e。

**確認したいこと**:
- (a) 39 条 7 項の「基準日から一年以内」に、この読み方を当てはめてよいか
- (b) 前倒し・分割付与の起点と、第二基準日の按分（労基則 24 条の 5）の運用

**関連条文**: 労基法 39 条 7 項 <https://laws.e-gov.go.jp/law/322AC0000000049>、労基則 24 条の 5 <https://laws.e-gov.go.jp/law/322M40000100023>、民法 140 条・143 条 <https://laws.e-gov.go.jp/law/129AC0000000089>、基発 1228 第 15 号 <https://www.mhlw.go.jp/web/t_doc?dataId=00tc3842&dataType=1&pageNo=1>

'''+a)
open(N,'w').write(s)
# ROADMAP
R='docs/ROADMAP.md'
s=load(R)
m=re.findall(r'^- \[ \] \*\*4-3 36 協定.*$',s,re.M); assert len(m)==1
s=s.replace(m[0],m[0]+'''／設計: `docs/superpowers/specs/2026-12-27-phase4-3a-compliance-foundation-design.md`（5 本に分割・§8 に後続への申し送り）
  - [x] **4-3a 判定の土台**（PR #TBD）: 法定値の定数（`Compliance::LegalLimits`）・集計の計算と保存の分離（`MonthlySummaries::Calculate`）・判定の読み口（`PeriodFigures`）・週 40h を超えた時間（`Compliance::OverFortyHours`）・組織設定を読まないことのガード spec。保存値と画面は変わらない
  - [ ] **4-3b 36 協定と 60h の判定**: 集計から漏れた打刻日の扱い・週次/月次バッチ・通知の記録。前提: 「割当隙間日の遡及補正」（別 PR）
  - [ ] **4-3c 退勤時の即時アラート**
  - [ ] **4-3d 産業医面談**: 対象判定・本人への通知・面談の記録
  - [ ] **4-3e 有給 5 日**: 判定と段階通知（4-3b の通知の記録を使う）''')
i=s.index('36 協定系 4 カラムは Phase 4-3 で法定定数モジュールと同一 PR'); j=s.index('\n',i)
s=s[:i]+'36 協定系 4 カラムは追加しない（4-3a 設計 D7。判定は `Compliance::LegalLimits` を使う）'+s[j:]
m=re.findall(r'^- \[ \] \*\*clocked 済 AR への全休承認.*$',s,re.M); assert len(m)==1 and m[0].count('MonthlySummaries::Aggregate::WORKED_STATUSES')==1
s=s.replace(m[0],m[0].replace('MonthlySummaries::Aggregate::WORKED_STATUSES','AttendanceRecord::WORKED_STATUSES'))
a='（進行中・次は 4-3）'; assert s.count(a)==1; s=s.replace(a,'（進行中・4-3a 完了・次は 4-3b）')
a='- [ ] **割当隙間日の遡及補正**:'; assert s.count(a)==1
s=s.replace(a,'- [ ] **割当隙間日の遡及補正**（**4-3b の前に、別の PR で直す**。4-3b の「要確認」を消す手段になる）:')
a='⑤勤務パターンが未割当のまま打刻した日は、後から割り当てても計算されず、直す手段がない（`work_pattern_id` は出勤のときにだけ書く）'; assert s.count(a)==1
s=s.replace(a,a+'→「割当隙間日の遡及補正」で扱う')
a='より 1 日遅くないかも確かめる'; assert s.count(a)==1
s=s.replace(a,a+'（読み方は社労士確認 #38）')
a='- [ ] **代休 LeaveBalance の繰越除外**'; assert s.count(a)==1
s=s.replace(a,'- [ ] **申請のない法定休日労働が、保存値と CSV の 35% 対象時間に入らない**（4-3a 設計 D8）: 今は時間外の側で数える。4-3a では判定の合算だけを直した。給与に影響するため、社労士確認 #30 の回答を待って決める\n'+a)
open(R,'w').write(s)
print(subprocess.run('ruby scripts/regen_spec_index.rb; git diff --stat -- docs',shell=True,capture_output=True,text=True).stdout)
```

- [ ] **古い参照が残っていないことを確かめる**: `grep -rnE "Aggregate(::| の |` の )WORKED_STATUSES|WEEKLY_LEGAL_HOURS" docs/*.md CLAUDE.md .claude/agents .claude/skills` → 完了済みの項目（ROADMAP「重複 LR の撤回で…」）だけが残ってよい
- [ ] **差分を読む**: §4.15 の表から参考閾値の 4 行だけが消えたこと、社労士確認の最大番号が #38 で重複がないこと（`grep -n "^### #"` と冒頭の表の両方）、冒頭の索引の行番号が合うこと
- [ ] **`/legal-citation-audit`**: 新しく書いた条文・通達の引用を照合する
- [ ] **コミット**

```bash
git add docs
git commit -m "docs(4-3a): 判定に使う値の出どころ・算定式・v1 の制約を記す" -m "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>"
```

---

### Task 8: 全体の検証

- [ ] `bundle exec rspec` → 1685 examples, 0 failures, 1 pending
- [ ] rubocop（共通の制約のコマンド）→ 17 files, no offenses
- [ ] `bin/brakeman --no-pager` → 警告 0
- [ ] **わざと壊す確認**: 1 か所ずつ変え、`spec/calculators spec/config` と `spec/services/monthly_summaries/` の spec が落ちることを確かめて戻す

| ファイル | 変更 |
|---|---|
| `calculate.rb` | `day_types.fetch(record.work_date)` → `day_types[record.work_date]` |
| 〃 | `day_types.fetch(_1) == :weekday` → `day_types[_1] == :weekday` |
| 〃 | `(holiday_basis == :calendar \|\| record.is_holiday_work)` → `record.is_holiday_work` ／ `true` |
| 〃 | `legal_holiday && (` → `true && (` |
| 〃 | `weekly_overtime_hours` の `weekly_day` へ `holiday_basis:` を渡さない |
| 〃 | `reject { holiday_work?(_1, holiday_basis) }` → `:approved` に固定 |
| 〃 | `work_date: @period.week_window` → `@period.range` |
| 〃 | `in_period` の `@period.range.cover?(…)` → `true` |
| `period_figures.rb` | `:calendar` の指定を 1 つずつ外す ／ `with_tenant` を外す ／ `period.range.count` → `30` |
| `aggregate.rb` | `day_types: @day_types` → `nil` |
| `over_forty_hours.rb` | `* calendar_days / 7` → `* (calendar_days / 7)` |
| `legal_limits.rb` | `BigDecimal("60")` → `BigDecimal("61")` |
| `attendance_record.rb` | `counted_in_summary` から `where(status: …)` を外す |

計画の作成時には、この表のすべてが検出された。

## マージ前のレビュー

実際の diff から導き直す。想定する面は次のとおり。

- `labor-law-compliance-reviewer`: `app/calculators`・`Compliance`・36 協定・週 40h 超。`/legal-citation-audit` も通す
- `tenant-isolation-reviewer`: `app/models` の変更と、`PeriodFigures`・`Calculate` の `with_tenant`
- `approval-engine-reviewer`: 締めの照合（`CheckOutdated`・`Finalize`）が使う計算の移設
- レビュアーは読み取り専用。画面は変わらないので、ブラウザでの確認は要らない

「規則を変えるとき」の 3 つ（docs/DEVELOPMENT_WORKFLOW.md）は、保存値と画面の規則を変えないため対象外とする。判定の規則は 4-3b で決める。

## 実行後

PR を作り、ROADMAP の `#TBD` を PR 番号に置き換える。マージはユーザーの承認を得てから行う（squash）。
