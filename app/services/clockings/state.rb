# frozen_string_literal: true

module Clockings
  # ホームのヘッダー・ボタン活性・バナー導出（読み取り専用・1-1 設計 §2）。
  # サービスのガードと同じ述語（awaiting_clock_out・出勤すると書き込む日の行）を共有し UI とサーバー判定を割らない。
  # クエリは全て user.attendance_records 起点 + with_tenant 自己完結（サービスと同じ規約）
  class State
    def initialize(user:)
      @user = user
      @organization = user.organization
      @today = @organization.today
    end

    attr_reader :today

    # 未出勤 :off_duty / 出勤中 :working / 退勤済 :clocked_out
    def status
      if working_record
        :working
      elsif target_record&.clock_out.present? && !target_record.on_leave?
        :clocked_out
      else
        :off_duty
      end
    end

    def can_clock_in?
      with_tenant { Clockings.can_clock_in?(target_record:, open_record: working_record) }
    end

    def can_clock_out? = working_record.present?

    # いま出勤すると、どの日の勤務になるか（夜勤などでは暦日と違うことがある）
    def clock_in_date = @clock_in_date ||= WorkDate.for(@user)

    def target_record
      return @target_record if defined?(@target_record)

      @target_record = with_tenant { @user.attendance_records.find_by(work_date: clock_in_date) }
    end

    def working_record
      return @working_record if defined?(@working_record)

      @working_record = with_tenant do
        @user.attendance_records.awaiting_clock_out(Clockings.window(@today))
             .order(work_date: :desc).first
      end
    end

    # まだ勤務中とみなす記録の日（カレンダーの色分け用）。次の出勤ができる時刻を過ぎたら退勤忘れとみて nil
    def working_date = with_tenant { working_record.work_date if Clockings.blocks_clock_in?(working_record) }

    # もう退勤を打てない取り残し working = window より前か、後の日に出勤済み（退勤忘れバナー — 労務レビュー反映・ユーザー承認）。
    # 出勤は止めない（打刻ブロック禁止の原則）— 検知バッチと是正経路は 4-2/2-3
    def stale_working_record
      return @stale_working_record if defined?(@stale_working_record)

      @stale_working_record = with_tenant do
        records = @user.attendance_records
        records.working_within(..@today).where.not(id: records.awaiting_clock_out(Clockings.window(@today)))
             .order(work_date: :desc).first
      end
    end

    # 未割当バナー（SPEC §5.4 透明化・0b-4 社員詳細バナーと同型の E 原則）
    def unassigned_pattern?
      return @unassigned_pattern if defined?(@unassigned_pattern)

      @unassigned_pattern = with_tenant { @user.user_work_patterns.effective_on(clock_in_date).none? }
    end

    private

    def with_tenant(&) = ActsAsTenant.with_tenant(@organization, &)
  end
end
