# frozen_string_literal: true

require "rails_helper"

RSpec.describe DailyAttendanceTenantJob, type: :job do
  it "with_tenant(org) 内で Detect.call(date: org.today.prev_day) を呼ぶ" do
    org = create(:organization)

    expect(AttendanceAnomalies::Detect).to receive(:call) do |date:|
      expect(date).to eq(org.today.prev_day)
      expect(ActsAsTenant.current_tenant).to eq(org) # §3.6 テナント文脈内
    end

    described_class.perform_now(org.id)
  end

  it "前日を含む締め期間の行を作る（期の初日の実行では前の期）" do
    org = create(:organization)
    ActsAsTenant.with_tenant(org) { create(:user) }
    travel_to(Time.utc(2026, 3, 31, 17)) { described_class.perform_now(org.id) } # 日本時間 4/1 2:00
    ActsAsTenant.with_tenant(org) do
      expect(MonthlyAttendanceSummary.pluck(:year_month)).to eq([ "2026-03" ])
    end
  end

  it "検知が失敗しても締めの行は作り、例外は握り潰さない" do
    org = create(:organization)
    ActsAsTenant.with_tenant(org) { create(:user) }
    allow(AttendanceAnomalies::Detect).to receive(:call).and_raise("boom")
    expect { described_class.perform_now(org.id) }.to raise_error("boom")
    expect(ActsAsTenant.with_tenant(org) { MonthlyAttendanceSummary.count }).to eq(1)
  end

  it "org 削除済み（nil）なら何もしない（§11⑪ 削除レース耐性）" do
    expect(AttendanceAnomalies::Detect).not_to receive(:call)
    expect { described_class.perform_now(-1) }.not_to raise_error
  end
end
