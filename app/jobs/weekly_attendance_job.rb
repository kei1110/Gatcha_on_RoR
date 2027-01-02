# frozen_string_literal: true

# 週次バッチのディスパッチャ（SPEC §10）。組織をスコープの外で列挙し、子には id だけを渡す（§3.6）
class WeeklyAttendanceJob < ApplicationJob
  def perform
    Organization.active.find_each { WeeklyAttendanceTenantJob.perform_later(_1.id) }
  end
end
