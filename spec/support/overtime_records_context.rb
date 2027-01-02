# frozen_string_literal: true

# 残業の上限の事例（4-3b 設計 §6）の打刻を作る。月末締め・3 月決算・所定 8 時間・休憩 60 分
RSpec.shared_context "残業の記録" do
  let(:org) { create(:organization, fiscal_year_end_month: 3) }
  let(:user) { create(:user) }
  let(:pattern) { create(:work_pattern) }
  let(:flex) { create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def dates(year_month, days: 1..7) = Date.strptime(year_month, "%Y-%m").all_month.select { days.cover?(_1.cwday) }

  # 休憩 60 分を含めて打刻し、本番と同じ計算を通す
  def work(date, hours: 8, work_pattern: pattern, out: true, **attrs)
    clock_in = ActiveSupport::TimeZone[org.time_zone].parse("#{date} 09:00")
    record = create(:attendance_record, user:, work_date: date, work_pattern:, clock_in:,
                    clock_out: (clock_in + hours.hours + 1.hour if out), status: out ? :clocked_out : :working, **attrs)
    Clockings::Recalculate.call(record:) if out && work_pattern
    record
  end

  # 平日に 8h ずつ、合計 overtime 時間の残業を割り振る。打刻は分単位なので、端数は 1 日目に寄せる
  def month(year_month, overtime, days: 15)
    each, rest = (overtime.to_d / days).floor.then { [ _1, overtime.to_d - _1 * days ] }
    rows = dates(year_month, days: 1..5).first(days).each_with_index.map do |date, i|
      extra = each + (i.zero? ? rest : 0)
      clock_in = date.to_time(:utc)
      { organization_id: org.id, user_id: user.id, work_date: date, clock_in:, clock_out: clock_in + 9.hours + (extra * 60).round.minutes,
        status: 1, work_pattern_id: pattern.id, actual_work_hours: 8 + extra, legal_overtime_hours: extra, deep_night_hours: 0 }
    end
    AttendanceRecord.insert_all!(rows)
  end

  def months(first, count, overtime) = count.times { |i| month((Date.strptime(first, "%Y-%m") >> i).strftime("%Y-%m"), overtime) }
  def last_week_of_july = (26..31).each { work(Date.new(2026, 7, _1)) } # 7/26 は日曜。土曜は 8/1
  def legal_holiday(date) = create(:company_calendar, date:, day_type: :legal_holiday)
end
