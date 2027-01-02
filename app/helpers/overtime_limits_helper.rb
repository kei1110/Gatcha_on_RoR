# frozen_string_literal: true

# 残業の上限の一覧の文（4-3b 設計 §2・§4.4）
module OvertimeLimitsHelper
  include Compliance::OvertimeText

  OVERTIME_LIMIT_NAMES = { monthly_45: "月 45 時間", annual_360: "年 360 時間", annual_720: "年 720 時間", months_over_45: "45 時間超が年 6 回",
                           monthly_100: "月 100 時間（休日労働を含む）", average_80: "複数月平均 80 時間（休日労働を含む）",
                           monthly_60: "月 60 時間（割増率）" }.freeze

  BREAK_CHECK = "要確認（休憩）は、集計した値では上限以内ですが、所定の休憩を取っていなかった場合は超えます。休憩を取れていたかを確かめてください"

  def overtime_limit_label(verdict)
    { exceeded: OVERTIME_LIMIT_EXCEEDED.fetch(verdict.kind).first, needs_review: "要確認", break_only: "要確認（休憩）" }.fetch(verdict.status)
  end

  def overtime_limit_value(verdict, value = verdict.counted)
    return "#{value} 回" if verdict.kind == :months_over_45

    hours = limit_hours(value, atleast: verdict.kind == :monthly_100)
    verdict.kind == :average_80 ? "#{verdict.figures.size} か月平均 #{hours}" : hours
  end

  # 値に関わる期。最初の期の、期初の週の前の側にある日のために、その前の期も入れる
  def overtime_limit_periods(row) = [ row.figures.first.period.prev, *row.figures.map(&:period) ]

  # 判定の値と並べて示すこと（確かめる日や、値に含まれる時間）。「要確認」の理由（Verdict#reasons）は、必ずこのどれかで説明する
  def overtime_limit_notes(row, summaries)
    exceeded, others = row.verdicts.partition(&:exceeded?)
    review = others.select(&:needs_review?)
    [
      *(exceeded + review).flat_map(&:figures).uniq.flat_map(&:uncounted).uniq.sort_by(&:work_date).map { uncounted_limit_note(row, _1, summaries) },
      *review.flat_map { |verdict| verdict.next_week.map { next_week_note(_1, verdict.basis) } },
      *by_kinds(exceeded) { from_previous_note(_1) },
      *by_kinds(exceeded) { unrequested_holiday_note(_1) },
      *flextime_notes((exceeded + review).flat_map(&:figures).uniq),
      (BREAK_CHECK if others.any? { _1.status == :break_only }),
      (on_duty_note if row.on_duty)
    ].compact.uniq
  end

  def on_duty_note = "いま勤務中の記録があります。退勤すると値が変わります"

  private

  def uncounted_limit_note(row, record, summaries)
    label = overtime_limit_periods(row).find { _1.range.cover?(record.work_date) }&.label
    summary = summaries[[ row.user.id, label ]]
    note = if AttendanceRecord::WORKED_STATUSES.include?(record.status) then uncounted_note(record, summary)
    else "#{record.absent? ? "欠勤" : "休暇"}ですが打刻があります。働いた時間があるかを確かめてください"
    end
    safe_join([ "#{record.work_date}: #{note}", (link_to("締めの詳細", monthly_attendance_summary_path(summary), class: "text-blue-600 hover:underline") if summary) ].compact, " ")
  end

  # 判定ごとに値の範囲が違うので、どの判定の話かを先に書く。同じ文になる判定は 1 つにまとめる
  def by_kinds(verdicts)
    verdicts.group_by { yield _1 }.filter_map do |note, list|
      "#{list.map { OVERTIME_LIMIT_NAMES.fetch(_1.kind) }.join("・")}: #{note}" if note
    end
  end

  def next_week_note(figure, basis)
    label, following = figure.period.label, figure.period.next.label
    week = "#{last_week_start(figure)} からの週の"
    hours = figure.estimated.public_send(basis).next_hours
    moved = if hours == figure.counted.public_send(basis).next_hours then "#{week} #{limit_hours(hours)}は #{following} の期に付けています"
    else "集計に入っていない日を足すと、#{week} #{limit_hours(hours)}が #{following} の期に付きます"
    end
    "#{moved}。#{label} に足すと、上限を超えることがあります"
  end
end
