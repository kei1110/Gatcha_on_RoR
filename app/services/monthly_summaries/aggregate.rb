# frozen_string_literal: true

module MonthlySummaries
  # 月次（締め期間）集計（SPEC §4.13/§5.2/§6.4/§8・3-1 設計 §3）。
  # Calculate の結果に休暇とインターバル違反の件数を足し、MonthlyAttendanceSummary（永久保持）へ per-user・冪等に upsert。
  # 集計の期間は締め期間（AttendancePeriod・closing_day 基準）。判定（§8 コンプラ）はしない＝素材保存のみ。
  # 無条件上書き（F1）: status は見ない純関数。submitted/finalized を上書きしないゲートは呼び出し側責務（3-2/4-2）。
  class Aggregate
    # day_types を渡すときは period.week_window の全日を含めること
    def self.call(user:, period:, day_types: nil) = new(user:, period:, day_types:).call

    def initialize(user:, period:, day_types: nil)
      @user = user
      @period = period
      @day_types = day_types
    end

    def call
      ActsAsTenant.with_tenant(@user.organization) do
        summary = MonthlyAttendanceSummary.find_or_initialize_by(user: @user, year_month: @period.label)
        summary.update!(attributes)
        summary
      end
    end

    private

    def attributes
      Calculate.call(user: @user, period: @period, day_types: @day_types)
               .merge(interval_violation_count:)
               .merge(LeaveAggregator.call(user: @user, period: @period))
    end

    # §6.9/§8.4: 違反回数の SSOT は AttendanceHistory(interval_shortage)（1 違反 = 1 イベント・
    # event_date = 当日 work_date）。締め時派生で月中の MAS 行生成・AttendancePeriod.label 再現を
    # 不要化する（設計 §13① — clock_in 経路は MAS に触れない）
    def interval_violation_count
      AttendanceHistory.where(user: @user, event_type: :interval_shortage,
                              event_date: @period.range).count
    end
  end
end
