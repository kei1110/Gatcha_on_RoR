# frozen_string_literal: true

require "rails_helper"

RSpec.describe WeeklyAttendanceJob, type: :job do
  include ActiveJob::TestHelper

  it "利用中の組織ごとに、子のジョブを 1 件だけ積む" do
    org = create(:organization)
    inactive = create(:organization, active: false)
    expect { described_class.perform_now }.to have_enqueued_job(WeeklyAttendanceTenantJob).exactly(Organization.active.count).times
    expect(WeeklyAttendanceTenantJob).to have_been_enqueued.with(org.id)
    expect(WeeklyAttendanceTenantJob).not_to have_been_enqueued.with(inactive.id)
  end
end
