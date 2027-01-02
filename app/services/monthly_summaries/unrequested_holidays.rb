# frozen_string_literal: true

module MonthlySummaries
  # 会社カレンダーの法定休日に、承認済みの休日出勤申請がないまま働いた日（SPEC §6.4・社労士確認 #30）。
  # その時間は「法定休日労働」に入らないので、月次 CSV の前に知らせる。{ 締めの id => Row }・該当のない締めは含まない。
  # 時間はいまの記録とカレンダーによる値で、締めた値とは限らない。値も状態も変えない。
  # summaries は policy_scope で絞った行を、締めと同じ組織の with_tenant 内で渡すこと。問い合わせは人数によらず一定
  class UnrequestedHolidays
    # own_days / previous_days = 当期の日・前の期の日（この期に付く週 40h 超に入っているものだけ）。[[日付, 実労働時間]]
    # overtime_hours / overtime_hours_over_60 = それらの日の時間のうち、この期の総残業・60h 超に入っている時間
    Row = Data.define(:own_days, :previous_days, :overtime_hours, :overtime_hours_over_60)

    def self.call(summaries:) = new(summaries).call

    def initialize(summaries)
      @summaries = summaries.to_a
    end

    def call
      # 別の組織の文脈では勤怠が見えず、「該当なし」と区別できないため止める（§3.6）
      @organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
      raise ArgumentError, "締めの組織の with_tenant 内で呼ぶこと" unless @summaries.all? { _1.organization_id == @organization.id }

      # 管理監督者には、休日の割増の規定が適用されない（労基法 41 条 2 号）。登録された区分に従う
      targets = @summaries.reject { _1.user.exempt_from_overtime? }
      return {} if targets.empty?

      @periods = targets.map(&:year_month).uniq.index_with { AttendancePeriod.new(organization: @organization, year_month: _1) }
      records = records_by_user(targets.map(&:user_id).uniq)
      targets.each_with_object({}) do |summary, result|
        row = row(summary.user, @periods[summary.year_month], records.fetch(summary.user_id, []))
        result[summary.id] = row if row
      end
    end

    private

    def window = @window ||= @periods.values.map { _1.week_window.first }.min..@periods.values.map { _1.week_window.last }.max
    def day_types = @day_types ||= CompanyCalendarResolver.new(organization: @organization).day_types(window.first, window.last)

    # 該当する日のある人だけ、重なる時間の計算に要る期間の記録を読む
    def records_by_user(user_ids)
      holidays = day_types.select { |_, type| type == :legal_holiday }.keys
      scope = AttendanceRecord.counted_in_summary
      found = scope.where(user_id: user_ids, work_date: holidays, is_holiday_work: false).distinct.pluck(:user_id)
      scope.where(user_id: found, work_date: window).includes(:work_pattern).order(:work_date).group_by(&:user_id)
    end

    def row(user, period, records)
      records = records.select { period.week_window.cover?(_1.work_date) }
      own, previous = records.select { unrequested?(_1) }.partition { period.range.cover?(_1.work_date) }
      previous = [] unless first_week_over_forty?(period, records)
      previous = previous.select { _1.actual_work_hours.positive? && WeeklyOvertimeCalculator.countable?(weekly_day(_1)) }
      return if own.empty? && previous.empty?

      all = calculate(user, period, records)
      rest = calculate(user, period, records - own - previous)
      Row.new(own_days: days(own), previous_days: days(previous),
              overtime_hours: all[:total_overtime_hours] - rest[:total_overtime_hours],
              overtime_hours_over_60: all[:overtime_hours_over_60] - rest[:overtime_hours_over_60])
    end

    def unrequested?(record) = Calculate.holiday_work?(record, day_types, holiday_basis: :calendar) && !record.is_holiday_work

    # 期初の週の週 40h 超は、前の期に働いた分も含めてこの期に付く
    def first_week_over_forty?(period, records)
      week = period.week_window.first..(period.week_window.first + 6)
      WeeklyOvertimeCalculator.call(period_range: week, days: records.select { week.cover?(_1.work_date) }.map { weekly_day(_1) }).positive?
    end

    def weekly_day(record) = Calculate.weekly_day(record, day_types)
    def calculate(user, period, records) = Calculate.new(user:, period:, day_types:, records:).attributes
    def days(records) = records.map { [ _1.work_date, _1.actual_work_hours ] }
  end
end
