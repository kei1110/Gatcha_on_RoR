# frozen_string_literal: true

require "bigdecimal"

module Compliance
  # 労働時間の法定の上限（SPEC §8・4-3a 設計 §3.1）。テナントの設定では変えられない（鉄則 5）。
  # 行末の「超」「以上」は、抵触する側の比較。100 時間だけが「以上」
  module LegalLimits
    WEEKLY_HOURS                  = BigDecimal("40")  # 超。労基法 32 条 1 項
    PREMIUM_THRESHOLD_HOURS       = BigDecimal("60")  # 超。労基法 37 条 1 項ただし書
    MONTHLY_OVERTIME_HOURS        = BigDecimal("45")  # 超。労基法 36 条 4 項
    ANNUAL_OVERTIME_HOURS         = BigDecimal("360") # 超。労基法 36 条 4 項
    ANNUAL_SPECIAL_OVERTIME_HOURS = BigDecimal("720") # 超。労基法 36 条 5 項
    MONTHS_OVER_45_PER_YEAR       = 6                 # 超（回数）。労基法 36 条 5 項
    MONTHLY_COMBINED_HOURS        = BigDecimal("100") # 以上。労基法 36 条 6 項 2 号（「百時間未満であること」）
    # 次の 2 つは、同じ 80 でも根拠と母数が違うので共用しない
    MULTI_MONTH_AVERAGE_HOURS     = BigDecimal("80")  # 超。労基法 36 条 6 項 3 号
    MEDICAL_GUIDANCE_HOURS        = BigDecimal("80")  # 超。安衛則 52 条の 2 第 1 項
  end
end
