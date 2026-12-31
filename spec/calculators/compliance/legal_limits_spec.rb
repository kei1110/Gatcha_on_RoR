# frozen_string_literal: true

require "rails_helper"

RSpec.describe Compliance::LegalLimits do
  # 期待値はリテラルで書く（定数どうしを比べると、値の誤りを検出できない）
  {
    WEEKLY_HOURS: "40", PREMIUM_THRESHOLD_HOURS: "60", MONTHLY_OVERTIME_HOURS: "45",
    ANNUAL_OVERTIME_HOURS: "360", ANNUAL_SPECIAL_OVERTIME_HOURS: "720", MONTHLY_COMBINED_HOURS: "100",
    MULTI_MONTH_AVERAGE_HOURS: "80", MEDICAL_GUIDANCE_HOURS: "80"
  }.each do |name, hours|
    it "#{name} は #{hours} 時間" do
      expect(described_class.const_get(name)).to be_a(BigDecimal).and eq(BigDecimal(hours))
    end
  end

  it "月 45 時間超の回数は年 6 回" do
    expect(described_class::MONTHS_OVER_45_PER_YEAR).to be_an(Integer).and eq(6)
  end
end
