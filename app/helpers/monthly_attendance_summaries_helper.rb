# frozen_string_literal: true

module MonthlyAttendanceSummariesHelper
  # 集計に入らない日（AttendanceRecord.uncounted）の理由と直し方。見る人にできない操作は案内しない
  def uncounted_note(record, summary)
    case record.uncounted_reason
    when :clock_out_missing
      "退勤が未入力。#{clock_out_missing_fix(summary)}" \
        "#{"。勤務パターンも未割当のため、退勤時刻を入れても集計に入りません" if record.work_pattern_id.nil?}"
    when :pattern_unassigned
      "勤務パターンが未割当のため計算できません。差し戻しても直りません。出退勤の時刻は日別明細 CSV で確かめてください"
    when :not_calculated
      "労働時間を計算できていません。#{summary.closed? ? "上長か人事が差し戻し、再提出すると計算し直します" : "提出のときに計算し直します"}"
    end
  end

  private

  def clock_out_missing_fix(summary)
    if !summary.user.active? then "退職した社員の退勤時刻は、このシステムでは入れられません"
    elsif summary.closed? then "直すには、上長か人事が差し戻してから、本人が打刻変更を申請します"
    elsif summary.user == current_user then "提出する前に、打刻変更を申請してください（提出後は申請できません）"
    else "提出する前に、本人へ打刻変更の申請を依頼してください（提出後は申請できません）"
    end
  end
end
