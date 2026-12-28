# frozen_string_literal: true

require "rails_helper"

# 締め日（7/31）の勤務が終わる前に 7 月を提出し、あとから退勤すると、その日が集計から漏れる（SPEC §6.6）。
# 退勤を打てる間は提出を待たせる。時刻は組織の時刻（日本時間）
RSpec.describe MonthlySummaries::Submit, "退勤を打てる記録が残っているとき" do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:zone) { ActiveSupport::TimeZone[org.time_zone] }
  let(:period) { AttendancePeriod.new(organization: org, year_month: "2026-07") }
  let(:day) { create(:work_pattern, organization: org, start_time: "09:00", end_time: "18:00") }
  let(:night) { create(:work_pattern, organization: org, start_time: "22:00", end_time: "07:00", night_shift: true) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def at(text) = zone.parse("2026-#{text}")

  def assign(pattern) = create(:user_work_pattern, user:, work_pattern: pattern, start_date: Date.new(2026, 1, 1))

  def clocked_in(date, time, pattern: day, **attrs)
    create(:attendance_record, user:, work_date: "2026-#{date}", clock_in: at(time), work_pattern: pattern, **attrs)
  end

  def submit(time) = travel_to(at(time)) { described_class.call(user:, period:) }

  def expect_to_wait(time)
    expect { submit(time) }.to raise_error(described_class::ClockOutPendingError)
    expect(MonthlyAttendanceSummary.count).to eq(0)
  end

  it "日勤の残業中は待たせ、退勤すれば提出でき、その日が集計に入る" do
    assign(day)
    clocked_in("07-31", "07-31 09:00")
    expect_to_wait("08-01 00:30")
    travel_to(at("08-01 00:35")) { expect(Clockings::ClockOut.call(user:)).to be_success }
    expect(submit("08-01 00:40")).to have_attributes(status: "submitted", work_days: 1, total_work_hours: 14.58, total_overtime_hours: 6.58)
  end

  it "夜勤の終業後の残業中も待たせる" do
    assign(night)
    clocked_in("07-31", "07-31 22:00", pattern: night)
    expect_to_wait("08-01 07:30")
  end

  it "退勤忘れとみなしたあとも、退勤を打てる間は待たせる（打つと約 23 時間が漏れる）" do
    assign(day)
    record = clocked_in("07-31", "07-31 09:00")
    travel_to(at("08-01 09:00")) { expect(Clockings.blocks_clock_in?(record)).to be(false) }
    expect_to_wait("08-01 09:00")
    expect_to_wait("08-01 23:59")
  end

  it "翌々日か、翌日に出勤したあとは、退勤を打てないので提出できる" do
    assign(day)
    clocked_in("07-31", "07-31 09:00")
    expect(submit("08-02 00:00")).to be_submitted
    travel_to(at("08-02 00:05")) { expect(Clockings::ClockOut.call(user:)).not_to be_success }

    MonthlyAttendanceSummary.delete_all
    clocked_in("08-01", "08-01 09:00")
    expect(submit("08-01 09:30")).to be_submitted
  end

  it "半休の日の勤務中も待たせる" do
    assign(day)
    clocked_in("07-31", "07-31 14:00", status: :morning_half, leave_type: create(:leave_type, organization: org))
    expect_to_wait("08-01 00:10")
  end

  it "翌期の勤務（0:00 始業の人の前夜の出勤）は待たせない" do
    zero = create(:work_pattern, organization: org, start_time: "00:00", end_time: "09:00")
    assign(zero)
    clocked_in("08-01", "07-31 23:50", pattern: zero)
    expect(submit("08-01 01:00")).to be_submitted
  end

  it "差し戻された締めの再提出も待たせる" do
    assign(day)
    summary = create(:monthly_attendance_summary, user:, year_month: "2026-07", status: :deferred, deferral_reason: "x")
    clocked_in("07-31", "07-31 09:00")
    expect { submit("08-01 00:30") }.to raise_error(described_class::ClockOutPendingError)
    expect(summary.reload).to be_deferred
  end

  it "退職した人は待たせない（退勤を打てる人がいない）" do
    clocked_in("07-31", "07-31 09:00")
    user.update!(active: false)
    expect(submit("08-01 09:00")).to be_submitted
  end

  it "打刻変更を申請中なら、申請中を理由に拒む" do
    record = clocked_in("07-31", "07-31 09:00")
    travel_to(at("08-01 09:00")) do
      create(:clock_change_request, requester: user, attendance_record: record, change_type: :clock_out,
                                    new_clock_in: nil, new_clock_out: at("07-31 18:00"))
    end
    expect { submit("08-01 09:10") }.to raise_error(Approvals::ConflictError)
  end

  it "打刻変更の申請が却下か取消になったら、また退勤を待つ" do
    record = clocked_in("07-31", "07-31 09:00")
    %i[rejected canceled].each do |approval_status|
      travel_to(at("08-01 09:00")) do
        create(:clock_change_request, requester: user, attendance_record: record, change_type: :clock_out,
                                      new_clock_in: nil, new_clock_out: at("07-31 18:00"), approval_status:)
      end
      expect_to_wait("08-01 09:10")
    end
  end

  it "翌日が全休でも待たせる（休暇だけの日は、次の出勤に数えない）" do
    clocked_in("07-31", "07-31 09:00")
    create(:attendance_record, user:, work_date: "2026-08-01", clock_in: nil, status: :on_leave, leave_type: create(:leave_type, organization: org))
    expect_to_wait("08-01 09:00")
  end

  it "出勤したあとで全休が承認された日は、退勤を打てないので待たせない" do
    clocked_in("07-31", "07-31 09:00", status: :on_leave, leave_type: create(:leave_type, organization: org))
    expect(submit("08-01 09:00")).to be_submitted
  end

  describe "退勤済みなのに労働時間が計算されていない日" do
    before { clocked_in("07-31", "07-31 09:00", status: :clocked_out, clock_out: at("07-31 18:00")) }

    it "計算し直してから集計する" do
      expect(submit("08-01 09:00")).to have_attributes(work_days: 1, total_work_hours: 8)
    end

    it "締めた期へもう一度提出を送っても、勤怠を計算し直さない（漏れたまま警告だけが消える）" do
      %i[submitted finalized].each do |status|
        MonthlyAttendanceSummary.delete_all
        create(:monthly_attendance_summary, user:, year_month: "2026-07", status:)
        expect { submit("08-01 09:00") }.to raise_error(AASM::InvalidTransition)
        expect(user.attendance_records.uncounted.count).to eq(1)
      end
    end

    it "計算にまた失敗しても、提出は止めない" do
      # SQL の失敗。savepoint がないと、提出のトランザクションごと使えなくなる
      allow(Clockings::Recalculate).to receive(:call) { ActiveRecord::Base.connection.execute("SELECT 1/0") }
      expect(Rails.error).to receive(:report)
      expect(submit("08-01 09:00")).to have_attributes(status: "submitted", work_days: 0)
    end
  end
end
