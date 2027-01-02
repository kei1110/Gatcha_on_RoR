# frozen_string_literal: true

module MonthlyAttendanceSummariesHelper
  PAYROLL_HOUR_LABELS = { total_work_hours: "総労働", total_overtime_hours: "総残業", overtime_hours_over_60: "60h 超",
                          holiday_work_hours: "法定休日労働", total_deep_night_hours: "深夜" }.freeze

  PREVIOUS_ROW_MISSING = "前の期の締めがないため、上の日の労働時間は CSV に出ません。支払いが済んでいなければ、人事が給与計算へ直接入れてください"

  # 週 40h を超えた時間は、働いた日の期の総労働にも入っている。片方だけを見ると、基本の賃金の二重払いか割増の漏れになる
  PAYMENT_CHECK = "基本の賃金と割増のそれぞれについて、支払いが済んでいるかを確かめてください"

  HOLIDAY_DOUBLE_COUNT = "休日労働として支払うときは、総残業と 60 時間を超える分に入っている同じ時間を、重ねて数えないでください"

  # 集計に入らない日（AttendanceRecord.uncounted）の理由と直し方。見る人にできない操作は案内しない。
  # summary はその日が属する期の締め（行がなければ nil）。次の期の画面にも出すので、どの期の操作かを月で示す
  def uncounted_note(record, summary)
    case record.uncounted_reason
    when :clock_out_missing
      "退勤が未入力。#{clock_out_missing_fix(record, summary)}" \
        "#{"。勤務パターンも未割当のため、退勤時刻が入ったあとで、人事が社員詳細で計算に入れる必要があります" if record.work_pattern_id.nil? && record.user.active?}"
    when :pattern_unassigned
      "勤務パターンが未割当のため計算できていません。#{pattern_unassigned_fix(summary)}"
    when :not_calculated
      "労働時間を計算できていません。#{not_calculated_fix(record, summary)}"
    end
  end

  # 前の期の漏れ（MonthlySummaries::PreviousPeriodGaps）があるとき、この期をどうするか。
  # この期だけを差し戻して再提出しても直らず、正しく数えてあった時間外まで消えることがある
  def previous_gap_guidance(records, summary, previous)
    fixable, unfixable = records.partition { gap_fixable?(_1, previous) }
    [
      (previous_gap_fix(fixable, summary, previous) if fixable.any?),
      ("#{"画面から直せない日（#{unfixable.map(&:work_date).join("、")}）は、前の期を直したあとで、" if fixable.any?}" \
        "#{unfixable_gap_guidance(summary)}" if unfixable.any?),
      (PREVIOUS_ROW_MISSING if previous.nil?) # 直せるかによらない。場合分けの中に書くと、出ない場合が残る
    ].compact
  end

  # 締めた値が現在の記録と違うときの直し方
  def outdated_guidance(previous_gaps, previous)
    if previous_gaps.empty? then "差し戻して再提出すると更新されます。"
    elsif previous_gaps.any? { gap_fixable?(_1, previous) } then "前の期に集計に入っていない日があります。この期を差し戻す前に、先に前の期を直してください（下の案内）。"
    else "差し戻して再提出すると更新されますが、前の期の集計に入っていない日の分は入りません。差し戻す前に、下の案内を確かめてください。"
    end
  end

  # 月次 CSV の確認画面で、後から計算に入れた日のある行に添える注意（MonthlySummaries::BackfilledRows::Row）
  def backfilled_row_notes(row, previous_gaps:, uncounted:, unrequested_holidays: nil)
    [
      (previous_backfilled_note(row.previous_dates, row.summary) if row.previous_dates.any?),
      (blocked_row_note(row, previous_gaps) unless row.selectable?),
      ("#{row.uncounted_dates.join("、")} は、いま集計に入っていません（計算に入れたあとで、休暇や打刻の変更がありました）" if row.uncounted_dates.any?),
      ("出勤したのに集計に入っていない日があります: #{uncounted.join("、")}" if uncounted),
      ("前の期に集計に入っていない日（#{previous_gaps.join("、")}）があり、総残業が少ない可能性があります" if previous_gaps),
      (unrequested_holidays_note(unrequested_holidays) if unrequested_holidays),
      (last_export_note(row) if row.last_export)
    ].compact
  end

  # 前の期の日は、この期の行を出しても労働時間が出ない。入っていると読むと、前の期の分が未払いになる
  def previous_backfilled_note(dates, summary)
    previous = summary.period.prev.label
    "#{dates.join("、")} は前の期（#{previous}）の日です。この期に入るのは、週 40 時間を超えた分だけです。その日の労働時間は #{previous} の締めの行に入ります（締めがなければ CSV に出ません）"
  end

  # 申請のない法定休日の出勤（MonthlySummaries::UnrequestedHolidays::Row）の、日付と時間。
  # 示す時間のすべてが総残業に入っているとは限らない。そのまま引くと正しい残業まで削るので、入っている時間を添える
  def unrequested_holidays_text(row)
    days = row.previous_days.map { |date, hours| "前の期の #{date}: #{two_decimals(hours)} 時間" } +
           row.own_days.map { |date, hours| "#{date}: #{two_decimals(hours)} 時間" }
    "（#{days.join("、")}）。" +
      if row.overtime_hours.positive?
        "このうち #{two_decimals(row.overtime_hours)} 時間が、この期の総残業に入ります" \
          "#{"（60 時間を超える分には #{two_decimals(row.overtime_hours_over_60)} 時間）" if row.overtime_hours_over_60.positive?}"
      else
        "この期の総残業には入りません"
      end
  end

  # 該当する日が 2 日以上ある人に添える。上の時間がどの日の分かは分からず、一部の日だけを休日労働として払うときに、引きすぎるため。
  # 日ごとの時間は足しても全体にならないことがあるので、全体の時間と並べる
  def unrequested_holidays_by_day_text(row)
    return if row.by_day.empty? || !row.overtime_hours.positive?

    days = row.by_day.map { |date, *hours| "#{date} は #{overlap_text(*hours)}" }
    "。この期の総残業と重なる時間は、すべての日が休日労働にあたるなら #{overlap_text(row.overtime_hours, row.overtime_hours_over_60)}、" \
      "1 日だけなら、#{days.join("、")}です#{"。2 日以上（すべてを除く）があたるときの時間は、示していません。日ごとの時間を足しても、正しい時間にならないことがあります" if days.size > 2}"
  end

  def unrequested_holidays_note(row)
    "承認済みの休日出勤申請がない、法定休日の出勤があります#{unrequested_holidays_text(row)}。この時間は「法定休日労働」に入っていません。" \
      "休日労働にあたるかを確かめ、#{PAYMENT_CHECK}。#{HOLIDAY_DOUBLE_COUNT}#{unrequested_holidays_by_day_text(row)}"
  end

  # 退職した社員の締めに添える注意（MonthlySummaries::RetireeCarryovers）。月次 CSV の確認の指紋にもこの文を使う。
  # 支払い済みかどうかは分からないので、金額の補い方は示さない
  def retiree_notes(summary, carryovers)
    [ ("この締めは未提出のため、人事が代理で提出するまで、この社員の #{summary.year_month} の行は月次 CSV に出ません" if summary.aggregating? && carryovers.any?) ].compact +
      carryovers.flat_map { carryover_notes(_1, summary.user) } +
      [ ("所定出勤日数には、退職後の日も含まれることがあります。所定と出勤の日数の差だけで、控除や支給を決めないでください" if summary.retired_without_work?) ].compact
  end

  private

  def overlap_text(hours, over_60)
    "#{two_decimals(hours)} 時間#{"（60 時間を超える分とは #{two_decimals(over_60)} 時間）" if over_60.positive?}"
  end

  def two_decimals(hours) = number_with_precision(hours, precision: 2)

  def carryover_notes(carryover, user)
    [
      carryover.outgoing? ? outgoing_hours(carryover) : incoming_hours(carryover),
      ("後から計算に入れた日があるため、#{carryover.to.label} の月次 CSV には、人事が選んだときだけこの社員の行が入ります" if carryover.outgoing? && carryover.backfilled? && !carryover_lost?(carryover)),
      "この週の労働時間は、#{carryover.worked_labels.join(" と ")} の総労働にも数えます",
      ("承認済みの休日出勤申請がない、法定休日の出勤（#{carryover.unapproved_holidays.join("、")}）を含みます。休日労働として支払うときは、同じ時間を重ねて数えないでください" if carryover.unapproved_holidays.any?),
      *carryover_payment(carryover, user)
    ].compact
  end

  def carryover_week(carryover) = carryover.week.minmax.map { _1.strftime("%-m/%-d") }.join("〜")

  def outgoing_hours(carryover)
    to = carryover.to.label
    hours = "#{carryover_week(carryover)} の週の、週 40 時間を超えた #{carryover.hours} 時間（現在の記録による値）は、"
    proxy = "人事が #{carryover.to.submittable_from} 以降に代理で提出すると、#{to} の月次 CSV に出ます"
    if carryover.following.nil?
      hours + (carryover_lost?(carryover) ? "#{to} の締めがないため、CSV の総残業に出ません" : "#{to} の締めに入る予定です。#{proxy}")
    elsif carryover.following.aggregating? then "#{hours}#{to} の締めに入ります。#{proxy}"
    elsif carryover.following.deferred? then "#{hours}#{to} の締めに付きます。#{to} は差戻し中のため、再提出するまで、CSV には差し戻す前の値が出ます"
    else "#{hours}#{to} の締めに付きます。締めたあとで記録が変わっていれば、#{to} の CSV に入っている時間とは違うことがあります"
    end
  end

  def incoming_hours(carryover)
    hours = "前の期（#{carryover.from.label}）から続く週（#{carryover_week(carryover)}）の、週 40 時間を超えた #{carryover.hours} 時間（現在の記録による値）"
    row = carryover.following
    if row.aggregating? then "#{hours}が、この期に付きます"
    elsif row.deferred? then "#{hours}が、この期に付きます。差戻し中のため、再提出するまで、月次 CSV には差し戻す前の値が出ます"
    elsif row.recalculation_needed? then "#{hours}が、この期に付きます。締めた値は現在の記録と一致していないことがあるので、締めの総残業と見比べてください"
    else "#{hours}が、この期の総残業に付きます。締めたあとで記録が変わっていれば、月次 CSV に入っている時間とは違うことがあります"
    end
  end

  def carryover_payment(carryover, user)
    if user.exempt_from_overtime
      [ "管理監督者として登録されています。管理監督者にあたる人には、時間外と休日の割増の規定は適用されません（深夜の割増は必要です）。この時間を支払うかは、社内の扱いを確かめてください" ]
    elsif !carryover.outgoing?
      [ "退職のときなどに支払い済みの分があれば、月次 CSV の値で支払うと二重になります。#{PAYMENT_CHECK}" ]
    else
      to = carryover.to.label
      [ "退職した人の賃金は、本人などの権利者から請求があれば、7 日以内に支払う定めがあります（労基法 23 条 1 項）。請求がないときの支払日も、社内の定めを確かめてください",
        if carryover_lost?(carryover) then "#{PAYMENT_CHECK}。済んでいない分があれば、人事が給与計算へ直接入れてください"
        elsif carryover.following.nil? || carryover.following.aggregating? then "#{PAYMENT_CHECK}。先に支払うときは、#{to} の CSV で重ねて支払わないよう、給与の記録に残してください"
        else "#{to} の分として支払い済みのことがあります。#{PAYMENT_CHECK}。済んでいない分を先に支払うときは、重ねて支払わないよう、給与の記録に残してください"
        end ]
    end
  end

  # 次の期の締めの行がなく、もう作られない（Clockings::BackfillPattern と同じ判定。締め日の翌日のうちは、まだ作られることがある）
  def carryover_lost?(carryover) = carryover.following.nil? && ActsAsTenant.current_tenant.today > carryover.to.submittable_from

  def blocked_row_note(row, previous_gaps)
    case row.blocked_reason
    when :not_closed then "差戻し中のため、CSV に入れられません。再提出すると選べます"
    when :unsettled then "前の期が未提出か差戻し中のため、CSV に入れられません。前の期の申請を片付けてから提出してください（人事が代わりに提出できます）"
    when :mismatch
      columns = PAYROLL_HOUR_LABELS.select { |column, _| row.summary.payroll_hours[column] != row.current[column] }.values.join("・")
      fix = previous_gaps ? "差し戻すと正しい時間外まで消えることがあります。締めの詳細の案内を確かめ、入れられないときは、値を確かめて給与計算へ直接入れてください" : "差し戻して再提出すると選べます"
      "締めの値が現在の記録と違うため（#{columns}）、CSV に入れられません。#{fix}"
    end
  end

  def last_export_note(row)
    at = row.last_export.created_at.in_time_zone(row.summary.organization.time_zone).strftime("%-m/%-d %H:%M")
    "#{at} に、この社員を入れて出力しています（#{last_export_comparison(row.last_export.note, row.summary)}）。二重に取り込まないよう確かめてください"
  end

  # 監査の note は読み取って使わない決まりだが、前回の値との比較だけは、固定の文が含まれるかで見る
  def last_export_comparison(note, summary)
    return "値は今と違います: #{note}" unless note.include?(summary.payroll_hours_text)
    return "時間は今と同じ。遅刻・早退の回数は記録されていません" unless note.match?(/遅刻 \d+ 回/) # 回数を残す前の監査

    note.include?(summary.late_early_counts_text) ? "値は今と同じ" : "値は今と違います: #{note}"
  end

  # 勤務パターンが未割当で退勤済みの日は、前の期の締めや在籍によらず、人事が計算に入れられる。
  # それ以外は、前の期の締めがないと再提出で計算し直せず、本人の打刻変更しか手段がない
  def gap_fixable?(record, previous)
    record.uncounted_reason == :pattern_unassigned || (record.uncounted_fixable? && (previous.present? || record.user.active?))
  end

  def pattern_unassigned_fix(summary)
    who = current_user.hr_admin? ? "社員詳細で、割当がなければ割り当ててから計算に入れてください" : "人事に、社員詳細で計算に入れるよう依頼してください"
    if summary.nil? then who
    elsif summary.closed? then "上長か人事が #{summary.year_month} を差し戻してから計算に入れ、再提出します。#{who}"
    else "#{summary.year_month} を提出する前に、#{who}"
    end
  end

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

  def previous_gap_fix(records, summary, previous)
    if previous.nil? && records.all? { _1.uncounted_reason == :pattern_unassigned }
      summary.closed? ? "計算に入れると、この期を自動で照合します。不一致の警告が出たら、上長か人事が差し戻し、再提出してください" : "先に計算に入れてから、この期を提出してください"
    elsif previous.nil?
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
