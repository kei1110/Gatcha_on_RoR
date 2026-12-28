# frozen_string_literal: true

module Approvals
  # 承認インボックスの ClockChangeRequest 行（2-3 設計 §4）。approvable_type 別描画の 2 つ目。
  class ClockChangeRequestRowComponent < ViewComponent::Base
    CHANGE_LABELS = { "clock_in" => "出勤時刻", "clock_out" => "退勤時刻", "both" => "両方" }.freeze

    def initialize(assignment:)
      @assignment = assignment
      @ccr = assignment.approvable
    end

    def stage_label
      @ccr.single_stage? ? "単段（独立性なし）" : "第 #{@assignment.position} 段階"
    end

    def change_type_label = CHANGE_LABELS.fetch(@ccr.change_type, @ccr.change_type)

    # 対象日と違う日付は時刻だけだと気づけないため、日付も出す（夜勤の翌朝・日付の入力間違い）
    def fmt(time)
      return if time.nil?

      local = time.in_time_zone(@ccr.organization.time_zone)
      local.strftime(local.to_date == @ccr.attendance_record.work_date ? "%H:%M" : "%-m/%-d %H:%M")
    end
  end
end
