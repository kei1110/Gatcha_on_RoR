# frozen_string_literal: true

require "rails_helper"

# 夜勤の退勤忘れを、勤務日の翌々日の実行で 1 回だけ知らせる（SPEC §6.8）。
# 勤務日は 7/1、22:00〜翌 7:00。日次バッチは毎日 2:00（日本時間）に動く
RSpec.describe "夜勤の退勤忘れの検知", type: :service do
  let(:org) { create(:organization, time_zone: "Asia/Tokyo") }
  let(:night) { create(:work_pattern, night_shift: true, start_time: "22:00", end_time: "07:00") }
  let(:manager) { create(:user, role: :manager) }
  let(:user) { create(:user, manager:) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }

  before { org.setting.update!(closing_day: 31) }

  def jst(text) = ActiveSupport::TimeZone["Asia/Tokyo"].parse("2026-#{text}")

  def night_record(date = "07-01", **attrs)
    create(:attendance_record, user:, work_date: "2026-#{date}", clock_in: jst("#{date} 22:00"), work_pattern: night, **attrs)
  end

  def notices = Notification.clock_out_missing.where(target_user: user).order(:id)

  # 指定した日の 2:00 に実行し、その回に届いた件数を返す
  def run(date)
    before = notices.count
    travel_to(jst("#{date} 02:00")) { DailyAttendanceTenantJob.perform_now(org.id) }
    notices.count - before
  end

  def request_clock_out(record, at: "07-02 12:00", **attrs)
    travel_to(jst(at)) do
      create(:clock_change_request, requester: user, attendance_record: record, change_type: :clock_out,
                                    new_clock_in: nil, new_clock_out: jst("07-02 07:10"), **attrs)
    end
  end

  it "退勤が未入力のままなら、翌々日の実行で 1 回だけ、勤務日を示して知らせる" do
    night_record
    expect(%w[07-02 07-03 07-04 07-05].map { run(_1) }).to eq([ 0, 1, 0, 0 ])
    expect(notices.last.body).to include("2026-07-01 の退勤打刻").and include("打刻変更").and include("2026-07 の締めを提出する前")
    expect(notices.last).to be_reference
  end

  it "翌朝に退勤していれば知らせない" do
    night_record(status: :clocked_out, clock_out: jst("07-02 07:10"))
    expect([ run("07-02"), run("07-03") ]).to eq([ 0, 0 ])
  end

  it "次の出勤をしていても、忘れた勤務だけを知らせる" do
    night_record
    night_record("07-02")
    expect(run("07-03")).to eq(1)
    expect(notices.last.body).to include("2026-07-01").and(satisfy { _1.exclude?("2026-07-02") })
  end

  describe "退勤時刻の打刻変更" do
    it "申請中なら知らせない（退勤だけ・出勤と退勤の両方）" do
      request_clock_out(night_record)
      expect(run("07-03")).to eq(0)

      ClockChangeRequest.last.update!(change_type: :both, new_clock_in: jst("07-01 21:55"))
      expect(run("07-03")).to eq(0)
    end

    it "退勤を含まない申請では止めない" do
      request_clock_out(night_record).update_columns(change_type: 0, new_clock_in: jst("07-01 21:55"), new_clock_out: nil)
      expect(run("07-03")).to eq(1)
    end

    it "別の勤務の申請では止めない" do
      night_record
      request_clock_out(night_record("06-30"))
      expect(run("07-03")).to eq(1)
    end

    %i[rejected canceled].each do |status|
      it "実行の前に #{status} になっていれば知らせ、後なら知らせない" do
        request = request_clock_out(night_record)
        expect(run("07-03")).to eq(0)
        request.update_columns(approval_status: ClockChangeRequest.approval_statuses.fetch(status))
        expect(run("07-04")).to eq(0)
        expect(run("07-03")).to eq(1)
      end
    end

    it "承認のあとで撤回され、退勤が未入力に戻っていれば知らせる" do
      request_clock_out(night_record).update_columns(approval_status: ClockChangeRequest.approval_statuses.fetch(:withdrawn))
      expect(run("07-03")).to eq(1)
    end
  end

  describe "その日の状態" do
    it "半休の日の夜勤も知らせる" do
      night_record(status: :morning_half, leave_type: create(:leave_type))
      expect([ run("07-02"), run("07-03") ]).to eq([ 0, 1 ])
    end

    it "全休・欠勤・まだ出勤していない半休は知らせない" do
      create(:attendance_record, user:, work_date: "2026-07-01", clock_in: nil, work_pattern: night, status: :on_leave)
      expect(run("07-03")).to eq(0)
      AttendanceRecord.last.update!(status: :absent)
      expect(run("07-03")).to eq(0)
      AttendanceRecord.last.update!(status: :morning_half)
      expect(run("07-03")).to eq(0)
    end

    it "出勤のあとで全休になった日は知らせない（打刻変更を申請できないため）" do
      night_record(status: :on_leave)
      expect(run("07-03")).to eq(0)
    end
  end

  it "無効にした社員には知らせない" do
    night_record
    user.update!(active: false)
    expect(run("07-03")).to eq(0)
  end

  describe "締めの状態" do
    before { night_record("07-31") }

    def close(status, **attrs) = create(:monthly_attendance_summary, user:, year_month: "2026-07", status:, **attrs)

    it "集計中・差戻し中なら、提出の前に申請するよう示す" do
      summary = close(:aggregating)
      expect([ run("08-01"), run("08-02") ]).to eq([ 0, 1 ])
      expect(notices.last.body).to include("2026-07 の締めを提出する前に申請してください").and(satisfy { _1.exclude?("未設定") })
      summary.update!(status: :deferred, deferral_reason: "修正")
      expect(run("08-02")).to eq(1)
      expect(notices.last.body).to include("2026-07 の締めを提出する前に申請してください").and(satisfy { _1.exclude?("未設定") })
    end

    %i[submitted finalized].each do |status|
      it "#{status} なら、差戻しの依頼を示し、そのまま申請するようには書かない" do
        close(status)
        expect(run("08-02")).to eq(1)
        expect(notices.last.body).to include("上長か人事に差戻しを依頼してください").and(satisfy { _1.exclude?("提出する前") })
      end
    end

    context "上長が未設定" do
      before { user.update!(manager: nil) }

      it "提出の前なら、先に上長の設定を頼むよう示す" do
        summary = close(:aggregating)
        message = "2026-07-31 の退勤打刻が記録されていません。" \
                  "上長が未設定のため、打刻変更を申請できません。人事に上長の設定を依頼してください。" \
                  "設定されたら、実際に退勤した時刻での打刻変更を、2026-07 の締めを提出する前に申請してください。" \
                  "提出したあとは申請できないので、そのときは人事に差戻しを依頼してください。"
        expect(run("08-02")).to eq(1)
        expect(notices.last.body).to eq(message)
        summary.update!(status: :deferred, deferral_reason: "修正")
        expect(run("08-02")).to eq(1)
        expect(notices.last.body).to eq(message)
      end

      %i[submitted finalized].each do |status|
        it "#{status} なら、上長の設定と差戻しの両方を人事に頼むよう示す" do
          close(status)
          expect(run("08-02")).to eq(1)
          expect(notices.last.body).to eq(
            "2026-07-31 の退勤打刻が記録されていません。" \
            "2026-07 の締めを提出したあとで、上長も未設定のため、いまは打刻変更を申請できません。人事に上長の設定と差戻しを依頼してください。" \
            "どちらも済んだら、実際に退勤した時刻で打刻変更を申請し、承認されてから再提出してください。"
          )
        end
      end
    end

    it "勤務日の月ではなく、勤務日が属する期を示す" do
      org.setting.update!(closing_day: 20)
      night_record("07-21")
      expect(run("07-23")).to eq(1)
      expect(notices.last.body).to include("2026-08 の締めを提出する前")
    end
  end

  describe "夜勤かどうか" do
    it "記録に写された勤務パターンで決め、いまの割当では決めない" do
      create(:attendance_record, user:, work_date: "2026-07-01", clock_in: jst("07-01 09:00"), work_pattern: create(:work_pattern))
      create(:user_work_pattern, user:, work_pattern: night)
      expect([ run("07-02"), run("07-03") ]).to eq([ 1, 0 ])
    end

    it "日勤と未割当は、これまでどおり翌日に、これまでの文で知らせる" do
      [ create(:work_pattern), nil ].each do |work_pattern|
        AttendanceRecord.delete_all
        create(:attendance_record, user:, work_date: "2026-07-01", clock_in: jst("07-01 09:00"), work_pattern:)
        expect([ run("07-02"), run("07-03") ]).to eq([ 1, 0 ])
        expect(notices.last.body).to eq("2026-07-01 の退勤打刻が記録されていません。退勤時刻の打刻変更申請をご確認ください。")
      end
    end

    it "日勤は、上長が未設定でも、これまでの文のまま知らせる" do
      user.update!(manager: nil)
      create(:attendance_record, user:, work_date: "2026-07-01", clock_in: jst("07-01 09:00"), work_pattern: create(:work_pattern))
      expect(run("07-02")).to eq(1)
      expect(notices.last.body).to eq("2026-07-01 の退勤打刻が記録されていません。退勤時刻の打刻変更申請をご確認ください。")
    end

    it "日勤は、退勤時刻を申請中でも、これまでどおり知らせる" do
      record = create(:attendance_record, user:, work_date: "2026-07-01", clock_in: jst("07-01 09:00"), work_pattern: create(:work_pattern))
      request_clock_out(record, at: "07-01 23:00", new_clock_out: jst("07-01 18:00"))
      expect(run("07-02")).to eq(1)
    end
  end

  it "翌々日の実行は退勤忘れだけを見て、欠勤候補を 2 日前の日付で作らない" do
    user
    run("07-03")
    expect(AbsenceCandidate.pluck(:target_date).uniq).to eq([ Date.new(2026, 7, 2) ])
  end

  it "1 人の失敗で、ほかの人への通知を止めない" do
    night_record
    other = create(:user)
    create(:attendance_record, user: other, work_date: "2026-07-01", clock_in: jst("07-01 22:00"), work_pattern: night)
    allow(Notifier).to receive(:call).and_call_original
    allow(Notifier).to receive(:call).with(hash_including(target_user: user)).and_raise("boom")
    run("07-03")
    expect(Notification.clock_out_missing.pluck(:target_user_id)).to eq([ other.id ])
  end

  it "夜勤の記録を読めなくても、欠勤の予告は送る" do
    user
    allow(AttendanceRecord).to receive(:working_within).and_wrap_original do |original, window|
      window == (Date.new(2026, 7, 1)..Date.new(2026, 7, 1)) ? raise("boom") : original.call(window)
    end
    expect { run("07-03") }.to raise_error("boom")
    expect(AbsenceCandidate.where.not(notified_on: nil).pluck(:user_id)).to include(user.id)
  end

  # 走査して失敗した場合も 0 件になるため、自組織の 1 件と、エラーの報告がないことを合わせて見る
  it "他の組織の夜勤には触れない" do
    night_record
    other = create(:organization)
    ActsAsTenant.with_tenant(other) do
      create(:attendance_record, user: create(:user), work_date: "2026-07-01", clock_in: jst("07-01 22:00"),
                                 work_pattern: create(:work_pattern, night_shift: true, start_time: "22:00", end_time: "07:00"))
    end
    expect(Rails.error).not_to receive(:report)
    run("07-03")
    expect(ActsAsTenant.without_tenant { Notification.clock_out_missing.pluck(:organization_id, :target_user_id) }).to eq([ [ org.id, user.id ] ])
  end
end
