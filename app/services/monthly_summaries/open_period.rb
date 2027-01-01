# frozen_string_literal: true

module MonthlySummaries
  # 締め提出の入口になる「集計中」の行を用意する（SPEC §13.4）。日次バッチから呼ぶ。
  # 対象は、在籍者・当期に勤怠のある人・期初の週の週 40h 超が当期に付き得る人。
  # 提出画面は既存の行を起点にするため、行が無いと初めての締めを提出できない。
  # 集計はしない（値は既定の 0 のまま）。集計は提出時の Aggregate が行う。
  # 既存の行には触れない（ON CONFLICT DO NOTHING）ので、毎日呼んでよい。
  class OpenPeriod
    # 期初の週のうち前の期の側だけで週 40h を超えるのに要る、出勤の日数。1 日が週 40h 超を増やすのは法定の 8h まで
    MIN_CARRYOVER_DAYS = Compliance::LegalLimits::WEEKLY_HOURS.to_i * 60 / OvertimeCalculator::LEGAL_DAILY_MINUTES + 1

    def self.call(date:)
      org = ActsAsTenant.current_tenant
      raise ActsAsTenant::Errors::NoTenantSet, "OpenPeriod は with_tenant 内で呼ぶこと（§3.6）" if org.nil?

      period = AttendancePeriod.containing(organization: org, date:)
      # 期の初日に働いて退職した人は、実行時点で在籍者から外れているため勤怠からも拾う
      worked = User.where(id: AttendanceRecord.where(work_date: period.range).select(:user_id))
      rows = User.active.or(worked).or(carried_over(period)).ids.map do |user_id|
        { organization_id: org.id, user_id:, year_month: period.label }
      end
      return if rows.empty?

      MonthlyAttendanceSummary.insert_all(rows, unique_by: %i[organization_id user_id year_month])
    end

    # 締め日をまたぐ週の途中で退職した人。週 40h 超は土曜が属する期に付くので、当期の行がないと消える（社労士確認 #33）。
    # 計算されていない日も数える。打刻変更の承認や人事の操作で、あとから計算に入ることがある
    def self.carried_over(period)
      lead = period.week_window.first...period.range.first
      User.where(id: AttendanceRecord.where(work_date: lead).where.not(clock_in: nil)
                                     .group(:user_id).having("COUNT(*) >= ?", MIN_CARRYOVER_DAYS).select(:user_id))
    end
    private_class_method :carried_over
  end
end
