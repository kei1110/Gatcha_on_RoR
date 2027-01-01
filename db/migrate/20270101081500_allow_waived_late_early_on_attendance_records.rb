# frozen_string_literal: true

class AllowWaivedLateEarlyOnAttendanceRecords < ActiveRecord::Migration[8.1]
  NULL_COLUMNS = "is_late IS NULL AND late_minutes IS NULL AND is_early_leave IS NULL " \
                 "AND early_leave_minutes IS NULL AND scheduled_overtime_hours IS NULL"

  # 戻す前に、2 の行を 1 へ直すこと。古い CHECK は 2 を通すが、古いコードは読めず、その日の保存が失敗する
  def change
    remove_check_constraint :attendance_records, "late_early_status <> 1 OR (#{NULL_COLUMNS})", name: "attendance_records_unconfirmed_late_early_null"
    # 2 = 問わない（人事が遅刻・早退を判断しないと決めた日・SPEC §6.1）。整数は enum のマッピングに依存・append-only
    add_check_constraint :attendance_records, "late_early_status IN (0, 1, 2)", name: "attendance_records_late_early_status_known"
    # 自動判定でない日は、所定の時刻から決まる 5 列を持たない
    add_check_constraint :attendance_records, "late_early_status = 0 OR (#{NULL_COLUMNS})", name: "attendance_records_undetermined_late_early_null"
  end
end
