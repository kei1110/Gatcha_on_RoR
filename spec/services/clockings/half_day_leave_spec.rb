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

  it "前日の半休の退勤忘れも、勤務中とみなす間は出勤を止め、後の日の出勤後は退勤忘れとして知らせる" do
    approve_leave
    at(4) { clock_in }
    travel_to(Time.utc(2026, 6, 1, 16)) { expect(clock_in.error).to eq(:still_working) } # JST 6/2 01:00（終業の 7 時間後）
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

  it "同僚の未出勤の半休の記録には、本人の出勤も代理の出勤も触れない" do
    mate = create(:user, manager: approver)
    mates_record = create(:attendance_record, user: mate, work_date:, status: :morning_half, leave_type:, clock_in: nil)
    at(4) do
      expect(clock_in).to be_success
      proxied = create(:user, manager: approver)
      expect(Clockings::ProxyClockIn.call(operator: approver, target_user: proxied, reason: "other")).to be_success
      expect(proxied.attendance_records.sole).to be_working
    end
    expect(record).to be_working
    expect(mates_record.reload).to have_attributes(status: "morning_half", clock_in: nil, note: nil)
  end

  it "代理出勤の履歴を保存できなければ、半休の記録の出勤時刻と備考も元に戻す" do
    approve_leave
    record.update!(note: "既存の備考")
    allow(Clockings).to receive(:record_history).and_raise(ActiveRecord::RecordInvalid.new(AttendanceHistory.new))
    at(4) do
      result = Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "other")
      expect(result.error).to eq(:proxy_clock_failed)
    end
    expect(record.reload).to have_attributes(status: "morning_half", clock_in: nil, note: "既存の備考",
                                             proxy_clock_reason: nil)
  end

  {
    "本人の退勤" => ->(user, _) { Clockings::ClockOut.call(user:) },
    "代理退勤" => ->(user, operator) { Clockings::ProxyClockOut.call(operator:, target_user: user, reason: "other") }
  }.each do |label, clock_out_by|
    describe "#{label}の途中で、ほかの処理が先に終わった" do
      let!(:leave) { approve_leave }

      before { at(4) { clock_in } }

      it "先に入った退勤時刻を守る" do
        winner = Time.utc(2026, 6, 1, 8)
        allow_any_instance_of(AttendanceRecord).to receive(:with_lock).and_wrap_original do |original, &block|
          AttendanceRecord.where(user_id: user.id, work_date:).update_all(clock_out: winner)
          original.call(&block)
        end
        at(9) { expect(clock_out_by.call(user, approver).error).to eq(:not_working) }
        expect(record).to have_attributes(status: "morning_half", clock_out: winner)
      end

      it "再計算の前に休暇が撤回されたら、撤回後の状態で計算する" do
        interrupted = false
        allow(Clockings::Recalculate).to receive(:call).and_wrap_original do |original, **args|
          unless interrupted
            interrupted = true
            LeaveRequests::Withdraw.call(leave_request: leave, acting_user: approver)
          end
          original.call(**args)
        end
        at(9) { expect(clock_out_by.call(user, approver)).to be_success }
        expect(interrupted).to be(true)
        expect(record).to have_attributes(status: "clocked_out", is_late: true, late_minutes: 240, actual_work_hours: 4.0)
      end
    end
  end

  # 行ロックの競合は 2 接続が要る（RAILS_GOTCHAS）
  describe "同時の打刻" do
    self.use_transactional_tests = false

    after { purge_append_only_and_truncate! }

    it "出勤は半休の記録のロックを取ってから読む（先に確定した出勤時刻を上書きしない）" do
      half = create(:attendance_record, user:, work_date:, status: :morning_half, leave_type:, clock_in: nil)
      hold_row_lock(AttendanceRecord, half.id, org:) do
        ActiveRecord::Base.connection.execute("SET lock_timeout = '300ms'")
        # ロックなしで読んでも UPDATE は待たされるため、待ったのが読み取りであることまで確かめる
        at(4) { expect { clock_in }.to raise_error(ActiveRecord::LockWaitTimeout) { expect(_1.sql).to include("FOR UPDATE") } }
      ensure
        ActiveRecord::Base.connection.execute("SET lock_timeout = DEFAULT")
      end
    end

    it "再計算は記録のロックを取ってから読む（読み直しと更新の間に撤回を割り込ませない）" do
      done = create(:attendance_record, :done, user:, work_date:, work_pattern: pattern)
      hold_row_lock(AttendanceRecord, done.id, org:) do
        ActiveRecord::Base.connection.execute("SET lock_timeout = '300ms'")
        expect { Clockings::Recalculate.call(record: done) }
          .to raise_error(ActiveRecord::LockWaitTimeout) { expect(_1.sql).to include("FOR UPDATE") }
      ensure
        ActiveRecord::Base.connection.execute("SET lock_timeout = DEFAULT")
      end
    end

    # 当日の行が無いと確かめた直後に、別の接続で半休が承認されて行ができる
    def approve_half_day_after_lookup
      interrupted = false
      allow(Clockings).to receive(:lock_record_for_clock_in).and_wrap_original do |original, *args|
        original.call(*args).tap do
          next if interrupted

          interrupted = true
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              ActsAsTenant.with_tenant(org) { approve_leave }
            end
          end.join
        end
      end
    end

    it "半休の承認と同時でも、本人の出勤を半休の記録へ入れる" do
      approve_half_day_after_lookup
      at(4) { expect(clock_in).to have_attributes(success: true, error: nil) }
      expect(record).to have_attributes(status: "morning_half", clock_in: Time.utc(2026, 6, 1, 4))
    end

    it "半休の承認と同時でも、代理の出勤を半休の記録へ入れ、履歴は 1 件だけ残す" do
      approve_half_day_after_lookup
      at(4) do
        result = Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "other")
        expect(result).to have_attributes(success: true, error: nil)
      end
      expect(record).to have_attributes(status: "morning_half", clock_in: Time.utc(2026, 6, 1, 4))
      expect(AttendanceHistory.proxy_clock.count).to eq(1)
    end
  end
end
