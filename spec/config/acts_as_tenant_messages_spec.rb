# frozen_string_literal: true

require "rails_helper"

# gem の同梱訳は英語だけなので、訳が無いと画面に「Translation missing」が出る
RSpec.describe "acts_as_tenant のエラー文言" do
  let(:other_org) { create(:organization) }

  it "他組織のレコードを参照したときのエラーは日本語で出る" do
    foreign = ActsAsTenant.with_tenant(other_org) { create(:user, :manager_role) }
    user = build(:user, manager_id: foreign.id)
    expect(user).to be_invalid
    expect(user.errors[:manager_id]).to include("が現在の組織に見つかりません")
  end

  it "他組織のレコードを作ろうとすると、置き換えずに日本語のエラーで拒否する" do
    ActsAsTenant.with_tenant(create(:organization)) do
      user = build(:user, organization: other_org)
      expect(user).to be_invalid
      expect(user.errors[:organization_id]).to include("が現在の組織と一致しません")
    end
  end
end
