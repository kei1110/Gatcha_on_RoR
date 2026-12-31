# frozen_string_literal: true

require "rails_helper"

# 前の期（7 月）を直したとき、次の期（8 月）の週 40h 超を照合する（SPEC §6.6）。
# 基本: 7/27（月）〜30（木）各 8h・7/31（金）4h・8/1（土）8h = 週 44h → 8 月の時間外 4.0h。値は打刻から計算する
RSpec.describe "締めた値と現在の勤怠の照合" do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:pattern) { create(:work_pattern, organization: org) }
  let(:base) { { "07-27" => 8, "07-28" => 8, "07-29" => 8, "07-30" => 8, "07-31" => 4, "08-01" => 8 } }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  before do
    travel_to(Time.utc(2026, 9, 10))
    org.setting.update!(closing_day: 31)
    base.each { |day, hours| work(day, hours) }
  end

  def date(day) = Date.parse("2026-#{day}")
  def period(month) = AttendancePeriod.new(organization: org, year_month: "2026-#{month}")
  def summary(month) = MonthlyAttendanceSummary.find_by(user:, year_month: "2026-#{month}")
  def submit(month) = MonthlySummaries::Submit.call(user:, period: period(month))
  def finalize(month) = MonthlySummaries::Finalize.call(summary: summary(month))
  def defer(month) = MonthlySummaries::Defer.call(summary: summary(month), reason: "修正")
  def record(day) = AttendanceRecord.find_by(user:, work_date: date(day))

  def work(day, hours, **attrs)
    clock_in = ActiveSupport::TimeZone[org.time_zone].local(2026, date(day).month, date(day).day, 9)
    r = AttendanceRecord.find_or_initialize_by(user:, work_date: date(day))
    r.update!(work_pattern: pattern, status: :clocked_out, clock_in:, clock_out: clock_in + (hours + 1).hours, **attrs)
    Clockings::Recalculate.call(record: r)
    raise "実労働が #{hours}h にならない" unless r.reload.actual_work_hours == hours
  end

  # 両方の期を確定してから 7 月を差し戻し、直して再提出する
  def correct_july
    submit("07")
    submit("08")
    finalize("08")
    defer("07")
    yield
    submit("07")
    summary("08")
  end

  describe "7 月を直して再提出したとき（8 月は確定済み）" do
    it "7/31 を 4h→8h: 印が付き、8 月の値と状態は変えない" do
      august = correct_july { work("07-31", 8) }
      expect(august).to have_attributes(recalculation_needed?: true, status: "finalized",
                                        total_overtime_hours: 4, current_overtime_hours: 8)
    end

    it "7/31 の勤務を消す: 多すぎる場合も印が付く" do
      august = correct_july { record("07-31").destroy! }
      expect(august).to have_attributes(recalculation_needed?: true, total_overtime_hours: 4, current_overtime_hours: 0)
    end

    it "7/30 を 8h→12h: 増えた分は 7 月の日次の時間外なので、印は付かない" do
      expect(correct_july { work("07-30", 12) }).not_to be_recalculation_needed
      expect(summary("07").total_overtime_hours).to eq(4)
    end

    it "7/31 を 4h→10h: 7 月の日次と 8 月の週次の両方が増える" do
      expect(correct_july { work("07-31", 10) }).to have_attributes(recalculation_needed?: true, current_overtime_hours: 8)
      expect(summary("07").total_overtime_hours).to eq(2)
    end

    it "期をまたがない 7/7 を直しても、印は付かない" do
      work("07-07", 8)
      expect(correct_july { work("07-07", 12) }).not_to be_recalculation_needed
    end

    it "7/26（法定休日）の休日出勤が後から承認される: 週の計算から外れて減る" do
      create(:company_calendar, date: date("07-26"), day_type: :legal_holiday)
      work("07-26", 8)
      august = correct_july { work("07-26", 8, is_holiday_work: true) }
      expect(august).to have_attributes(recalculation_needed?: true, total_overtime_hours: 12, current_overtime_hours: 4)
    end

    it "フレックスの日を直しても、印は付かない" do
      record("07-31").update!(work_pattern: create(:work_pattern, organization: org, flextime: true,
                                                                core_time_start: "10:00", core_time_end: "15:00"))
      august = correct_july { record("07-31").update!(actual_work_hours: 8) }
      expect(august).not_to be_recalculation_needed
    end

    it "管理監督者も、時間の把握のため印を付ける" do
      user.update!(exempt_from_overtime: true)
      expect(correct_july { work("07-31", 8) }).to be_recalculation_needed
    end

    it "全休が撤回されて勤務に戻る: 増える分に印が付く" do
      record("07-31").update_columns(status: AttendanceRecord.statuses[:on_leave])
      august = correct_july { record("07-31").update_columns(status: AttendanceRecord.statuses[:clocked_out]) }
      expect(august).to have_attributes(recalculation_needed?: true, total_overtime_hours: 0, current_overtime_hours: 4)
    end

    it "退職した社員の分も照合する" do
      expect(correct_july { user.update!(active: false) && work("07-31", 8) }).to be_recalculation_needed
    end

    it "月 60h 超の時間も、再提出で直る" do
      { "08-03" => 16, "08-04" => 16, "08-05" => 16, "08-06" => 16, "08-07" => 16, "08-10" => 16,
        "08-11" => 16, "08-12" => 9 }.each { |d, h| work(d, h) } # 日次の時間外 57h ＋ 週次 4h
      expect(correct_july { work("07-31", 8) }).to have_attributes(overtime_hours_over_60: 1, recalculation_needed?: true)
      defer("08")
      submit("08")
      expect(summary("08").overtime_hours_over_60).to eq(5)
    end

    it "元に戻して再提出すると、印が外れる" do
      correct_july { work("07-31", 8) }
      defer("07")
      work("07-31", 4)
      submit("07")
      expect(summary("08")).not_to be_recalculation_needed
    end

    it "印の付いた日時は、ずれたまま再提出しても変わらない" do
      marked_at = correct_july { work("07-31", 8) }.recalculation_needed_at
      travel 1.day
      defer("07")
      work("07-31", 7)
      submit("07")
      expect(summary("08").recalculation_needed_at).to eq(marked_at)
    end

    it "8 月を差し戻して再提出すると、値が直って印が外れ、確定できる" do
      correct_july { work("07-31", 8) }
      defer("08")
      submit("08")
      expect(summary("08")).to have_attributes(recalculation_needed_at: nil, total_overtime_hours: 8)
      finalize("08")
      expect(summary("08")).to be_finalized
    end

    context "週 38h（40h 以下）のとき" do
      let(:base) { { "07-27" => 8, "07-28" => 8, "07-29" => 8, "07-31" => 6, "08-01" => 8 } }

      it "40h を超えれば印が付き、超えなければ付かない" do
        expect(correct_july { work("07-31", 8) }).not_to be_recalculation_needed # 40h ちょうど
        defer("07")
        work("07-30", 2)
        submit("07")
        expect(summary("08")).to have_attributes(recalculation_needed?: true, current_overtime_hours: 2)
      end
    end
  end

  describe "締め日と週の関係" do
    it "20 日締めで、期末が週の途中なら印が付く" do
      org.setting.update!(closing_day: 20) # 7/20（月）まで
      { "07-20" => 4, "07-21" => 8, "07-22" => 8, "07-23" => 8, "07-24" => 8, "07-25" => 8 }.each { |d, h| work(d, h) }
      expect(correct_july { work("07-20", 8) }).to be_recalculation_needed
    end

    it "期末が土曜なら、またぐ週がないので印は付かない" do
      org.setting.update!(closing_day: 25) # 7/25（土）まで
      { "07-20" => 8, "07-21" => 8, "07-22" => 8, "07-23" => 8, "07-24" => 4, "07-25" => 8 }.each { |d, h| work(d, h) }
      expect(correct_july { work("07-24", 8) }).not_to be_recalculation_needed
      expect(summary("07").total_overtime_hours).to eq(8) # 週 48h の超過分はすべて 7 月に付く
    end
  end

  describe "8 月の状態" do
    it "提出済みなら、印が付いて確定できない" do
      submit("07")
      submit("08")
      defer("07")
      work("07-31", 8)
      submit("07")
      expect(summary("08")).to be_recalculation_needed
      expect { finalize("08") }.to raise_error(MonthlySummaries::Finalize::OutdatedError)
      expect(summary("08")).to be_submitted
    end

    it "7 月が未提出のまま 8 月を先に提出しても、7 月の提出で照合する" do
      submit("08")
      work("07-31", 8)
      submit("07")
      expect(summary("08")).to be_recalculation_needed
    end

    it "7 月が差戻し中で未提出でも、確定のときに照合して拒み、印を残す" do
      submit("07")
      submit("08")
      defer("07")
      work("07-31", 8)
      expect(summary("08")).not_to be_recalculation_needed
      expect { finalize("08") }.to raise_error(MonthlySummaries::Finalize::OutdatedError)
      expect(summary("08")).to have_attributes(recalculation_needed?: true, status: "submitted")
    end

    it "差戻し中・行なしなら、7 月の提出では何もしない" do
      expect { submit("07") }.not_to change { summary("08") }
      submit("08")
      defer("08")
      defer("07")
      work("07-31", 8)
      submit("07")
      expect(summary("08")).to have_attributes(recalculation_needed_at: nil, status: "deferred")
    end

    it "提出した後にその期の勤怠が変わっても、時間外が違えば確定できない" do
      submit("08")
      work("08-31", 12) # 提出した直後の退勤で、その日の勤務が後から入った場合など
      expect { finalize("08") }.to raise_error(MonthlySummaries::Finalize::OutdatedError)
    end

    it "まだ提出していない 8 月に確定を送っても、印を付けない（値は提出のときに入る）" do
      create(:monthly_attendance_summary, user:, year_month: "2026-08")
      expect { finalize("08") }.to raise_error(AASM::InvalidTransition)
      expect(summary("08")).not_to be_recalculation_needed
    end

    it "8 月を直すと、9 月も照合する" do
      travel_to(Time.utc(2026, 10, 10))
      { "08-31" => 8, "09-01" => 8, "09-02" => 8, "09-03" => 8, "09-04" => 8 }.each { |d, h| work(d, h) } # 週 40h
      %w[08 09].each { submit(_1) }
      defer("08")
      work("08-30", 3)
      submit("08")
      expect(summary("09")).to have_attributes(recalculation_needed?: true, current_overtime_hours: 3)
    end
  end

  describe "通知" do
    let!(:hr) { create(:user, :hr_admin, organization: org) }

    def notices = Notification.where(source_type: :summary_outdated)

    it "人事と直属の上長へ、前後の値を添えて 1 回だけ送る" do
      manager = create(:user, :manager_role, organization: org)
      user.update!(manager:)
      retired_hr = create(:user, :hr_admin, organization: org, active: false)
      correct_july { work("07-31", 8) }
      expect(notices.map(&:target_user)).to contain_exactly(hr, manager)
      expect(notices.map(&:target_user)).not_to include(retired_hr)
      expect(notices.first).to have_attributes(subject_user: user, priority: "action_required",
                                               body: a_string_including("2026-08", "4.0 時間", "8.0 時間"),
                                               title: a_string_including(user.name, "2026-08"))
      defer("07")
      work("07-31", 7)
      expect { submit("07") }.not_to change { notices.count }
    end

    # 本文に氏名と時間数が入るため、見る権限のない人へ広げない
    it "直属でない上長と、他組織の人事には送らない" do
      user.update!(manager: create(:user, :manager_role, organization: org))
      create(:user, :manager_role, organization: org)
      other_org = create(:organization)
      ActsAsTenant.with_tenant(other_org) { create(:user, :hr_admin, organization: other_org) }
      expect(Notifier).to receive(:call).twice.and_call_original # 他組織宛ては保存でも拒まれるので、呼ぶ前に数える
      correct_july { work("07-31", 8) }
      sent_to = ActsAsTenant.without_tenant { Notification.where(source_type: :summary_outdated).pluck(:target_user_id) }
      expect(sent_to).to contain_exactly(hr.id, user.manager_id)
    end

    # 照合は行ロックの中、通知は commit 後。逆にすると、通知の失敗で提出が取り消されるか、取り消した提出を知らせ得る
    it "照合はトランザクションの中で、通知はその外で行う" do
      depth = -> { ActiveRecord::Base.connection.open_transactions }
      outside = depth.call
      checked = []
      notified = []
      allow(MonthlySummaries::CheckOutdated).to receive(:call).and_wrap_original { |m, **a| checked << depth.call; m.call(**a) }
      allow(MonthlySummaries::NotifyOutdated).to receive(:call) { notified << depth.call }
      correct_july { work("07-31", 8) } # 確定で 1 回・7 月の再提出で 1 回照合する
      defer("08")
      submit("08")
      work("08-31", 12)
      expect { finalize("08") }.to raise_error(MonthlySummaries::Finalize::OutdatedError)
      expect(checked.size).to eq(3)
      expect(checked).to all(be > outside)
      expect(notified).to eq([ outside, outside ])
    end

    it "人事本人の締めも、本人を含む人事へ知らせる" do
      user.update!(role: :hr_admin)
      expect { correct_july { work("07-31", 8) } }.to change { Notification.where(source_type: :summary_outdated, target_user: user).count }.by(1)
    end

    it "テナント文脈の外から呼んでも送れる" do
      august = correct_july { work("07-30", 8) }
      check = MonthlySummaries::CheckOutdated::Result.new(outdated: true, newly_marked: true, current_overtime_hours: 8)
      default = ActsAsTenant.test_tenant
      begin
        ActsAsTenant.test_tenant = nil # 残すと、文脈なしのときの代わりに使われる
        ActsAsTenant.with_tenant(nil) { MonthlySummaries::NotifyOutdated.call(summary: august, check:) }
      ensure
        ActsAsTenant.test_tenant = default
      end
      expect(Notification.where(source_type: :summary_outdated).pluck(:target_user_id)).to include(hr.id)
    end

    it "別の組織の文脈で提出すると、照合を飛ばさずに失敗する" do
      july = period("07")
      expect { ActsAsTenant.with_tenant(create(:organization)) { MonthlySummaries::Submit.call(user:, period: july) } }
        .to raise_error(ArgumentError, /with_tenant/)
      expect(summary("07")).to be_nil
    end

    it "退職した上長には送らない" do
      manager = create(:user, :manager_role, organization: org)
      user.update!(manager:)
      manager.update_column(:active, false)
      correct_july { work("07-31", 8) }
      expect(notices.map(&:target_user)).to eq([ hr ])
    end

    it "確定のときに見つかった場合も送る" do
      submit("08")
      work("07-31", 8)
      expect { finalize("08") }.to raise_error(MonthlySummaries::Finalize::OutdatedError)
      expect(notices.map(&:target_user)).to eq([ hr ])
    end

    it "一致していれば送らない" do
      correct_july { work("07-30", 12) }
      expect(notices).to be_empty
    end

    it "通知が失敗しても、提出と印は残り、ほかの宛先には送る" do
      other = create(:user, :hr_admin, organization: org)
      allow(Notifier).to receive(:call).and_call_original
      allow(Notifier).to receive(:call).with(hash_including(target_user: hr)).and_raise("送信失敗")
      expect(correct_july { work("07-31", 8) }).to be_recalculation_needed
      expect(summary("07")).to be_submitted
      expect(notices.map(&:target_user)).to eq([ other ])
    end

    it "照合に失敗したら、7 月の提出ごと取り消す" do
      submit("07")
      submit("08")
      defer("07")
      allow(MonthlySummaries::CheckOutdated).to receive(:call).and_raise("照合失敗")
      expect { submit("07") }.to raise_error("照合失敗")
      expect(summary("07")).to be_deferred
      expect(notices).to be_empty
    end
  end

  it "一括確定は、一致しない人だけ飛ばして残りを確定する" do
    other = create(:user, organization: org)
    submit("08")
    work("07-31", 8)
    fine = MonthlySummaries::Submit.call(user: other, period: period("08"))
    MonthlySummaries::BulkFinalizeJob.perform_now(organization_id: org.id, summary_ids: [ summary("08").id, fine.id ])
    expect(summary("08")).to have_attributes(status: "submitted", recalculation_needed?: true)
    expect(fine.reload).to be_finalized
  end
end

# 7 月と 8 月の提出が重なったとき、互いの確定を待つ（待たないと、古い状態を見て照合を飛ばし得る）
RSpec.describe MonthlySummaries::Submit, "行ロック" do
  include ConcurrencyHelpers

  self.use_transactional_tests = false

  let(:org) { create(:organization) }

  after { truncate_all_tables! }

  %w[2026-04 2026-05].each do |held|
    it "#{held} の行を他の処理が握っている間、4 月の提出は集計を始めずに待つ" do
      ActsAsTenant.with_tenant(org) do
        user = create(:user, organization: org)
        rows = %w[2026-05 2026-04].to_h { |month| [ month, create(:monthly_attendance_summary, user:, year_month: month) ] }
        period = AttendancePeriod.new(organization: org, year_month: "2026-04")
        expect(MonthlySummaries::Aggregate).not_to receive(:call)
        hold_row_lock(MonthlyAttendanceSummary, rows[held].id, org:) do
          ActiveRecord::Base.connection.execute("SET lock_timeout = '300ms'")
          expect { described_class.call(user:, period:) }.to raise_error(ActiveRecord::LockWaitTimeout)
        ensure
          ActiveRecord::Base.connection.execute("RESET lock_timeout")
        end
      end
    end
  end
end
