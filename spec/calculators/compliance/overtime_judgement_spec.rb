# frozen_string_literal: true

require "rails_helper"

RSpec.describe Compliance::OvertimeJudgement do
  figures_class = MonthlySummaries::PeriodFigures::Figures
  level = MonthlySummaries::PeriodFigures::Level
  amount = MonthlySummaries::PeriodFigures::Amount

  # 時間外と合算は別に渡せる。estimated・without_break は、渡さなければ counted と同じ
  define_method(:figure) do |overtime = 0, combined: overtime, next_hours: 0, estimated: nil, without_break: nil, unknown: false, mixed: false, uncounted: []|
    build = lambda do |ot, all|
      level.new(**{ overtime: ot, combined: all }.transform_values { amount.new(hours: _1.to_d, with_next: _1.to_d + next_hours) })
    end
    zero = level.new(overtime: 0, combined: 0)
    figures_class.new(period: nil, counted: build.(overtime, combined), estimated: build.(estimated || overtime, estimated || combined),
                      without_break: build.(without_break || overtime, without_break || combined), from_previous: zero,
                      unrequested_holiday: zero, unrequested_holiday_dates: [], uncounted:, unknown:, flextime: false, mixed:, over_forty_hours: 0)
  end

  # 足りない期は 0 時間で前に足す
  def judge(*figures, months_in_year: figures.size)
    figures.unshift(figure) while figures.size < 6
    described_class.call(figures:, months_in_year:).index_by(&:kind)
  end

  def statuses(...) = judge(...).transform_values(&:status)

  describe "境界（直前・ちょうど・直後）" do
    {
      monthly_45: [ 44.99, 45, 45.01 ], monthly_60: [ 59.99, 60, 60.01 ]
    }.each do |kind, (below, just, above)|
      it "#{kind} は #{above} から超える" do
        expect([ below, just, above ].map { statuses(figure(_1))[kind] }).to eq(%i[within within exceeded])
      end
    end

    it "monthly_100 だけは、ちょうどで超える。合算の値で見る" do
      expect([ 99.99, 100, 100.01 ].map { statuses(figure(0, combined: _1))[:monthly_100] }).to eq(%i[within exceeded exceeded])
      expect(statuses(figure(100, combined: 99))[:monthly_100]).to eq(:within)
    end

    it "annual_360 と annual_720 は、時間外だけの年の合計で見る" do
      expect([ 29.99, 30, 30.01 ].map { |h| statuses(*Array.new(12) { figure(h, combined: 0) })[:annual_360] }).to eq(%i[within within exceeded])
      expect([ 59.99, 60, 60.01 ].map { |h| statuses(*Array.new(12) { figure(h, combined: 0) })[:annual_720] }).to eq(%i[within within exceeded])
    end

    it "months_over_45 は 7 回目から超える" do
      results = [ 6, 7 ].map { |n| judge(*Array.new(n) { figure(45.01) })[:months_over_45] }
      expect(results.map(&:status)).to eq(%i[within exceeded])
      expect(results.map(&:counted)).to eq([ 6, 7 ])
    end
  end

  describe "確定値に期末の週の時間を足した値" do
    it "足して 100 時間に届くときだけ、超えるとする" do
      verdicts = [ 91.99, 92 ].map { judge(figure(_1, next_hours: 8))[:monthly_100] }
      expect(verdicts.map(&:with_next_week)).to eq([ 99.99.to_d, 100 ])
      expect(verdicts.map(&:exceeded_with_next_week)).to eq([ false, true ])
    end

    it "集計に入っていない日の見込みは足さない" do
      verdict = judge(figure(50, next_hours: 8, estimated: 95, unknown: true, uncounted: [ :record ]))[:monthly_100]
      expect(verdict).to have_attributes(status: :needs_review, with_next_week: 58, exceeded_with_next_week: false)
    end

    it "途中の期の分は足さない（翌期の値に入っている）" do
      expect(judge(figure(80, next_hours: 8), figure(80))[:average_80]).to have_attributes(exceeded_with_next_week: false)
    end
  end

  describe "複数月平均" do
    # 判定する期から n 期前までの合計だけが 80 × n を超えるように、いちばん古い期に差を置く
    (2..6).each do |months|
      it "#{months} か月の窓で 80 時間を超えたら見つける。ちょうどは超えない" do
        build = ->(extra) { Array.new(6) { |i| i < 6 - months ? figure : figure(0, combined: i == 6 - months ? 80 + extra : 80) } }
        expect(statuses(*build.(0))[:average_80]).to eq(:within)
        verdict = judge(*build.(0.01))[:average_80]
        expect(verdict).to have_attributes(status: :exceeded)
        expect(verdict.figures.size).to eq(months)
      end
    end

    it "判定する期だけが 80 時間を超えても、平均の超過にしない（入社した月だけの 90 時間）" do
      expect(statuses(figure(90), months_in_year: 1)[:average_80]).to eq(:within)
    end

    it "年度で区切らない" do
      expect(statuses(figure(85), figure(76), months_in_year: 1)).to include(average_80: :exceeded, annual_360: :within)
    end

    it "同じ結果の窓の中では、期末の週の時間を含めると超える窓を示す（退勤忘れのある長い窓に隠さない）" do
      verdict = judge(figure("79.2".to_d, unknown: true), *Array.new(3) { figure("79.2".to_d) }, figure("78.6".to_d), figure("78.6".to_d, next_hours: 3))[:average_80]
      expect(verdict).to have_attributes(status: :needs_review, with_next_week: "80.1".to_d, exceeded_with_next_week: true)
      expect(verdict.figures.size).to eq(2)
    end

    it "示すのは、最も重い結果の窓" do
      # 2 か月は休憩を引かない値だけが超え、3 か月は集計に入った値で超える
      verdict = judge(figure(100), figure(70, without_break: 90), figure(79, without_break: 90))[:average_80]
      expect(verdict).to have_attributes(status: :exceeded, counted: 83)
      # 平均の大きさより、結果の重さを先に見る
      light = figure(70, without_break: 85)
      verdict = judge(figure(0, unknown: true), light, light)[:average_80]
      expect(verdict).to have_attributes(status: :needs_review)
      expect(verdict.figures.size).to eq(3)
    end
  end

  describe "4 通りの決め方" do
    it "集計に入った値で超えていれば、上限が分からなくても exceeded" do
      expect(statuses(figure(46, unknown: true))[:monthly_45]).to eq(:exceeded)
    end

    it "見込みを足すと超えるなら needs_review、休憩を引かない値だけなら break_only" do
      expect(statuses(figure(40, estimated: 46, without_break: 60))[:monthly_45]).to eq(:needs_review)
      expect(statuses(figure(40, estimated: 45, without_break: 46))[:monthly_45]).to eq(:break_only)
      expect(statuses(figure(40, estimated: 45, without_break: 45))[:monthly_45]).to eq(:within)
    end

    it "上限が分からない期があれば、それを足す判定はすべて needs_review。6 回は 1 回と数える" do
      result = statuses(figure(0, unknown: true), figure)
      expect(result).to include(annual_360: :needs_review, annual_720: :needs_review, average_80: :needs_review,
                                monthly_45: :within, monthly_60: :within, monthly_100: :within, months_over_45: :within)
      expect(statuses(*Array.new(6) { figure(46) }, figure(0, unknown: true))[:months_over_45]).to eq(:needs_review)
    end

    it "6 回の休憩を引かない値でも、上限が分からない期を 1 回と数える" do
      expect(statuses(*Array.new(6) { figure(40, without_break: 46) }, figure(0, unknown: true))[:months_over_45]).to eq(:break_only)
    end
  end

  describe "期末の週の分" do
    it "最後の期だけで足す（途中の期の分は、翌期の値に入っている）" do
      last = judge(figure(40), figure(40, next_hours: 8), months_in_year: 2)
      expect(last[:monthly_45]).to have_attributes(status: :needs_review, counted: 40, reasons: [ :next_week ])
      # 途中の期の 8 時間まで足すと 160 を超える
      expect(statuses(figure(80, next_hours: 8), figure(80))[:average_80]).to eq(:within)
      expect(statuses(figure(80), figure(80, next_hours: 8))[:average_80]).to eq(:needs_review)
    end

    it "6 回では、それぞれの期で足す" do
      expect(judge(*Array.new(6) { figure(46) }.insert(3, figure(40, next_hours: 8)))[:months_over_45])
        .to have_attributes(status: :needs_review, counted: 6, reasons: [ :next_week ])
    end
  end

  describe "理由" do
    it "足したものをすべて挙げ、needs_review のほかでは空にする" do
      verdict = judge(figure(40, estimated: 47, next_hours: 1, mixed: true, uncounted: [ :record ]))[:monthly_45]
      expect(verdict.reasons).to eq(%i[uncounted next_week mixed])
      expect(judge(figure(46, uncounted: [ :record ]))[:monthly_45].reasons).to eq([])
    end

    it "足していない期末の週は挙げない" do
      expect(judge(figure(0, next_hours: 8), figure(0, unknown: true, uncounted: [ :record ]))[:annual_360].reasons).to eq([ :uncounted ])
    end
  end

  it "期が足りなければ、少ない合計で判定せずに止まる" do
    expect { described_class.call(figures: Array.new(5) { figure }, months_in_year: 1) }.to raise_error(ArgumentError)
    expect { described_class.call(figures: Array.new(6) { figure }, months_in_year: 7) }.to raise_error(ArgumentError)
    expect { described_class.call(figures: Array.new(6) { figure }, months_in_year: 0) }.to raise_error(ArgumentError)
  end
end
