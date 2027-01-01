# frozen_string_literal: true

require "rails_helper"

# 7/26（日）〜8/1（土）は、月末締めの 7 月と 8 月をまたぐ週。週 40h 超は土曜の属する 8 月に付く
RSpec.describe MonthlySummaries::RetireeCarryovers, type: :service do
  let(:org) { create(:organization) }
  let(:pattern) { create(:work_pattern) }
  let(:user) { create(:user) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  def work(date, hours = 8, who: user, work_pattern: pattern, **attrs)
    day = Date.parse("2026-#{date}")
    clock_in = ActiveSupport::TimeZone[org.time_zone].local(2026, day.month, day.day, 9)
    record = create(:attendance_record, user: who, work_date: day, work_pattern:, clock_in:, clock_out: clock_in + (hours + 1).hours, status: :clocked_out, **attrs)
    Clockings::Recalculate.call(record:)
    record
  end

  def days(from, count) = Array.new(count) { (Date.parse("2026-#{from}") + _1).strftime("%m-%d") }
  def work_days(from, count, hours = 8, **) = days(from, count).each { work(_1, hours, **) }

  def close(month, who: user, **attrs) = create(:monthly_attendance_summary, user: who, year_month: "2026-#{month}", **attrs)

  # [向き, 時間] の一覧
  def found(month, who: user, following: [])
    who.update!(active: false) if who.active?
    summary = close(month, who:)
    described_class.call(summaries: [ summary ], following_rows: following).fetch(summary.id, []).map { [ _1.direction, _1.hours.to_f ] }
  end

  describe "時間" do
    it "週 6 日で退職した人は、前の期に「出る」、次の期に「入る」8 時間" do
      work_days("07-26", 6)
      expect([ found("07"), found("08"), found("09") ]).to eq([ [ [ :outgoing, 8.0 ] ], [ [ :incoming, 8.0 ] ], [] ])
    end

    {
      "週 5 日" => [ "07-27", 5, 8, [] ],
      "6 日で 40 時間以下" => [ "07-26", 6, 6, [] ],
      "日次の時間外は含めない" => [ "07-26", 6, 9, [ [ :outgoing, 8.0 ] ] ],
      "5 日各 12 時間はすべて日次" => [ "07-27", 5, 12, [] ],
      "次の期の土曜も働いた（7 日）" => [ "07-26", 7, 8, [ [ :outgoing, 16.0 ] ] ]
    }.each do |name, (from, count, hours, expected)|
      it(name) do
        work_days(from, count, hours)
        expect(found("07")).to eq(expected)
      end
    end

    it "退勤忘れの日は数えない" do
      work_days("07-26", 5)
      create(:attendance_record, user:, work_date: "2026-07-31", clock_in: Time.utc(2026, 7, 31, 0), work_pattern: pattern)
      expect(found("07")).to eq([])
    end

    it "出勤のあとで全休になった日は、時間が残っていても数えない" do
      work_days("07-26", 5)
      work("07-31").update!(status: :on_leave, leave_type: create(:leave_type))
      expect(found("07")).to eq([])
    end

    it "承認済みの法定休日労働は数えず、申請のない法定休日の出勤は数えて日付を返す" do
      create(:company_calendar, date: "2026-07-26", day_type: :legal_holiday, name: "法定休日")
      holiday = work("07-26")
      work_days("07-27", 5)
      user.update!(active: false)
      july = close("07")
      carryover = described_class.call(summaries: [ july ], following_rows: []).fetch(july.id).sole
      expect(carryover).to have_attributes(hours: 8, unapproved_holidays: [ Date.new(2026, 7, 26) ])
      holiday.update!(is_holiday_work: true)
      expect(described_class.call(summaries: [ july ], following_rows: [])).to eq({})
    end

    it "20 日締めでも、締め日をまたぐ週で数える" do
      org.setting.update!(closing_day: 20)
      work_days("11-15", 6) # 11/20 は金曜
      expect([ found("11"), found("12") ]).to eq([ [ [ :outgoing, 8.0 ] ], [ [ :incoming, 8.0 ] ] ])
    end

    it "期初が日曜なら、またぐ週はない" do
      work_days("10-25", 7)
      expect([ found("10"), found("11") ]).to eq([ [], [] ])
    end
  end

  it "前の期の側に働いた日がなければ、前の期から続くとは言わない" do
    work_days("06-01", 6) # 週は 5/31（日）から
    expect([ found("05"), found("06") ]).to eq([ [], [] ])
  end

  it "1 つの締めに、入る側と出る側の両方があれば、両方を返す" do
    work_days("06-28", 7) # 7/4 まで
    work_days("07-26", 6)
    expect(found("07")).to eq([ [ :incoming, 16.0 ], [ :outgoing, 8.0 ] ])
  end

  it "在籍者には返さない" do
    work_days("07-26", 6)
    summary = close("07")
    expect(described_class.call(summaries: [ summary ], following_rows: [])).to eq({})
  end

  it "次の期の行・働いた日の期・計算に入れた日を返す" do
    work_days("07-26", 7)
    user.update!(active: false)
    july = close("07")
    august = close("08", status: :submitted)
    call = -> { described_class.call(summaries: [ july ], following_rows: [ august ]).fetch(july.id).sole }
    expect(call.call).to have_attributes(following: august, worked_labels: %w[2026-07 2026-08], backfilled?: false, week: Date.new(2026, 7, 26)..Date.new(2026, 8, 1))
    work("08-10", late_early_status: :unconfirmed)
    expect(call.call).to be_backfilled
  end

  it "人数が増えても、問い合わせは増えない" do
    summaries = lambda do |count|
      Array.new(count) { create(:user).tap { |who| work_days("07-26", 6, who:) }.tap { _1.update!(active: false) } }
           .flat_map { |who| [ close("07", who:), close("08", who:) ] }
    end
    count = lambda do |rows|
      n = 0
      ActiveSupport::Notifications.subscribed(->(*) { n += 1 }, "sql.active_record") { expect(described_class.call(summaries: rows, following_rows: []).size).to eq(rows.size) }
      n
    end
    one = summaries.call(1)
    many = summaries.call(4)
    count.call(one) # 組織の設定などは、最初の 1 回だけ読む
    expect(count.call(many)).to eq(count.call(one))
  end

  it "別の組織の文脈や、テナントのない文脈では止める（該当なしと区別できないため）" do
    user.update!(active: false)
    summary = close("07")
    ActsAsTenant.with_tenant(create(:organization)) do
      expect { described_class.call(summaries: [ summary ], following_rows: []) }.to raise_error(ArgumentError)
      expect { described_class.call(summaries: [], following_rows: [ summary ]) }.to raise_error(ArgumentError)
    end
    ActsAsTenant.without_tenant do
      ActsAsTenant.current_tenant = nil
      expect { described_class.call(summaries: [ summary ], following_rows: []) }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
    end
  end
end
