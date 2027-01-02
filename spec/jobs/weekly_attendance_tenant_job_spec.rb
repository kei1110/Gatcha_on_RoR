# frozen_string_literal: true

require "rails_helper"

RSpec.describe WeeklyAttendanceTenantJob, type: :job do
  it "渡された組織の文脈で、残業の上限を知らせる" do
    org = create(:organization)
    tenant = nil
    allow(Compliance::NotifyOvertimeLimits).to receive(:call) { tenant = ActsAsTenant.current_tenant }
    described_class.perform_now(org.id)
    expect(tenant).to eq(org)
  end

  it "積んだあとに組織が消えていたら、何もしない" do
    expect(Compliance::NotifyOvertimeLimits).not_to receive(:call)
    expect { described_class.perform_now(-1) }.not_to raise_error
  end
end
