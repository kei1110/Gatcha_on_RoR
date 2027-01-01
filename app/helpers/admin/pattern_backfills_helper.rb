# frozen_string_literal: true

module Admin
  module PatternBackfillsHelper
    # まだ計算に入れられない日（Clockings::BackfillCandidates::Row）の理由と、先にすること
    def backfill_blocked_note(row)
      case row.blocked_reason
      when :clock_out_missing
        row.record.user.active? ? "退勤が未入力です。本人の打刻変更が承認されてから入れられます" : "退勤が未入力です。退職した社員の退勤時刻は、このシステムでは入れられません"
      when :period_closed
        "#{row.period.label} の締めが提出済みです。差し戻してから入れ、再提出してください"
      when :unassigned
        "この日に有効な割当がありません。先に、この日を含む期間で割り当ててください（当時のパターンが無効なら、一時的に有効に戻し、終了日を付けて割り当てます）"
      end
    end

    def backfill_time(time, user) = time.in_time_zone(user.organization.time_zone).strftime("%-m/%-d %H:%M")

    def payroll_hour_label(column) = MonthlyAttendanceSummariesHelper::PAYROLL_HOUR_LABELS.fetch(column)
  end
end
