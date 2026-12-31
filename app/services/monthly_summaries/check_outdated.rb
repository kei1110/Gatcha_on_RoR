# frozen_string_literal: true

module MonthlySummaries
  # 締めた行の時間外を現在の勤怠と照合し、違えば印（recalculation_needed_at）を付け、同じなら外す（SPEC §6.6）。
  # 週 40h 超は期初日を含む週の日曜から数えるため、前の期の勤怠を直すと、締めた後でも正しい値が変わる。
  # 集計値と status は変えない（3-2 設計 D7）。直すには差し戻して再提出する。
  # 比べるのは、期の外の日を読む唯一の系統である時間外だけ。週に由来する列を足すときは、ここにも足すこと。
  # 呼び出し側が行をロックしてから呼ぶこと（ロック前の値と比べると、直した行に印を付け直し得る）
  class CheckOutdated
    # newly_marked = 今回初めて印が付いた（通知するか）
    Result = Data.define(:outdated, :newly_marked, :current_overtime_hours) do
      def outdated? = outdated
      def newly_marked? = newly_marked
    end

    def self.call(summary:)
      current_overtime_hours = summary.current_overtime_hours
      outdated = summary.total_overtime_hours != current_overtime_hours
      newly_marked = outdated && !summary.recalculation_needed?
      summary.update!(recalculation_needed_at: outdated ? (summary.recalculation_needed_at || Time.current) : nil)
      Result.new(outdated:, newly_marked:, current_overtime_hours:)
    end
  end
end
