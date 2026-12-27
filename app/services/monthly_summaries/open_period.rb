# frozen_string_literal: true

module MonthlySummaries
  # 締め提出の入口になる「集計中」の行を、在籍者と当期に勤怠のある人に用意する（SPEC §13.4）。日次バッチから呼ぶ。
  # 提出画面は既存の行を起点にするため、行が無いと初めての締めを提出できない。
  # 集計はしない（値は既定の 0 のまま）。集計は提出時の Aggregate が行う。
  # 既存の行には触れない（ON CONFLICT DO NOTHING）ので、毎日呼んでよい。
  class OpenPeriod
    def self.call(date:)
      org = ActsAsTenant.current_tenant
      raise ActsAsTenant::Errors::NoTenantSet, "OpenPeriod は with_tenant 内で呼ぶこと（§3.6）" if org.nil?

      period = AttendancePeriod.containing(organization: org, date:)
      # 期の初日に働いて退職した人は、実行時点で在籍者から外れているため勤怠からも拾う
      worked = User.where(id: AttendanceRecord.where(work_date: period.range).select(:user_id))
      rows = User.active.or(worked).ids.map do |user_id|
        { organization_id: org.id, user_id:, year_month: period.label }
      end
      return if rows.empty?

      MonthlyAttendanceSummary.insert_all(rows, unique_by: %i[organization_id user_id year_month])
    end
  end
end
