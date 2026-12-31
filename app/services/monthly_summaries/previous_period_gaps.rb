# frozen_string_literal: true

module MonthlySummaries
  # 前の期の末尾にある、集計に入っていない日（AttendanceRecord.uncounted）のうち、その期の時間外を少なくしているおそれのある日。
  # 週 40h 超は土曜が属する期に付くため、前の期の漏れで次の期の値が減る（SPEC §6.4）。{ 締めの id => [記録] }・該当のない締めは含まない。
  # 入っていない日を法定の 8h 働いたと見込み、期初の週が 40h を超えるときだけ示す（週 5 日なら、入っても値は変わらない）。
  # 1 日が週 40h 超を増やすのは 8h まで（超えた分は日次の時間外）なので、8h と見込めば見落とさない。
  # 値も状態も変えない。締めと同じ組織の with_tenant 内で呼ぶこと。問い合わせは人数によらず一定
  class PreviousPeriodGaps
    ASSUMED_HOURS = BigDecimal(OvertimeCalculator::LEGAL_DAILY_MINUTES) / 60

    def self.call(summaries:) = new(summaries).call

    def initialize(summaries)
      @summaries = summaries.to_a
    end

    def call
      # 別の組織の文脈では勤怠が見えず、「漏れなし」と区別できないため止める（§3.6）
      @organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
      raise ArgumentError, "締めの組織の with_tenant 内で呼ぶこと" unless @summaries.all? { _1.organization_id == @organization.id }

      rows = first_week_records
      return {} if rows.empty?

      @day_types = CompanyCalendarResolver.new(organization: @organization).day_types(*rows.values.flatten.map(&:work_date).minmax)
      @summaries.each_with_object({}) do |summary, result|
        gaps = gaps_in(periods[summary.year_month], rows.fetch(summary.user_id, []))
        result[summary.id] = gaps if gaps.any?
      end
    end

    private

    def periods
      @periods ||= @summaries.map(&:year_month).uniq.index_with { AttendancePeriod.new(organization: @organization, year_month: _1) }
    end

    # 期初日より前（前の期）にある、期初の週の日。期初が日曜なら空
    def lead(period) = period.week_window.first...period.range.first

    # 期初の週だけを見る。期の後ろの週を混ぜると、そこの週 40h 超を拾ってしまう
    def first_week(period) = period.week_window.first..(period.week_window.first + 6)

    # { user_id => [記録] }・前の期の側に漏れのある人だけ
    def first_week_records
      weeks = periods.values.reject { lead(_1).none? }
      return {} if weeks.empty?

      user_ids = AttendanceRecord.uncounted.where(user_id: @summaries.map(&:user_id).uniq, work_date: weeks.map { lead(_1) })
                                 .distinct.pluck(:user_id)
      return {} if user_ids.empty?

      scope = AttendanceRecord.where(user_id: user_ids, work_date: weeks.map { first_week(_1) })
      scope.merge(AttendanceRecord.uncounted).or(scope.where(status: Aggregate::WORKED_STATUSES).calculated)
           .includes(:work_pattern).order(:work_date).group_by(&:user_id)
    end

    def gaps_in(period, records)
      week = records.select { first_week(period).cover?(_1.work_date) }
      days = week.map { day(_1) }
      return [] unless WeeklyOvertimeCalculator.call(period_range: first_week(period), days:).positive?

      week.zip(days).select { |record, day| uncounted?(record) && lead(period).cover?(record.work_date) && WeeklyOvertimeCalculator.countable?(day) }.map(&:first)
    end

    def day(record)
      day = Aggregate.weekly_day(record, @day_types)
      uncounted?(record) ? day.merge(actual_hours: ASSUMED_HOURS) : day
    end

    def uncounted?(record) = record.actual_work_hours.nil?
  end
end
