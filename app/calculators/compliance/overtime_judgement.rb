# frozen_string_literal: true

require "bigdecimal"

module Compliance
  # 36 協定の上限と月 60 時間の判定（SPEC §8.1・§8.2・4-3b 設計 §2・§3）。DB を読まない。
  # 結果は 4 通り。exceeded: 集計に入った時間だけで超えた / needs_review: 集計に入っていない日や期末の週を足すと超える・超えるか分からない /
  # break_only: 休憩を引かない時間だけが超える（社労士確認 #31） / within: どれも超えない
  class OvertimeJudgement
    STATUSES = %i[exceeded needs_review break_only within].freeze # 重い順
    AVERAGE_MONTHS = (2..6)

    # counted・without_break は limit と比べた値（months_over_45 は回数、average_80 は 1 か月あたりの平均、ほかは時間）。
    # figures は足し合わせた期。basis は使った時間の系統（PeriodFigures::Level）。reasons は needs_review の理由。
    # next_week は、期末の週の時間を足した期のうち、その時間がある期。
    # with_next_week は、集計に入った時間に期末の週の分だけを足した値（集計に入っていない日は足さない）
    Verdict = Data.define(:kind, :status, :counted, :without_break, :with_next_week, :exceeded_with_next_week, :reasons, :figures, :basis, :next_week) do
      def exceeded? = status == :exceeded
      def needs_review? = status == :needs_review
    end

    # figures: MonthlySummaries::PeriodFigures::Figures を古い順に。最後が判定する期で、直前の 5 期以上と、年度の初めからの全期を含むこと。
    # 記録のない期は 0 時間の figures を入れる（入社した月だけを「平均」にしない）。months_in_year: 判定する期の年度に入る期の数
    def self.call(figures:, months_in_year:) = new(figures, months_in_year).call

    def initialize(figures, months_in_year)
      if figures.size < [ months_in_year, AVERAGE_MONTHS.last ].max || !months_in_year.positive?
        raise ArgumentError, "判定に必要な期が足りません"
      end

      @figures = figures
      @year = figures.last(months_in_year)
    end

    def call
      month = @figures.last(1)
      [
        total(:monthly_45, month, :overtime) { _1 > LegalLimits::MONTHLY_OVERTIME_HOURS },
        total(:annual_360, @year, :overtime) { _1 > LegalLimits::ANNUAL_OVERTIME_HOURS },
        total(:annual_720, @year, :overtime) { _1 > LegalLimits::ANNUAL_SPECIAL_OVERTIME_HOURS },
        months_over_45,
        total(:monthly_100, month, :combined) { _1 >= LegalLimits::MONTHLY_COMBINED_HOURS }, # ここだけ「以上」
        average_80,
        total(:monthly_60, month, :overtime) { _1 > LegalLimits::PREMIUM_THRESHOLD_HOURS }
      ]
    end

    private

    def total(kind, figures, basis, &over)
      counted = figures.sum(BigDecimal("0")) { _1.counted.public_send(basis).hours }
      verdict(kind, figures, basis, counted:, without_break: with_next(figures, :without_break, basis),
              with_next_week: with_next(figures, :counted, basis), estimated: with_next(figures, :estimated, basis), next_week: figures.last(1), &over)
    end

    # 期末の週の分を足すのは最後の期だけ。途中の期の分は、翌期の値に入っている
    def with_next(figures, level, basis)
      *rest, last = figures.map { _1.public_send(level).public_send(basis) }
      rest.sum(BigDecimal("0"), &:hours) + last.with_next
    end

    # 割り算をせずに合計で比べる。窓は最も重い結果のものを 1 つ返す。
    # 同じ結果なら、期末の週の分で超える窓（退勤忘れのある別の窓に隠さない）、平均の大きい窓の順に選ぶ
    def average_80
      AVERAGE_MONTHS.map do |months|
        sum = total(:average_80, @figures.last(months), :combined) { _1 > LegalLimits::MULTI_MONTH_AVERAGE_HOURS * months }
        sum.with(**%i[counted without_break with_next_week].index_with { sum.public_send(_1) / months })
      end.min_by { [ STATUSES.index(_1.status), _1.exceeded_with_next_week ? 0 : 1, -_1.counted ] }
    end

    # 期末の週の分は、それぞれの期で足す（どの期に付くかで回数が変わるため）。上限の分からない期は 1 回と数える
    def months_over_45
      over = ->(hours) { hours > LegalLimits::MONTHLY_OVERTIME_HOURS }
      count = ->(level) { @year.count { _1.unknown || over.(_1.public_send(level).overtime.with_next) } }
      verdict(:months_over_45, @year, :overtime, counted: @year.count { over.(_1.counted.overtime.hours) }, without_break: count.(:without_break),
              with_next_week: @year.count { over.(_1.counted.overtime.with_next) }, estimated: count.(:estimated), next_week: @year, unknown: false) { _1 > LegalLimits::MONTHS_OVER_45_PER_YEAR }
    end

    def verdict(kind, figures, basis, counted:, estimated:, without_break:, with_next_week:, next_week:, unknown: figures.any?(&:unknown))
      status = if yield(counted) then :exceeded
      elsif unknown || yield(estimated) then :needs_review
      elsif yield(without_break) then :break_only
      else :within
      end
      next_week = next_week.select { _1.estimated.public_send(basis).next_hours.positive? }
      reasons = status == :needs_review ? reasons(figures, next_week) : []
      Verdict.new(kind:, status:, counted:, without_break:, with_next_week:, exceeded_with_next_week: yield(with_next_week), reasons:, figures:, basis:, next_week:)
    end

    # 足したものをすべて挙げる。どれが結果を変えたかは調べない
    def reasons(figures, next_week)
      [
        (:uncounted if figures.any? { _1.uncounted.any? }),
        (:next_week if next_week.any?),
        (:mixed if figures.any?(&:mixed))
      ].compact
    end
  end
end
