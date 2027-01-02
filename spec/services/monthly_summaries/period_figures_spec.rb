# frozen_string_literal: true

require "rails_helper"

# 期間は 2026-03（31 日・3/1 が日曜）。週 40h の総枠は 31 × 40 ÷ 7 = 177.142…h
RSpec.describe MonthlySummaries::PeriodFigures do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:period) { AttendancePeriod.new(organization: org, year_month: "2026-03") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def figures(period: self.period, records: AttendanceRecord.where(user:).where.not(clock_in: nil).includes(:work_pattern).to_a, **)
    day_types = CompanyCalendarResolver.new(organization: org).day_types(period.week_window.first, period.week_window.last)
    described_class.call(user:, period:, records:, day_types:, **)
  end

  # 集計に入った日だけの、この期に付く時間（時間外だけ・合算）
  def counted(...) = figures(...).counted.then { [ _1.overtime.hours, _1.combined.hours ] }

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
    expect(counted).to eq([ 3, 3 ])
    expect(figures.over_forty_hours).to eq(0)

    worked(3, actual: 10) # 締めた後に増えた打刻も入る
    expect(counted).to eq([ 5, 5 ])
  end

  it "承認済みの法定休日労働は、時間外には入らず、合算に入る" do
    legal_holiday(1)
    worked(1, actual: 10, is_holiday_work: true)
    worked(2, actual: 9)
    expect(counted).to eq([ 1, 11 ])
  end

  # 設計 D8 の例。休日労働を足すだけの実装では 2 になる
  it "申請のない法定休日労働も合算に全部入り、時間外は保存値と同じ基準のまま" do
    legal_holiday(1)
    worked(1, actual: 10, is_holiday_work: false)
    (2..5).each { worked(_1, actual: 8) }
    expect(counted).to eq([ 2, 10 ])
    expect(counted.first).to eq(MonthlySummaries::Aggregate.call(user:, period:).total_overtime_hours)
  end

  # 5/31（日・法定休日・申請なし）10h + 6/1〜6/5 各 8h = 50h。土曜の 6/6 は 6 月期
  # 時間外だけ: 50 − 40 − 日次 2 = 8h が 6 月期に付く。合算: 5/31 は 5 月期の休日労働なので、6 月期は 0h
  it "期をまたぐ週では、合算が時間外だけの値より小さくなることがある" do
    create(:company_calendar, date: Date.new(2026, 5, 31), day_type: :legal_holiday)
    worked(31, month: 5, actual: 10, is_holiday_work: false)
    (1..5).each { worked(_1, month: 6, actual: 8) }
    may, june = %w[2026-05 2026-06].map { counted(period: AttendancePeriod.new(organization: org, year_month: _1)) }
    expect(june).to eq([ 8, 0 ])
    expect(may).to eq([ 2, 10 ])
  end

  # 11h × 26 日 = 286h。286 − 177.142… = 108.857…。給与用の値は日次だけで 3 × 26 = 78h のまま（社労士確認 #18）
  it "フレックスの社員の時間外は、総枠を超えた時間で数える。給与用の値は変わらない" do
    flex = create(:work_pattern, organization: org, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
    (1..26).each { worked(_1, actual: 11, work_pattern: flex) }
    expect(counted.map { _1.round(2) }).to eq([ BigDecimal("108.86") ] * 2)
    expect(MonthlySummaries::Calculate.call(user:, period:)[:total_overtime_hours]).to eq(78)
    expect(figures.over_forty_hours.round(2)).to eq(BigDecimal("108.86"))
  end

  it "管理監督者も除かない（判定する側で分ける）" do
    user.update!(exempt_from_overtime: true)
    worked(2, actual: 11)
    expect(counted).to eq([ 3, 3 ])
  end

  it "集計に入っていない日は、確定値と面接指導の時間から抜ける" do
    worked(2, actual: 11)
    missing = create(:attendance_record, user:, work_date: Date.new(2026, 3, 3), clock_in: Time.utc(2026, 3, 3, 0))
    expect(counted).to eq([ 3, 3 ])
    expect(figures).to have_attributes(uncounted: [ missing ], unknown: true)
  end

  it "渡された記録とカレンダーだけで計算し、問い合わせをしない" do
    worked(2, actual: 8)
    records = AttendanceRecord.where(user:).includes(:work_pattern).to_a
    day_types = period.week_window.index_with { :weekday }
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { described_class.call(user:, period:, records:, day_types:) }
    expect(queries).to be_empty
  end

  describe "テナント" do
    it "文脈がなければ NoTenantSet" do
      [ user, period.range ] # 文脈のない中で作ると、そちらで先に落ちる
      default = ActsAsTenant.test_tenant
      ActsAsTenant.test_tenant = nil # 残すと、文脈なしのときの代わりに使われる
      ActsAsTenant.with_tenant(nil) do
        expect { described_class.call(user:, period:, records: [], day_types: {}) }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
      end
    ensure
      ActsAsTenant.test_tenant = default
    end

    it "別の組織の文脈から呼ぶと、値を返さずに止まる" do
      worked(2, actual: 11)
      records = AttendanceRecord.where(user:).includes(:work_pattern).to_a
      day_types = period.week_window.index_with { :weekday }
      ActsAsTenant.with_tenant(create(:organization)) do
        expect { described_class.call(user:, period:, records:, day_types:) }.to raise_error(ArgumentError, /with_tenant/)
      end
    end

    it "ほかの社員の記録が混ざっていれば、値を返さずに止まる" do
      record = create(:attendance_record, :done, user: create(:user), work_date: Date.new(2026, 3, 2), actual_work_hours: 8,
                      legal_overtime_hours: 0, deep_night_hours: 0)
      expect { figures(records: [ record ]) }.to raise_error(ArgumentError, /別の社員/)
      # 退勤のない記録は計算に渡らないので、受け取ったところで止める
      open = create(:attendance_record, user: create(:user), work_date: Date.new(2026, 3, 3), clock_in: Time.utc(2026, 3, 3))
      expect { figures(records: [ open ]) }.to raise_error(ArgumentError, /別の社員/)
    end
  end
end
