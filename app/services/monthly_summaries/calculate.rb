# frozen_string_literal: true

require "bigdecimal"

module MonthlySummaries
  # 締め期間の数値を、打刻と会社カレンダーから計算する（SPEC §4.13/§5.2・4-3a 設計 §3.2）。勤怠と締めの行は書かない。
  # 保存は Aggregate、コンプライアンス判定の読み口は PeriodFigures。
  # インスタンスを直接使うときは、user の組織の with_tenant 内で使うこと。period は user の組織から作ること（AttendancePeriod は組織を公開せず、違っても検出できない）
  class Calculate
    # 休日労働とみなす条件（4-3a 設計 D8）。
    # approved: 承認済みの休日出勤 かつ 法定休日（保存値・給与・時間外だけの判定） / calendar: 法定休日なら申請の有無によらない（合算の判定）
    HOLIDAY_BASES = %i[approved calendar].freeze

    # 保存する 9 列（MonthlyAttendanceSummary::AGGREGATE_COLUMNS）
    def self.call(user:, period:, day_types: nil)
      ActsAsTenant.with_tenant(user.organization) { new(user:, period:, day_types:).attributes }
    end

    # 指定した日の記録を除いて計算した値。週 40h 超は週全体で決まるので、その日の時間を引くだけでは合わない
    def self.without(user:, period:, dates:)
      ActsAsTenant.with_tenant(user.organization) { new(user:, period:, except_dates: dates).attributes }
    end

    # 現在の勤怠から数えた時間外（60h 超はここから決まる）。締めた行との照合に使う
    def self.overtime_hours(user:, period:)
      ActsAsTenant.with_tenant(user.organization) { new(user:, period:).total_overtime_hours }
    end

    # WeeklyOvertimeCalculator に渡す 1 日分の値。週 40h に数えない日の条件を PreviousPeriodGaps と共有する
    def self.weekly_day(record, day_types, holiday_basis: :approved)
      { date: record.work_date,
        actual_hours: record.actual_work_hours || 0,
        daily_legal_overtime_hours: record.legal_overtime_hours || 0,
        legal_holiday_work: holiday_work?(record, day_types, holiday_basis:),
        flextime: record.work_pattern&.flextime? || false } # 3-1 設計 D7・未割当は false
    end

    # 日の区分が渡されていなければ KeyError にする（黙って「法定休日でない」と扱わない）
    def self.holiday_work?(record, day_types, holiday_basis: :approved)
      raise ArgumentError, "unknown holiday_basis: #{holiday_basis.inspect}" unless HOLIDAY_BASES.include?(holiday_basis)

      legal_holiday = day_types.fetch(record.work_date) == :legal_holiday
      legal_holiday && (holiday_basis == :calendar || record.is_holiday_work)
    end

    # day_types を渡すときは period.week_window の全日を含めること。
    # records は読み込み済みの記録（同じ名前の属性を持つ値でもよい）。集計の母数（counted_in_summary）に絞るのは渡す側。
    # except_dates は自分で読むときだけ効く
    def initialize(user:, period:, day_types: nil, except_dates: [], records: nil)
      @user = user
      @period = period
      @day_types = day_types
      @except_dates = except_dates
      @records = own_records(records) if records
    end

    def attributes
      {
        scheduled_work_days:    @period.range.count { day_types.fetch(_1) == :weekday },
        work_days:              in_period.size,
        total_work_hours:       total_work_hours,
        total_deep_night_hours: sum_hours(in_period, :deep_night_hours),
        holiday_work_hours:     holiday_work_hours,
        total_overtime_hours:   total_overtime_hours,
        overtime_hours_over_60: [ total_overtime_hours - Compliance::LegalLimits::PREMIUM_THRESHOLD_HOURS, BigDecimal("0") ].max,
        late_days:              in_period.count(&:is_late),
        early_leave_days:       in_period.count(&:is_early_leave)
      }
    end

    def total_work_hours = sum_hours(in_period, :actual_work_hours)

    def holiday_work_hours(holiday_basis: :approved)
      sum_hours(in_period.select { holiday_work?(_1, holiday_basis) }, :actual_work_hours)
    end

    # 日次 legal OT 寄与（period.range 内・法定休日除く）＋ 週次 extra（週末土曜が period.range 内）。
    # 日次=各日の属する締め期間／週次=土曜の属する締め期間（二重の帰属軸・3-1 設計 §3.3）。
    def total_overtime_hours(holiday_basis: :approved)
      sum_hours(in_period.reject { holiday_work?(_1, holiday_basis) }, :legal_overtime_hours) + weekly_overtime_hours(holiday_basis)
    end

    private

    # 記録を calculator が食える値配列へ写すだけ。分配は WeeklyOvertimeCalculator（3-1 設計 D8）。
    def weekly_overtime_hours(holiday_basis)
      WeeklyOvertimeCalculator.call(period_range: @period.range,
                                    days: records.map { self.class.weekly_day(_1, day_types, holiday_basis:) })
    end

    # 窓は week_window（期初の週の、前の期の側を含む）
    def records
      ensure_own_tenant

      @records ||= AttendanceRecord.counted_in_summary.where(user: @user, work_date: @period.week_window)
                                   .where.not(work_date: @except_dates)
                                   .includes(:work_pattern).to_a
    end

    # 別の組織の文脈では勤怠が見えず、「0 時間」と区別できないため止める（§3.6）
    def ensure_own_tenant
      raise ArgumentError, "社員の組織の with_tenant 内で使うこと" unless ActsAsTenant.current_tenant&.id == @user.organization_id
    end

    # 渡された記録は読むときのスコープを通っていないので、ここで持ち主を確かめる
    def own_records(records)
      ensure_own_tenant
      unless records.all? { _1.user_id == @user.id && _1.organization_id == @user.organization_id }
        raise ArgumentError, "別の社員の記録が含まれています"
      end

      records.select { @period.week_window.cover?(_1.work_date) }
    end

    # 日次集計の母数 = period.range 内の出勤行
    def in_period
      @in_period ||= records.select { @period.range.cover?(_1.work_date) }
    end

    def day_types
      @day_types ||= CompanyCalendarResolver.new(organization: @user.organization)
                                            .day_types(@period.week_window.first, @period.week_window.last)
    end

    def holiday_work?(record, holiday_basis) = self.class.holiday_work?(record, day_types, holiday_basis:)

    def sum_hours(records, attr)
      records.sum(BigDecimal("0")) { _1.public_send(attr) || 0 }
    end
  end
end
