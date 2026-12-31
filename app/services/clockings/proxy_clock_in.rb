# frozen_string_literal: true

module Clockings
  # 代理出勤（1-3 設計 §4）。自己打刻 ClockIn とは別クラス（current_user 固定の不変条件を壊さない）。
  # 打刻と履歴を同一 tx で原子的に（履歴は法的必須・証跡なき改変を作らない）。
  class ProxyClockIn
    def self.call(operator:, target_user:, reason:) = new(operator, target_user, reason).call

    def initialize(operator, target_user, reason)
      @operator = operator
      @target_user = target_user
      @reason = reason
      @organization = operator.organization
    end

    def call
      return failure(:reason_required) if @reason.blank?
      return failure(:self_proxy_forbidden) if @operator == @target_user

      ActsAsTenant.with_tenant(@organization) do
        # fail-closed テナント検証（console/将来ジョブ経路も守る・§3.6）。
        # 部下境界は controller の policy_scope 専任（service は認可境界でない）
        next failure(:cross_tenant) unless @target_user.organization_id == @operator.organization_id

        today = @organization.today
        # 日付の判定と打刻の時刻に同じ値を使う（ロックを待つ間に終業や 0 時を過ぎても食い違わない）。
        # サブ秒は切り詰める（1-2 設計 R2 — ClockOut と対）
        now = Time.current.change(usec: 0)
        work_date = WorkDate.for(@target_user, now:)
        fragment = Clockings.proxy_note_fragment(
          operator: @operator, organization: @organization, kind: "出勤", reason: @reason)
        Clockings.retry_once_on_conflict do
          ActiveRecord::Base.transaction do
            open_record = Clockings.lock_open_record(@target_user, today)
            record = Clockings.lock_record_for_clock_in(@target_user, work_date)
            next failure(:already_clocked_in) if record.nil?
            next failure(:still_working) if Clockings.blocks_clock_in?(open_record)

            previous = record.dup if record.persisted? # 半休の承認で先に作られた行（before-values）
            record.update!(
              clock_in: now,
              work_pattern_id: Clockings.snapshot_pattern_id(@target_user, work_date),
              proxy_clock_reason: @reason,
              note: Clockings.append_note(record.note, fragment),
              is_holiday_work: @target_user.holiday_work_reserved_on?(work_date)   # target を見る（2-4 D1）
            )
            Clockings.record_history(
              event_type: :proxy_clock, organization: @organization,
              user: @target_user, actor: @operator, source: record, note: fragment,
              previous:, current: record
            )
            Result.new(success: true, record:, error: nil)
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique
      failure(:already_clocked_in)
    rescue ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid => e
      Rails.error.report(e, severity: :error,
                            context: { target_user_id: @target_user.id }, source: "clockings")
      failure(:proxy_clock_failed)
    end

    private

    def failure(error) = Result.new(success: false, record: nil, error:)
  end
end
