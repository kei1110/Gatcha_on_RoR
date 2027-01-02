# frozen_string_literal: true

FactoryBot.define do
  factory :compliance_notice do
    organization { ActsAsTenant.current_tenant || ActsAsTenant.test_tenant || association(:organization) }
    user { association(:user) }
    kind { :monthly_45 }
    period_key { "2026-07" }
  end
end
