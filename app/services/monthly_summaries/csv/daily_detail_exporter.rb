# frozen_string_literal: true

module MonthlySummaries
  module Csv
    # 日別明細 CSV（§6.4・1 行=1 実在 AR・3-3 設計 §4/§5）。
    # records は controller が period.range で事前 .to_a した AR 配列（work_pattern も読み込み済み）・time_zone は組織 TZ。
    # day_types は records の全日を含む { 日付 => 会社カレンダーの区分 }。本体は応答を返すときに遅れて動くので、ここで DB を引かない
    class DailyDetailExporter
      def self.call(records:, time_zone:, day_types:) = new(records:, time_zone:, day_types:).call

      def initialize(records:, time_zone:, day_types:)
        @records = records
        @time_zone = time_zone
        @day_types = day_types
      end

      def call
        Enumerator.new do |y|
          y << Row::BOM + Row.line(I18n.t("monthly_summaries.csv.detail_headers"))
          @records.each { |r| y << Row.line(row_for(r), time_zone: @time_zone) }
        end
      end

      private

      def row_for(record)
        worked = worked?(record)
        [
          record.work_date, record.clock_in, record.clock_out,
          record.actual_work_hours, record.legal_overtime_hours, record.deep_night_hours,
          (record.late_minutes if worked), (record.early_leave_minutes if worked),
          I18n.t("activerecord.attributes.attendance_record.statuses.#{record.status}"),
          (I18n.t("activerecord.attributes.attendance_record.late_early_statuses.#{record.late_early_status}") if worked),
          (scheduled_hours(record) if worked)
        ]
      end

      # 計算済みの出勤した日か。違う日（未計算・全休・欠勤）は、判定済みに見えないよう遅刻・早退と所定を空欄にする
      def worked?(record) = !record.actual_work_hours.nil? && AttendanceRecord::WORKED_STATUSES.include?(record.status)

      # 実労働と比べるための所定労働時間。登録された値をそのまま出し、始業・終業から計算し直さない（半休は 1 日の半分の目安）。
      # 所定と比べられない日（平日でない日・休日出勤・フレックス・勤務パターンなし）は空欄
      def scheduled_hours(record)
        pattern = record.work_pattern
        return if pattern.nil? || pattern.flextime? || record.is_holiday_work || @day_types.fetch(record.work_date) != :weekday

        record.day_part == :full ? pattern.standard_work_hours : (pattern.standard_work_hours / 2).round(2)
      end
    end
  end
end
