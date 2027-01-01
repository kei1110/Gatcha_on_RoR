# frozen_string_literal: true

module Clockings
  # 後から計算に入れた日の遅刻・早退を、判断しない（問わない）と決めて終える。取り消して未確認へ戻すこともできる
  # （SPEC §6.1・人事の操作）。どちらの状態でも遅刻・早退の列は NULL のままで、締めの値は変わらない。
  # そのため、提出済・確定の期でも、退職者でも行える。全件か無か。勤怠は古い日からロックする
  class SettleLateEarly
    class NotEligibleError < StandardError; end   # 対象でない日が混ざる・日付が不正・空の選択
    class ReasonRequiredError < StandardError; end

    # 監査の note と通知に残す文。あとから画面の訳を変えても、過去の記録の意味が変わらないよう固定の文で書く
    WAIVE_REASONS = {
      "not_informed" => "本人が時刻を知らされていない",
      "wrong_schedule" => "所定の時刻が違う",
      "holiday_work" => "休日の勤務",
      "wrong_work_date" => "勤務日のずれ",
      "retired" => "退職",
      "none_by_clock" => "打刻からは遅刻と早退がない",
      "other" => "その他"
    }.freeze

    # 未確認の日。全休になった日と計算されていない日は、遅刻・早退を問う勤務がないので含めない
    def self.undecided(user) = user.attendance_records.late_early_unconfirmed.counted_in_summary
    def self.waived(user) = user.attendance_records.late_early_waived

    # reason = WAIVE_REASONS のキー。detail は other なら必須
    def self.waive(operator:, user:, dates:, reason:, detail: nil)
      label = WAIVE_REASONS[reason.to_s]
      detail = detail.to_s.strip
      raise ReasonRequiredError if label.nil? || (reason.to_s == "other" && detail.empty?)

      new(operator, user, dates).call(from: :undecided, to: :waived, event_type: :late_early_waived,
                                      reason: detail.empty? ? label : "#{label}（#{detail}）")
    end

    def self.reopen(operator:, user:, dates:, reason:)
      reason = reason.to_s.strip
      raise ReasonRequiredError if reason.empty?

      new(operator, user, dates).call(from: :waived, to: :unconfirmed, event_type: :late_early_reopened, reason:)
    end

    def initialize(operator, user, dates)
      @operator = operator
      @user = user
      @dates = parse(dates)
    end
    private_class_method :new

    # from = 対象の日を返すクラスメソッドの名前（with_tenant に入ってから引く）
    def call(from:, to:, event_type:, reason:)
      # with_tenant は昇格であって境界ではない。入る前に、操作者と対象の組織の一致を独立に確かめる（§3.6）
      raise Pundit::NotAuthorizedError, "人事だけが実行できます" unless @operator.hr_admin? && @operator.active?
      raise Pundit::NotAuthorizedError, "別の組織の社員です" unless @operator.organization_id == @user.organization_id

      ActsAsTenant.with_tenant(@user.organization) do
        AttendanceRecord.transaction do
          records = self.class.public_send(from, @user).where(work_date: @dates).order(:work_date).lock.to_a
          raise NotEligibleError unless records.map(&:work_date) == @dates

          records.each { |record| change(record, to, event_type, reason) }
        end
        notify_user(event_type, reason) # commit 後
      end
      @dates
    end

    private

    def parse(dates)
      parsed = Array(dates).map { Date.iso8601(_1.to_s) }.uniq.sort
      raise NotEligibleError if parsed.empty?

      parsed
    rescue ArgumentError # Date::Error の親。128 文字を超える文字列は Date::Error にならない
      raise NotEligibleError
    end

    def change(record, to, event_type, reason)
      previous = record.dup
      record.update!(late_early_status: to)
      action = event_type == :late_early_waived ? "遅刻・早退を「問わない」にした。前の状態: 未確認" : "遅刻・早退を「未確認」に戻した。前の状態: 問わない"
      note = [ action, "理由: #{reason}", ("本人による実行" if @operator.id == @user.id) ].compact.join("。")
      Clockings.record_history(event_type:, organization: @user.organization, user: @user, actor: @operator,
                               source: record, note:, previous:, current: record)
    end

    # 通知の失敗で、済んだ実行を失敗に見せない。退職者はログインできないので送らない（人事の画面で示す）
    def notify_user(event_type, reason)
      return if !@user.active? || @operator.id == @user.id

      title, result = if event_type == :late_early_waived
        [ "後から計算に入れた日の遅刻・早退を問わないことにしました", "遅刻・早退を「問わない」にしました。このシステムは、この日の遅刻と早退を判断しません（なかったという意味ではありません）" ]
      else
        [ "後から計算に入れた日の遅刻・早退を「未確認」に戻しました", "「問わない」としていた遅刻・早退を「未確認」に戻しました" ]
      end
      Notifier.call(target_user: @user, subject_user: @operator, priority: :informational, source_type: event_type, title:,
                    body: "#{@operator.name} さんが次の日の#{result}: #{@dates.join("、")}。理由: #{reason}。内容が違うときは、人事へ申し出てください。")
    rescue StandardError => e
      Rails.logger.error("[Notifier] producer 通知失敗 source_type=#{event_type} user=#{@user.id}: #{e.class}: #{e.message}")
    end
  end
end
