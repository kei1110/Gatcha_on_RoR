# frozen_string_literal: true

require "rails_helper"

# 勤務日と暦日が違う記録の画面（SPEC §6.1）。時刻は日本時間
RSpec.describe "日付をまたぐ勤務の画面", type: :request do
  let(:org) { create(:organization, subdomain: "acme") }
  let(:user) { ActsAsTenant.with_tenant(org) { create(:user, organization: org) } }

  # 時刻を大きく進めるとセッションが切れるので、そのつど新しいセッションでログインする
  def at(month, day, hour, min = 0)
    travel_to(ActiveSupport::TimeZone["Asia/Tokyo"].local(2026, month, day, hour, min)) do
      reset!
      host! "acme.example.com"
      sign_in user
      yield
    end
  end

  def assign(**pattern)
    ActsAsTenant.with_tenant(org) do
      create(:user_work_pattern, user:, work_pattern: create(:work_pattern, **pattern), start_date: Date.new(2026, 1, 1))
    end
  end

  it "打刻変更の画面は、勤務日と違う日の時刻に日付を付ける" do
    assign start_time: "22:00", end_time: "07:00", night_shift: true
    at(6, 2, 0, 30) { post clock_in_clocking_path }
    at(6, 2, 7) { post clock_out_clocking_path }
    record = AttendanceRecord.unscoped.sole
    at(6, 2, 10) do
      get new_clock_change_request_path
      expect(response.body).to include("2026-06-01", "出勤 6/2 00:30", "退勤 6/2 07:00")
      get new_clock_change_request_path(attendance_record_id: record.id)
      expect(response.body).to include("出勤 6/2 00:30", "退勤 6/2 07:00")
    end
  end

  it "当日の退勤を忘れたまま次の出勤ができる時刻なら、申請後にホームの退勤を押さないよう案内する" do
    assign start_time: "00:00", end_time: "09:00"
    at(6, 1, 0) { post clock_in_clocking_path }
    record = AttendanceRecord.unscoped.sole
    notice = "ホームの「退勤」は押さないでください"
    at(6, 1, 16, 59) do
      get new_clock_change_request_path(attendance_record_id: record.id)
      expect(response.body).not_to include(notice)
    end
    at(6, 1, 21) do
      get new_clock_change_request_path(attendance_record_id: record.id)
      expect(response.body).to include(notice)
    end
  end

  it "前日の夜に翌日の勤務へ出勤したら、カレンダーは翌日だけを勤務中にする" do
    assign start_time: "00:00", end_time: "09:00"
    at(6, 1, 0) { post clock_in_clocking_path } # 退勤を忘れる
    at(6, 1, 23, 50) do
      post clock_in_clocking_path
      get root_path
      cells = Nokogiri::HTML(response.body).css("td").select { _1["class"].to_s.include?("bg-blue-200 font-bold") }
      expect(cells.map { _1.text.strip }).to eq([ "2" ])
    end
  end

  it "カレンダーの前日は、夜勤の勤務中は勤務中の色、次の出勤ができる時刻を過ぎたら退勤忘れの色にする" do
    assign start_time: "22:00", end_time: "07:00", night_shift: true
    working = -> { get(root_path) && Nokogiri::HTML(response.body).css("td[class*='bg-blue-200']").map { _1.text.strip } }
    at(6, 2, 0, 30) do
      post clock_in_clocking_path
      expect(working.call).to eq([ "1" ])
    end
    at(6, 2, 16, 30) { expect(working.call).to be_empty }
  end

  it "締め日の夜勤が終わるまで、提出ボタンを出さず、送られても断る" do
    assign start_time: "22:00", end_time: "07:00", night_shift: true
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-05", status: :aggregating) }
    message = "締め期間の最終日の勤務時間が終わっていません"
    at(6, 1, 0, 10) do
      get monthly_attendance_summary_path(summary)
      expect(response.body).to include(message)
      expect(response.body).not_to include(submit_monthly_attendance_summary_path(summary))
      patch submit_monthly_attendance_summary_path(summary)
      follow_redirect!
      expect(response.body).to include("#{message}。終業時刻を過ぎてから提出してください")
    end
    at(6, 1, 7) do
      get monthly_attendance_summary_path(summary)
      expect(response.body).to include(submit_monthly_attendance_summary_path(summary))
    end
  end
end
