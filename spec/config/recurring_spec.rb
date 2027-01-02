# frozen_string_literal: true

require "rails_helper"
require "fugit"

RSpec.describe "config/recurring.yml" do
  let(:schedules) do
    YAML.load_file(Rails.root.join("config/recurring.yml")).fetch("production")
        .transform_values { |task| Fugit.parse(task.fetch("schedule")) }
  end

  it "daily_attendance は日本時間の 2 時に動く" do
    next_time = schedules.fetch("daily_attendance").next_time(Time.utc(2026, 6, 1))
    expect(next_time.to_t.utc).to eq(Time.utc(2026, 6, 1, 17)) # 翌日 02:00 JST
  end

  it "weekly_attendance は日本時間の月曜 3 時に動く" do
    next_time = schedules.fetch("weekly_attendance").next_time(Time.utc(2026, 6, 2)) # 火曜
    expect(next_time.to_t.utc).to eq(Time.utc(2026, 6, 7, 18)) # 6/8（月）3:00 JST
  end

  # 時刻帯が無いと config.time_zone（未設定 = UTC）で解釈され、日本時間とずれる
  it "時刻を指定する定期ジョブは時刻帯を明記する" do
    without_zone = schedules.select { |_, cron| cron.hours && cron.timezone.nil? }
    expect(without_zone.keys).to be_empty
  end
end
