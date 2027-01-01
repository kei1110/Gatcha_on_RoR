# frozen_string_literal: true

class AddLateEarlyStatusToAttendanceRecords < ActiveRecord::Migration[8.1]
  def change
    # 遅刻・早退の確認の状態（0 = 自動判定・1 = 未確認。後から計算に入れた日・SPEC §6.1）
    add_column :attendance_records, :late_early_status, :integer, null: false, default: 0
    # 未確認の日は、所定の時刻から決まる 5 列を判定しない（整数は enum のマッピングに依存・append-only）
    add_check_constraint :attendance_records, <<~SQL.squish, name: "attendance_records_unconfirmed_late_early_null"
      late_early_status <> 1 OR (is_late IS NULL AND late_minutes IS NULL AND is_early_leave IS NULL
                                 AND early_leave_minutes IS NULL AND scheduled_overtime_hours IS NULL)
    SQL
  end
end
