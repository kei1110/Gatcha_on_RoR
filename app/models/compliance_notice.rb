# frozen_string_literal: true

# 残業の上限を超えたことを知らせた記録（4-3b 設計 §5.3）。同じ超過を 2 回知らせないために持つ。
# 送る条件を満たさなくなったら消す。判定の結果ではないので、画面や集計には使わない
class ComplianceNotice < ApplicationRecord
  PERIOD_KEY_FORMAT = /\A\d{4}(-(0[1-9]|1[0-2]))?\z/

  acts_as_tenant(:organization)

  belongs_to :user

  # 値を足すときは末尾に足す。並べ替えと再利用はしない
  enum :kind, { monthly_45: 0, annual_360: 1, annual_720: 2, months_over_45: 3, monthly_100: 4, average_80: 5 }, validate: true

  validates :period_key, format: { with: PERIOD_KEY_FORMAT }
  validate :user_must_belong_to_same_organization

  private

  # ID 基点 fail-closed（§3.6・複合 FK と二層）
  def user_must_belong_to_same_organization
    return if user_id.nil?
    return if user&.organization_id == organization_id

    errors.add(:user, "は同一組織でなければなりません")
  end
end
