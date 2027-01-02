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

  BREAK_CHECK = "要確認（休憩）は、集計した値では上限以内ですが、所定の休憩を取っていなかった場合は超えます。休憩を取れていたかを確かめてください"

  def overtime_limit_label(verdict)
    { exceeded: OVERTIME_LIMIT_EXCEEDED.fetch(verdict.kind).first, needs_review: "要確認", break_only: "要確認（休憩）" }.fetch(verdict.status)
  end

  def overtime_limit_value(verdict, value = verdict.counted)
    return "#{value} 回" if verdict.kind == :months_over_45

    hours = limit_hours(value, atleast: verdict.kind == :monthly_100)
    verdict.kind == :average_80 ? "#{verdict.figures.size} か月平均 #{hours}" : hours
  end

  # 上限はどれも整数なので、丸めて整数になるときだけ、判定と食い違って見えない側へ寄せる
  # （45.0014 の超過を 45.00、99.9971 の 100 時間未満を 100.00 と示さない）。atleast: ちょうどで超える判定
  def limit_hours(hours, atleast: false)
    rounded = hours.round(2)
    rounded = atleast ? hours.floor(2) : hours.ceil(2) if rounded == rounded.to_i
    "#{number_with_precision(rounded, precision: 2)} 時間"
  end

  # 値に関わる期。最初の期の、期初の週の前の側にある日のために、その前の期も入れる
  def overtime_limit_periods(row) = [ row.figures.first.period.prev, *row.figures.map(&:period) ]

  # 判定の値と並べて示すこと（確かめる日や、値に含まれる時間）。「要確認」の理由（Verdict#reasons）は、必ずこのどれかで説明する
  def overtime_limit_notes(row, summaries)
    exceeded, others = row.verdicts.partition(&:exceeded?)
    review = others.select(&:needs_review?)
    [
      *review.flat_map(&:figures).uniq.flat_map(&:uncounted).uniq.sort_by(&:work_date).map { uncounted_limit_note(row, _1, summaries) },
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
    week = "#{figure.period.range.last.beginning_of_week(:sunday).strftime("%-m/%-d")} からの週の"
    hours = figure.estimated.public_send(basis).next_hours
    moved = if hours == figure.counted.public_send(basis).next_hours then "#{week} #{limit_hours(hours)}は #{following} の期に付けています"
    else "集計に入っていない日を足すと、#{week} #{limit_hours(hours)}が #{following} の期に付きます"
    end
    "#{moved}。#{label} に足すと、上限を超えることがあります"
  end

  def from_previous_note(verdict)
    hours = verdict.figures.first.from_previous.public_send(verdict.basis)
    return unless hours.positive?

    previous = verdict.figures.first.period.prev.label
    "#{previous} の期に働いた #{limit_hours(hours)}を含みます。#{previous} の判定でも同じ時間を足していることがあり、どちらか一方の期の時間です"
  end

  # 時間外だけの判定と合算の判定では、休日労働にあたるときの動きが逆になる（社労士確認 #30）
  def unrequested_holiday_note(verdict)
    figures = verdict.figures.select { _1.unrequested_holiday.public_send(verdict.basis).positive? }
    return if figures.empty?

    dates = figures.flat_map { _1.unrequested_holiday_dates.public_send(verdict.basis) }.uniq.map { _1.strftime("%-m/%-d") }.join("、")
    "申請のない法定休日の労働（#{dates}）を #{limit_hours(figures.sum { _1.unrequested_holiday.public_send(verdict.basis) })}含みます。" +
      if verdict.basis == :combined then "振替などで休日労働にあたらなければ、値が変わります"
      elsif verdict.kind == :months_over_45 then "休日労働にあたる場合は、この時間が外れ、回数が減ることがあります"
      else "休日労働にあたる場合は、この時間が外れて値が小さくなります"
      end
  end

  def flextime_notes(figures)
    [
      ("フレックスの日は、期間の総枠（暦日数 ÷ 7 × 40 時間）を超えた時間で計算しています。月次サマリと CSV は日ごとの 8 時間超で計算しているので、一致しません。" \
       "割増の支払いは別に確かめてください。清算期間が 1 か月でない場合や、完全週休 2 日の特例を使う場合は、値が変わります" if figures.any?(&:flextime)),
      ("期の途中で通常とフレックスが変わったため、時間外を正確に計算できません。実際はこれより長いことがあります" if figures.any?(&:mixed))
    ]
  end
end
