# frozen_string_literal: true

require "rails_helper"

# 前日の退勤忘れがある日の出勤（SPEC §6.1）。所定の終業から 8 時間と、実際の出勤から
# 16 時間の両方が過ぎれば、退勤を打たなくても出勤できる（勤務パターンが未割当なら出勤からだけ数える）。時刻は organization の時刻帯で書く
RSpec.describe "退勤忘れの翌日の出勤", type: :model do
  include ConcurrencyHelpers

  let(:org) { create(:organization) }
  let(:zone) { ActiveSupport::TimeZone[org.time_zone] }
  let(:approver) { create(:user, :manager_role) }
  let(:user) { create(:user, manager: approver) }
  let(:work_date) { Date.new(2026, 6, 1) }
  let(:day_shift) { create(:work_pattern) } # 9:00〜18:00

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  def at(day, hour, min = 0, sec = 0, &) = travel_to(zone.local(2026, 6, day, hour, min, sec), &)
  def state = Clockings::State.new(user:)
  def clock_in = Clockings::ClockIn.call(user:)
  def clock_out = Clockings::ClockOut.call(user:)
  def proxy_clock_in = Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "forgot_punch")

  def open_record(pattern: day_shift, hour: 9, min: 0, **attrs)
    create(:attendance_record, user:, work_date:, work_pattern: pattern,
                               clock_in: zone.local(2026, 6, 1, hour, min), **attrs)
  end

  # 直前の 1 秒は画面・本人・代理のすべてで止まり、ちょうどの時刻からすべてで通る
  def expect_released_at(time)
    travel_to(time - 1.second) do
      expect(state).to have_attributes(can_clock_in?: false, can_clock_out?: true)
      expect(clock_in.error).to eq(:still_working)
      expect(proxy_clock_in.error).to eq(:still_working)
    end
    travel_to(time) do
      expect(state).to have_attributes(can_clock_in?: true, can_clock_out?: true)
      AttendanceRecord.transaction do
        expect(proxy_clock_in).to be_success
        raise ActiveRecord::Rollback
      end
      expect(clock_in).to be_success
    end
  end

  describe "出勤できるようになる時刻" do
    it "日勤: 所定の終業 18:00 の 8 時間後" do
      open_record
      expect_released_at(zone.local(2026, 6, 2, 2))
    end

    it "夜勤: 翌朝 7:00 の終業の 8 時間後（勤務中と夜勤明けの直後は止める）" do
      night = create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true)
      open_record(pattern: night, hour: 22)
      expect_released_at(zone.local(2026, 6, 2, 15))
    end

    it "フレックス: コアタイムではなく所定の終業から数える" do
      flex = create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
      open_record(pattern: flex)
      expect_released_at(zone.local(2026, 6, 2, 2))
    end

    it "未割当: 出勤の 16 時間後" do
      open_record(pattern: nil, hour: 10)
      expect_released_at(zone.local(2026, 6, 2, 2))
    end

    it "0:00 始業で前日 23:50 に出勤: 翌日の勤務になるので、翌日の終業 9:00 の 8 時間後" do
      open_record(pattern: create(:work_pattern, start_time: "00:00", end_time: "09:00"), hour: 23, min: 50,
                  work_date: Date.new(2026, 6, 2))
      released_at = Clockings.clock_in_released_at(user.attendance_records.sole)
      expect(released_at).to eq(zone.local(2026, 6, 2, 17))
    end

    it "日勤の人が 23:00 に呼び出されて出勤: 出勤の 16 時間後" do
      open_record(hour: 23)
      expect_released_at(zone.local(2026, 6, 2, 15))
    end

    it "午前半休: 13:00 の出勤の 16 時間後（1 日の終業の 8 時間後より遅い）" do
      open_record(hour: 13, status: :morning_half, leave_type: create(:leave_type))
      expect_released_at(zone.local(2026, 6, 2, 5))
    end

    it "午後半休: 残り半日の終わり 13:00 ではなく、出勤の 16 時間後のほうが遅い" do
      open_record(status: :afternoon_half, leave_type: create(:leave_type))
      expect_released_at(zone.local(2026, 6, 2, 1))
    end

    it "午後半休: 早く出勤したら、残り半日の終わりの 8 時間後（夜の半日勤務 18:00〜22:30 なら翌 6:30）" do
      evening = create(:work_pattern, start_time: "18:00", end_time: "03:00", night_shift: true)
      open_record(pattern: evening, hour: 14, status: :afternoon_half, leave_type: create(:leave_type))
      expect_released_at(zone.local(2026, 6, 2, 6, 30))
    end

    context "組織の時刻帯が日本以外" do
      let(:org) { create(:organization, time_zone: "America/New_York") }

      it "組織の時刻帯の終業から数える" do
        open_record
        expect_released_at(zone.local(2026, 6, 2, 2))
      end
    end
  end

  it "出勤すると、前日の記録は退勤忘れとして残り、その後の退勤は当日に入る" do
    missed = open_record
    at(2, 9) do
      expect(clock_in).to be_success
      expect(state).to have_attributes(can_clock_in?: false, can_clock_out?: true, stale_working_record: missed)
      expect(clock_in.error).to eq(:already_clocked_in)
    end
    at(2, 18) { expect(clock_out.record.work_date).to eq(Date.new(2026, 6, 2)) }
    expect(missed.reload).to have_attributes(status: "working", clock_out: nil, actual_work_hours: nil)
  end

  it "徹夜明けに退勤を選ぶと、前日の記録に入り、そのあと出勤もできる" do
    record = open_record
    at(2, 9) do
      expect(clock_out.record).to eq(record)
      expect(record.reload).to have_attributes(status: "clocked_out", clock_out: Time.current)
      expect(clock_in).to be_success
    end
  end

  it "当日が半休でも、前日の退勤忘れから出勤できる" do
    open_record
    half = create(:attendance_record, user:, work_date: Date.new(2026, 6, 2), status: :morning_half,
                                      leave_type: create(:leave_type), clock_in: nil)
    at(2, 13) do
      expect(state).to have_attributes(can_clock_in?: true, can_clock_out?: true)
      expect(clock_in.record).to eq(half)
    end
  end

  it "退勤忘れの翌日の出勤では、インターバル不足を記録しない（前日の退勤が分からず判定できない）" do
    create(:attendance_record, :done, user:, work_date: Date.new(2026, 5, 31), clock_in: zone.local(2026, 5, 31, 9))
    open_record
    at(2, 9) do
      result = Clockings.check_interval_safely(record: clock_in.record, actor: user)
      expect(result).not_to be_violation
    end
    expect(AttendanceHistory.interval_shortage).to be_empty
  end

  # 出勤と退勤の両方を押せる間に、別のタブから続けて押された場合。行ロックの競合は 2 接続が要る（RAILS_GOTCHAS）
  describe "出勤と退勤の競合" do
    self.use_transactional_tests = false

    after { purge_append_only_and_truncate! }

    it "出勤は前日の記録をロックし、退勤の確定を待つ" do
      record = open_record
      at(2, 9) do
        hold_row_lock(AttendanceRecord, record.id, org:) do
          expect do
            AttendanceRecord.transaction do
              ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '100ms'")
              clock_in
            end
          end.to raise_error(ActiveRecord::LockWaitTimeout)
        end
      end
    end

    # 休暇の承認が前日の行を取ったあと、出勤が待ちに入ってから当日の行へ進む。
    # 出勤が当日の行を先に取っていると、互いに相手を待って ActiveRecord::Deadlocked になる
    it "前日と当日を含む休暇の承認と重なっても、互いに待ち合わず、承認のあとで判定する" do
      missed = open_record
      leave_type = create(:leave_type, system_type: :other, paid_leave: false)
      today = create(:attendance_record, user:, work_date: Date.new(2026, 6, 2), status: :morning_half,
                                         leave_type:, clock_in: nil)
      leave = create(:leave_request, requester: user, leave_type:, start_date: work_date, end_date: today.work_date,
                                     days_requested: 2, approval_status: :approved)
      clock_in_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
      at(2, 9) do
        locked = Queue.new
        approval = Thread.new do
          approve_after_clock_in_waits(missed, leave, clock_in_pid, locked)
        rescue StandardError => e
          locked << e
          e
        end
        expect(locked.pop).to eq(:ok)
        expect(clock_in.error).to eq(:already_clocked_in) # 当日は全休になった
        expect(approval.value).to eq(:approved)
      end
      expect([ missed, today ].map { _1.reload.status }).to all(eq("on_leave"))
    end

    def approve_after_clock_in_waits(missed, leave, clock_in_pid, locked)
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        ActsAsTenant.with_tenant(org) do
          AttendanceRecord.transaction do
            AttendanceRecord.lock.find(missed.id)
            locked << :ok
            Timeout.timeout(5) do
              sleep 0.01 until conn.select_value("SELECT pg_backend_pid() = ANY(pg_blocking_pids(#{clock_in_pid}))")
            end
            LeaveRequests::ApplyApproval.call(leave_request: leave, acting_user: approver)
          end
        end
      end
      :approved
    end
  end

  { "本人" => :clock_in, "代理" => :proxy_clock_in }.each do |label, action|
    it "#{label}の出勤をやり直すときは、前日の記録も読み直して判定する" do
      missed = open_record
      attempts = 0
      allow(Clockings).to receive(:lock_open_record).and_wrap_original do |original, *args|
        attempts += 1
        # 1 回目が取り消されてロックが外れた間に、前日の出勤時刻の訂正などで、まだ勤務中とみなす記録に変わった
        missed.update!(work_pattern: nil, clock_in: 1.hour.ago) if attempts == 2
        original.call(*args)
      end
      allow(Clockings).to receive(:lock_record_for_clock_in).and_wrap_original do |original, *args|
        raise ActiveRecord::RecordNotUnique, "当日の行が先にできた" if attempts == 1

        original.call(*args)
      end
      at(2, 9) { expect(send(action).error).to eq(:still_working) }
      expect(attempts).to eq(2)
    end
  end

  it "出勤できるかの判定は、テナントが未設定の呼び出し元からでも動く" do
    open_record
    target = User.find(user.id)
    ActsAsTenant.test_tenant = nil
    ActsAsTenant.current_tenant = nil
    at(2, 9) { expect(Clockings::State.new(user: target).can_clock_in?).to be(true) }
  end

  { "本人" => :clock_out, "代理" => :proxy_clock_out }.each do |label, action|
    it "#{label}の退勤が対象を選んだあとに出勤が確定したら、前日の記録に退勤を入れない" do
      record = open_record
      at(2, 9) do
        # ロックを取る直前に、もう一方の出勤が確定した状態を作る
        allow_any_instance_of(AttendanceRecord).to receive(:with_lock).and_wrap_original do |original, _receiver, *args, &block|
          create(:attendance_record, user:, work_date: Date.new(2026, 6, 2), clock_in: Time.current)
          original.call(*args, &block)
        end
        expect(send(action).error).to eq(:not_working)
      end
      expect(record.reload.clock_out).to be_nil
    end
  end

  def proxy_clock_out = Clockings::ProxyClockOut.call(operator: approver, target_user: user, reason: "forgot_punch")
end
