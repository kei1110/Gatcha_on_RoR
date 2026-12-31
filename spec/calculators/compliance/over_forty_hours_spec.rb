# frozen_string_literal: true

require "rails_helper"

RSpec.describe Compliance::OverFortyHours do
  def call(hours, days) = described_class.call(total_work_hours: BigDecimal(hours), calendar_days: days)

  it "28 日で 240 時間なら 80 ちょうど" do
    expect(call("240", 28)).to eq(80)
  end

  # 30 日: 240 − 30 × 40 ÷ 7 = 68.571…、31 日: 259 − 177.142… = 81.857…、245 − 177.142… = 67.857…
  { [ "240", 30 ] => "68.57", [ "259", 31 ] => "81.86", [ "245", 31 ] => "67.86" }.each do |(hours, days), expected|
    it "#{days} 日で #{hours} 時間なら #{expected}（小数 2 桁に丸めて比べる）" do
      expect(call(hours, days).round(2)).to eq(BigDecimal(expected))
    end
  end

  it "結果は丸めない" do
    expect(call("259", 31)).not_to eq(call("259", 31).round(2))
  end

  it "総枠ちょうどなら 0、下回っても負にしない" do
    expect(call("160", 28)).to eq(0)
    expect(call("159.99", 28)).to eq(0)
  end
end
