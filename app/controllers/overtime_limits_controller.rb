# frozen_string_literal: true

# 残業の上限の一覧（SPEC §8.2・4-3b 設計 §4.4）。見るだけで、何も書き込まない
class OvertimeLimitsController < ApplicationController
  PERIOD_CHOICES = 24

  def index
    authorize :overtime_limit, :index?
    current = AttendancePeriod.containing(organization: current_tenant, date: current_tenant.today)
    @period = selected_period(current)
    @choices = ([ @period.label ] + recent_labels(current)).uniq.sort.reverse
    users = policy_scope(User, policy_scope_class: OvertimeLimitPolicy::Scope).order(:employee_code)
    rows = Compliance::OvertimeLimits.call(users:, year_month: @period.label)
    @failed, judged = rows.partition(&:failed?)
    @rows = judged.group_by(&:status)
    @listed = @rows.values_at(:exceeded, :needs_review).compact.flatten
    @summaries = summaries_of(@listed)
  end

  private

  # 書式の違う指定と、まだ始まっていない期は、当期として扱う
  def selected_period(current)
    label = params[:year_month].to_s
    return current unless AttendancePeriod::YEAR_MONTH_FORMAT.match?(label) && label < current.label

    AttendancePeriod.new(organization: current_tenant, year_month: label)
  end

  def recent_labels(current)
    Array.new(PERIOD_CHOICES - 1).reduce([ current ]) { |periods, _| periods << periods.last.prev }.map(&:label)
  end

  # { [社員の id, 期] => 締め }。集計に入っていない日の直し方は、その日が属する期の締めの状態で変わる
  def summaries_of(rows)
    labels = rows.flat_map { |row| row.figures.map { _1.period.label } }.uniq
    policy_scope(MonthlyAttendanceSummary).where(user_id: rows.map { _1.user.id }, year_month: labels)
                                          .includes(:user).index_by { [ _1.user_id, _1.year_month ] }
  end
end
