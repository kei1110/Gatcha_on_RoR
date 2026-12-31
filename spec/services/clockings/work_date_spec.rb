# frozen_string_literal: true

require "rails_helper"

# 日付をまたぐ勤務の出勤が、どの日の勤務になるか（SPEC §6.1）。時刻は organization の時刻帯で書く
RSpec.describe Clockings::WorkDate do
  let(:org) { create(:organization) }
  let(:zone) { ActiveSupport::TimeZone[org.time_zone] }
  let(:approver) { create(:user, :manager_role) }
  let(:user) { create(:user, manager: approver) }
  let(:day_shift) { create(:work_pattern) } # 9:00〜18:00
  let(:night_shift) { create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true) }
  let(:midnight_shift) { create(:work_pattern, start_time: "00:00", end_time: "09:00") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  def jst(day, hour, min = 0, sec = 0) = zone.local(2026, 6, day, hour, min, sec)
  def at(...) = travel_to(jst(...)) { yield }
  def date(day) = Date.new(2026, 6, day)
  def assign(pattern, from: Date.new(2026, 1, 1), to: nil, target: user)
    create(:user_work_pattern, user: target, work_pattern: pattern, start_date: from, end_date: to)
  end
  def work_date(...) = described_class.for(user, now: jst(...))
  def state = Clockings::State.new(user:)
  def clock_in = Clockings::ClockIn.call(user:)
  def clock_out = Clockings::ClockOut.call(user:)
  def proxy_clock_in = Clockings::ProxyClockIn.call(operator: approver, target_user: user, reason: "forgot_punch")

  describe "どの日の勤務か" do
    it "日勤と早番と未割当は、1 日中ずっと暦日のまま" do
      early = create(:work_pattern, start_time: "05:00", end_time: "14:00")
      [ nil, day_shift, early ].each do |pattern|
        UserWorkPattern.where(user:).destroy_all
        assign(pattern) if pattern
        times = (0..23).flat_map { |hour| [ [ hour, 0 ], [ hour, 59 ] ] }
        expect(times.map { |hour, min| work_date(10, hour, min) }.uniq).to eq([ date(10) ])
      end
    end

    it "夜勤は、所定の終業の直前まで前日・終業から当日" do
      assign night_shift
      expect(work_date(10, 0, 30)).to eq(date(9))
      expect(work_date(10, 6, 59, 59)).to eq(date(9))
      expect(work_date(10, 7)).to eq(date(10))
      expect(work_date(10, 23, 50)).to eq(date(10))
    end

    it "長い夜勤（16:30〜翌 9:30）でも、当日の始業のほうが近い 5:00 は前日のまま" do
      assign create(:work_pattern, start_time: "16:30", end_time: "09:30", night_shift: true)
      expect(work_date(10, 5)).to eq(date(9))
      expect(work_date(10, 9, 30)).to eq(date(10))
    end

    it "0:00 始業は、3 時間前の 21:00 から翌日" do
      assign midnight_shift
      expect(work_date(10, 20, 59, 59)).to eq(date(10))
      expect(work_date(10, 21)).to eq(date(11))
      expect(work_date(11, 0, 10)).to eq(date(11))
    end

    it "夜勤から日勤へ切り替わる日は、当日の始業の 3 時間前から当日" do
      assign night_shift, to: date(9)
      assign create(:work_pattern, start_time: "06:00", end_time: "15:00"), from: date(10)
      expect(work_date(10, 2, 59, 59)).to eq(date(9))
      expect(work_date(10, 3)).to eq(date(10))
      expect(work_date(10, 6, 30)).to eq(date(10)) # 前日の夜勤の終業 7:00 より前だが、当日の始業を過ぎている
    end

    it "翌日から 0:00 始業になっても、当日の始業の 3 時間前から終業までは当日" do
      assign night_shift, to: date(10)
      assign midnight_shift, from: date(11)
      expect(work_date(10, 21, 50)).to eq(date(10))
      expect(work_date(10, 23)).to eq(date(10))
    end

    it "日勤が終わったあとなら、翌日からの 0:00 始業の勤務になる" do
      assign day_shift, to: date(10)
      assign midnight_shift, from: date(11)
      expect(work_date(10, 21, 30)).to eq(date(11))
    end

    # 6/6 は土曜、6/7 は日曜
    describe "寄せる先の日に勤務がないとき" do
      def reserve(day, approval_status: :approved)
        create(:holiday_work_request, requester: user, work_date: date(day), approval_status:)
      end

      it "前日が全休なら当日（呼び出されて働いた時間を記録できるように）" do
        assign night_shift
        create(:attendance_record, user:, work_date: date(9), status: :on_leave, clock_in: nil, leave_type: create(:leave_type))
        expect(work_date(10, 3)).to eq(date(10))
        at(10, 3) { expect(clock_in.record.work_date).to eq(date(10)) }
      end

      it "翌日が全休なら当日" do
        assign midnight_shift
        create(:attendance_record, user:, work_date: date(11), status: :on_leave, clock_in: nil, leave_type: create(:leave_type))
        expect(work_date(10, 21, 30)).to eq(date(10))
      end

      it "前日が承認のない休日で、当日の休日出勤が承認済みなら当日（休日労働に数える）" do
        assign night_shift
        reserve(7)
        at(7, 2) { expect(clock_in.record).to have_attributes(work_date: date(7), is_holiday_work: true) }
      end

      it "当日の休日出勤が申請中でも当日（あとで承認されると、その日の記録が休日出勤になる）・却下なら前日" do
        assign night_shift
        request = reserve(7, approval_status: :applying)
        expect(work_date(7, 2)).to eq(date(7))
        request.update_column(:approval_status, :rejected)
        expect(work_date(7, 2)).to eq(date(6))
      end

      it "前日の休日の夜勤に出勤していたら、当日の休日出勤が承認済みでも前日" do
        assign night_shift
        reserve(7)
        create(:attendance_record, :done, user:, work_date: date(6))
        expect(work_date(7, 3)).to eq(date(6))
      end

      it "翌日が平日でも、当日の休日出勤にまだ出勤していなければ当日・済んでいれば翌日" do
        assign midnight_shift
        reserve(7)
        expect(work_date(7, 21, 30)).to eq(date(7))
        create(:attendance_record, :done, user:, work_date: date(7))
        expect(work_date(7, 23, 50)).to eq(date(8))
      end

      it "前日の休日出勤も承認済みなら前日" do
        assign night_shift
        [ 6, 7 ].each { reserve(_1) }
        expect(work_date(7, 2)).to eq(date(6))
      end

      it "前日が平日なら、当日の休日出勤が承認済みでも前日（平日の夜勤への遅刻）" do
        assign night_shift
        reserve(6)
        expect(work_date(6, 0, 30)).to eq(date(5))
      end

      it "ほかの人の全休や休日出勤には影響されない" do
        other = create(:user, manager: approver)
        [ user, other ].each { assign night_shift, target: _1 }
        create(:attendance_record, user: other, work_date: date(9), status: :on_leave, clock_in: nil, leave_type: create(:leave_type))
        expect(described_class.for_users(org, [ user.id, other.id ], now: jst(10, 3))).to eq(user.id => date(9), other.id => date(10))
      end
    end

    it "前日で割当が終わった夜勤の人も、終業までは前日" do
      assign night_shift, to: date(9)
      expect(work_date(10, 0, 30)).to eq(date(9))
    end

    context "組織の時刻帯が日本以外" do
      let(:org) { create(:organization, time_zone: "America/New_York") }

      it "組織の時刻帯で判定する" do
        assign night_shift
        expect(work_date(10, 0, 30)).to eq(date(9))
        expect(work_date(10, 23, 50)).to eq(date(10))
      end
    end

    it "他組織の社員の勤務パターンは読まない" do
      other_org = create(:organization)
      foreign = ActsAsTenant.with_tenant(other_org) do
        create(:user, organization: other_org).tap do |target|
          night = create(:work_pattern, organization: other_org, start_time: "22:00", end_time: "07:00", night_shift: true)
          create(:user_work_pattern, organization: other_org, user: target, work_pattern: night, start_date: Date.new(2026, 1, 1))
        end
      end
      expect(described_class.for(foreign, now: jst(10, 0, 30))).to eq(date(9)) # 自組織なら前日
      expect(described_class.for_users(org, [ foreign.id ], now: jst(10, 0, 30))).to eq(foreign.id => date(10))
    end

    it "テナントが未設定の呼び出し元からでも、まとめて引いても同じ" do
      other = create(:user)
      assign night_shift
      ActsAsTenant.test_tenant = nil
      ActsAsTenant.current_tenant = nil
      expect(described_class.for_users(org, [ user.id, other.id ], now: jst(10, 0, 30)))
        .to eq(user.id => date(9), other.id => date(10))
    end
  end

  { "本人" => :clock_in, "代理" => :proxy_clock_in }.each do |label, action|
    describe "#{label}の出勤" do
      it "夜勤で 0:30 に出勤すると前日の勤務になり、その夜も出勤できる" do
        assign night_shift
        at(2, 0, 30) do
          expect(state).to have_attributes(clock_in_date: date(1), can_clock_in?: true, unassigned_pattern?: false)
          expect(send(action).record).to have_attributes(work_date: date(1), work_pattern: night_shift)
          expect(state).to have_attributes(status: :working, can_clock_in?: false)
        end
        at(2, 7) { clock_out }
        expect(user.attendance_records.sole).to have_attributes(late_minutes: 150, early_leave_minutes: 0)
        at(2, 22) { expect(send(action).record.work_date).to eq(date(2)) }
      end

      it "夜勤の割当が前日で終わっていても、前日のパターンで記録し、未割当の案内を出さない" do
        assign night_shift, to: date(1)
        at(2, 0, 30) do
          expect(state).not_to be_unassigned_pattern
          expect(send(action).record).to have_attributes(work_date: date(1), work_pattern: night_shift)
        end
      end

      it "0:00 始業で前日 23:50 に出勤すると翌日の勤務になり、連勤でも出勤でき、0 時前でも退勤できる" do
        assign midnight_shift
        at(1, 0) { send(action) }
        at(1, 9) { clock_out }
        at(1, 23, 50) do
          expect(state).to have_attributes(status: :off_duty, can_clock_in?: true)
          expect(send(action).record).to have_attributes(work_date: date(2), work_pattern: midnight_shift)
          expect(state).to have_attributes(status: :working, can_clock_in?: false, can_clock_out?: true)
        end
        at(1, 23, 55) { expect(clock_out.record.work_date).to eq(date(2)) }
      end

      it "0:00 始業の翌日の勤務は、遅刻にも早退にもならない" do
        assign midnight_shift
        at(1, 23, 50) { send(action) }
        at(2, 9) { clock_out }
        expect(user.attendance_records.sole).to have_attributes(is_late: false, is_early_leave: false)
      end

      it "夜勤の午前半休で翌 2:30 に出勤すると、半休の記録に入る" do
        assign night_shift
        half = create(:attendance_record, user:, work_date: date(1), status: :morning_half,
                                          leave_type: create(:leave_type), clock_in: nil)
        at(2, 2, 30) { expect(send(action).record).to eq(half) }
        expect(user.attendance_records.count).to eq(1)
      end

      it "夜勤を早退したら、その勤務の終業までは出勤できず、その夜の出勤はできる" do
        assign night_shift
        at(1, 22) { send(action) }
        at(2, 1) { clock_out }
        at(2, 6, 59) do
          expect(state).to have_attributes(status: :clocked_out, can_clock_in?: false)
          expect(send(action).error).to eq(:already_clocked_in)
        end
        at(2, 7) { expect(state.can_clock_in?).to be(true) }
        at(2, 22) { expect(send(action)).to be_success }
      end

      it "日付が変わっても、翌日の勤務は勤務中のままで、もう一度は出勤できない" do
        assign midnight_shift
        at(1, 23, 50) { send(action) }
        at(2, 0, 10) do
          expect(state).to have_attributes(status: :working, can_clock_in?: false, can_clock_out?: true)
          expect(send(action).error).to eq(:already_clocked_in)
        end
      end

      it "ロックを待つ間に終業を過ぎても、押した時刻とその日の勤務で記録する" do
        assign night_shift
        at(2, 6, 59) do
          allow(Clockings).to receive(:lock_open_record).and_wrap_original do |original, *args|
            travel 2.minutes
            original.call(*args)
          end
          expect(send(action).record).to have_attributes(work_date: date(1), clock_in: jst(2, 6, 59))
        end
      end

      it "休日出勤かどうかも、勤務になる日で判定する" do
        assign night_shift
        create(:holiday_work_request, requester: user, work_date: date(7), approval_status: :approved) # 日曜
        at(8, 0, 30) { expect(send(action).record).to be_is_holiday_work }
      end

      it "前の日の退勤を忘れて翌日の勤務に出勤すると、前の日は退勤忘れになる" do
        assign midnight_shift
        missed = create(:attendance_record, user:, work_date: date(1), work_pattern: midnight_shift, clock_in: jst(1, 0))
        at(1, 23, 50) do
          expect(send(action).record.work_date).to eq(date(2))
          expect(state.stale_working_record).to eq(missed)
        end
      end
    end
  end
end
