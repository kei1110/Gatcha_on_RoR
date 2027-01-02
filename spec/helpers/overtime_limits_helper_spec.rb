# frozen_string_literal: true

require "rails_helper"

RSpec.describe OvertimeLimitsHelper, type: :helper do
  def value(kind, hours)
    verdict = Compliance::OvertimeJudgement::Verdict.new(kind:, status: :within, counted: hours.to_d, without_break: 0, with_next_week: 0, exceeded_with_next_week: false, reasons: [],
                                                         figures: [ nil, nil ], basis: :overtime, next_week: [])
    helper.overtime_limit_value(verdict)
  end

  it "丸めた値が、判定と食い違って見えないようにする" do
    expect(value(:monthly_45, "45.0014")).to eq("45.01 時間")
    expect(value(:monthly_45, "45")).to eq("45.00 時間")
    expect(value(:monthly_100, "99.9971")).to eq("99.99 時間")
    expect(value(:monthly_100, "100")).to eq("100.00 時間")
    expect(value(:average_80, "80.0003")).to eq("2 か月平均 80.01 時間")
    expect(value(:monthly_45, "91.0714")).to eq("91.07 時間")
  end

  describe "注記" do
    let(:organization) { create(:organization) }

    def level(hours, next_hours: 0)
      amount = MonthlySummaries::PeriodFigures::Amount.new(hours: hours.to_d, with_next: hours.to_d + next_hours)
      MonthlySummaries::PeriodFigures::Level.new(overtime: amount, combined: amount)
    end

    def figure(year_month, holiday: 0, dates: [], counted_next: 0, estimated_next: 0)
      flat = ->(hours) { MonthlySummaries::PeriodFigures::Level.new(overtime: hours.to_d, combined: 8.to_d) }
      MonthlySummaries::PeriodFigures::Figures.new(
        period: AttendancePeriod.new(organization:, year_month:), counted: level(40, next_hours: counted_next),
        estimated: level(40, next_hours: estimated_next), without_break: level(40),
        from_previous: MonthlySummaries::PeriodFigures::Level.new(overtime: 0, combined: 0), unrequested_holiday: flat.(holiday),
        unrequested_holiday_dates: MonthlySummaries::PeriodFigures::Level.new(overtime: dates, combined: []), uncounted: [], unknown: false, flextime: false, mixed: false, over_forty_hours: 0
      )
    end

    def notes(status, figures, next_week: [], kind: :annual_360)
      verdict = Compliance::OvertimeJudgement::Verdict.new(kind:, status:, counted: 0, without_break: 0, with_next_week: 0, exceeded_with_next_week: false, reasons: [],
                                                           figures:, basis: :overtime, next_week:)
      row = Compliance::OvertimeLimits::Row.new(user: build(:user), verdicts: [ verdict ], figures:, on_duty: false)
      ActsAsTenant.with_tenant(organization) { helper.overtime_limit_notes(row, {}) }
    end

    it "期をまたぐ週の法定休日は、2 つの期の値に入っていても、日付を 1 回だけ書く" do
      sunday = Date.new(2026, 5, 31) # 日次 8 時間超が 5 月、週 40 時間超が 6 月に付く
      figures = [ figure("2026-05", holiday: 2, dates: [ sunday ]), figure("2026-06", holiday: 8, dates: [ sunday ]) ]
      expect(notes(:exceeded, figures)).to contain_exactly(start_with("年 360 時間: 申請のない法定休日の労働（5/31）を 10.00 時間含みます"))
    end

    it "申請のない法定休日は、6 回の判定では、回数が減るとは言い切らない" do
      figures = [ figure("2026-07", holiday: 8, dates: [ Date.new(2026, 7, 5) ]) ]
      expect(notes(:exceeded, figures)).to contain_exactly(end_with("（7/5）を 8.00 時間含みます。休日労働にあたる場合は、この時間が外れて値が小さくなります"))
      expect(notes(:exceeded, figures, kind: :months_over_45)).to contain_exactly(end_with("休日労働にあたる場合は、この時間が外れ、回数が減ることがあります"))
    end

    it "期末の週の時間が、集計に入っていない日を足したときだけ翌期に付くなら、付いているとは書かない" do
      actual = figure("2026-07", counted_next: 8, estimated_next: 8)
      expect(notes(:needs_review, [ actual ], next_week: [ actual ])).to contain_exactly(start_with("7/26 からの週の 8.00 時間は 2026-08 の期に付けています"))
      expected = figure("2026-07", estimated_next: 8)
      expect(notes(:needs_review, [ expected ], next_week: [ expected ]))
        .to contain_exactly(start_with("集計に入っていない日を足すと、7/26 からの週の 8.00 時間が 2026-08 の期に付きます"))
    end
  end
end
