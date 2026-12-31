# frozen_string_literal: true

module MonthlySummaries
  # コンプライアンス判定（SPEC §8）が使う締め期間の数値（4-3a 設計 §3.3）。
  # 締めの状態によらず、常に現在の打刻から計算する。MonthlyAttendanceSummary の保存値は使わない（同 D2）。
  # 集計に入っていない日（AttendanceRecord.uncounted）は全項目から抜ける。漏れがある期間の値は下限の値。
  # 管理監督者（exempt_from_overtime）はここでは除かない。面接指導の対象には含むため、判定する側で分ける
  class PeriodFigures
    # total_overtime_hours       : 時間外（承認済みの法定休日労働を除く）。月 45h・年 360h・年 720h・年 6 回・月 60h に使う
    # overtime_and_holiday_hours : 時間外 + 法定休日労働（申請の有無によらない）。単月 100h・複数月平均 80h に使う。
    #                              休日労働の基準が違うため、total_overtime_hours に休日労働を足した値とは限らない
    # over_forty_hours           : 週 40h を超えた時間（通達の算定式）。面接指導に使う
    Figures = Data.define(:total_overtime_hours, :overtime_and_holiday_hours, :over_forty_hours)

    # day_types を渡すときは period.week_window の全日を含めること
    def self.call(user:, period:, day_types: nil)
      ActsAsTenant.with_tenant(user.organization) do
        calculate = Calculate.new(user:, period:, day_types:)
        Figures.new(
          total_overtime_hours: calculate.total_overtime_hours,
          overtime_and_holiday_hours: calculate.total_overtime_hours(holiday_basis: :calendar) +
                                      calculate.holiday_work_hours(holiday_basis: :calendar),
          over_forty_hours: Compliance::OverFortyHours.call(total_work_hours: calculate.total_work_hours,
                                                            calendar_days: period.range.count)
        )
      end
    end
  end
end
