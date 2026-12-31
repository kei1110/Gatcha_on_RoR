# frozen_string_literal: true

require "rails_helper"

# 前の期の漏れで、次の期の週 40h 超が少なくなるおそれのある日（SPEC §6.4）。値はすべて打刻から計算する。
# 基本: 週は 7/26（日）〜8/1（土）。7/27（月）〜30（木）各 8h
RSpec.describe MonthlySummaries::PreviousPeriodGaps do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:pattern) { create(:work_pattern, organization: org) }
  let(:closing_day) { 31 }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day:) }

  def date(day) = Date.parse("2026-#{day}")
  def record(day, who: user) = AttendanceRecord.find_by(user: who, work_date: date(day))
  def summary(month = "08", who: user) = MonthlyAttendanceSummary.find_or_create_by!(user: who, year_month: "2026-#{month}")
  def shown(month = "08") = described_class.call(summaries: [ summary(month) ]).fetch(summary(month).id, []).map { _1.work_date.strftime("%m-%d") }
  def overtime(month = "08") = summary(month).current_overtime_hours

  # hours が nil なら退勤が未入力
  def work(day, hours, who: user, work_pattern: pattern, **attrs)
    clock_in = ActiveSupport::TimeZone[org.time_zone].local(2026, date(day).month, date(day).day, 9)
    r = AttendanceRecord.find_or_initialize_by(user: who, work_date: date(day))
    r.update!(work_pattern:, status: hours ? :clocked_out : :working, clock_in:, clock_out: hours && clock_in + (hours + 1).hours, **attrs)
    hours && work_pattern ? Clockings::Recalculate.call(record: r) : Clockings::Recalculate.clear(record: r)
  end

  def weekdays(hours = 8, **) = %w[07-27 07-28 07-29 07-30].each { work(_1, hours, **) }

  # 表示と、漏れを fix 時間で埋めたときの 8 月の時間外の増減を並べて確かめる
  def expect_gap(days, before:, after:, fix: 8, month: "08", fill: days, **)
    expect(shown(month)).to eq(days)
    expect(overtime(month)).to eq(before)
    fill.each { work(_1, fix, **) }
    expect(overtime(month)).to eq(after)
    expect(shown(month)).to be_empty
  end

  describe "週 40h を超え得るとき" do
    it "1. 土曜も 8h 働いた" do
      weekdays
      work("07-31", nil)
      work("08-01", 8)
      expect_gap(%w[07-31], before: 0, after: 8)
    end

    it "3. 土曜は 4h" do
      weekdays
      work("07-31", nil)
      work("08-01", 4)
      expect_gap(%w[07-31], before: 0, after: 4)
    end

    it "4・6. 10h の日があっても、8h を超えた分は二重に数えない" do
      weekdays(10)
      work("07-31", nil)
      work("08-01", 8)
      expect_gap(%w[07-31], before: 0, after: 8, fix: 10)
    end

    it "8. 2 日が漏れ" do
      weekdays
      work("07-30", nil)
      work("07-31", nil)
      work("08-01", 8)
      expect_gap(%w[07-30 07-31], before: 0, after: 8)
    end

    it "9. 当期の側も漏れていれば、前の期の日だけを示す" do
      weekdays
      work("07-31", nil)
      work("08-01", nil)
      expect_gap(%w[07-31], before: 0, after: 8, fill: %w[07-31 08-01])
    end

    it "13・14. 勤務パターンが未割当の日と、計算できていない日" do
      weekdays
      work("07-31", 8, work_pattern: nil)
      work("08-01", 8)
      expect(shown).to eq(%w[07-31])
      record("07-31").update!(work_pattern: pattern)
      expect_gap(%w[07-31], before: 0, after: 8)
    end

    it "17. 午前半休の日" do
      weekdays
      work("07-31", nil, status: :morning_half)
      work("08-01", 8)
      expect(shown).to eq(%w[07-31])
    end

    it "20. 休日出勤の承認がない法定休日の出勤は、集計でも週 40h に数えるので示す" do
      create(:company_calendar, organization: org, date: date("07-26"), day_type: :legal_holiday)
      weekdays
      work("07-31", 8)
      work("07-26", nil)
      expect_gap(%w[07-26], before: 0, after: 8)
    end

    context "20 日締め" do
      let(:closing_day) { 20 }

      it "15. 8/20（木）が漏れ、8/22（土）まで勤務" do
        %w[08-17 08-18 08-19 08-21 08-22].each { work(_1, 8) }
        work("08-20", nil)
        expect_gap(%w[08-20], before: 0, after: 8, month: "09")
      end
    end
  end

  describe "値が変わらないとき（示さない）" do
    it "2. 週 5 日。8 月の後ろの週に週 40h 超があっても混ぜない" do
      weekdays
      work("07-31", nil)
      %w[08-03 08-04 08-05 08-06 08-07 08-08].each { work(_1, 8) }
      expect_gap([], before: 8, after: 8, fill: %w[07-31])
    end

    it "7. 月〜木が 6h なら、足しても 40h に届かない" do
      weekdays(6)
      work("07-31", nil)
      work("08-01", 8)
      expect_gap([], before: 0, after: 0, fill: %w[07-31])
    end

    it "10. 前の週の漏れ" do
      weekdays
      work("07-24", nil)
      work("07-31", 8)
      work("08-01", 8)
      expect_gap([], before: 8, after: 8, fill: %w[07-24])
    end

    it "11. フレックスの日" do
      flex = create(:work_pattern, organization: org, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
      weekdays(work_pattern: flex)
      work("07-31", nil, work_pattern: flex)
      work("08-01", 8, work_pattern: flex)
      expect_gap([], before: 0, after: 0, fill: %w[07-31], work_pattern: flex)
    end

    it "11 の続き. フレックスの日だけが漏れ、ほかの日だけで 40h を超えている" do
      flex = create(:work_pattern, organization: org, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
      weekdays
      work("07-31", 8)
      work("08-01", 8)
      work("07-26", nil, work_pattern: flex)
      expect_gap([], before: 8, after: 8, fill: %w[07-26], work_pattern: flex)
    end

    it "打刻のない午後半休は、入っていない日として見込まない" do
      weekdays
      record("07-28").destroy!
      create(:attendance_record, user:, work_date: date("07-28"), clock_in: nil, status: :afternoon_half)
      work("07-31", nil)
      work("08-01", 8)
      expect_gap([], before: 0, after: 0, fill: %w[07-31])
    end

    it "12. 休日出勤として記録された法定休日の出勤（ほかの日だけで 40h を超えていても示さない）" do
      create(:company_calendar, organization: org, date: date("07-26"), day_type: :legal_holiday)
      weekdays
      work("07-31", 8)
      work("08-01", 8)
      work("07-26", nil, is_holiday_work: true)
      expect_gap([], before: 8, after: 8, fill: %w[07-26], is_holiday_work: true)
    end

    it "16. 期初日が日曜（11 月）" do
      %w[10-26 10-27 10-28 10-29 10-30].each { work(_1, 8) }
      work("10-31", nil)
      work("11-02", 8)
      expect_gap([], before: 0, after: 0, month: "11", fill: %w[10-31])
    end

    it "18. 出勤のあとで全休が承認された日と、19. 欠勤のある週" do
      weekdays
      work("08-01", 8)
      work("07-31", nil)
      record("07-31").update!(status: :on_leave, leave_type: create(:leave_type, organization: org))
      expect(shown).to be_empty
      record("07-31").update!(status: :working, leave_type: nil)
      expect(shown).to eq(%w[07-31])
      record("07-28").destroy!
      create(:attendance_record, user:, work_date: date("07-28"), clock_in: nil, status: :absent, absence_reason: :unauthorized)
      expect(shown).to be_empty
    end
  end

  it "まとめて渡しても、人と月を取り違えない" do
    other = create(:user, organization: org)
    [ user, other ].each { |who| weekdays(who:); work("08-01", 8, who:) }
    work("07-31", nil)
    work("07-31", 8, who: other)
    work("08-31", 8, who: other) # 9/5（土）までの週は 9 月の期
    %w[09-01 09-02 09-03 09-04 09-05].each { work(_1, 8, who: other) }
    work("08-31", nil, who: other)
    rows = [ user, other ].product(%w[07 08 09]).map { |who, month| summary(month, who:) }
    expect(described_class.call(summaries: rows).transform_values { |list| list.map(&:work_date) })
      .to eq(summary("08").id => [ date("07-31") ], summary("09", who: other).id => [ date("08-31") ])
  end

  it "該当する締めがなければ空" do
    expect(described_class.call(summaries: [])).to eq({})
    expect(described_class.call(summaries: [ summary ])).to eq({})
  end

  it "テナント文脈がなければ止める" do
    row = summary
    ActsAsTenant.without_tenant do
      ActsAsTenant.current_tenant = nil
      expect { described_class.call(summaries: [ row ]) }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
    end
  end

  it "締めと違う組織の文脈では止める（空を返すと「漏れなし」と区別できない）" do
    row = summary
    ActsAsTenant.with_tenant(create(:organization)) do
      expect { described_class.call(summaries: [ row ]) }.to raise_error(ArgumentError)
    end
  end

  it "8h と見込めば、入っていない日が何時間でも見落とさない" do
    weekdays
    work("08-01", 8)
    [ 0, 3, 8, 12 ].each do |hours|
      work("07-31", hours)
      gain = overtime
      work("07-31", nil)
      expect(shown).to eq(%w[07-31]), "#{hours}h"
      expect(gain).to eq([ hours, 8 ].min)
    end
  end
end
