# frozen_string_literal: true

require "rails_helper"

RSpec.describe AttendanceRecord, type: :model do
  describe "status enum" do
    it "整数マッピングを固定する（残り 4 値は §4.8 列挙順で 2〜5 を予約 — 並べ替え事故防止）" do
      expect(described_class.statuses).to eq(
        "working" => 0, "clocked_out" => 1,
        "morning_half" => 2, "afternoon_half" => 3, "on_leave" => 4, "absent" => 5
      )
    end
  end

  describe "検証" do
    it "work_date / clock_in / status は必須" do
      record = described_class.new
      record.valid?
      expect(record.errors[:work_date]).to be_present
      expect(record.errors[:clock_in]).to be_present
      expect(record.errors[:status]).to be_present
    end

    it "clock_out が clock_in より前なら invalid" do
      record = build(:attendance_record,
                     clock_in: Time.utc(2026, 6, 1, 0), clock_out: Time.utc(2026, 5, 31, 23))
      expect(record).not_to be_valid
      expect(record.errors[:clock_out]).to be_present
    end

    it "clock_out 同時刻は valid（境界）・翌日に跨ぐ退勤も valid（夜勤）" do
      base = Time.utc(2026, 6, 1, 13) # JST 22:00
      expect(build(:attendance_record, clock_in: base, clock_out: base, status: :clocked_out)).to be_valid
      expect(build(:attendance_record, clock_in: base, clock_out: base + 9.hours, status: :clocked_out)).to be_valid
    end
  end

  describe "unique index [user_id, work_date]" do
    it "同一ユーザー同一日の 2 行目は RecordNotUnique（モデル検証は意図的に無し — TOCTOU）" do
      record = create(:attendance_record)
      dup = build(:attendance_record, user: record.user, work_date: record.work_date)
      expect { dup.save! }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "複合 FK（越境の最終防衛 — fail-closed 検証を意図的に置かない決定の唯一防衛を固定）" do
    it "is enforced by composite FK (organization_id, user_id) even when validation is bypassed" do
      other_org = create(:organization)
      foreign_user = ActsAsTenant.with_tenant(other_org) { create(:user) }
      record = create(:attendance_record)
      expect {
        record.update_column(:user_id, foreign_user.id)
      }.to raise_error(ActiveRecord::InvalidForeignKey)
    end

    it "is enforced by composite FK (organization_id, work_pattern_id) even when validation is bypassed" do
      other_org = create(:organization)
      foreign_pattern = ActsAsTenant.with_tenant(other_org) { create(:work_pattern) }
      record = create(:attendance_record)
      expect {
        record.update_column(:work_pattern_id, foreign_pattern.id)
      }.to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end

  describe "acts_as_tenant" do
    it "organization はテナント文脈から自動代入される" do
      record = described_class.create!(user: create(:user), work_date: Date.new(2026, 6, 3),
                                       clock_in: Time.utc(2026, 6, 3, 0), status: :working)
      expect(record.organization).to eq(ActsAsTenant.test_tenant)
    end
  end

  describe ".working_within" do
    let(:user) { create(:user) }

    it "window 内の working のみ返す（clocked_out・window 外 working を除外）" do
      inside = create(:attendance_record, user:, work_date: Date.new(2026, 6, 2),
                      clock_in: Time.utc(2026, 6, 2, 0))
      create(:attendance_record, user:, work_date: Date.new(2026, 6, 1), status: :clocked_out,
             clock_in: Time.utc(2026, 6, 1, 0), clock_out: Time.utc(2026, 6, 1, 9))
      create(:attendance_record, user:, work_date: Date.new(2026, 5, 30),
             clock_in: Time.utc(2026, 5, 30, 0))

      window = Date.new(2026, 6, 1)..Date.new(2026, 6, 2)
      expect(described_class.working_within(window)).to contain_exactly(inside)
    end

    it "端なし Range も受ける（State の stale 探索と同一述語 — 二度書き防止の前提）" do
      old = create(:attendance_record, user:, work_date: Date.new(2026, 5, 30),
                   clock_in: Time.utc(2026, 5, 30, 0))
      expect(described_class.working_within(..Date.new(2026, 5, 31))).to contain_exactly(old)
    end
  end

  describe "absence_reason enum" do
    # attendance_histories.absence_reason（5 年保存・4-2c-2 で新設）が本マッピングの整数を永続化し、
    # attendance_records の DB CHECK も生整数を使う。並べ替えると過去行が別の理由へ再デコードされる（鉄則 7）。
    # AttendanceHistory 側は本定数から派生するため、凍結の唯一の砦がこの assert
    it "整数マッピングは凍結（append-only・鉄則 7）" do
      expect(AttendanceRecord.absence_reasons).to eq(
        "unauthorized" => 0, "illness" => 1, "family" => 2, "investigating" => 3, "other" => 4
      )
    end
  end

  it "late_early_status の整数は固定（DB の CHECK が参照する）" do
    expect(described_class.late_early_statuses).to eq("automatic" => 0, "unconfirmed" => 1, "waived" => 2)
  end

  describe "proxy_clock_reason enum" do
    it "整数マッピングが固定" do
      expect(AttendanceRecord.proxy_clock_reasons).to eq(
        "system_failure" => 0, "unreachable" => 1, "forgot_punch" => 2, "other" => 3
      )
    end

    it "不正値は ArgumentError でなく検証エラー（毒入力対策）" do
      rec = build(:attendance_record)
      rec.proxy_clock_reason = "bogus"
      expect(rec).to be_invalid
    end
  end

  describe "leave status（2-2b）" do
    around { |ex| ActsAsTenant.with_tenant(create(:organization)) { ex.run } }

    it "on_leave / morning_half / afternoon_half は clock_in nil でも valid" do
      %i[on_leave morning_half afternoon_half].each do |st|
        record = build(:attendance_record, status: st, clock_in: nil)
        expect(record).to be_valid, "#{st} は clock_in nil で valid のはず: #{record.errors.full_messages}"
      end
    end

    it "working / clocked_out は clock_in nil なら invalid（条件付き presence 維持）" do
      record = build(:attendance_record, status: :working, clock_in: nil)
      expect(record).to be_invalid
      expect(record.errors[:clock_in]).to be_present
    end

    it "新 enum 3 値が登録済み" do
      expect(AttendanceRecord.statuses).to include(
        "morning_half" => 2, "afternoon_half" => 3, "on_leave" => 4
      )
    end
  end

  describe "leave_type 整合（3-3a）" do
    let(:leave_type) { create(:leave_type) }

    it "worked status（clocked_out）に leave_type を付けると invalid" do
      rec = build(:attendance_record, :done, leave_type:)
      expect(rec).to be_invalid
      expect(rec.errors[:leave_type]).to be_present
    end

    it "on_leave status なら leave_type を付けて valid" do
      rec = build(:attendance_record, status: :on_leave, clock_in: nil, leave_type:)
      expect(rec).to be_valid
    end

    it "leave_type なしの worked は valid（回帰）" do
      expect(build(:attendance_record, :done)).to be_valid
    end

    it "CHECK 制約: worked 行へ leave_type_id を update_column で差しても DB が弾く" do
      rec = create(:attendance_record, :done)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          rec.update_column(:leave_type_id, leave_type.id) # validation バイパス
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /leave_type_only_on_leave_status|check constraint/i)
    end
  end

  describe "absent ステータス（4-2）" do
    let(:org) { create(:organization) }

    around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

    it "absent は打刻なしで有効（clock_in presence をスキップ）" do
      user = create(:user)
      ar = build(:attendance_record, user:, status: :absent, absence_reason: :unauthorized,
                                     clock_in: nil, work_date: Date.new(2026, 5, 1))
      expect(ar).to be_valid
    end

    it "absent + absence_reason を保存できる" do
      user = create(:user)
      ar = create(:attendance_record, user:, status: :absent, absence_reason: :illness, clock_in: nil)
      expect(ar.reload).to be_absent
      expect(ar.absence_reason).to eq("illness")
    end

    it "absence_reason は absent 以外の status では設定できない" do
      user = create(:user)
      ar = build(:attendance_record, user:, status: :working, absence_reason: :unauthorized)
      expect(ar).to be_invalid
      expect(ar.errors[:absence_reason]).to be_present
    end

    it "absent でも absence_reason は null 可（理由未入力の確定を許す前に弾かない）" do
      user = create(:user)
      ar = build(:attendance_record, user:, status: :absent, absence_reason: nil, clock_in: nil)
      expect(ar).to be_valid
    end

    it "absent は calculated スコープ外（計算 8 列 NULL）" do
      user = create(:user)
      create(:attendance_record, user:, status: :absent, absence_reason: :family, clock_in: nil)
      expect(AttendanceRecord.calculated).to be_empty
    end

    it "非 absent status に absence_reason 残置は DB CHECK が拒否（model 検証を貫通・§12⑥）" do
      user = create(:user)
      ar = build(:attendance_record, user:, status: :on_leave, clock_in: nil,
                                     leave_type: create(:leave_type))
      ar.absence_reason = :unauthorized # 本来 model 検証で invalid だが save(validate:false) で DB を突く
      expect { ar.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid, /absence_reason/)
    end

    it "absent + absence_reason は DB CHECK を通る" do
      user = create(:user)
      ar = build(:attendance_record, user:, status: :absent, absence_reason: :illness, clock_in: nil)
      expect { ar.save!(validate: false) }.not_to raise_error
    end
  end

  describe "計算 8 列（1-2 設計 §1）" do
    let(:org) { create(:organization) }
    let(:user) { ActsAsTenant.with_tenant(org) { create(:user) } }

    it "numericality: 負値 invalid・nil valid（NULL = 未計算）" do
      ActsAsTenant.with_tenant(org) do
        record = build(:attendance_record, user:,
                       actual_work_hours: -1, legal_overtime_hours: -1, scheduled_overtime_hours: -1,
                       deep_night_hours: -1, late_minutes: -5, early_leave_minutes: -5)
        expect(record).not_to be_valid
        %i[actual_work_hours legal_overtime_hours scheduled_overtime_hours
           deep_night_hours late_minutes early_leave_minutes].each do |col|
          expect(record.errors[col]).to be_present
        end
        expect(build(:attendance_record, user:)).to be_valid # 8 列 nil で valid
      end
    end

    it "calculated スコープは actual_work_hours 非 NULL のみ返す（is_late 直接 where 禁止の代替経路）" do
      ActsAsTenant.with_tenant(org) do
        raw  = create(:attendance_record, user:, work_date: Date.new(2026, 6, 1))
        calc = create(:attendance_record, user:, work_date: Date.new(2026, 6, 2),
                      clock_in: Time.utc(2026, 6, 2, 0), status: :clocked_out,
                      clock_out: Time.utc(2026, 6, 2, 9), actual_work_hours: 8.0)
        expect(AttendanceRecord.calculated).to contain_exactly(calc)
        expect(AttendanceRecord.calculated).not_to include(raw)
      end
    end
  end

  describe "user の同一組織検証（§11⑥・二層防御の model 層）" do
    let(:org) { create(:organization) }
    let(:other_org) { create(:organization, subdomain: "other") }

    around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

    it "他テナントの user_id を直接代入した記録は invalid（DB FK 500 でなく 422 に落とす）" do
      stranger = ActsAsTenant.with_tenant(other_org) { create(:user, organization: other_org) }
      record = build(:attendance_record, work_date: Date.new(2026, 6, 2))
      record.user_id = stranger.id

      expect(record).to be_invalid
      # `belongs_to` presence（"must exist"）と二重発火するため、error type で判別する。
      # この assert が無いと validator を削除しても緑のまま（RAILS_GOTCHAS「同一組織 validator は
      # presence と二重発火し model テストで単体検証できない」への対処）
      expect(record.errors.details[:user]).to include(a_hash_including(error: :cross_tenant))
    end

    it "同一組織の user なら valid" do
      record = build(:attendance_record, user: create(:user), work_date: Date.new(2026, 6, 2))
      expect(record).to be_valid
    end
  end
end
