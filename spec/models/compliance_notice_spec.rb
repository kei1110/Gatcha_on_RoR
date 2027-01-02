# frozen_string_literal: true

require "rails_helper"

RSpec.describe ComplianceNotice, type: :model do
  let(:org) { create(:organization) }
  let(:other) { create(:organization) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  it "社員・種類・期間が同じ記録は、DB が 2 つ目を拒む" do
    notice = create(:compliance_notice)
    expect { create(:compliance_notice, user: notice.user) }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "社員・種類・期間のどれかが違えば、別の記録として作れる" do
    notice = create(:compliance_notice)
    create(:compliance_notice)
    create(:compliance_notice, user: notice.user, kind: :monthly_100)
    create(:compliance_notice, user: notice.user, period_key: "2026-08")
    expect(described_class.count).to eq(4)
  end

  it "期間は、期（2026-07）か年度（2026）の形だけを受け付ける" do
    valid = %w[2026-07 2026].map { build(:compliance_notice, period_key: _1).valid? }
    invalid = [ nil, "", "2026-13", "2026-7", "2026-07\n", "26" ].map { build(:compliance_notice, period_key: _1).valid? }
    expect(valid).to all(be(true))
    expect(invalid).to all(be(false))
  end

  it "種類の整数を変えない" do
    expect(described_class.kinds).to eq("monthly_45" => 0, "annual_360" => 1, "annual_720" => 2, "months_over_45" => 3, "monthly_100" => 4, "average_80" => 5)
  end

  it "ほかの組織の社員の記録は、検証でも DB でも拒む" do
    outsider = ActsAsTenant.with_tenant(other) { create(:user) }
    notice = build(:compliance_notice, user: nil)
    notice.user_id = outsider.id
    expect(notice).not_to be_valid
    expect(notice.errors[:user]).to include("は同一組織でなければなりません")
    expect { notice.save!(validate: false) }.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  it "ほかの組織の記録は見えない" do
    ActsAsTenant.with_tenant(other) { create(:compliance_notice) }
    expect(described_class.count).to eq(0)
  end

  it "社員を消すと、記録も消える" do
    notice = create(:compliance_notice)
    expect { notice.user.destroy! }.to change(described_class, :count).by(-1)
  end
end
