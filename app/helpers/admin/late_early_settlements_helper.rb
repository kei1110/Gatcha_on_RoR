# frozen_string_literal: true

module Admin
  module LateEarlySettlementsHelper
    # 所定の時刻。time 列をそのまま整形すると時刻帯の換算が入るため、計算と同じ ScheduledWindow から出す
    def scheduled_times(record)
      pattern = record.work_pattern
      return "—" if pattern.nil?

      window = ScheduledWindow.for(pattern:, work_date: record.work_date, zone: ActiveSupport::TimeZone[record.organization.time_zone])
      half = "・#{t("activerecord.attributes.attendance_record.statuses.#{record.status}")}" unless record.day_part == :full
      "#{pattern.name}（#{window.start_at.strftime("%H:%M")}〜#{window.end_at.strftime("%H:%M")}#{half}）"
    end
  end
end
