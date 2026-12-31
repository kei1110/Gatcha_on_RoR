# frozen_string_literal: true

module MonthlyAttendanceSummariesHelper
  # 集計に入らない日（AttendanceRecord.uncounted）の理由と直し方。見る人にできない操作は案内しない。
  # summary はその日が属する期の締め（行がなければ nil）。次の期の画面にも出すので、どの期の操作かを月で示す
  def uncounted_note(record, summary)
    case record.uncounted_reason
    when :clock_out_missing
      "退勤が未入力。#{clock_out_missing_fix(record, summary)}" \
        "#{"。勤務パターンも未割当のため、退勤時刻を入れても集計に入りません" if record.work_pattern_id.nil?}"
    when :pattern_unassigned
      "勤務パターンが未割当のため計算できません。差し戻しても直りません。#{recorded_times(record, summary)}"
    when :not_calculated
      "労働時間を計算できていません。#{not_calculated_fix(record, summary)}"
    end
  end

  # 前の期の漏れ（MonthlySummaries::PreviousPeriodGaps）があるとき、この期をどうするか。
  # この期だけを差し戻して再提出しても直らず、正しく数えてあった時間外まで消えることがある
  def previous_gap_guidance(records, summary, previous)
    fixable, unfixable = records.partition { gap_fixable?(_1, previous) }
    [
      (previous_gap_fix(summary, previous) if fixable.any?),
      ("#{"画面から直せない日（#{unfixable.map(&:work_date).join("、")}）は、前の期を直したあとで、" if fixable.any?}" \
        "#{unfixable_gap_guidance(summary)}" if unfixable.any?)
    ].compact
  end

  # 締めた値が現在の記録と違うときの直し方
  def outdated_guidance(previous_gaps, previous)
    if previous_gaps.empty? then "差し戻して再提出すると更新されます。"
    elsif previous_gaps.any? { gap_fixable?(_1, previous) } then "前の期に集計に入っていない日があります。この期を差し戻す前に、先に前の期を直してください（下の案内）。"
    else "差し戻して再提出すると更新されますが、前の期の集計に入っていない日の分は入りません。差し戻す前に、下の案内を確かめてください。"
    end
  end

  private

  # 前の期の締めがないと再提出で計算し直せず、本人の打刻変更しか手段がない
  def gap_fixable?(record, previous) = record.uncounted_fixable? && (previous.present? || record.user.active?)

  def clock_out_missing_fix(record, summary)
    if !record.user.active? then "退職した社員の退勤時刻は、このシステムでは入れられません"
    elsif summary.nil? then "直すには、本人が打刻変更を申請します"
    elsif summary.closed? then "直すには、上長か人事が差し戻してから、本人が打刻変更を申請します"
    elsif summary.user == current_user then "#{summary.year_month} を提出する前に、打刻変更を申請してください（提出後は申請できません）"
    else "#{summary.year_month} を提出する前に、本人へ打刻変更の申請を依頼してください（提出後は申請できません）"
    end
  end

  def not_calculated_fix(record, summary)
    if summary&.closed? then "上長か人事が差し戻し、再提出すると計算し直します"
    elsif summary then "#{summary.year_month} を提出するときに計算し直します"
    elsif record.user.active? then "本人が打刻変更を申請し、承認されると計算し直します"
    else "退職した社員で、その期の締めもないため、このシステムでは直せません。#{recorded_times(record, summary)}"
    end
  end

  def recorded_times(record, summary)
    return "出退勤の時刻は #{summary.year_month} の日別明細 CSV で確かめてください" if summary

    zone = record.organization.time_zone
    "出退勤の記録は #{[ record.clock_in, record.clock_out ].map { _1.in_time_zone(zone).strftime("%-m/%-d %H:%M") }.join(" 〜 ")} です"
  end

  def previous_gap_fix(summary, previous)
    if previous.nil?
      "前の期の締めがないため、直してもこの期は自動では照合されません。" \
        "#{summary.closed? ? "直したあとで、上長か人事がこの期を差し戻し、再提出してください" : "直してから、この期を提出してください"}"
    elsif summary.closed?
      "この期だけを差し戻しても直りません。先に前の期を直して提出してください。そのあとで、この期に不一致の警告が出ていれば、上長か人事が差し戻し、再提出します"
    else
      "先に前の期を直して提出してから、この期を提出してください"
    end
  end

  # 締めた値にその日が入っていたかは、値の差からは分からない（前の期のほかの日を直しても差が出る）。
  # 足す時間を決めつけず、その日を入れて計算し直すよう案内する
  def unfixable_gap_guidance(summary)
    "人事が実際に働いた時刻を確かめ、その日を入れてこの期の総残業を計算し直し、CSV の値との差を給与計算で調整してください。" \
      "1 日 8 時間を超える分は前の期に付き、週 40 時間を超える分とは重ねて数えません。月 60 時間を超える分も変わることがあります" \
      "#{"。この期を再提出しても、その日の分は入りません（締めたときに入っていた場合は消えます）" unless summary.aggregating?}"
  end
end
