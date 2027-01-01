# frozen_string_literal: true

module Clockings
  # 勤務パターンが未割当のまま打刻した日と、いま計算に入れられるか（SPEC §6.1）。
  # 条件はここだけに置く。社員詳細の一覧と、実行（BackfillPattern・行ロックの後）の両方が使う
  class BackfillCandidates
    # blocked_reason: nil = 入れられる / :clock_out_missing / :period_closed / :unassigned
    Row = Data.define(:record, :period, :summary, :pattern, :blocked_reason) do
      def eligible? = blocked_reason.nil?
    end

    def self.scope(user) = user.attendance_records.uncounted.where(work_pattern_id: nil)

    def self.call(user:)
      # 別の組織の文脈では勤怠が見えず、「該当なし」と区別できないため止める（§3.6）
      raise ArgumentError, "社員の組織の with_tenant 内で呼ぶこと" unless ActsAsTenant.current_tenant&.id == user.organization_id

      records = scope(user).order(:work_date).to_a
      labels = records.map { period_of(user, _1.work_date).label }.uniq
      rows(user:, records:, summaries: MonthlyAttendanceSummary.where(user:, year_month: labels).index_by(&:year_month))
    end

    # summaries = { "YYYY-MM" => 締めの行 }（その日の期の行。無ければキーなし）
    def self.rows(user:, records:, summaries:)
      pattern_ids = records.to_h { |r| [ r.work_date, Clockings.snapshot_pattern_id(user, r.work_date) ] }
      patterns = WorkPattern.where(id: pattern_ids.values.compact.uniq).index_by(&:id)
      records.map do |record|
        period = period_of(user, record.work_date)
        summary = summaries[period.label]
        pattern = patterns[pattern_ids[record.work_date]]
        Row.new(record:, period:, summary:, pattern:, blocked_reason: blocked_reason(record, summary, pattern))
      end
    end

    def self.period_of(user, date) = AttendancePeriod.containing(organization: user.organization, date:)

    def self.blocked_reason(record, summary, pattern)
      if record.clock_out.nil? then :clock_out_missing
      elsif summary&.closed? then :period_closed
      elsif pattern.nil? then :unassigned
      end
    end
    private_class_method :blocked_reason
  end
end
