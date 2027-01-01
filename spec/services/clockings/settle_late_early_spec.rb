# frozen_string_literal: true

require "rails_helper"

# 設計書 2027-01-01-late-early-confirmation-design.md の②（A1〜A6）と事例 18・22・26・30
RSpec.describe Clockings::SettleLateEarly do
  let(:org) { create(:organization) }
  let(:hr) { create(:user, :hr_admin, name: "人事太郎") }
  let(:user) { create(:user) }
  let(:pattern) { create(:work_pattern) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  # 13:00〜18:00（所定 9:00〜18:00）。自動判定なら遅刻 240 分が付く
  def day(date, who: user, late_early_status: :unconfirmed, **attrs)
    zone = ActiveSupport::TimeZone[org.time_zone]
    create(:attendance_record, user: who, work_date: Date.parse(date), status: :clocked_out, work_pattern: pattern, late_early_status:,
           clock_in: zone.parse("#{date} 13:00"), clock_out: zone.parse("#{date} 18:00"), **attrs)
      .tap { Clockings::Recalculate.call(record: _1) }
  end

  def waive(*dates, by: hr, who: user, reason: "not_informed", **) = described_class.waive(operator: by, user: who, dates:, reason:, **)
  def reopen(*dates, by: hr, who: user, reason: "決め直す") = described_class.reopen(operator: by, user: who, dates:, reason:)
  def undetermined = { actual_work_hours: 4, is_late: nil, late_minutes: nil, is_early_leave: nil, early_leave_minutes: nil, scheduled_overtime_hours: nil }

  it "未確認の日を「問わない」にし、遅刻・早退の列は空のまま残す（#18）" do
    record = day("2026-08-03")
    expect(waive("2026-08-03")).to eq([ Date.new(2026, 8, 3) ])
    expect(record.reload).to have_attributes(late_early_status: "waived", **undetermined)
    expect(described_class.undecided(user)).to be_empty
    expect(AttendanceRecord.backfilled).to eq([ record ]) # 月次 CSV の既定の除外は続ける（A6）
  end

  it "「未確認」に戻せる（A5）" do
    record = day("2026-08-03")
    waive("2026-08-03")
    reopen("2026-08-03")
    expect(record.reload).to have_attributes(late_early_status: "unconfirmed", **undetermined)
  end

  describe "対象でない日が混ざれば、全体を拒む" do
    let!(:record) { day("2026-08-03") }

    def expect_rejected(*dates)
      expect { waive(*dates) }.to raise_error(described_class::NotEligibleError)
      expect(record.reload).to be_late_early_unconfirmed
      expect(AttendanceHistory.count).to eq(0)
    end

    it "自動判定の日・すでに「問わない」の日・記録のない日" do
      day("2026-08-04", late_early_status: :automatic)
      day("2026-08-05", late_early_status: :waived)
      %w[2026-08-04 2026-08-05 2026-08-06].each { expect_rejected("2026-08-03", _1) }
    end

    it "計算後に全休になった日と、計算されていない日" do
      %i[unconfirmed waived].each_with_index do |late_early_status, i|
        day("2026-08-0#{4 + i}", late_early_status:).update!(status: :on_leave, leave_type: create(:leave_type))
        Clockings::Recalculate.clear(record: day("2026-08-0#{6 + i}", late_early_status:))
      end
      %w[2026-08-04 2026-08-06].each { expect_rejected("2026-08-03", _1) }
      %w[2026-08-05 2026-08-07].each { |date| expect { reopen(date) }.to raise_error(described_class::NotEligibleError) }
      expect(described_class.waived(user)).to be_empty
      expect(described_class.undecided(user)).to eq([ record ])
    end

    it "別の社員の日・空の選択・不正な日付" do
      other = day("2026-08-04", who: create(:user))
      expect_rejected("2026-08-03", "2026-08-04")
      expect(other.reload).to be_late_early_unconfirmed
      expect_rejected
      expect_rejected("x")
      expect_rejected("1" * 200)
    end

    it "未確認の日は「未確認に戻す」の対象にならない" do
      expect { reopen("2026-08-03") }.to raise_error(described_class::NotEligibleError)
    end
  end

  it "理由がなければ拒む。「その他」は内容も要る" do
    record = day("2026-08-03")
    [ { reason: nil }, { reason: "unknown" }, { reason: "other" }, { reason: "other", detail: "  " },
      { detail: "あ" * 201 }, { detail: { "a" => "1" } } ].each do |attrs|
      expect { waive("2026-08-03", **attrs) }.to raise_error(described_class::ReasonRequiredError)
    end
    expect(record.reload).to be_late_early_unconfirmed
    waive("2026-08-03", reason: "other", detail: "台風で始業を遅らせた")
    expect(AttendanceHistory.late_early_waived.sole.note).to include("理由: その他（台風で始業を遅らせた）")
    [ " ", "あ" * 201, { "a" => "1" } ].each do |reason|
      expect { reopen("2026-08-03", reason:) }.to raise_error(described_class::ReasonRequiredError)
    end
  end

  it "提出済・確定の期でも、両方向に行え、締めの値も不一致の印も変わらない（#26）" do
    day("2026-08-03")
    summary = MonthlySummaries::Submit.call(user:, period: AttendancePeriod.new(organization: org, year_month: "2026-08"))
    %i[submitted finalized].each do |status|
      summary.update_columns(status: MonthlyAttendanceSummary.statuses[status])
      expect { waive("2026-08-03"); reopen("2026-08-03") }.not_to change { summary.reload.attributes }
      waive("2026-08-03")
      expect(MonthlySummaries::Calculate.call(user:, period: summary.period)).to include(late_days: 0, early_leave_days: 0, total_work_hours: 4)
      reopen("2026-08-03")
    end
  end

  # 事例 22。S2: 再計算しても状態は変わらず、計算値は入らない
  describe "「問わない」の日を計算し直す" do
    let!(:record) { day("2026-08-03").tap { waive("2026-08-03") }.reload }

    def expect_still_waived(**attrs) = expect(record.reload).to have_attributes(late_early_status: "waived", **undetermined, **attrs)

    it "打刻変更の承認と撤回" do
      ccr = create(:clock_change_request, requester: user, attendance_record: record, change_type: :clock_in,
                   new_clock_in: record.clock_in + 1.hour, original_clock_in: record.clock_in, original_clock_out: record.clock_out)
      ClockChangeRequests::ApplyApproval.call(clock_change_request: ccr, acting_user: hr)
      expect_still_waived(actual_work_hours: 3) # 14:00〜18:00 から休憩 1 時間を引く
      expect(record.clock_in).to eq(ccr.new_clock_in)
      ClockChangeRequests::Withdraw.call(clock_change_request: ccr, acting_user: hr)
      expect_still_waived
    end

    # recalculate_safely は例外を握るので、先に空にして、値が書かれることまで見る
    it "退勤と提出のときの計算" do
      Clockings::Recalculate.clear(record:)
      expect_still_waived(actual_work_hours: nil)
      Clockings.recalculate_safely(record)
      expect_still_waived
    end

    it "退勤の打刻が消えて、代理で退勤を入れ直しても" do
      zone = ActiveSupport::TimeZone[org.time_zone]
      record.update!(status: :working, clock_out: nil)
      Clockings::Recalculate.clear(record:)
      travel_to(zone.parse("2026-08-03 19:00"))
      Clockings::ProxyClockOut.call(operator: hr, target_user: user, reason: "forgot_punch")
      expect_still_waived(status: "clocked_out", actual_work_hours: 5) # 13:00〜19:00 から休憩 1 時間を引く
    end

    it "半休の承認と撤回" do
      leave = create(:leave_request, requester: user, leave_type: create(:leave_type, system_type: :other, paid_leave: false, allow_half_day: true),
                                     start_date: record.work_date, end_date: record.work_date, half_day_type: :morning,
                                     days_requested: BigDecimal("0.5"), approval_status: :approved)
      LeaveRequests::ApplyApproval.call(leave_request: leave, acting_user: hr)
      expect_still_waived(status: "morning_half", actual_work_hours: 4.5)
      LeaveRequests::Withdraw.call(leave_request: leave, acting_user: hr)
      expect_still_waived(status: "clocked_out", actual_work_hours: 4)
    end
  end

  it "自動判定でない日に遅刻などの値を入れることと、知らない状態を、DB が拒む" do
    record = day("2026-08-03", late_early_status: :waived)
    expect(record.tap { _1.is_late = false }).not_to be_valid
    record.reload
    write = ->(attrs) { AttendanceRecord.transaction(requires_new: true) { record.update_columns(attrs) } }
    expect { write.call(is_late: false) }.to raise_error(ActiveRecord::StatementInvalid, /undetermined_late_early/)
    expect { AttendanceRecord.transaction(requires_new: true) { AttendanceRecord.connection.execute("UPDATE attendance_records SET late_early_status = 3") } }
      .to raise_error(ActiveRecord::StatementInvalid, /late_early_status_known/)
  end

  describe "監査と通知（A4）" do
    it "日ごとに監査を残し、本人へ 1 通知らせる" do
      day("2026-08-03")
      day("2026-08-04")
      waive("2026-08-04", "2026-08-03", reason: "wrong_schedule")
      histories = AttendanceHistory.late_early_waived.order(:event_date)
      expect(histories.map { [ _1.event_date.day, _1.actor, _1.user, _1.note ] })
        .to eq([ 3, 4 ].map { [ _1, hr, user, "遅刻・早退を「問わない」にした（システムは判定しない。遅刻・早退の有無と、控除の要否は決めていない）。前の状態: 未確認。理由: 所定の時刻が違う" ] })
      body = Notification.late_early_waived.where(target_user: user).sole.body
      expect(body).to include("人事太郎", "2026-08-03、2026-08-04", "なかったという意味ではありません", "この操作では決まりません", "理由: 所定の時刻が違う", "人事へ申し出て")

      reopen("2026-08-03")
      expect(AttendanceHistory.late_early_reopened.sole.note).to eq("遅刻・早退を「未確認」に戻した。前の状態: 問わない。理由: 決め直す")
      expect(Notification.late_early_reopened.where(target_user: user).sole.body).to include("2026-08-03", "遅刻・早退が付いたわけではありません", "この操作では決まりません", "理由: 決め直す")
    end

    it "人事が自分の日に行えば監査に残り、通知は送らない（#30）。退職者にも送らない" do
      day("2026-08-03", who: hr)
      waive("2026-08-03", who: hr)
      expect(AttendanceHistory.late_early_waived.sole.note).to end_with("本人による実行")
      day("2026-08-03")
      user.update!(active: false)
      waive("2026-08-03", reason: "retired")
      expect(AttendanceHistory.late_early_waived.where(user:).sole.note).not_to include("本人による実行")
      expect(Notification.count).to eq(0)
    end

    it "通知に失敗しても、実行は成功のまま残る" do
      record = day("2026-08-03")
      allow(Notifier).to receive(:call).and_raise("x")
      waive("2026-08-03")
      expect(record.reload).to be_late_early_waived
    end

    it "監査を残せなければ、状態も変えない" do
      record = day("2026-08-03")
      allow(AttendanceHistory).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
      expect { waive("2026-08-03") }.to raise_error(ActiveRecord::RecordInvalid)
      expect(record.reload).to be_late_early_unconfirmed
      expect(Notification.count).to eq(0)
    end
  end

  it "人事以外・無効になった人事・別の組織の人事は、どちらの操作もできない" do
    record = day("2026-08-03")
    outsider = ActsAsTenant.with_tenant(create(:organization)) { create(:user, :hr_admin) }
    [ create(:user, :manager_role), create(:user, :hr_admin, active: false), outsider ].each do |operator|
      expect { waive("2026-08-03", by: operator) }.to raise_error(Pundit::NotAuthorizedError)
      expect { reopen("2026-08-03", by: operator) }.to raise_error(Pundit::NotAuthorizedError)
    end
    expect(record.reload).to be_late_early_unconfirmed
  end

  describe "行ロック" do
    include ConcurrencyHelpers

    self.use_transactional_tests = false
    after { purge_append_only_and_truncate! }

    it "勤怠の行が別の処理に押さえられていれば、空くのを待ってから判定する" do
      record = day("2026-08-03")
      hold_row_lock(AttendanceRecord, record.id, org:) do
        expect do
          AttendanceRecord.transaction do
            ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '100ms'")
            waive("2026-08-03")
          end
        end.to raise_error(ActiveRecord::LockWaitTimeout) { |e| expect(e.sql).to match(/FOR UPDATE/) }
      end
    end
  end
end
