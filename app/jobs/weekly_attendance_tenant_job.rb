# frozen_string_literal: true

# 1 組織分の週次の処理。残業の上限を超えた人を知らせる（SPEC §8.2）
class WeeklyAttendanceTenantJob < ApplicationJob
  def perform(organization_id)
    organization = Organization.find_by(id: organization_id)
    return if organization.nil? # 積んだあとに組織が消えた

    ActsAsTenant.with_tenant(organization) { Compliance::NotifyOvertimeLimits.call } # §3.6 必須
  end
end
