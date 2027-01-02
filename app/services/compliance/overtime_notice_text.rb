# frozen_string_literal: true

module Compliance
  # 残業の上限の通知の題と本文（4-3b 設計 §5.2）。verdict は、確定の値で超えたか、期末の週の分を足すと超える判定。
  # ベルには題しか出ないので、題だけで、誰の・いつの・何の上限かが分かるようにする
  class OvertimeNoticeText
    include OvertimeText

    # period: 判定した期
    def initialize(user:, verdict:, period:)
      @user = user
      @verdict = verdict
      @period = period
    end

    def title
      combined = "時間外・休日労働"
      with_next = "は、翌期に付けた時間を含めると" unless @verdict.exceeded?
      "#{@user.name} さんの " +
        case @verdict.kind
        when :monthly_45 then "#{@period.label} の時間外労働が 45 時間を超えました"
        when :annual_360 then "#{@period.fiscal_year} 年度の時間外労働が 360 時間を超えました"
        when :annual_720 then "#{@period.fiscal_year} 年度の時間外労働が 720 時間を超えました"
        when :months_over_45 then "#{@period.fiscal_year} 年度に、時間外労働が 45 時間を超えた月が #{@verdict.counted} 回あります"
        when :monthly_100 then "#{@period.label} の#{combined}#{with_next || "が"} 100 時間以上です"
        when :average_80 then with_next ? "#{range} の#{combined}#{with_next}平均 80 時間を超えます" : "#{range} の#{combined}が、平均 80 時間を超えました"
        end
    end

    def body
      sentences = [
        value, limit, uncounted, (counted_elsewhere if @verdict.exceeded?), from_previous_note(@verdict), unrequested_holiday_note(@verdict),
        *flextime_notes(@verdict.figures), in_progress, "現在の打刻から計算した値です",
        "メニューの「残業の上限」で、締め期間に #{@period.label} を選ぶと内訳を確かめられます"
      ]
      sentences.compact.map { "#{_1}。" }.join
    end

    private

    def figures = @verdict.figures
    def range = "#{figures.first.period.label}〜#{figures.last.period.label}"
    def following = @period.next.label

    # 期末の週の、翌期に付けた時間。集計に入った日の分だけ
    def next_hours = figures.last.counted.public_send(@verdict.basis).next_hours

    def value
      case @verdict.kind
      when :monthly_45 then "時間外労働が #{limit_hours(@verdict.counted)}です"
      when :annual_360, :annual_720 then "#{range} の時間外労働が、合わせて #{limit_hours(@verdict.counted)}です"
      when :months_over_45 then "#{range} の #{figures.size} か月のうち、#{@verdict.counted} 回です。上限は年 #{LegalLimits::MONTHS_OVER_45_PER_YEAR} 回です"
      when :monthly_100 then monthly_100
      when :average_80 then average_80
      end
    end

    def monthly_100
      return "時間外と法定休日の労働が、合わせて #{combined_hours(@verdict.counted)}です" if @verdict.exceeded?

      "#{@period.label} の期は #{combined_hours(@verdict.counted)}です。#{with_next_week} #{combined_hours(@verdict.with_next_week)}です"
    end

    def average_80
      total = figures.sum { _1.counted.combined.hours } # 平均に月数を掛けて戻すと、割り切れないとき 0.01 時間増えて見える
      counted = "時間外と法定休日の労働は、#{range} の合計で #{limit_hours(total)}、1 か月あたり #{limit_hours(@verdict.counted)}です"
      return counted if @verdict.exceeded?

      "#{counted}。#{with_next_week}、合計 #{limit_hours(total + next_hours)}、1 か月あたり #{limit_hours(@verdict.with_next_week)}です"
    end

    def combined_hours(hours) = limit_hours(hours, atleast: true)
    def with_next_week = "#{following} の期に付けた #{limit_hours(next_hours)}（#{last_week_start(figures.last)} からの週）を含めると"

    def limit
      text = OVERTIME_LIMIT_EXCEEDED.fetch(@verdict.kind).last
      return text if @verdict.exceeded?

      "この時間を #{@period.label} の期の時間とみると、#{text}。同じ時間は #{following} の期の判定にも入ります。どちらか一方の期の時間です"
    end

    def uncounted
      days = figures.flat_map(&:uncounted).uniq.size
      "ほかに、集計に入っていない日が #{days} 日あります。実際の時間はこれより長いことがあります" if days.positive?
    end

    def in_progress
      return if @period.ended?

      @user.active? ? "期間の途中の値で、この後の勤務で増えることがあります" : "期間の途中の値です"
    end

    # 回数は、どの期に付くかで増えることも変わらないこともあるので書かない
    def counted_elsewhere
      return if @verdict.kind == :months_over_45 || !next_hours.positive?

      "#{last_week_start(figures.last)} からの週の #{limit_hours(next_hours)}は #{following} の期に付けており、この値には入っていません"
    end
  end
end
