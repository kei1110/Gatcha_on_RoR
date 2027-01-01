# frozen_string_literal: true

require "bigdecimal"

module MonthlySummaries
  # コンプライアンス判定（SPEC §8）が使う、社員 1 人・締め期間 1 つの数値（4-3b 設計 §3）。
  # 締めの状態によらず、渡された打刻から計算する。MonthlyAttendanceSummary の保存値は使わない（4-3a 設計 D2）。
  # 給与用の値との違いは 2 つ。フレックスの日は 1 日 8h 超ではなく総枠を超えた時間で数え、集計に入らない日の見込みも返す。
  # 管理監督者（exempt_from_overtime）はここでは除かない。面接指導の対象には含むため、判定する側で分ける
  class PeriodFigures
    # 時間の 2 系統。overtime: 時間外だけ（承認済みの法定休日労働を除く）/ combined: 時間外 + 法定休日労働（申請の有無によらない）。
    # 休日労働の基準が違うので、combined が overtime より小さいこともある（SPEC §8.2）。互いに代用しない
    Level = Data.define(:overtime, :combined)
    BASES = { overtime: :approved, combined: :calendar }.freeze

    # hours: この期に付く時間 / with_next: 期末の週の、翌期に付く週 40h 超を足した時間（社労士確認 #19・#33）
    Amount = Data.define(:hours, :with_next) do
      def next_hours = with_next - hours
    end

    # counted              : 集計に入った日だけの値（Level の中身は Amount・次の 2 つも同じ）
    # estimated            : 集計に入っていない日を、拘束時間（退勤 − 出勤）で足した値。退勤がない日は入らない（unknown を見る）
    # without_break        : 出勤と退勤がある日を、すべて拘束時間に置き換えた値（社労士確認 #31）
    # from_previous        : counted のうち、前の期に働いた分（期初の週の週 40h 超）
    # unrequested_holiday  : counted のうち、申請のない法定休日労働で増えている分（同 #30）・増やしている日が unrequested_holiday_dates
    # uncounted            : 出勤の打刻があるのに集計に入っていない記録 / unknown: そのうち退勤がない日がある（上限を出せない）
    # flextime             : フレックスの日がある / mixed: 通常とフレックスの勤務が混ざり、時間外を正確に出せない
    # over_forty_hours     : 週 40h を超えた時間（通達の算定式）。面接指導に使う。時間外とは別の数値
    Figures = Data.define(:period, :counted, :estimated, :without_break, :from_previous, :unrequested_holiday,
                          :unrequested_holiday_dates, :uncounted, :unknown, :flextime, :mixed, :over_forty_hours)

    # 計算に渡す 1 日分の値。勤怠を書き換えずに、時間だけを差し替える
    Day = Data.define(:organization_id, :user_id, :work_date, :is_holiday_work, :work_pattern, :actual_work_hours, :legal_overtime_hours)
    FLEXTIME = Data.define { def flextime? = true }.new

    # user は 1 人、records はその人の、出勤の打刻がある記録（status によらない。period.week_window の外は無視する）。
    # on_duty_ids はいま退勤を打てる記録の id（まだ終わっていない勤務は、漏れとして扱わない）。
    # period は current_tenant から作ること（AttendancePeriod は組織の違いを検出できない）。day_types は period.week_window の全日を含めること
    def self.call(user:, period:, records:, day_types:, on_duty_ids: [])
      new(user:, period:, records:, day_types:, on_duty_ids:).call
    end

    def initialize(user:, period:, records:, day_types:, on_duty_ids:)
      raise ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと" unless ActsAsTenant.current_tenant

      @user = user
      @period = period
      @day_types = day_types
      @on_duty_ids = on_duty_ids
      @records = records.select { period.week_window.cover?(_1.work_date) }
      ensure_own_records
    end

    def call
      counted = counted_records.map { counted_day(_1) }
      with_uncounted = counted + uncounted.select(&:clock_out).map { gross_day(_1) }
      gross = finished_records.map { gross_day(_1) }
      Figures.new(
        period: @period,
        counted: level { amount(counted, _1) },
        estimated: level { estimate(with_uncounted, _1) },
        without_break: level { estimate(gross, _1) },
        from_previous: level { from_previous(counted, _1) },
        unrequested_holiday: unrequested_holiday(counted),
        unrequested_holiday_dates: unrequested_holiday_dates(counted),
        uncounted:,
        unknown: uncounted.any? { _1.clock_out.nil? },
        flextime: flextimes.include?(true),
        mixed: flextimes.size > 1,
        over_forty_hours: Compliance::OverFortyHours.call(total_work_hours: calculate(counted).total_work_hours, calendar_days:)
      )
    end

    private

    # 集計に入らない記録は Calculate に渡らず、そこでの確認を通らないので、受け取ったところで確かめる
    def ensure_own_records
      raise ArgumentError, "社員の組織の with_tenant 内で呼ぶこと" unless @user.organization_id == ActsAsTenant.current_tenant.id
      return if @records.all? { _1.user_id == @user.id && _1.organization_id == @user.organization_id }

      raise ArgumentError, "別の社員か、別の組織の記録が含まれています"
    end

    def level(&) = Level.new(**BASES.transform_values(&))

    def counted_records = @counted_records ||= @records.select { counted?(_1) }

    # AttendanceRecord.counted_in_summary と同じ条件
    def counted?(record) = AttendanceRecord::WORKED_STATUSES.include?(record.status) && !record.actual_work_hours.nil?

    # 前の期にあるフレックスの日は、この期の値に入らないので見ない
    def uncounted
      @uncounted ||= @records.reject do |record|
        counted?(record) || @on_duty_ids.include?(record.id) ||
          (!@period.range.cover?(record.work_date) && record.work_pattern&.flextime?)
      end
    end

    # counted_records か uncounted のうち、出勤と退勤がある日
    def finished_records = (counted_records + uncounted).select(&:clock_out)

    def counted_day(record) = day(record, record.actual_work_hours, record.legal_overtime_hours)

    # 休憩を引かない拘束時間
    def gross_day(record)
      minutes = MinuteConversion.minutes_between(record.clock_in, record.clock_out)
      day(record, MinuteConversion.to_hours(minutes),
          MinuteConversion.to_hours([ minutes - OvertimeCalculator::LEGAL_DAILY_MINUTES, 0 ].max))
    end

    def day(record, actual_work_hours, legal_overtime_hours)
      Day.new(organization_id: record.organization_id, user_id: record.user_id, work_date: record.work_date,
              is_holiday_work: record.is_holiday_work, work_pattern: record.work_pattern, actual_work_hours:, legal_overtime_hours:)
    end

    # 勤務パターンが未割当の日は、通常とみなした値とフレックスとみなした値の大きいほうを使う。
    # ほかの日が通常だけの期では、フレックスとはみなさない
    def estimate(days, basis)
      normal = amount(days, basis, longest: true)
      return normal if days.none? { _1.work_pattern.nil? } || flextimes == [ false ]

      flex = amount(days.map { _1.work_pattern ? _1 : _1.with(work_pattern: FLEXTIME) }, basis, longest: true)
      Amount.new(hours: [ normal.hours, flex.hours ].max, with_next: [ normal.with_next, flex.with_next ].max)
    end

    # longest: 通常とフレックスが混ざる期で、時間外が長くなる見方をする
    def amount(days, basis, longest: false)
      hours = hours(days, basis, longest:)
      Amount.new(hours:, with_next: hours + to_next(days, basis))
    end

    # 通常の日の日次 8h 超 + 週 40h 超 + フレックスの日の総枠超（+ 合算では法定休日労働）。
    # フレックスの日は週 40h 超に入らない（WeeklyOvertimeCalculator）ので、日次の時間外を 0 にすれば Calculate をそのまま使える
    def hours(days, basis, longest: false)
      calculate = calculate(days.map { flextime?(_1) ? _1.with(legal_overtime_hours: BigDecimal("0")) : _1 })
      calculate.total_overtime_hours(holiday_basis: basis) + over_flex_frame(days, basis, longest:) +
        (basis == :calendar ? calculate.holiday_work_hours(holiday_basis: basis) : 0)
    end

    # 清算期間（締め期間と同じ 1 か月とみなす）の総枠を超えた時間（昭 63.1.1 基発 1 号・社労士確認 #18）
    def over_flex_frame(days, basis, longest:)
      within = in_period(days)
      flex = within.select { flextime?(_1) }
      return BigDecimal("0") if flex.empty?

      # フレックスの期間が何日かは分からない。期の全日数なら時間外は最も短く、最初から最後のフレックスの日までなら長くなる
      first, last = flex.map(&:work_date).minmax
      frame_days = longest && flex.size < within.size ? (last - first).to_i + 1 : calendar_days
      worked = flex.reject { holiday_work?(_1, basis) }.sum(BigDecimal("0"), &:actual_work_hours)
      Compliance::OverFortyHours.call(total_work_hours: worked, calendar_days: frame_days)
    end

    # 期末の週の、翌期に付く週 40h 超。土曜が翌期にある週だけを見る
    def to_next(days, basis)
      last = @period.range.last
      weekly(days.select { _1.work_date >= last.beginning_of_week(:sunday) }, (last + 1)..last.end_of_week(:sunday), basis)
    end

    # 期初の週の週 40h 超のうち、前の期に働いた日だけで超えている分（前の期の to_next と同じ値）
    def from_previous(days, basis)
      first = @period.range.first
      weekly(days.select { _1.work_date < first }, first..first.end_of_week(:sunday), basis)
    end

    def weekly(days, saturdays, basis)
      return BigDecimal("0") if days.empty? || saturdays.none?

      WeeklyOvertimeCalculator.call(period_range: saturdays,
                                    days: days.map { Calculate.weekly_day(_1, @day_types, holiday_basis: basis) })
    end

    # 申請のない法定休日労働を除いて計算し直した値との差
    def unrequested_holiday(days)
      rest = days.reject { unrequested_holiday?(_1) }
      return Level.new(overtime: BigDecimal("0"), combined: BigDecimal("0")) if rest.size == days.size

      level { hours(days, _1) - hours(rest, _1) }
    end

    # 外すと値が減る日だけ。前の期の日も、週 40h 超でこの期の時間外に入ることがある
    def unrequested_holiday_dates(days)
      candidates = days.select { unrequested_holiday?(_1) }
      level do |basis|
        candidates.select { |day| hours(days, basis) > hours(days.reject { _1.equal?(day) }, basis) }.map(&:work_date).sort
      end
    end

    def unrequested_holiday?(day) = holiday_work?(day, :calendar) && !day.is_holiday_work

    # 期内の、割当のある日の種類
    def flextimes = @flextimes ||= in_period(@records).filter_map(&:work_pattern).map(&:flextime?).uniq
    def holiday_work?(day, basis) = Calculate.holiday_work?(day, @day_types, holiday_basis: basis)
    def flextime?(day) = day.work_pattern&.flextime? || false
    def in_period(days) = days.select { @period.range.cover?(_1.work_date) }
    def calendar_days = @period.range.count
    def calculate(days) = Calculate.new(user: @user, period: @period, day_types: @day_types, records: days)
  end
end
