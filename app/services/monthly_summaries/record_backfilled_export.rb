# frozen_string_literal: true

module MonthlySummaries
  # 後から計算に入れた日のある行を、人事が選んで月次 CSV に入れたことを監査に残す（SPEC §6.4・§4.14）。
  # 出力より先に呼ぶこと。全員分を 1 つのトランザクションで書き、失敗したら出力させない
  class RecordBackfilledExport
    # rows = BackfilledRows::Row の配列
    def self.call(actor:, rows:)
      raise Pundit::NotAuthorizedError, "人事だけが実行できます" unless actor.hr_admin? && actor.active?
      raise Pundit::NotAuthorizedError, "別の組織の締めです" unless rows.all? { _1.summary.organization_id == actor.organization_id }

      ActsAsTenant.with_tenant(actor.organization) do
        AttendanceHistory.transaction { rows.each { |row| create(actor, row) } }
      end
    end

    def self.create(actor, row)
      summary = row.summary
      note = [ "#{summary.year_month} の月次 CSV に入れて出力", "計算に入れた日: #{row.dates.join("、")}", summary.payroll_hours_text, summary.late_early_counts_text,
               ("本人による実行" if actor.id == summary.user_id) ].compact.join("。")
      AttendanceHistory.create!(organization: summary.organization, user: summary.user, actor:, source: summary,
                                event_type: :backfilled_summary_exported, event_date: summary.period.range.last, note:)
    end
    private_class_method :create
  end
end
