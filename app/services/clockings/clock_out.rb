# frozen_string_literal: true

module Clockings
  # 退勤打刻（1-1 設計 §2）。対象は「window 内の最新の勤務中」— work_date でなく勤務中か起点に
  # するのが夜勤対応の要（日付跨ぎ退勤が前日の出勤レコードに合流する・SPEC §4.8 勤務日の統一)。
  # window 外の取り残し working は触らない（4-2 打刻漏れバッチの検出対象として温存）。
  # 退勤済み後の再打刻は不可 — 時刻修正は 2-3 打刻変更申請に一本化（§0 時刻不変条件）
  class ClockOut
    def self.call(user:) = new(user).call

    def initialize(user)
      @user = user
      @organization = user.organization
    end

    def call
      ActsAsTenant.with_tenant(@organization) do
        today = @organization.today
        record = @user.attendance_records.awaiting_clock_out(Clockings.window(today)).order(work_date: :desc).first
        next failure(:not_working) if record.nil?

        result = record.with_lock do
          # 同時タブ race: ロック待ちの間に他方が退勤済みへ変えるか、次の出勤を確定していたら敗北
          # （先勝ちの時刻を保持し、退勤忘れの記録に当日の時刻を入れない）
          if Clockings.still_awaiting_clock_out?(record, today)
            # usec 切り詰め: PG timestamptz はマイクロ秒精度 — サブ秒を残すと「ちょうど打刻」が
            # 偽遅刻になる（1-2 設計 R2。MinuteConversion の floor 安全性の前提でもある）
            record.update!(clock_out: Time.current.change(usec: 0), status: record.status_after_clock_out)
            Result.new(success: true, record:, error: nil)
          else
            failure(:not_working)
          end
        end
        # with_lock の外（commit 後）で再計算 — tx 内で SQL 例外を rescue すると PG が aborted
        # になり「偽 success + 退勤消失」する（品質レビュー② R12・GOTCHAS 参照）。
        # 外出しなら退勤は確定済み・Recalculate の失敗は 8 列 NULL に閉じる
        Clockings.recalculate_safely(record) if result.success?
        result
      end
    end

    private

    def failure(error) = Result.new(success: false, record: nil, error:)
  end
end
