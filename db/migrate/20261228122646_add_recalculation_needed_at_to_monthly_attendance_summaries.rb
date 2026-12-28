# frozen_string_literal: true

class AddRecalculationNeededAtToMonthlyAttendanceSummaries < ActiveRecord::Migration[8.1]
  def change
    # 締めた値が現在の勤怠と一致しないと分かった日時（SPEC §6.6）。NULL = 不一致は見つかっていない
    add_column :monthly_attendance_summaries, :recalculation_needed_at, :timestamptz
  end
end
