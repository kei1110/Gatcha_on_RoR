# frozen_string_literal: true

module MonthlySummaries
  # 締めた値が現在の勤怠と一致しないことを、在籍中の人事全員と直属の上長へ知らせる（SPEC §6.6・§9.2）。
  # 前後の値を本文に残す（再提出すると前の値は上書きされる）。支給済みかどうかと、差額の精算方法は分からないので書かない。
  # commit 後に呼ぶこと。通知の失敗で、済んだ提出を失敗に見せない
  class NotifyOutdated
    # check = 印を付けたときの CheckOutdated::Result
    def self.call(summary:, check:) = new(summary, check).call

    def initialize(summary, check)
      @summary = summary
      @check = check
    end

    def call
      ActsAsTenant.with_tenant(@summary.organization) do
        @user = @summary.user
        text = body
        recipients.each { |recipient| notify(recipient, text) }
      end
    rescue StandardError => e
      report(e)
    end

    private

    def recipients
      User.active.hr_admin.or(User.active.where(id: @user.manager_id)).order(:id).to_a
    end

    def notify(recipient, text)
      Notifier.call(
        target_user: recipient, subject_user: @user,
        priority: :action_required, source_type: :summary_outdated,
        title: "#{@user.name} さんの #{@summary.year_month} の締めが現在の記録と一致しません", body: text
      )
    rescue StandardError => e
      report(e)
    end

    def body
      "#{@user.name} さんの #{@summary.year_month} の締めは、総残業が #{@summary.total_overtime_hours} 時間で" \
        "保存されていますが、現在の記録では #{@check.current_overtime_hours} 時間です。" \
        "差し戻して再提出すると更新されます。支給済みの場合の扱いは、別途ご確認ください。"
    end

    def report(error)
      Rails.logger.error(
        "[Notifier] producer 通知失敗 source_type=summary_outdated summary=#{@summary.id}: #{error.class}: #{error.message}"
      )
    end
  end
end
