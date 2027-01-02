# frozen_string_literal: true

module Compliance
  # 時間外の上限の判定を、社員の一覧に対して行う（4-3b 設計 §4）。画面と週次の通知（NotifyOvertimeLimits）の共通の入口。書き込まない。
  # 結果は保存せず、毎回、現在の打刻から計算する。current_tenant の中で呼び、users にほかの組織の社員を混ぜないこと
  class OvertimeLimits
    BATCH_SIZE = 50

    # figures: 読んだ期の値を古い順に（最後が判定する期）。on_duty: 判定する期に、まだ退勤を打てる勤務がある。
    # 計算に失敗した人は verdicts・figures とも空
    Row = Data.define(:user, :verdicts, :figures, :on_duty) do
      def failed? = verdicts.empty?
      def status = verdicts.map(&:status).min_by { OvertimeJudgement::STATUSES.index(_1) }
    end

    def self.call(users:, year_month:) = new(users, year_month).call

    def initialize(users, year_month)
      @organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
      @users = users.to_a
      # ほかの組織の社員の打刻は見えず、「0 時間」と区別できないため止める（§3.6）
      unless @users.all? { _1.organization_id == @organization.id }
        raise ArgumentError, "別の組織の社員が含まれています"
      end

      @period = AttendancePeriod.new(organization: @organization, year_month:)
    end

    # 管理監督者と、読む期に出勤の打刻がない人は返さない。在籍しているかは見ない（退職者の翌期に付く時間がある・社労士確認 #33）
    def call
      @users.reject(&:exempt_from_overtime).each_slice(BATCH_SIZE).flat_map do |users|
        records = records_of(users)
        on_duty_ids = on_duty_ids(users)
        users.filter_map { |user| row(user, records[user.id], on_duty_ids) if records.key?(user.id) }
      end
    end

    private

    # 年度の初めか 5 期前の、早いほうから判定する期まで
    def periods
      @periods ||= begin
        list = [ @period ]
        until list.size >= OvertimeJudgement::AVERAGE_MONTHS.last && list.first.prev.fiscal_year != @period.fiscal_year
          list.unshift(list.first.prev)
        end
        list
      end
    end

    def months_in_year = periods.count { _1.fiscal_year == @period.fiscal_year }

    def day_types
      @day_types ||= CompanyCalendarResolver.new(organization: @organization)
                                            .day_types(periods.first.week_window.first, @period.range.last)
    end

    # 出勤の打刻があれば、status によらず読む（出勤のあとで全休になった日も「集計に入っていない日」として示すため・同 #28）
    def records_of(users)
      AttendanceRecord.where(user_id: users.map(&:id), work_date: periods.first.week_window.first..@period.range.last)
                      .where.not(clock_in: nil).includes(:work_pattern, :user).order(:work_date).group_by(&:user_id)
                      .select { |_, records| records.last.work_date >= periods.first.range.first }
    end

    # MonthlySummaries::Submit.open_record と同じ条件。退職者の退勤は誰も打てないので、勤務中とみなさない
    def on_duty_ids(users)
      AttendanceRecord.awaiting_clock_out(Clockings.window(@organization.today))
                      .where(user_id: users.select(&:active?).map(&:id)).pluck(:id).to_set
    end

    def row(user, records, on_duty_ids)
      figures = periods.map { MonthlySummaries::PeriodFigures.call(user:, period: _1, records:, day_types:, on_duty_ids:) }
      Row.new(user:, figures:, verdicts: OvertimeJudgement.call(figures:, months_in_year:),
              on_duty: records.any? { on_duty_ids.include?(_1.id) && @period.range.cover?(_1.work_date) })
    rescue StandardError => e
      # 1 人の失敗で、ほかの人の結果まで見られなくしない
      Rails.logger.error("[OvertimeLimits] 計算に失敗 user=#{user.id} year_month=#{@period.label}: #{e.class}: #{e.message}")
      Rails.error.report(e, handled: true, context: { user_id: user.id, year_month: @period.label })
      Row.new(user:, figures: [], verdicts: [], on_duty: false)
    end
  end
end
