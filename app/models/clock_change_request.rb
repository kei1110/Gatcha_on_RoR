# frozen_string_literal: true

# 打刻変更申請（SPEC §4.11・Phase 2-3 設計 §1.1）。承認対象の 2 つ目。
# original_*/new_*/approval_status の writer は ClockChangeRequests::Create / 承認エンジンのみ（strong params 恒久ブロック）。
class ClockChangeRequest < ApplicationRecord
  acts_as_tenant(:organization)

  belongs_to :requester, class_name: "User"
  belongs_to :attendance_record, optional: true   # new_entry は null（本スライスは非 null）

  include Withdrawable # approval_status の AASM + 撤回フロー（2-5）
  include ClosingRestricted # §6.7 締め制限

  # prefix: :change — 述語 change_clock_in? / change_clock_out? / change_both? / change_new_entry?
  enum :change_type, { clock_in: 0, clock_out: 1, both: 2, new_entry: 3 },
       validate: true, prefix: :change

  validates :reason, presence: true
  # new_entry は Phase 4-2 で解除予定。現時点では受け付けない（設計 §0 D1・§1.1「Create が弾く」）
  validates :change_type, exclusion: { in: %w[new_entry], message: "は現在この種別の申請を受け付けていません" }
  validate :new_times_present_for_change_type
  # 対象記録の状態は申請時だけ確かめる: 申請後に記録側が変わると、毎回の検証では却下も取消もできなくなり、
  # 承認待ちのまま締めの提出を止め続ける。承認・撤回承認の時点の食い違いは service の check_conflict! が止める
  validate :resulting_times_consistent, on: :create
  # 撤回の申請時にも確かめる: 全休が残る限り承認できず、1 回きりの撤回の機会だけを使い切ってしまう
  validate :target_record_not_on_leave, if: -> { new_record? || (approval_status_changed? && withdrawal_requested?) }
  validate :target_record_clocked_in, on: :create
  validate :missing_clock_out_supplied, on: :create
  validate :requester_owns_target_record
  validate :requester_must_belong_to_same_organization
  validate :attendance_record_must_belong_to_same_organization

  # フォームは出退勤の両欄を常時表示するため、change_type の対象外に入力された値を捨てる。
  # 残すと承認行で「退勤 X → Y」と表示されるのに apply_times! は触らず、表示と反映が乖離する（Codex review）。
  before_validation :clear_non_target_new_times

  # 締め判定の対象日（§6.7・3-2）。対象 AR の work_date。AR 不在なら空（偽陽性ロック防止・設計 §2.2）。
  def closing_target_dates = [ attendance_record&.work_date ].compact

  # 承認確定時の副作用（§6.3・§13.6）。Approve エンジンの with_lock 内・同一 tx で呼ばれる。
  def apply_approval_effects!(acting_user:)
    ClockChangeRequests::ApplyApproval.call(clock_change_request: self, acting_user:)
  end

  # 撤回確定時の逆操作（§7.6・§13.6）。Approve エンジンの with_lock 内・同一 tx で呼ばれる。
  def apply_withdrawal_effects!(acting_user:)
    ClockChangeRequests::Withdraw.call(clock_change_request: self, acting_user:)
  end

  private

  # change_type の対象側だけ new_* を残し、対象外は nil にする（表示・保存・反映の一致を担保）
  def clear_non_target_new_times
    self.new_clock_in = nil unless change_clock_in? || change_both?
    self.new_clock_out = nil unless change_clock_out? || change_both?
  end

  def new_times_present_for_change_type
    errors.add(:new_clock_in, "を入力してください") if (change_clock_in? || change_both?) && new_clock_in.blank?
    errors.add(:new_clock_out, "を入力してください") if (change_clock_out? || change_both?) && new_clock_out.blank?
  end

  # 片側・両側いずれの変更型でも、変更後の最終 clock_in/out が矛盾しないことを保証する。
  # 変更しない側は attendance_record の現値を使用。退勤が未入力の記録は missing_clock_out_supplied が見る。
  def resulting_times_consistent
    return if attendance_record.nil?

    final_in  = (change_clock_in? || change_both?) ? new_clock_in  : attendance_record.clock_in
    final_out = (change_clock_out? || change_both?) ? new_clock_out : attendance_record.clock_out
    return if final_in.blank? || final_out.blank?
    return if final_out > final_in

    errors.add(:base, "変更後の退勤時刻は出勤時刻以降にしてください")
  end

  def target_record_not_on_leave
    return unless attendance_record&.on_leave?

    if withdrawal_requested?
      errors.add(:base, "全休日のため撤回を申請できません。先に休暇を撤回してください")
    else
      errors.add(:attendance_record, "は全休日のため打刻変更できません")
    end
  end

  # 打刻のない記録（欠勤・半休のみ）への追加は new_entry の領分（未実装 #48）
  def target_record_clocked_in
    return if attendance_record.nil?
    return if attendance_record.on_leave?   # not_on_leave 検証に一本化（二重エラー防止）
    return if attendance_record.clock_in.present?

    errors.add(:attendance_record, "は出勤の打刻がないため変更できません")
  end

  # 退勤が未入力の記録は、退勤時刻を入れる申請だけを受け付ける（打刻忘れの回復・§6.8）。
  # 未来の時刻は拒む: 勤務中に退勤を先に申請し、実際の勤務と違う時刻が残るのを防ぐ
  def missing_clock_out_supplied
    return if attendance_record.nil? || attendance_record.clock_in.blank? || attendance_record.clock_out.present?

    if change_clock_in?
      errors.add(:base, "退勤が未入力の記録です。退勤時刻も入力してください")
    elsif new_clock_out.present? && new_clock_out > Time.current
      errors.add(:new_clock_out, "は現在より前の時刻にしてください")
    end
  end

  def requester_owns_target_record
    return if attendance_record.nil? || attendance_record.user_id == requester_id

    errors.add(:attendance_record, "は本人の記録ではありません")
  end

  # ID 基点 fail-closed（leave_request.rb 同型）
  def requester_must_belong_to_same_organization
    return if requester_id.nil?
    return if requester&.organization_id == organization_id

    errors.add(:requester, "は同一組織でなければなりません")
  end

  def attendance_record_must_belong_to_same_organization
    return if attendance_record_id.nil?
    return if attendance_record&.organization_id == organization_id

    errors.add(:attendance_record, "は同一組織でなければなりません")
  end
end
