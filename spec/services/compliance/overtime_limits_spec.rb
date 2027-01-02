# frozen_string_literal: true

require "rails_helper"

# 事例の番号は 4-3b 設計 §6。月末締め・3 月決算・所定 8 時間・休憩 60 分
RSpec.describe Compliance::OvertimeLimits do
  let(:org) { create(:organization, fiscal_year_end_month: 3) }
  let(:user) { create(:user) }
  let(:pattern) { create(:work_pattern) }
  let(:flex) { create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before do
    travel_to(Time.utc(2027, 4, 10))
    org.setting.update!(closing_day: 31)
  end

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

  def row(year_month, users: [ user ]) = described_class.call(users:, year_month:).first

  # 上限以内でない判定だけを並べる
  def result(year_month) = row(year_month).verdicts.reject { _1.status == :within }.to_h { [ _1.kind, _1.status ] }

  # 判定する期の [確定値, 見込み（期末の週を含む）, 休憩を引かない値（同）]
  def hours(year_month, basis = :overtime)
    figures = row(year_month).figures.last
    [ figures.counted.public_send(basis).hours, figures.unknown ? :unknown : figures.estimated.public_send(basis).with_next,
      figures.without_break.public_send(basis).with_next ].map { _1.is_a?(Symbol) ? _1 : _1.round(2).to_f }
  end

  over = { monthly_45: :exceeded, monthly_60: :exceeded }.freeze

  # 1 分は 0.02 時間になるので、設計の表の「0.01 時間の差」は 0.02 時間で確かめる
  describe "1 か月の時間外（事例 1〜7）" do
    [
      [ 1, 0, 20, [ 0, 0, 20 ], {} ],
      [ 2, 25.02, 20, [ 25.02, 25.02, 45.02 ], { monthly_45: :break_only } ],
      [ 3, 45, 15, [ 45, 45, 60 ], { monthly_45: :break_only } ],
      [ 4, 45.02, 15, [ 45.02, 45.02, 60.02 ], { monthly_45: :exceeded, monthly_60: :break_only } ],
      [ 5, 60.02, 15, [ 60.02, 60.02, 75.02 ], over ],
      [ 6, 99.98, 15, [ 99.98, 99.98, 114.98 ], { **over, monthly_100: :break_only } ],
      [ 7, 100, 15, [ 100, 100, 115 ], { **over, monthly_100: :exceeded } ]
    ].each do |number, overtime, days, values, expected|
      it "事例 #{number}: 残業 #{overtime}" do
        month("2026-06", overtime, days:)
        expect(hours("2026-06")).to eq(values)
        expect(result("2026-06")).to eq(expected)
      end
    end
  end

  describe "集計に入っていない日（事例 8〜13）" do
    it "事例 8・9: 退勤忘れが 1 日あると、翌月も年と平均の判定は要確認のまま" do
      month("2026-06", 0)
      missing = work(Date.new(2026, 6, 26), out: false)
      month("2026-07", 0)
      expect(hours("2026-06")).to eq([ 0, :unknown, 15 ])
      expect(result("2026-06")).to eq(%i[monthly_45 annual_360 annual_720 monthly_100 average_80 monthly_60].index_with(:needs_review))
      expect(result("2026-07")).to eq(%i[annual_360 annual_720 average_80].index_with(:needs_review))
      verdict = row("2026-07").verdicts.find { _1.kind == :annual_360 }
      expect(verdict.reasons).to eq([ :uncounted ])
      expect(verdict.figures.flat_map(&:uncounted)).to eq([ missing ])
    end

    it "事例 10: 集計に入った値で超えていれば、違反は確定する" do
      month("2026-06", 100)
      work(Date.new(2026, 6, 26), out: false)
      expect(result("2026-06")).to eq(**over, monthly_100: :exceeded, annual_360: :needs_review, annual_720: :needs_review, average_80: :needs_review)
    end

    it "事例 11・12: 勤務パターンが未割当の日は、拘束時間で見込む" do
      month("2026-06", 30)
      work(Date.new(2026, 6, 26), work_pattern: nil)
      expect(hours("2026-06")).to eq([ 30, 31, 46 ])
      expect(result("2026-06")).to eq(monthly_45: :break_only)
      month("2026-07", 44.5)
      work(Date.new(2026, 7, 24), work_pattern: nil)
      expect(hours("2026-07")).to eq([ 44.5, 45.5, 60.5 ])
      expect(result("2026-07")).to include(monthly_45: :needs_review, monthly_60: :break_only)
    end

    it "事例 13: 出勤のあとで全休になった日も、拘束時間で見込む" do
      month("2026-06", 44.5)
      work(Date.new(2026, 6, 26)).update!(status: :on_leave, actual_work_hours: nil, legal_overtime_hours: nil, deep_night_hours: nil,
                                          is_late: nil, late_minutes: nil, is_early_leave: nil, early_leave_minutes: nil, scheduled_overtime_hours: nil)
      expect(hours("2026-06")).to eq([ 44.5, 45.5, 60.5 ])
      expect(result("2026-06")).to eq(monthly_45: :needs_review, monthly_60: :break_only)
    end
  end

  describe "申請のない法定休日労働（事例 14・15）" do
    it "事例 14: 合算にだけ入り、除くと値が変わる分を返す" do
      legal_holiday(Date.new(2026, 6, 28))
      month("2026-06", 92)
      work(Date.new(2026, 6, 28))
      expect(hours("2026-06")).to eq([ 92, 92, 108 ])
      expect(hours("2026-06", :combined)).to eq([ 100, 100, 116 ])
      expect(result("2026-06")).to eq(**over, monthly_100: :exceeded)
      expect(row("2026-06").figures.last).to have_attributes(unrequested_holiday: have_attributes(overtime: 0, combined: 8),
                                                             unrequested_holiday_dates: have_attributes(overtime: [], combined: [ Date.new(2026, 6, 28) ]))
    end

    it "事例 15: 平日 5 日働いた週なら、時間外だけの値も増える" do
      legal_holiday(Date.new(2026, 6, 14))
      month("2026-06", 92)
      work(Date.new(2026, 6, 14))
      expect(hours("2026-06")).to eq([ 100, 100, 116 ])
      expect(row("2026-06").figures.last.unrequested_holiday).to have_attributes(overtime: 8, combined: 8)
    end

    it "承認済みなら、時間外には入らず、除く分もない" do
      legal_holiday(Date.new(2026, 6, 14))
      month("2026-06", 92)
      work(Date.new(2026, 6, 14), is_holiday_work: true)
      expect([ hours("2026-06"), hours("2026-06", :combined) ].map(&:first)).to eq([ 92, 100 ])
      expect(row("2026-06").figures.last).to have_attributes(unrequested_holiday_dates: have_attributes(overtime: [], combined: []), unrequested_holiday: have_attributes(combined: 0))
    end
  end

  describe "期をまたぐ週（事例 16〜20）" do
    it "事例 16・17: 翌期に付く分を足すと超えるなら要確認。翌期に出勤がなくても、付いた時間は残る" do
      month("2026-07", 40, days: 10)
      last_week_of_july
      expect(hours("2026-07")).to eq([ 40, 48, 64 ])
      expect(result("2026-07")).to eq(monthly_45: :needs_review, monthly_60: :break_only)
      expect(row("2026-07").verdicts.first.reasons).to eq([ :next_week ])
      expect(hours("2026-08")).to eq([ 8, 8, 8 ])
      expect(result("2026-08")).to eq({})
      expect(row("2026-08").figures.last.from_previous).to have_attributes(overtime: 8, combined: 8)
    end

    it "事例 18: 95 + 8 時間" do
      month("2026-07", 95)
      last_week_of_july
      expect(hours("2026-07")).to eq([ 95, 103, 124 ])
      expect(result("2026-07")).to eq(**over, monthly_100: :needs_review)
    end

    it "事例 19: 前の期に働いた 8 時間で 100 時間に届けば違反。8/1 にも働いた週では、前の期の分だけを返す" do
      last_week_of_july
      month("2026-08", 92, days: 20)
      expect(hours("2026-08")).to eq([ 100, 100, 120 ])
      expect(result("2026-08")).to eq(**over, monthly_100: :exceeded)
      work(Date.new(2026, 8, 1))
      expect(hours("2026-08").first).to eq(108)
      expect(row("2026-08").figures.last.from_previous.overtime).to eq(8)
    end

    it "事例 20: 年度の最後の週の分は、年の判定でも要確認" do
      org.update!(fiscal_year_end_month: 7)
      months("2025-08", 9, 40)
      last_week_of_july
      expect(result("2026-07")).to eq(annual_360: :needs_review, months_over_45: :break_only)
      expect(row("2026-08").verdicts.find { _1.kind == :annual_360 }.counted).to eq(8)
    end
  end

  describe "年と複数月（事例 21〜29）" do
    it "事例 21・22: 45 × 8 か月と、その翌月に 1 時間" do
      months("2026-04", 8, 45)
      month("2026-12", 1)
      expect(result("2026-11")).to eq(%i[monthly_45 annual_360 months_over_45].index_with(:break_only))
      expect(result("2026-12")).to eq(annual_360: :exceeded, months_over_45: :break_only)
    end

    it "事例 23・24: 80 × 9 か月と、その翌月に 1 時間" do
      months("2026-04", 9, 80)
      month("2027-01", 1)
      expect(result("2026-12")).to eq(**over, annual_360: :exceeded, months_over_45: :exceeded, annual_720: :break_only, average_80: :break_only)
      expect(result("2027-01")).to eq(annual_360: :exceeded, annual_720: :exceeded, months_over_45: :exceeded, average_80: :break_only)
    end

    it "事例 25・26: 46 × 6 か月と 7 か月" do
      months("2026-04", 7, 46)
      expect(result("2026-09")).to eq(monthly_45: :exceeded, monthly_60: :break_only, annual_360: :break_only)
      expect(result("2026-10")).to eq(monthly_45: :exceeded, monthly_60: :break_only, annual_360: :break_only, months_over_45: :exceeded)
    end

    it "事例 27: 平均は年度をまたぐ" do
      month("2026-03", 85)
      month("2026-04", 76)
      expect(result("2026-04")).to eq(**over, average_80: :exceeded)
      expect(row("2026-04").verdicts.find { _1.kind == :average_80 }.counted).to eq(80.5)
    end

    it "事例 28・29: 平均ちょうど 80 と、入社した月だけの 90" do
      month("2026-06", 90)
      month("2026-07", 70)
      expect(result("2026-06")).to eq(**over, monthly_100: :break_only)
      expect(result("2026-07")).to eq(**over, average_80: :break_only)
    end
  end

  describe "フレックス（事例 30〜35・社労士確認 #18）" do
    it "事例 30〜32: 1 日 8 時間ではなく、総枠を超えた時間で数える" do
      dates("2026-06", days: 1..6).first(26).each { work(_1, work_pattern: flex) }
      expect(hours("2026-06")).to eq([ 36.57, 36.57, 62.57 ])
      expect(result("2026-06")).to eq(monthly_45: :break_only, monthly_60: :break_only)
      dates("2026-09", days: 1..6).first(26).each { work(_1, hours: 10.5, work_pattern: flex) }
      expect(hours("2026-09")).to eq([ 101.57, 101.57, 127.57 ])
      expect(result("2026-09")).to include(**over, monthly_100: :exceeded)
      dates("2026-11", days: 1..5).first(18).each_with_index { |d, i| work(d, hours: i < 12 ? 12 : 4, work_pattern: flex) }
      expect(hours("2026-11")).to eq([ 0, 0, 14.57 ])
    end

    it "事例 33: 通常と混ざる期は、確定値を短いほうの見方、見込みを長いほうの見方で出す" do
      weekdays = dates("2026-06", days: 1..5)
      weekdays.first(10).each { work(_1, hours: 10) }
      weekdays[10, 12].each { work(_1, hours: 11, work_pattern: flex) }
      expect(hours("2026-06")).to eq([ 20, 60.57, 82.57 ])
      expect(result("2026-06")).to eq(monthly_45: :needs_review, monthly_60: :needs_review)
      expect(row("2026-06").verdicts.first.reasons).to eq([ :mixed ])
    end

    it "事例 34: 翌月からフレックスになっても、前の期から付く時間は消えない" do
      month("2026-07", 0, days: 10)
      last_week_of_july
      dates("2026-08", days: 1..5).first(20).each { work(_1, hours: 9, work_pattern: flex) }
      expect(hours("2026-08")).to eq([ 10.86, 10.86, 30.86 ])
      expect(result("2026-08")).to eq({})
    end

    it "事例 35: 混ざる期の期末の週も、二重に数えない" do
      dates("2026-07", days: 1..6).first(15).each { work(_1, hours: 14, work_pattern: flex) }
      last_week_of_july
      expect(hours("2026-07")).to eq([ 32.86, 120.86, 141.86 ])
      expect(result("2026-07")).to eq(%i[monthly_45 monthly_60 monthly_100].index_with(:needs_review))
    end

    it "未割当の日は、通常とフレックスの大きいほうで見込む" do
      dates("2026-06", days: 1..5).first(20).each { work(_1, hours: 9.5, work_pattern: nil) } # 拘束 10.5h。フレックスなら 38.57
      expect(hours("2026-06")).to eq([ 0, 50, 50 ])
      # 通常とみなすと 43.57 + 1 = 44.57、フレックスとみなすと 144 − 91.43 = 52.57
      dates("2026-09", days: 1..5).first(10).each { work(_1) }
      (15..30).first(16).each { work(Date.new(2026, 9, _1), hours: _1 == 15 ? 9 : 8.4, work_pattern: flex) unless _1 == 22 }
      work(Date.new(2026, 9, 22), work_pattern: nil)
      total = 9 + 8.4 * 14
      expect(hours("2026-09")[1]).to eq((total + 9 - 640.0 / 7).round(2))
      expect(row("2026-09").figures.last.estimated.overtime.hours.round(2).to_f).to eq((total + 9 - 640.0 / 7).round(2))
    end

    it "総枠と比べる時間から、法定休日労働を除く。合算にはそのまま足す" do
      legal_holiday(Date.new(2026, 6, 28))
      dates("2026-06", days: 1..6).first(23).each { work(_1, hours: 8, work_pattern: flex) } # 184 − 171.43
      work(Date.new(2026, 6, 28), work_pattern: flex, is_holiday_work: true)
      expect(hours("2026-06").first).to eq(12.57)
      expect(hours("2026-06", :combined).first).to eq(20.57)
    end

    it "前の期の末尾にあるフレックスの退勤忘れは、翌期の値に関わらないので見ない" do
      work(Date.new(2026, 7, 30), work_pattern: flex, out: false)
      work(Date.new(2026, 8, 3))
      expect(row("2026-08").figures.last).to have_attributes(unknown: false, uncounted: [])
      work(Date.new(2026, 7, 31), out: false)
      expect(row("2026-08").figures.last).to have_attributes(unknown: true)
    end
  end

  describe "対象者" do
    it "管理監督者と、読む期に出勤のない人は返さない" do
      month("2026-06", 100)
      expect(described_class.call(users: [ user, create(:user) ], year_month: "2026-06").map(&:user)).to eq([ user ])
      user.update!(exempt_from_overtime: true)
      expect(described_class.call(users: [ user ], year_month: "2026-06")).to eq([])
    end

    it "その期に出勤がない人も返す（休職しても年の超過が消えない）。読む期より前だけの人は返さない" do
      months("2026-04", 5, 80)
      expect(result("2026-12")).to include(annual_360: :exceeded)
      expect(row("2027-10")).to be_nil
    end

    it "読む最初の期の、期初の週の前の期の側にだけ出勤がある人は返さない" do
      work(Date.new(2026, 3, 31))
      expect(row("2026-09")).to be_nil # 読むのは 4 月期から。4/1 は水曜
      work(Date.new(2026, 4, 1))
      expect(row("2026-09")).to be_present
    end

    it "退職した人も返す" do
      month("2026-06", 100)
      user.update!(active: false)
      expect(result("2026-06")).to include(monthly_100: :exceeded)
    end
  end

  describe "勤務中" do
    it "まだ退勤を打てる勤務は、漏れとみなさない。退勤忘れになれば漏れとみなす" do
      month("2026-06", 0)
      travel_to(Time.utc(2026, 6, 30, 3))
      work(Date.new(2026, 6, 30), out: false)
      expect(row("2026-06")).to have_attributes(on_duty: true, status: :within)
      travel_to(Time.utc(2026, 7, 3))
      expect(row("2026-06")).to have_attributes(on_duty: false, status: :needs_review)
    end

    it "退職した人の退勤は打てないので、漏れとみなす" do
      travel_to(Time.utc(2026, 6, 30, 3))
      work(Date.new(2026, 6, 30), out: false)
      user.update!(active: false)
      expect(row("2026-06")).to have_attributes(on_duty: false, status: :needs_review)
    end
  end

  # どれにも入らない日があると、上限の時間が黙って少なくなる
  it "出勤の打刻がある日は、母数・漏れ・勤務中のどれかに必ず入る" do
    travel_to(Time.utc(2026, 6, 30, 3))
    AttendanceRecord.statuses.keys.each_with_index do |status, i|
      2.times { |j| work(Date.new(2026, 6, 1 + i * 2 + j), out: j.zero?).update_columns(status:) }
    end
    on_duty = work(Date.new(2026, 6, 30), out: false)
    figures = row("2026-06").figures.last
    counted = AttendanceRecord.counted_in_summary.where(user:).pluck(:id)
    all = counted + figures.uncounted.map(&:id) + [ on_duty.id ]
    expect(all).to match_array(AttendanceRecord.where(user:).where.not(clock_in: nil).pluck(:id))
  end

  it "1 人の計算が失敗しても、ほかの人の結果は返す" do
    month("2026-06", 100)
    other = create(:user)
    create(:attendance_record, :done, user: other, work_date: Date.new(2026, 6, 1), actual_work_hours: 8, legal_overtime_hours: 0, deep_night_hours: 0)
    allow(MonthlySummaries::PeriodFigures).to receive(:call).and_wrap_original do |original, **args|
      args[:user] == user ? raise("壊れた記録") : original.call(**args)
    end
    expect(Rails.error).to receive(:report).with(instance_of(RuntimeError), hash_including(handled: true))
    rows = described_class.call(users: [ user, other ], year_month: "2026-06").index_by(&:user)
    expect(rows[user]).to be_failed
    expect(rows[other].status).to eq(:within)
  end

  it "勤怠を書き換えない" do
    work(Date.new(2026, 6, 1), hours: 9)
    expect { row("2026-06") }.not_to(change { AttendanceRecord.where(user:).first.attributes })
  end

  it "人数と期の数を増やしても、問い合わせは 50 人ごとに一定" do
    stub_const("#{described_class}::BATCH_SIZE", 2)
    tables = []
    callback = ->(*, payload) { tables << payload[:sql][/FROM "(\w+)"/, 1] unless payload[:cached] || payload[:name] == "SCHEMA" }
    users = Array.new(4) do
      create(:user).tap { |u| create(:attendance_record, :done, user: u, work_pattern: pattern, work_date: Date.new(2026, 6, 1)) }
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { described_class.call(users:, year_month: "2027-03") }
    # 勤怠と、いま退勤を打てる記録の 2 本ずつ
    expect(tables.tally).to include("attendance_records" => 4, "company_calendars" => 1)
    expect(tables.size).to be <= 10
  end

  describe "テナント" do
    let(:other_org) { create(:organization) }
    let(:outsider) { ActsAsTenant.with_tenant(other_org) { create(:user, organization: other_org) } }

    # 値を返さないことだけを見ると、acts_as_tenant のスコープの効果で、確認を外しても通ってしまう
    it "ほかの組織の社員が 1 人でも混ざっていれば、値を返さずに止まる" do
      month("2026-06", 100)
      expect { described_class.call(users: [ user, outsider ], year_month: "2026-06") }.to raise_error(ArgumentError, /別の組織/)
    end

    it "文脈がなければ NoTenantSet" do
      user
      default = ActsAsTenant.test_tenant
      ActsAsTenant.test_tenant = nil
      ActsAsTenant.with_tenant(nil) do
        expect { described_class.call(users: [ user ], year_month: "2026-06") }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
      end
    ensure
      ActsAsTenant.test_tenant = default
    end
  end
end
