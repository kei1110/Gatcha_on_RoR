# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClockChangeRequests::Withdraw do
  let(:org) { create(:organization) }
  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  let(:approver) { create(:user, :manager_role, organization: org) }
  let(:user) { create(:user, organization: org) }
  let(:work_date) { Date.new(2026, 6, 1) }
  let(:orig_in)  { Time.utc(2026, 6, 1, 0) }   # 09:00 JST
  let(:orig_out) { Time.utc(2026, 6, 1, 9) }   # 18:00 JST
  let(:new_out)  { Time.utc(2026, 6, 1, 10) }  # 19:00 JST（承認で適用済の現値）

  # 承認適用後の状態を再現: AR は new_out、CCR は original_out/new_out を保持し withdrawal_requested
  let(:record) { create(:attendance_record, :done, user:, work_date:, clock_in: orig_in, clock_out: new_out) }
  let(:ccr) do
    create(:clock_change_request, requester: user, attendance_record: record, change_type: :clock_out,
           original_clock_in: orig_in, original_clock_out: orig_out, new_clock_out: new_out,
           approval_status: :withdrawal_requested, withdrawal_reason: "誤申請")
  end
  def withdraw = described_class.call(clock_change_request: ccr, acting_user: approver)

  it "original_clock_out へ復元する" do
    withdraw
    expect(record.reload.clock_out).to eq(orig_out)
  end

  it "現値が new_* と一致しなければ ConflictError（別変更が割り込み）" do
    record.update!(clock_out: Time.utc(2026, 6, 1, 11))
    expect { withdraw }.to raise_error(Approvals::ConflictError)
  end

  it "clock_change_withdrawn 履歴を前後値つきで 1 行記録" do
    expect { withdraw }.to change { AttendanceHistory.where(event_type: :clock_change_withdrawn).count }.by(1)
    h = AttendanceHistory.find_by(event_type: :clock_change_withdrawn)
    expect(h.previous_clock_out).to eq(new_out)
    expect(h.new_clock_out).to eq(orig_out)
  end

  it "履歴の前後 status は AttendanceRecord の enum 整数で残る（文字列のままだと 0 に化ける）" do
    withdraw
    clocked_out = AttendanceRecord.statuses[:clocked_out]
    expect(AttendanceHistory.find_by(event_type: :clock_change_withdrawn))
      .to have_attributes(previous_status: clocked_out, new_status: clocked_out)
  end

  it "承認後に同じ日の全休が承認されていれば ConflictError（全休の記録の打刻を書き換えない）" do
    ccr
    record.update!(status: :on_leave, leave_type: create(:leave_type))
    expect { withdraw }.to raise_error(Approvals::ConflictError)
    expect(record.reload.clock_out).to eq(new_out)
  end

  describe "全休の日の撤回申請（全休が残る限り承認できない）" do
    let(:user) { create(:user, manager: approver) }

    it "申請を受け付けず、1 回きりの撤回の機会を残す" do
      ccr.update!(approval_status: :approved, withdrawal_reason: nil)
      record.update!(status: :on_leave, leave_type: create(:leave_type))
      expect { Approvals::RequestWithdrawal.call(approvable: ccr.reload, requester: user, reason: "誤申請") }
        .to raise_error(ActiveRecord::RecordInvalid, /全休日のため撤回を申請できません/)
      expect(ccr.reload).to be_approved.and be_no_prior_withdrawal_round
    end

    it "撤回申請のあとに全休が承認されても、撤回の却下はできる" do
      ccr.update!(approval_status: :approved, withdrawal_reason: nil)
      Approvals::RequestWithdrawal.call(approvable: ccr.reload, requester: user, reason: "誤申請")
      record.update!(status: :on_leave, leave_type: create(:leave_type))
      expect(ccr.reload).to be_valid
      Approvals::Reject.call(approvable: ccr.reload, approver:, comment: "全休のため")
      expect(ccr.reload).to be_approved
    end
  end

  describe "退勤が未入力だった記録の撤回" do
    let(:pattern) { create(:work_pattern, start_time: "09:00", end_time: "18:00", break_minutes: 60) }
    let(:record) do
      create(:attendance_record, :done, user:, work_date:, work_pattern: pattern, clock_in: orig_in, clock_out: new_out)
        .tap { |r| Clockings::Recalculate.call(record: r) }
    end
    let(:orig_out) { nil }

    it "勤務中・未計算へ戻す（計算値が残ると、退勤のない日が集計に入る）" do
      expect(record.actual_work_hours).to be_present
      withdraw
      expect(record.reload).to be_working
      expect(record.clock_out).to be_nil
      expect(record.attributes.slice(*Clockings::Recalculate::COLUMNS.map(&:to_s)).values).to all(be_nil)
      expect(AttendanceRecord.calculated).not_to include(record)
      expect(AttendanceHistory.find_by(event_type: :clock_change_withdrawn))
        .to have_attributes(previous_status: AttendanceRecord.statuses[:clocked_out],
                            new_status: AttendanceRecord.statuses[:working], new_is_late: nil)
    end

    it "承認後に半休が付いた日は、半休 status を保ったまま未計算へ戻す" do
      ccr
      record.update!(status: :afternoon_half, leave_type: create(:leave_type))
      withdraw
      expect(record.reload).to be_afternoon_half
      expect(record.actual_work_hours).to be_nil
    end
  end
end
