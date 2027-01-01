# frozen_string_literal: true

# 残業の上限の一覧（SPEC §8.2・4-3b 設計 §4.4）の headless policy（authorize :overtime_limit, :index?）。
# 人事は全員、ほかの人は直属の部下だけ。見られるかは役割（role）ではなく部下の有無で決める（通知が届く人と一致させる）
class OvertimeLimitPolicy < ApplicationPolicy
  def index? = user.hr_admin? || Scope.new(user, User).resolve.exists?

  # 退職者も含める（翌期に付く時間がある）。organization_id 明示（without_tenant 耐性）
  class Scope < ApplicationPolicy::Scope
    def resolve
      own = scope.where(organization_id: user.organization_id)
      user.hr_admin? ? own : own.where(manager_id: user.id)
    end
  end
end
