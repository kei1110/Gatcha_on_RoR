# frozen_string_literal: true

module Clockings
  # 出勤打刻（1-1 設計 §2）。操作対象は常に呼び出し側の current_user — user_id を外から受けない。
  # with_tenant で自己完結: console/将来ジョブから呼ばれても自社の行しか触れない（SPEC §3.6）。
  # クエリは全て user.attendance_records 起点（同一テナント内の他人に触れない — 1-1 設計 §2）
  class ClockIn
    def self.call(user:) = new(user).call

    def initialize(user)
      @user = user
      @organization = user.organization
    end

    def call
      ActsAsTenant.with_tenant(@organization) do
        today = @organization.today
        # 日付の判定と打刻の時刻に同じ値を使う（ロックを待つ間に終業や 0 時を過ぎても食い違わない）。
        # サブ秒は切り詰める（1-2 設計 R2 — ClockOut と対）
        now = Time.current.change(usec: 0)
        work_date = WorkDate.for(@user, now:)
        Clockings.retry_once_on_conflict do
          AttendanceRecord.transaction do
            open_record = Clockings.lock_open_record(@user, today)
            record = Clockings.lock_record_for_clock_in(@user, work_date)
            # ガードは Clockings::State と同じ述語（UI とサーバー判定を割らない）
            next failure(:already_clocked_in) if record.nil?
            next failure(:still_working) if Clockings.blocks_clock_in?(open_record)

            record.update!(
              clock_in: now,
              # パターンスナップショット（SPEC §4.8・§6.1）: 打刻時点で確定し以後の割当変更は当日に
              # 影響しない（不遡及）。未割当は NULL = 1-2 計算スキップ（SPEC §5.4）。
              # active 割当の重複は exclusion constraint（0b-4）で排除済みゆえ高々 1 件
              work_pattern_id: Clockings.snapshot_pattern_id(@user, work_date),
              is_holiday_work: @user.holiday_work_reserved_on?(work_date)   # 承認済 HWR があれば true（2-4 D1）
            )
            Result.new(success: true, record:, error: nil)
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique
      # 同時タブ・モバイル二重タップ（SPEC §6.1）: unique index [user_id, work_date] が一次防衛。
      # 読み直してもなお競合したときだけ、ここで「出勤済み」に合流する
      failure(:already_clocked_in)
    end

    private

    def failure(error) = Result.new(success: false, record: nil, error:)
  end
end
