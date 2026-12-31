# frozen_string_literal: true

require "bigdecimal"

module Compliance
  # 面接指導の対象を決める「週 40 時間を超えた時間」（安衛則 52 条の 2・SPEC §8.7・4-3a 設計 D4）。
  # 総労働時間 −（計算期間の総暦日数 ÷ 7）× 40（平成 18 年 2 月 24 日 基発第 0224003 号）。
  # 36 協定の時間外（日次 8h 超 + 週 40h 超）とは別の数値で、大小はどちらにもなる。互いに代用しない。
  # calendar_days は締め期間全体の日数。経過日数で割ると、月初に数日働いただけで過大になる。丸めは表示する側で行う
  module OverFortyHours
    def self.call(total_work_hours:, calendar_days:)
      # 先に 7 で割ると整数除算になる
      [ total_work_hours - LegalLimits::WEEKLY_HOURS * calendar_days / 7, BigDecimal("0") ].max
    end
  end
end
