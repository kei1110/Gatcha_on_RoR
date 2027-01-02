# frozen_string_literal: true

require "rails_helper"

# 事例の番号は docs/superpowers/specs/2027-01-02-unrequested-holiday-csv-warning-design.md §6
RSpec.describe MonthlySummaries::UnrequestedHolidays do
  include_context "残業の記録"

  before { %w[2026-07-12 2026-07-26].each { legal_holiday(_1) } }

  def close(year_month, who: user, **attrs) = create(:monthly_attendance_summary, user: who, year_month:, status: :submitted, **attrs)
  def weekdays(range, month: 7, **attrs) = range.each { work(Date.new(2026, month, _1), **attrs) }

  # [当期の日, 前の期の日, 総残業に入る時間, 60 時間を超える分に入る時間]。該当しなければ nil
  def found(year_month = "2026-07")
    summary = MonthlyAttendanceSummary.find_by(user:, year_month:) || close(year_month)
    row = described_class.call(summaries: [ summary ])[summary.id]
    row && [ row.own_days, row.previous_days ].map { |days| days.to_h { |date, hours| [ date.strftime("%-m/%-d"), hours.to_f ] } } +
           [ row.overtime_hours.to_f, row.overtime_hours_over_60.to_f ]
  end

  describe "当期の側" do
    it "平日 5 日と法定休日 8 時間なら、8 時間が総残業に入る（#1）" do
      weekdays(13..17)
      work("2026-07-12")
      expect(found).to eq([ { "7/12" => 8.0 }, {}, 8.0, 0.0 ])
    end

    it "10 時間なら、10 時間が総残業に入る（#2）" do
      weekdays(13..17)
      work("2026-07-12", hours: 10)
      expect(found).to eq([ { "7/12" => 10.0 }, {}, 10.0, 0.0 ])
    end

    it "その日だけなら、総残業には入らないが示す（#3）" do
      work("2026-07-12")
      expect(found).to eq([ { "7/12" => 8.0 }, {}, 0.0, 0.0 ])
    end

    it "承認済みの休日出勤は示さない（#4）" do
      weekdays(13..17)
      work("2026-07-12", is_holiday_work: true)
      expect(found).to be_nil
    end

    it "承認済みの日と申請のない日があれば、申請のない日だけを示し、その分の時間だけを返す" do
      work("2026-07-12", hours: 9)
      work("2026-07-26", hours: 10, is_holiday_work: true)
      expect(found).to eq([ { "7/12" => 9.0 }, {}, 1.0, 0.0 ])
    end

    it "フレックスでは、1 日 8 時間を超えた分だけが総残業に入る（#12・#13）" do
      weekdays(13..17, work_pattern: flex)
      record = work("2026-07-12", work_pattern: flex)
      expect(found).to eq([ { "7/12" => 8.0 }, {}, 0.0, 0.0 ])
      record.destroy!
      work("2026-07-12", hours: 10, work_pattern: flex)
      expect(found).to eq([ { "7/12" => 10.0 }, {}, 2.0, 0.0 ])
    end

    it "所定の休憩を引いて 0 時間でも示す（#14）" do
      work("2026-07-12", hours: -0.5)
      expect(found).to eq([ { "7/12" => 0.0 }, {}, 0.0, 0.0 ])
    end

    it "退勤忘れと、出勤のあとで全休になった日は示さない（#15・#16）" do
      record = work("2026-07-12", out: false)
      expect(found).to be_nil
      record.update_columns(status: AttendanceRecord.statuses[:on_leave], actual_work_hours: 8)
      expect(found).to be_nil
    end

    it "夜勤は、勤務日が法定休日のときだけ示す（#17・#18）" do
      night = create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true)
      %w[2026-07-11 2026-07-12].each do |date|
        clock_in = ActiveSupport::TimeZone[org.time_zone].parse("#{date} 22:00")
        record = create(:attendance_record, user:, work_date: date, work_pattern: night, clock_in:, clock_out: clock_in + 9.hours, status: :clocked_out)
        Clockings::Recalculate.call(record:)
      end
      expect(found).to eq([ { "7/12" => 8.0 }, {}, 0.0, 0.0 ])
    end

    it "登録のない日曜は示さない（#22）" do
      weekdays(19..24)
      expect(found).to be_nil
    end

    it "締めたあとで法定休日に変えた日は、いまのカレンダーで示す（#23）" do
      work("2026-07-19")
      close("2026-07")
      legal_holiday("2026-07-19")
      expect(found.first).to eq("7/19" => 8.0)
    end

    it "平日に変えた日は示さない（#21・#35）" do
      work("2026-07-12")
      CompanyCalendar.find_by!(date: "2026-07-12").update!(day_type: :weekday)
      expect(found).to be_nil
    end

    it "60 時間を超える分にも入っていれば、その時間も返す（#31）" do
      weekdays(13..17, hours: 19)
      work("2026-07-12", hours: 10)
      expect(found).to eq([ { "7/12" => 10.0 }, {}, 10.0, 5.0 ])
    end
  end

  describe "締め日をまたぐ週" do
    it "両方の期で示し、総残業に入るのは翌期だけ（#7）" do
      last_week_of_july
      expect(found).to eq([ { "7/26" => 8.0 }, {}, 0.0, 0.0 ])
      expect(found("2026-08")).to eq([ {}, { "7/26" => 8.0 }, 8.0, 0.0 ])
    end

    it "一部だけが翌期の総残業に入るなら、その時間を返す（#7b）。7 月の締めの行がなくても示す（#28）" do
      weekdays(26..30)
      work("2026-07-31", hours: 4)
      expect(found("2026-08")).to eq([ {}, { "7/26" => 8.0 }, 4.0, 0.0 ])
    end

    it "1 日 8 時間を超えた分は前の期に付くので、翌期の時間には入れない" do
      weekdays(27..31)
      work("2026-07-26", hours: 10)
      expect(found).to eq([ { "7/26" => 10.0 }, {}, 2.0, 0.0 ])
      expect(found("2026-08")).to eq([ {}, { "7/26" => 10.0 }, 8.0, 0.0 ])
    end

    it "離れた期の締めを一度に渡しても、期ごとの結果は変わらない" do
      last_week_of_july
      rows = %w[2026-07 2026-08 2026-10].map { close(_1) }
      result = described_class.call(summaries: rows)
      expect(result.keys).to eq(rows.first(2).map(&:id))
      rows.first(2).each { |row| expect(described_class.call(summaries: [ row ])).to eq(result.slice(row.id)) }
      expect(result.values.map(&:overtime_hours)).to eq([ 0, 8 ])
    end

    it "週 40 時間を超えなければ、翌期では示さない（#8）" do
      weekdays(26..30)
      weekdays(3..8, month: 8) # ほかの週の超過では示さない
      expect(found.first).to eq("7/26" => 8.0)
      expect(found("2026-08")).to be_nil
    end

    it "週 40 時間を超えていても、フレックスの日と 0 時間の日は、翌期では示さない" do
      weekdays(27..31, hours: 9)
      work("2026-08-01")
      record = work("2026-07-26", work_pattern: flex)
      expect(found("2026-08")).to be_nil
      record.destroy!
      work("2026-07-26", hours: -0.5)
      expect(found("2026-08")).to be_nil
    end

    it "前の期に 2 日あれば、翌期の総残業に入る日だけを示す" do
      legal_holiday("2026-07-27")
      work("2026-07-26")
      work("2026-07-27", hours: -0.5)
      weekdays(28..31, hours: 9)
      work("2026-08-01")
      expect(found("2026-08").second).to eq("7/26" => 8.0)
    end

    it "前の期と当期の両方にあれば、合わせた時間を返す（#32）" do
      legal_holiday("2026-08-09")
      last_week_of_july
      weekdays(9..14, month: 8)
      expect(found("2026-08")).to eq([ { "8/9" => 8.0 }, { "7/26" => 8.0 }, 16.0, 0.0 ])
    end

    it "締め日が月末でなくても、期の境で分ける（#33）" do
      org.setting.update!(closing_day: 20)
      legal_holiday("2026-07-19")
      weekdays(19..24)
      expect(found).to eq([ { "7/19" => 8.0 }, {}, 0.0, 0.0 ])
      expect(found("2026-08")).to eq([ {}, { "7/19" => 8.0 }, 8.0, 0.0 ])
    end
  end

  # 1 日だけが休日労働にあたるときに、総残業・60 時間を超える分と重なる時間。その日だけを承認済みにして計算した値との差と同じになる
  describe "該当する日が 2 日以上あるとき" do
    def by_day(year_month = "2026-07")
      summary = MonthlyAttendanceSummary.find_by(user:, year_month:) || close(year_month)
      row = described_class.call(summaries: [ summary ])[summary.id]
      result = row.by_day.map { |date, *hours| [ date.strftime("%-m/%-d"), *hours.map(&:to_f) ] }
      expect(result).to eq(row.by_day.map { |date, *| [ date.strftime("%-m/%-d"), *approved_difference(summary, date) ] })
      [ row.overtime_hours.to_f, row.overtime_hours_over_60.to_f, result ]
    end

    def approved_difference(summary, date)
      hours = -> { MonthlySummaries::Calculate.call(user:, period: summary.period).values_at(:total_overtime_hours, :overtime_hours_over_60) }
      record = AttendanceRecord.find_by!(user:, work_date: date)
      before = hours.call
      record.update_columns(is_holiday_work: true)
      before.zip(hours.call).map { |all, rest| (all - rest).to_f }
    ensure
      record.update_columns(is_holiday_work: false)
    end

    it "別の週なら、総残業に入っている日の分だけが重なる（#36）" do
      weekdays(12..17)
      weekdays(26..30)
      expect(by_day).to eq([ 8.0, 0.0, [ [ "7/12", 8.0, 0.0 ], [ "7/26", 0.0, 0.0 ] ] ])
    end

    it "同じ週なら、日ごとの時間の和は合計と一致しないことがある（#37）" do
      legal_holiday("2026-07-15")
      weekdays(12..16)
      work("2026-07-17", hours: 4)
      expect(by_day).to eq([ 4.0, 0.0, [ [ "7/12", 4.0, 0.0 ], [ "7/15", 4.0, 0.0 ] ] ])
    end

    it "60 時間を超える分と重なる時間も、日ごとに返す（#38）" do
      legal_holiday("2026-07-19")
      work("2026-07-12", hours: 10)
      weekdays(13..17, hours: 19)
      weekdays(19..24)
      expect(by_day).to eq([ 18.0, 13.0, [ [ "7/12", 10.0, 10.0 ], [ "7/19", 8.0, 8.0 ] ] ])
    end

    it "前の期の日と当期の日があれば、日付の順に返す" do
      legal_holiday("2026-08-09")
      last_week_of_july
      weekdays(9..13, month: 8)
      expect(by_day("2026-08")).to eq([ 8.0, 0.0, [ [ "7/26", 8.0, 0.0 ], [ "8/9", 0.0, 0.0 ] ] ])
    end

    it "1 日だけなら空" do
      weekdays(12..17)
      expect(by_day).to eq([ 8.0, 0.0, [] ])
    end
  end

  it "いま管理監督者として登録されている人は示さない（#19・#34）。退職した人は示す（#27）" do
    work("2026-07-12")
    user.update!(active: false)
    expect(found).to be_present
    user.update!(exempt_from_overtime: true)
    expect(found).to be_nil
  end

  it "締めた値も勤怠も変えない" do
    work("2026-07-12")
    summary = close("2026-07", total_overtime_hours: 3)
    expect { described_class.call(summaries: [ summary ]) }
      .not_to change { [ summary.reload.attributes, AttendanceRecord.order(:id).map(&:attributes) ] }
  end

  it "問い合わせの数は、人数によらない" do
    summaries = Array.new(4) do
      who = create(:user)
      create(:attendance_record, :done, user: who, work_date: "2026-07-12", clock_in: Time.utc(2026, 7, 12, 0), work_pattern: pattern)
        .then { |record| Clockings::Recalculate.call(record:) }
      close("2026-07", who:)
    end
    count = lambda do |rows|
      rows = MonthlyAttendanceSummary.where(id: rows.map(&:id)).includes(:user, organization: :organization_setting).to_a
      queries = 0
      counter = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { expect(described_class.call(summaries: rows).size).to eq(rows.size) }
      queries
    end
    expect(count[summaries]).to eq(count[summaries.first(1)])
  end

  describe "組織" do
    let(:summary) { close("2026-07") }

    it "締めと違う組織の文脈や、文脈なしでは止まる" do
      summary
      other = ActsAsTenant.without_tenant { create(:organization) }
      ActsAsTenant.with_tenant(other) { expect { described_class.call(summaries: [ summary ]) }.to raise_error(ArgumentError) }
      ActsAsTenant.without_tenant { expect { described_class.call(summaries: [ summary ]) }.to raise_error(ActsAsTenant::Errors::NoTenantSet) }
    end

    it "ほかの組織の締めが混ざっていれば止まる" do
      other = ActsAsTenant.without_tenant { create(:organization) }
      foreign = ActsAsTenant.with_tenant(other) { create(:monthly_attendance_summary, user: create(:user), year_month: "2026-07") }
      expect { described_class.call(summaries: [ summary, foreign ]) }.to raise_error(ArgumentError)
    end

    it "ほかの組織の会社カレンダーは使わない" do
      other = ActsAsTenant.without_tenant { create(:organization) }
      ActsAsTenant.with_tenant(other) { create(:company_calendar, date: "2026-07-19", day_type: :legal_holiday) }
      work("2026-07-19")
      expect(found).to be_nil
    end
  end
end
