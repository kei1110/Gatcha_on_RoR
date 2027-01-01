# frozen_string_literal: true

module MonthlySummaries
  # 後から計算に入れた日（AttendanceRecord.backfilled）が影響する締めの行（SPEC §6.4）。
  # 手で計算して支払い済みのことがあるため、月次 CSV には既定で入れず、人事が出力のたびに選んだ行だけを入れる。
  # summaries と previous_rows（前の期の行）は、先に読んだ行を渡すこと。日を先に読むと、間に計算と再提出が
  # 入ったとき、新しい値の行を見落とす。{ 締めの id => Row }・該当のない締めは含まない
  class BackfilledRows
    # without = その日を除いて計算した値 / current = 現在の記録から計算した値
    # blocked_reason: nil = CSV に入れられる / :not_closed / :unsettled（前の期が未提出か差戻し中）/ :mismatch（保存値が現在の記録と違う）
    Row = Data.define(:summary, :dates, :uncounted_dates, :without, :current, :blocked_reason, :last_export) do
      def selectable? = blocked_reason.nil?
      # 前の期の日は、週 40 時間を超えた分だけがこの期に入る。その日の労働時間は前の期の行に入る
      def own_dates = dates.select { summary.period.range.cover?(_1) }
      def previous_dates = dates - own_dates
      def fingerprint = [ summary.id, summary.status, blocked_reason, dates, uncounted_dates, summary.payroll_hours, summary.late_early_counts_text, current, without, last_export&.id ]
    end

    def self.call(summaries:, previous_rows:) = new(summaries, previous_rows).call

    def initialize(summaries, previous_rows)
      @summaries = summaries.to_a
      @previous = previous_rows.index_by { [ _1.user_id, _1.year_month ] }
    end

    def call
      # 別の組織の文脈では勤怠が見えず、「該当なし」と区別できないため止める（§3.6）
      organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
      raise ArgumentError, "締めの組織の with_tenant 内で呼ぶこと" unless @summaries.all? { _1.organization_id == organization.id }
      return {} if @summaries.empty?

      records = records_by_user
      found = @summaries.filter_map do |summary|
        window = summary.period.week_window
        days = records.fetch(summary.user_id, []).select { window.cover?(_1.work_date) }
        [ summary, days ] if days.any?
      end
      exports = last_exports(found.map(&:first))
      found.to_h { |summary, days| [ summary.id, row(summary, days, exports[summary.id]) ] }
    end

    private

    def records_by_user
      windows = @summaries.map(&:period).uniq(&:label).map(&:week_window)
      AttendanceRecord.backfilled.where(user_id: @summaries.map(&:user_id).uniq, work_date: windows.map(&:first).min..windows.map(&:last).max)
                      .order(:work_date).group_by(&:user_id)
    end

    def row(summary, days, last_export)
      dates = days.map(&:work_date)
      current = Calculate.call(user: summary.user, period: summary.period).slice(*MonthlyAttendanceSummary::PAYROLL_HOURS)
      without = Calculate.without(user: summary.user, period: summary.period, dates:).slice(*MonthlyAttendanceSummary::PAYROLL_HOURS)
      Row.new(summary:, dates:, without:, current:, last_export:,
              uncounted_dates: dates - AttendanceRecord.counted_in_summary.where(id: days.map(&:id)).pluck(:work_date),
              blocked_reason: blocked_reason(summary, current))
    end

    def blocked_reason(summary, current)
      if !summary.closed? then :not_closed
      elsif summary.may_change_by?(@previous[[ summary.user_id, summary.period.prev.label ]]) then :unsettled
      elsif summary.payroll_hours != current then :mismatch
      end
    end

    def last_exports(summaries)
      AttendanceHistory.backfilled_summary_exported.where(source_type: MonthlyAttendanceSummary.name, source_id: summaries.map(&:id))
                       .order(:id).index_by(&:source_id)
    end
  end
end
