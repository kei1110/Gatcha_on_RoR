# frozen_string_literal: true

module MonthlySummaries
  # 無効にした社員の、締め日をまたぐ週の週 40h 超（SPEC §6.4・社労士確認 #33）。この時間は土曜が属する期に付くので、
  # 前の期の締めだけを見て精算すると漏れ、手で精算したあとで次の期の CSV を使うと二重になる。
  # { 締めの id => [Carryover] }・該当のない締めは含まない。1 つの締めが、次の期へ出る側と前の期から入る側の両方になることがある。
  # hours は現在の記録による値で、締めた値とは限らない。値も状態も変えない。
  # 締めと同じ組織の with_tenant 内で呼ぶこと。following_rows は、見る人に見せてよい次の期の行。問い合わせは人数によらず一定
  class RetireeCarryovers
    # from / to = またぐ週の、前の期と次の期。following = to の締めの行（なければ nil。入る側では、その締め自身）
    # worked_labels = この週に働いた日が属する期 / unapproved_holidays = 承認済みの休日出勤申請がない法定休日の出勤で、hours に入っている日
    # backfilled = to の値に影響する「後から計算に入れた日」がある（月次 CSV には、人事が選んだときだけ入る）
    Carryover = Data.define(:direction, :week, :hours, :from, :to, :following, :worked_labels, :unapproved_holidays, :backfilled) do
      def outgoing? = direction == :outgoing
      def backfilled? = backfilled
    end

    def self.call(summaries:, following_rows:) = new(summaries, following_rows).call

    def initialize(summaries, following_rows)
      @summaries = summaries.to_a
      @following = following_rows.index_by { [ _1.user_id, _1.year_month ] }
    end

    def call
      # 別の組織の文脈では勤怠が見えず、「該当なし」と区別できないため止める（§3.6）
      @organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
      unless (@summaries + @following.values).all? { _1.organization_id == @organization.id }
        raise ArgumentError, "締めの組織の with_tenant 内で呼ぶこと"
      end

      @retirees = @summaries.reject { _1.user.active? }
      return {} if weeks.empty?

      @retirees.each_with_object({}) do |summary, result|
        found = [ carryover(summary, :incoming), carryover(summary, :outgoing) ].compact
        result[summary.id] = found if found.any?
      end
    end

    private

    # 次の期のラベル => { from:, to:, week: }。期初が日曜なら、またぐ週はない
    def weeks
      @weeks ||= @retirees.map(&:year_month).uniq.flat_map { |label| period(label).then { [ _1, _1.next ] } }.uniq(&:label)
                          .reject { _1.week_window.first == _1.range.first }
                          .to_h { |to| [ to.label, { from: to.prev, to:, week: to.week_window.first..(to.week_window.first + 6) } ] }
    end

    def period(label) = AttendancePeriod.new(organization: @organization, year_month: label)

    def carryover(summary, direction)
      label = direction == :incoming ? summary.year_month : period(summary.year_month).next.label
      return unless (from, to, week = weeks[label]&.values_at(:from, :to, :week))

      worked = records.fetch(summary.user_id, []).select { week.cover?(_1.work_date) }
      days = worked.map { Calculate.weekly_day(_1, day_types) }
      hours = WeeklyOvertimeCalculator.call(period_range: week, days:)
      counted = days.select { WeeklyOvertimeCalculator.countable?(_1) && _1[:actual_hours].positive? }.map { _1[:date] }
      # 前の期に週 40h に数える日がなければ、この週の時間はすべて次の期のもの
      return unless hours.positive? && counted.any? { from.range.cover?(_1) }

      Carryover.new(direction:, week:, hours:, from:, to:,
                    following: direction == :incoming ? summary : @following[[ summary.user_id, label ]],
                    worked_labels: [ from, to ].select { |p| counted.any? { p.range.cover?(_1) } }.map(&:label),
                    unapproved_holidays: counted.select { day_types.fetch(_1) == :legal_holiday },
                    backfilled: backfilled_dates.fetch(summary.user_id, []).any? { to.week_window.cover?(_1) })
    end

    def user_ids = @retirees.map(&:user_id).uniq

    def records
      @records ||= AttendanceRecord.counted_in_summary.where(user_id: user_ids, work_date: weeks.values.map { _1[:week] })
                                   .includes(:work_pattern).order(:work_date).group_by(&:user_id)
    end

    def backfilled_dates
      @backfilled_dates ||= AttendanceRecord.backfilled.where(user_id: user_ids, work_date: weeks.values.map { _1[:to].week_window })
                                            .pluck(:user_id, :work_date).group_by(&:first).transform_values { |rows| rows.map(&:last) }
    end

    def day_types
      @day_types ||= CompanyCalendarResolver.new(organization: @organization).day_types(*weeks.values.flat_map { _1[:week].minmax }.minmax)
    end
  end
end
