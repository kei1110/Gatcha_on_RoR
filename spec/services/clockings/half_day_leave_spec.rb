# frozen_string_literal: true

require "rails_helper"

# 半休の日の打刻（SPEC §6.1・§13.1）。休暇の承認が先に記録を作るため、打刻はその行へ時刻を埋める。
# 時刻リテラルはすべて UTC（org の TZ 既定は Asia/Tokyo）
RSpec.describe "半休の日の打刻", type: :model do
  include ConcurrencyHelpers

  let(:org) { create(:organization) }
  let(:approver) { create(:user, :manager_role) }
  let(:user) { create(:user, manager: approver) }
  let(:leave_type) { create(:leave_type, system_type: :other, paid_leave: false, allow_half_day: true) }
  let(:pattern) { create(:work_pattern, start_time: "09:00", end_time: "18:00", break_minutes: 60) }
  let(:work_date) { Date.new(2026, 6, 1) }
  let(:record) { user.attendance_records.find_by(work_date:) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { create(:user_work_pattern, user:, work_pattern: pattern, start_date: Date.new(2026, 1, 1)) }

  def approve_leave(half: :morning, date: work_date)
    days = half == :none ? 1 : BigDecimal("0.5")
    leave = create(:leave_request, requester: user, leave_type:, start_date: date, end_date: date,
                                   half_day_type: half, days_requested: days, approval_status: :approved)
    LeaveRequests::ApplyApproval.call(leave_request: leave, acting_user: approver)
    leave
  end

  def at(hour, min = 0, &) = travel_to(Time.utc(2026, 6, 1, hour, min), &) # JST は +9 時間
  def state = Clockings::State.new(user:)
  def clock_in = Clockings::ClockIn.call(user:)
  def clock_out = Clockings::ClockOut.call(user:)

  it "午前半休: 出勤から退勤まで半休のまま記録し、遅刻にせず計算する" do
    approve_leave
    at(4) do # JST 13:00
      expect(state).to have_attributes(status: :off_duty, can_clock_in?: true, can_clock_out?: false)
      expect { expect(clock_in).to be_success }.not_to change(AttendanceRecord, :count)
      expect(record).to have_attributes(status: "morning_half", leave_type_id: leave_type.id, clock_in: Time.current,
                                        work_pattern_id: pattern.id)
      expect(state).to have_attributes(status: :working, can_clock_in?: false, can_clock_out?: true)
      expect(clock_in.error).to eq(:already_clocked_in)
    end
    at(9) do # JST 18:00
      expect(clock_out).to be_success
      record.reload
      expect(record).to have_attributes(status: "morning_half", clock_out: Time.current,
                                        actual_work_hours: 4.5, is_late: false, is_early_leave: false)
      expect(state).to have_attributes(status: :clocked_out, can_clock_in?: false, can_clock_out?: false)
      expect(clock_out.error).to eq(:not_working)
    end
  end

  it "午後半休: 半休のまま記録し、早退にしない" do
    approve_leave(half: :afternoon)
    at(0) { expect(clock_in).to be_success }
    at(3) { expect(clock_out).to be_success }
    expect(record).to have_attributes(status: "afternoon_half", actual_work_hours: 2.5,
                                      is_late: false, is_early_leave: false)
  end

  it "勤務中に半休が承認されても退勤できる" do
    at(0) { clock_in }
    approve_leave(half: :afternoon)
    at(3) do
      expect(state).to have_attributes(status: :working, can_clock_out?: true)
      expect(clock_out).to be_success
    end
    expect(record).to have_attributes(status: "afternoon_half", clock_out: Time.utc(2026, 6, 1, 3))
  end

  it "代理の出勤と退勤も半休のまま記録し、履歴に前後の値を残す" do
    approve_leave
    record.update!(note: "既存の備考")
    at(4) do
      result = Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "forgot_punch")
      expect(result).to be_success
      expect(record.reload).to have_attributes(status: "morning_half", clock_in: Time.current,
                                               proxy_clock_reason: "forgot_punch", work_pattern_id: pattern.id)
      expect(record.note).to start_with("既存の備考；代理打刻（出勤）")
      expect(AttendanceHistory.proxy_clock.last).to have_attributes(
        previous_status: AttendanceRecord.statuses[:morning_half], new_status: AttendanceRecord.statuses[:morning_half],
        previous_clock_in: nil, new_clock_in: Time.current)
    end
    at(9) do
      result = Clockings::ProxyClockOut.call(operator: approver, target_user: user, reason: "forgot_punch")
      expect(result).to be_success
      expect(record.reload).to have_attributes(status: "morning_half", clock_out: Time.current, actual_work_hours: 4.5)
    end
  end

  describe "休暇の撤回" do
    it "退勤済みなら退勤済みへ戻し、遅刻を計算し直す" do
      leave = approve_leave
      at(4) { clock_in }
      at(9) { clock_out }
      LeaveRequests::Withdraw.call(leave_request: leave, acting_user: approver)
      expect(record.reload).to have_attributes(status: "clocked_out", leave_type_id: nil,
                                               clock_in: Time.utc(2026, 6, 1, 4), is_late: true, late_minutes: 240)
    end

    it "勤務中なら勤務中へ戻し、そのまま退勤できる" do
      leave = approve_leave
      at(4) { clock_in }
      LeaveRequests::Withdraw.call(leave_request: leave, acting_user: approver)
      expect(record.reload).to be_working
      at(9) { expect(clock_out).to be_success }
      expect(record.reload).to be_clocked_out
    end

    it "打刻の前なら記録が消え、通常どおり出勤できる" do
      leave = approve_leave
      LeaveRequests::Withdraw.call(leave_request: leave, acting_user: approver)
      at(0) { expect(clock_in).to be_success }
      expect(record).to be_working
    end
  end

  it "前日の半休の退勤忘れも、勤務中と同じく出勤を止め、後の日の出勤後は退勤忘れとして知らせる" do
    approve_leave
    at(4) { clock_in }
    travel_to(Time.utc(2026, 6, 2, 0)) { expect(clock_in.error).to eq(:still_working) }
    create(:attendance_record, user:, work_date: Date.new(2026, 6, 2), clock_in: Time.utc(2026, 6, 2, 0))
    travel_to(Time.utc(2026, 6, 2, 9)) { expect(state.stale_working_record).to eq(record) }
  end

  it "打刻のない半休は、退勤忘れとして扱わない" do
    approve_leave
    travel_to(Time.utc(2026, 6, 2, 0)) do
      expect(state).to have_attributes(can_clock_in?: true, stale_working_record: nil)
      expect(clock_in).to be_success
    end
  end

  %i[on_leave absent].each do |status|
    it "#{status} の日は、従来どおり出勤できない" do
      create(:attendance_record, user:, work_date:, status:, clock_in: nil,
                                 leave_type: (leave_type if status == :on_leave))
      at(4) do
        expect(state.can_clock_in?).to be(false)
        expect(clock_in.error).to eq(:already_clocked_in)
        expect(Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "other").error)
          .to eq(:already_clocked_in)
      end
      expect(record.clock_in).to be_nil
    end
  end

  # 行ロックの競合は 2 接続が要る（RAILS_GOTCHAS）
  describe "同時の打刻" do
    self.use_transactional_tests = false

    after { purge_append_only_and_truncate! }

    it "先に確定した出勤時刻を、後の打刻が上書きしない" do
      half = create(:attendance_record, user:, work_date:, status: :morning_half, leave_type:, clock_in: nil)
      winner = Time.utc(2026, 6, 1, 3)
      ready = Queue.new
      result = nil
      at(4) do
        first = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActsAsTenant.with_tenant(org) do
              AttendanceRecord.transaction do
                AttendanceRecord.lock.find(half.id).update!(clock_in: winner)
                ready << :ok
                sleep 0.3 # 未確定のまま保持し、後の打刻をロック待ちに入らせる
              end
            end
          end
        rescue StandardError => e
          ready << e
        end
        message = ready.pop
        raise message if message.is_a?(Exception)

        result = clock_in
        first.join
      end
      expect(result.error).to eq(:already_clocked_in)
      expect(half.reload.clock_in).to eq(winner)
    end
  end
end
