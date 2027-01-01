# frozen_string_literal: true

require "rails_helper"

RSpec.describe OvertimeLimitPolicy do
  let(:hr) { create(:user, :hr_admin) }
  let(:manager) { create(:user) }
  let(:sub) { create(:user, manager:) }

  def resolve(user) = described_class::Scope.new(user, User).resolve

  it "人事でも、ほかの組織の社員は含まない（テナントのスコープを外しても閉じる）" do
    other = create(:organization)
    outsider = ActsAsTenant.with_tenant(other) { create(:user, organization: other) }
    hr_admin, subordinate = hr, sub # without_tenant の中で初めて作ると、組織が決まらない
    ActsAsTenant.without_tenant do
      expect(resolve(hr_admin)).to include(subordinate)
      expect(resolve(hr_admin)).not_to include(outsider)
    end
  end

  it "人事でなければ、直属の部下だけ。部下の部下と本人は含まない" do
    create(:user, manager: sub)
    expect(resolve(manager)).to contain_exactly(sub)
  end
end
