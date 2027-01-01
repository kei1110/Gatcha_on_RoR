# frozen_string_literal: true

module Admin
  module LateEarlySettlementsHelper
    # 所定の時刻。time 列をそのまま整形すると時刻帯の換算が入るため、計算と同じ ScheduledWindow から出す。
    # 日別明細 CSV で所定が空欄になる日は、その理由を添える（休日に気づけるように）
    def scheduled_times(record, day_types)
      pattern = record.work_pattern
      return "—" if pattern.nil?

      window = ScheduledWindow.for(pattern:, work_date: record.work_date, zone: ActiveSupport::TimeZone[@user.organization.time_zone])
      start = window.start_at.strftime("%H:%M") unless record.day_part == :morning_half # 午前半休の日の始まりは、決まりがない
      times = "#{start}〜#{window.end_at_for(record.day_part).strftime("%H:%M")}"
      marks = [
        (t("activerecord.attributes.attendance_record.statuses.#{record.status}") unless record.day_part == :full),
        ("フレックス" if pattern.flextime?),
        ("休日出勤" if record.is_holiday_work),
        ("カレンダーでは休日" if day_types.fetch(record.work_date) != :weekday)
      ].compact
      "#{pattern.name}（#{[ times, *marks ].join("・")}）"
    end
  end
end
