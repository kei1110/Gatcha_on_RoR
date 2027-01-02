# frozen_string_literal: true

module Compliance
  # 時間外の上限を超えた人を、上長と人事へ知らせる（SPEC §8.2・§9.2・4-3b 設計 §5）。週次バッチから、with_tenant の中で呼ぶ。
  # 同じ超過は 1 回だけ知らせ、送る条件を満たさなくなったら ComplianceNotice を消す（もう一度超えたときに知らせるため）
  class NotifyOvertimeLimits
    # 知らせる単位が年度のもの。ほかの種類は期ごと。月 60 時間は割増率の話なので知らせない
    ANNUAL_KINDS = %i[annual_360 annual_720 months_over_45].freeze

    def self.call = new.call

    def initialize
      @organization = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet, "with_tenant 内で呼ぶこと")
    end

    # 直後の期（終わったばかりの期）と当期を見る。年度の種類は、その年度で最も新しい期だけで見る。両方で見ると、
    # 直後の期で「超えていない」と消し、当期で「超えた」と送ることを毎週繰り返す
    def call
      current = AttendancePeriod.containing(organization: @organization, date: @organization.today)
      last = current.prev
      errors = [ [ last, last.fiscal_year != current.fiscal_year ], [ current, true ] ].filter_map { |period, annual| check(period, annual:) }
      raise errors.first if errors.any? # 片方の期を読めなくても続け、ジョブは失敗として残す
    end

    private

    def check(period, annual:)
      rows = OvertimeLimits.call(users:, year_month: period.label).reject(&:failed?) # 計算に失敗した人の記録には触れない
      notices = ComplianceNotice.where(period_key: [ period.label, period.fiscal_year.to_s ]).index_by { [ _1.user_id, _1.kind, _1.period_key ] }
      rows.each do |row|
        row.verdicts.each do |verdict|
          next unless ComplianceNotice.kinds.key?(verdict.kind) && (annual || ANNUAL_KINDS.exclude?(verdict.kind))

          period_key = ANNUAL_KINDS.include?(verdict.kind) ? period.fiscal_year.to_s : period.label
          settle(row.user, verdict, period, period_key, notices[[ row.user.id, verdict.kind.to_s, period_key ]])
        end
      end
      nil
    rescue StandardError => e
      report(e, "year_month=#{period.label}")
      e
    end

    # 在籍しているかは見ない。退職した人にも、退職した週の時間が翌期に付く（社労士確認 #33）
    def users = @users ||= User.includes(:manager).order(:id).to_a
    def hr_admins = @hr_admins ||= users.select { _1.active? && _1.hr_admin? }

    # 1 人の失敗で、ほかの人の通知まで止めない
    def settle(user, verdict, period, period_key, notice)
      if notify?(verdict)
        notify(user, verdict, period, period_key) if notice.nil?
      else
        notice&.destroy!
      end
    rescue StandardError => e
      report(e, "user=#{user.id} kind=#{verdict.kind} period=#{period_key}")
    end

    # 100 時間と平均だけは、期末の週の分を足して超えたときも知らせる。既に働いた時間で、未定なのは付ける期だけだから
    def notify?(verdict) = verdict.exceeded? || (verdict.basis == :combined && verdict.exceeded_with_next_week)

    # 送ってから記録する。逆にすると、途中で止まったときに、知らせないまま記録だけが残る
    def notify(user, verdict, period, period_key)
      notice = ComplianceNotice.new(user:, kind: verdict.kind, period_key:)
      notice.validate! # 送ったあとに記録できないと、毎週届く
      text = OvertimeNoticeText.new(user:, verdict:, period:)
      title, body = text.title, text.body
      sent = recipients(user, verdict).map { |recipient| deliver(recipient, user, verdict, title:, body:) }
      record(notice) if sent.any? # 1 人にも送れなければ、次の回に送り直す
    end

    def recipients(user, verdict)
      managers = [ user.manager ].compact.select(&:active?)
      return managers if verdict.kind == :monthly_45 && managers.any?

      hr_admins | managers
    end

    def deliver(recipient, user, verdict, title:, body:)
      Notifier.call(target_user: recipient, subject_user: user, title:, body:, source_type: :overtime_limit,
                    priority: verdict.kind == :monthly_45 ? :reference : :action_required)
      true
    rescue StandardError => e
      report(e, "user=#{user.id} kind=#{verdict.kind} target_user=#{recipient.id}")
      false
    end

    def record(notice)
      notice.save!
    rescue ActiveRecord::RecordNotUnique
      nil # 別の実行が先に記録した
    end

    def report(error, context)
      Rails.logger.error("[NotifyOvertimeLimits] #{context}: #{error.class}: #{error.message}")
      Rails.error.report(error, handled: true)
    end
  end
end
