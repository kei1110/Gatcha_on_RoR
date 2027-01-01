# frozen_string_literal: true

# 残業の上限の一覧の文（4-3b 設計 §2・§4.4）
module OvertimeLimitsHelper
  OVERTIME_LIMIT_NAMES = { monthly_45: "月 45 時間", annual_360: "年 360 時間", annual_720: "年 720 時間", months_over_45: "45 時間超が年 6 回",
                           monthly_100: "月 100 時間（休日労働を含む）", average_80: "複数月平均 80 時間（休日労働を含む）",
                           monthly_60: "月 60 時間（割増率）" }.freeze

  AGREEMENT_CHECK = "協定に特別条項がなければ、協定で延長できる時間を超えています。特別条項がある場合も、定めた時間・回数・手続きの範囲内かを確かめてください"
  SPECIAL_CLAUSE_CHECK = "特別条項で定められる上限を超えています。協定の期間と事業場を確かめてください"

  # [区分名, 超えたときの文]。45・360・720・6 回は協定の内容を縛る上限なので「違反」と言い切らない（SPEC §8.2）
  OVERTIME_LIMIT_EXCEEDED = {
    monthly_45: [ "超過", AGREEMENT_CHECK ], annual_360: [ "超過", AGREEMENT_CHECK ],
    annual_720: [ "超過", SPECIAL_CLAUSE_CHECK ], months_over_45: [ "超過", SPECIAL_CLAUSE_CHECK ],
    monthly_100: [ "違反", "単月 100 時間未満の上限に達しています" ], average_80: [ "違反", "複数月平均 80 時間以内の上限を超えています" ],
    monthly_60: [ "対象", "60 時間を超えた分は 50% 以上の割増の対象です" ]
  }.freeze

  OVERTIME_LIMIT_REASONS = { uncounted: "集計に入っていない日がある", next_week: "期末の週の時間が翌期に付いている",
                             mixed: "通常とフレックスが期の途中で変わっている" }.freeze

  def overtime_limit_label(verdict)
    { exceeded: OVERTIME_LIMIT_EXCEEDED.fetch(verdict.kind).first, needs_review: "要確認", break_only: "要確認（休憩）" }.fetch(verdict.status)
  end

  def overtime_limit_value(verdict, value = verdict.counted)
    case verdict.kind
    when :months_over_45 then "#{value} 回"
    when :average_80 then "#{verdict.figures.size} か月平均 #{limit_hours(value.ceil(2))}" # 80 をわずかに超えた値を 80.00 と示さない
    else limit_hours(value)
    end
  end

  def limit_hours(hours) = "#{number_with_precision(hours, precision: 2)} 時間"

  # 判定の値と並べて示すこと（確かめる日や、値に含まれる時間）。同じ文は 1 つにまとめる
  def overtime_limit_notes(row, summaries)
    [
      *row.verdicts.select(&:needs_review?).flat_map(&:figures).uniq.flat_map(&:uncounted).uniq.sort_by(&:work_date)
          .map { uncounted_limit_note(row, _1, summaries) },
      *next_week_notes(row), from_previous_note(row), unrequested_holiday_note(row), *flextime_notes(row),
      ("いま勤務中の記録があります。退勤すると値が変わります" if row.on_duty)
    ].compact.uniq
  end

  private

  def uncounted_limit_note(row, record, summaries)
    label = row.figures.map(&:period).find { _1.range.cover?(record.work_date) }&.label
    summary = summaries[[ row.user.id, label ]]
    note = if AttendanceRecord::WORKED_STATUSES.include?(record.status) then uncounted_note(record, summary)
    else "#{record.absent? ? "欠勤" : "休暇"}ですが打刻があります。働いた時間があるかを確かめてください"
    end
    safe_join([ "#{record.work_date}: #{note}", (link_to("締めの詳細", monthly_attendance_summary_path(summary), class: "text-blue-600 hover:underline") if summary) ].compact, " ")
  end

  def next_week_notes(row)
    row.verdicts.select { _1.reasons.include?(:next_week) }.flat_map do |verdict|
      figures = verdict.kind == :months_over_45 ? verdict.figures : verdict.figures.last(1)
      basis = limit_basis(verdict)
      figures.select { _1.estimated.public_send(basis).next_hours.positive? }.map do |figure|
        last = figure.period.range.last
        "#{last.beginning_of_week(:sunday).strftime("%-m/%-d")} からの週の #{limit_hours(figure.estimated.public_send(basis).next_hours)}は " \
          "#{figure.period.next.label} の期に付けています。#{figure.period.label} に足すと、上限を超えることがあります"
      end
    end
  end

  def from_previous_note(row)
    verdict = row.verdicts.find { _1.exceeded? && from_previous_hours(_1).positive? }
    return unless verdict

    previous = verdict.figures.first.period.prev.label
    "#{previous} の期に働いた #{limit_hours(from_previous_hours(verdict))}を含みます。#{previous} の判定でも同じ時間を足していることがあり、どちらか一方の期の時間です"
  end

  def from_previous_hours(verdict) = verdict.figures.first.from_previous.public_send(limit_basis(verdict))

  def unrequested_holiday_note(row)
    verdict = row.verdicts.select(&:exceeded?).max_by { unrequested_holiday_hours(_1) }
    return unless verdict && unrequested_holiday_hours(verdict).positive?

    dates = verdict.figures.flat_map(&:unrequested_holiday_dates).map { _1.strftime("%-m/%-d") }.join("、")
    "申請のない法定休日の労働（#{dates}）を #{limit_hours(unrequested_holiday_hours(verdict))}含みます。振替などで休日労働にあたらなければ、値が変わります"
  end

  def unrequested_holiday_hours(verdict) = verdict.figures.sum { _1.unrequested_holiday.public_send(limit_basis(verdict)) }

  def flextime_notes(row)
    figures = row.verdicts.select { _1.exceeded? || _1.needs_review? }.flat_map(&:figures).uniq
    [
      ("フレックスの日は、期間の総枠（暦日数 ÷ 7 × 40 時間）を超えた時間で計算しています。月次サマリと CSV は日ごとの 8 時間超で計算しているので、一致しません。" \
       "割増の支払いは別に確かめてください。清算期間が 1 か月でない場合や、完全週休 2 日の特例を使う場合は、値が変わります" if figures.any?(&:flextime)),
      ("期の途中で通常とフレックスが変わったため、時間外を正確に計算できません。実際はこれより長いことがあります" if figures.any?(&:mixed))
    ]
  end

  def limit_basis(verdict) = %i[monthly_100 average_80].include?(verdict.kind) ? :combined : :overtime
end
