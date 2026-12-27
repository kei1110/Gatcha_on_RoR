# frozen_string_literal: true

require "rails_helper"

RSpec.describe MonthlySummaries::OpenPeriod, type: :model do
  let(:org) { create(:organization) }

  def open(date) = ActsAsTenant.with_tenant(org) { described_class.call(date:) }
  def rows = ActsAsTenant.with_tenant(org) { MonthlyAttendanceSummary.order(:user_id, :year_month).to_a }

  it "在籍者全員に、日付を含む締め期間の集計中の行を作る（打刻が無くても作る）" do
    users = ActsAsTenant.with_tenant(org) { create_list(:user, 2) }
    open(Date.new(2026, 3, 10))
    expect(rows.map(&:user_id)).to match_array(users.map(&:id))
    expect(rows).to all(be_aggregating.and(have_attributes(year_month: "2026-03", organization_id: org.id)))
  end

  it "締め日の翌日からは次の期間の行を作る" do
    ActsAsTenant.with_tenant(org) do
      create(:user)
      org.setting.update!(closing_day: 20)
    end
    open(Date.new(2026, 3, 20))
    open(Date.new(2026, 3, 21))
    expect(rows.map(&:year_month)).to eq(%w[2026-03 2026-04])
  end

  it "既にある行は、状態も集計値も変えない" do
    summary = ActsAsTenant.with_tenant(org) do
      create(:monthly_attendance_summary, user: create(:user), year_month: "2026-03",
                                          status: :finalized, total_work_hours: 160)
    end
    expect { 2.times { open(Date.new(2026, 3, 31)) } }.not_to(change { summary.reload.attributes })
    expect(rows.size).to eq(1)
  end

  it "退職者と他テナントの社員には作らない" do
    ActsAsTenant.with_tenant(org) { create(:user, active: false) }
    other = create(:organization)
    ActsAsTenant.with_tenant(other) { create(:user) }
    open(Date.new(2026, 3, 10))
    expect(ActsAsTenant.without_tenant { MonthlyAttendanceSummary.count }).to eq(0)
  end

  it "テナント未設定なら fail-closed で落ちる" do
    ActsAsTenant.without_tenant do
      ActsAsTenant.current_tenant = nil
      expect { described_class.call(date: Date.new(2026, 3, 10)) }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
    end
  end
end
