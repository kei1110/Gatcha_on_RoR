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

  def worked(day, month: 3, actual:, legal_ot: [ actual - 8, 0 ].max, **attrs)
    create(:attendance_record, :done, user:, work_date: Date.new(2026, month, day), clock_in: Time.utc(2026, month, day, 0),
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

  # 5/31（日・法定休日・申請なし）10h + 6/1〜6/5 各 8h = 50h。土曜の 6/6 は 6 月期
  # 時間外だけ: 50 − 40 − 日次 2 = 8h が 6 月期に付く。合算: 5/31 は 5 月期の休日労働なので、6 月期は 0h
  it "期をまたぐ週では、合算が時間外だけの値より小さくなることがある" do
    create(:company_calendar, date: Date.new(2026, 5, 31), day_type: :legal_holiday)
    worked(31, month: 5, actual: 10, is_holiday_work: false)
    (1..5).each { worked(_1, month: 6, actual: 8) }
    may, june = %w[2026-05 2026-06].map { described_class.call(user:, period: AttendancePeriod.new(organization: org, year_month: _1)) }
    expect(june).to have_attributes(total_overtime_hours: 8, overtime_and_holiday_hours: 0)
    expect(may).to have_attributes(total_overtime_hours: 2, overtime_and_holiday_hours: 10)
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
      default = ActsAsTenant.test_tenant
      begin
        ActsAsTenant.test_tenant = nil # 残すと、文脈なしのときの代わりに使われる
        ActsAsTenant.with_tenant(nil) { expect(figures.total_overtime_hours).to eq(3) }
      ensure
        ActsAsTenant.test_tenant = default
      end
    end

    it "別の組織の文脈から呼んでも、社員の組織の打刻から計算する" do
      worked(2, actual: 11)
      ActsAsTenant.with_tenant(create(:organization)) { expect(figures.total_overtime_hours).to eq(3) }
    end

    it "他社が同じ日に登録した法定休日の影響を受けない" do
      other = create(:organization)
      ActsAsTenant.with_tenant(other) { create(:company_calendar, organization: other, date: Date.new(2026, 3, 2), day_type: :legal_holiday) }
      worked(2, actual: 10)
      ActsAsTenant.with_tenant(other) { expect(figures).to have_attributes(total_overtime_hours: 2, overtime_and_holiday_hours: 2) }
    end
  end
end
