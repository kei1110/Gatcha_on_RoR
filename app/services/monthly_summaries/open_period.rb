# frozen_string_literal: true

module MonthlySummaries
  # 締め提出の入口になる「集計中」の行を、在籍者全員に用意する（SPEC §13.4）。日次バッチから呼ぶ。
  # 提出画面は既存の行を起点にするため、行が無いと初めての締めを提出できない。
  # 集計はしない（値は既定の 0 のまま）。集計は提出時の Aggregate が行う。
  # 既存の行には触れない（ON CONFLICT DO NOTHING）ので、毎日呼んでよい。
  class OpenPeriod
    def self.call(date:)
      org = ActsAsTenant.current_tenant
      raise ActsAsTenant::Errors::NoTenantSet, "OpenPeriod は with_tenant 内で呼ぶこと（§3.6）" if org.nil?

      year_month = AttendancePeriod.containing(organization: org, date:).label
      # insert_all は acts_as_tenant の注入を通らないため organization_id を明示する
      rows = User.active.ids.map { |user_id| { organization_id: org.id, user_id:, year_month: } }
      return if rows.empty?

      MonthlyAttendanceSummary.insert_all(rows, unique_by: %i[organization_id user_id year_month])
    end
  end
end
