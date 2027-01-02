# frozen_string_literal: true

class CreateComplianceNotices < ActiveRecord::Migration[8.1]
  def change
    create_table :compliance_notices do |t|
      t.references :organization, null: false, foreign_key: true # テナントルートは単純 FK
      t.bigint :user_id, null: false                             # 複合 FK ゆえ references にしない
      t.integer :kind, null: false
      t.string :period_key, null: false                          # 期なら 2026-07、年度なら 2026
      t.timestamps
    end

    add_index :compliance_notices, %i[organization_id id], unique: true # 複合 FK 標的（idiom 統一）
    add_index :compliance_notices, %i[organization_id user_id kind period_key],
              unique: true, name: "idx_compliance_notices_unique" # 同じ超過を 2 回知らせない
    add_foreign_key :compliance_notices, :users,
                    column: %i[organization_id user_id], primary_key: %i[organization_id id]
  end
end
