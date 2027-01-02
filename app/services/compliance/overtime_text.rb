# frozen_string_literal: true

module Compliance
  # 残業の上限について、画面（OvertimeLimitsHelper）と通知（OvertimeNoticeText）で共通に使う文（4-3b 設計 §2・§4.4）
  module OvertimeText
    AGREEMENT_CHECK = "協定に特別条項がなければ、協定で延長できる時間を超えています。特別条項がある場合も、定めた時間・回数・手続きの範囲内かを確かめてください"
    SPECIAL_CLAUSE_CHECK = "特別条項で定められる上限を超えています。協定の期間と事業場を確かめてください"

    # [区分名, 超えたときの文]。45・360・720・6 回は協定の内容を縛る上限なので「違反」と言い切らない（SPEC §8.2）
    OVERTIME_LIMIT_EXCEEDED = {
      monthly_45: [ "超過", AGREEMENT_CHECK ], annual_360: [ "超過", AGREEMENT_CHECK ],
      annual_720: [ "超過", SPECIAL_CLAUSE_CHECK ], months_over_45: [ "超過", SPECIAL_CLAUSE_CHECK ],
      monthly_100: [ "違反", "単月 100 時間未満の上限に達しています" ], average_80: [ "違反", "複数月平均 80 時間以内の上限を超えています" ],
      monthly_60: [ "対象", "60 時間を超えた分は 50% 以上の割増の対象です" ]
    }.freeze

    # 上限はどれも整数なので、丸めて整数になるときだけ、判定と食い違って見えない側へ寄せる
    # （45.0014 の超過を 45.00、99.9971 の 100 時間未満を 100.00 と示さない）。atleast: ちょうどで超える判定
    def limit_hours(hours, atleast: false)
      rounded = hours.round(2)
      rounded = atleast ? hours.floor(2) : hours.ceil(2) if rounded == rounded.to_i
      "#{ActiveSupport::NumberHelper.number_to_rounded(rounded, precision: 2)} 時間"
    end

    private

    # 期末の週（締め日を含む週）の初めの日
    def last_week_start(figure) = figure.period.range.last.beginning_of_week(:sunday).strftime("%-m/%-d")

    # 回数の判定には書かない（この時間で回数が変わったとは限らない）
    def from_previous_note(verdict)
      return if verdict.kind == :months_over_45

      hours = verdict.figures.first.from_previous.public_send(verdict.basis)
      return unless hours.positive?

      previous = verdict.figures.first.period.prev.label
      "#{previous} の期に働いた #{limit_hours(hours)}を含みます。#{previous} の判定でも同じ時間を足していることがあり、どちらか一方の期の時間です"
    end

    # 時間外だけの判定と合算の判定では、休日労働にあたるときの動きが逆になる（暫定・社労士確認事項 #30）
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
end
