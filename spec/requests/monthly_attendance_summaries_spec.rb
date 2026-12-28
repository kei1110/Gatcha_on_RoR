# frozen_string_literal: true

require "rails_helper"

RSpec.describe "MonthlyAttendanceSummaries", type: :request do
  let(:org) { create(:organization) }
  let(:user) { ActsAsTenant.with_tenant(org) { create(:user) } }

  before { sign_in user }

  def host_headers = { "HOST" => tenant_host(org) }

  it "本人が自分の締めを提出できる" do
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:) }
    patch submit_monthly_attendance_summary_path(summary), headers: host_headers
    expect(response).to have_http_status(:see_other)
    expect(summary.reload).to be_submitted
  end

  # 行を factory で作ると「行が無くて提出に進めない」欠落を検出できないため、日次バッチから通す
  it "日次バッチが作った行から、初めての締めを、締め日の翌日に提出できる" do
    travel_to(Time.utc(2026, 3, 31, 17)) # 日本時間 4/1 2:00（3 月の期末の翌日・日次バッチの時刻）
    work_date = ActsAsTenant.with_tenant(org) { org.today.prev_day }
    ActsAsTenant.with_tenant(org) { create(:attendance_record, :done, user:, work_date:, actual_work_hours: 8) }
    DailyAttendanceTenantJob.perform_now(org.id)

    get monthly_attendance_summaries_path, headers: host_headers
    path = response.body[%r{/monthly_attendance_summaries/\d+}]
    expect(path).to be_present

    get path, headers: host_headers
    expect(response.body).to include("#{path}/submit")
    patch "#{path}/submit", headers: host_headers
    expect(ActsAsTenant.with_tenant(org) { MonthlyAttendanceSummary.sole })
      .to be_submitted.and(have_attributes(work_days: 1, total_work_hours: 8))
    get path, headers: host_headers
    expect(response.body).to include("総労働時間").and include("8.0")
  end

  it "締め日までは提出ボタンを出さず、直接送っても提出にならない" do
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-03") }
    travel_to(Time.utc(2026, 3, 31, 3)) # 日本時間 3/31 12:00
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response.body).to include("2026-04-01 から提出できます")
    expect(response.body).not_to include(submit_monthly_attendance_summary_path(summary))

    patch submit_monthly_attendance_summary_path(summary), headers: host_headers
    expect(response).to redirect_to(monthly_attendance_summary_path(summary))
    expect(flash[:alert]).to include("2026-04-01 から提出できます")
    expect(summary.reload).to be_aggregating
  end

  it "退勤が未入力の日があれば、提出画面で警告する（提出はできる）" do
    travel_to(Time.utc(2026, 3, 31, 15, 30)) # 日本時間 4/1 0:30（3/31 の夜勤が終わっていない）
    summary = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 31), clock_in: Time.utc(2026, 3, 31, 13))
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, 30), clock_in: Time.utc(2026, 3, 30, 0))
      create(:attendance_record, user:, work_date: Date.new(2026, 4, 1), clock_in: Time.utc(2026, 3, 31, 15)) # 期間外
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 27), status: :afternoon_half,
             leave_type: create(:leave_type), clock_in: Time.utc(2026, 3, 27, 0)) # 出勤後に午後半休が承認された日
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 26), status: :on_leave,
             leave_type: create(:leave_type), clock_in: nil) # 打刻のない全休
      create(:attendance_record, user: create(:user), work_date: Date.new(2026, 3, 29)) # 他の社員
      create(:monthly_attendance_summary, user:, year_month: "2026-03")
    end
    get monthly_attendance_summary_path(summary), headers: host_headers
    warning = Nokogiri::HTML(response.body).at_css("#open-attendance-warning")
    expect(warning.text).to include("退勤が未入力の日があります")
    expect(warning.css("li").map(&:text)).to eq([ "2026-03-27", "2026-03-31" ])

    patch submit_monthly_attendance_summary_path(summary), headers: host_headers
    expect(summary.reload).to be_submitted
  end

  it "退勤がすべて入力済みなら警告しない" do
    summary = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, 30), clock_in: Time.utc(2026, 3, 30, 0))
      create(:monthly_attendance_summary, user:, year_month: "2026-03")
    end
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response.body).to include(submit_monthly_attendance_summary_path(summary))
    expect(response.body).not_to include("退勤が未入力")
  end

  it "退職した社員の分は、hr_admin が代理で提出できる" do
    admin, summary = ActsAsTenant.with_tenant(org) do
      [ create(:user, :hr_admin), create(:monthly_attendance_summary, user: create(:user, active: false)) ]
    end
    sign_in admin
    patch submit_monthly_attendance_summary_path(summary), headers: host_headers
    expect(summary.reload).to be_submitted
  end

  it "一覧と詳細に、誰の締めかを出す（hr_admin は全員分が並ぶ）" do
    admin = ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) }
    summary = ActsAsTenant.with_tenant(org) do
      create(:monthly_attendance_summary, user: create(:user, name: "締め太郎", employee_code: "E123"))
    end
    sign_in admin
    get monthly_attendance_summaries_path, headers: host_headers
    expect(response.body).to include("締め太郎").and include("E123")
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response.body).to include("締め太郎")
  end

  it "CSV の対象月の既定値は、集計中でない直近の月にする" do
    ActsAsTenant.with_tenant(org) do
      create(:monthly_attendance_summary, user:, year_month: "2026-02", status: :submitted)
      create(:monthly_attendance_summary, user:, year_month: "2026-03")
    end
    get monthly_attendance_summaries_path, headers: host_headers
    field = Nokogiri::HTML(response.body).at_css("input[name=year_month]")
    expect(field["value"]).to eq("2026-02")
  end

  it "未提出の締めは、0 の集計値ではなく提出時に集計する旨を出す" do
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:) }
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response.body).to include("提出時に集計します")
    expect(response.body).not_to include("総労働時間")
  end

  it "scope 外の summary は 404（IDOR）" do
    other = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: create(:user)) }
    patch submit_monthly_attendance_summary_path(other), headers: host_headers
    expect(response).to have_http_status(:not_found)
  end

  it "上長が部下の締めを確定できる" do
    manager = ActsAsTenant.with_tenant(org) { create(:user, :manager_role) }
    sub = ActsAsTenant.with_tenant(org) { create(:user, manager:) }
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: sub, status: :submitted) }
    sign_in manager
    patch finalize_monthly_attendance_summary_path(summary), headers: host_headers
    expect(summary.reload).to be_finalized
  end

  it "差戻しは reason 必須（空なら再描画・遷移しない）" do
    manager = ActsAsTenant.with_tenant(org) { create(:user, :manager_role) }
    sub = ActsAsTenant.with_tenant(org) { create(:user, manager:) }
    summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: sub, status: :submitted) }
    sign_in manager
    patch defer_monthly_attendance_summary_path(summary), params: { deferral_reason: "" }, headers: host_headers
    expect(summary.reload).to be_submitted # 遷移していない
  end

  describe "一括確定" do
    let(:manager) { ActsAsTenant.with_tenant(org) { create(:user, :manager_role) } }
    let(:sub) { ActsAsTenant.with_tenant(org) { create(:user, manager:) } }

    before { sign_in manager }

    it "scope 内 id のみで BulkFinalizeJob を enqueue する" do
      mine = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: sub, status: :submitted) }
      foreign = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: create(:user), status: :submitted) }
      expect {
        patch bulk_finalize_monthly_attendance_summaries_path,
              params: { summary_ids: [ mine.id, foreign.id ] }, headers: host_headers
      }.to have_enqueued_job(MonthlySummaries::BulkFinalizeJob)
        .with(organization_id: org.id, summary_ids: [ mine.id ]) # foreign は scope 交差で除外
    end

    it "manager は自分の submitted summary を params に含めても enqueue 引数から除外される（self-finalize 不可）" do
      own_summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: manager, status: :submitted) }
      sub_summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: sub, status: :submitted) }
      expect {
        patch bulk_finalize_monthly_attendance_summaries_path,
              params: { summary_ids: [ own_summary.id, sub_summary.id ] }, headers: host_headers
      }.to have_enqueued_job(MonthlySummaries::BulkFinalizeJob)
        .with(organization_id: org.id, summary_ids: [ sub_summary.id ]) # 自分の id は finalize? false で除外
    end

    it "hr_admin は自分の submitted summary を params に含めると enqueue 引数に含まれる" do
      hr = ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) }
      own_summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: hr, status: :submitted) }
      sign_in hr
      expect {
        patch bulk_finalize_monthly_attendance_summaries_path,
              params: { summary_ids: [ own_summary.id ] }, headers: host_headers
      }.to have_enqueued_job(MonthlySummaries::BulkFinalizeJob)
        .with(organization_id: org.id, summary_ids: [ own_summary.id ]) # hr_admin は自己確定可（finalize? true）
    end

    it "employee は一括確定できない（403）" do
      sign_in user # 一般社員
      patch bulk_finalize_monthly_attendance_summaries_path,
            params: { summary_ids: [] }, headers: host_headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "CSV エクスポート（3-3b）" do
    def host_headers = { "HOST" => tenant_host(org) }

    describe "summary_csv（collection・scope）" do
      it "manager は自分 + 部下のみ・他は除外（IDOR）" do
        manager = ActsAsTenant.with_tenant(org) { create(:user, :manager_role) }
        sub = ActsAsTenant.with_tenant(org) { create(:user, manager:, employee_code: "E777") }
        outsider = ActsAsTenant.with_tenant(org) { create(:user, employee_code: "E999") }
        ActsAsTenant.with_tenant(org) do
          create(:monthly_attendance_summary, user: sub, year_month: "2026-03", status: :submitted)
          create(:monthly_attendance_summary, user: outsider, year_month: "2026-03", status: :submitted)
        end
        sign_in manager
        get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-03" }, headers: host_headers
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/csv")
        expect(response.body).to start_with("﻿")
        expect(response.body).to include("E777")
        expect(response.body).not_to include("E999")
      end

      it "hr_admin は全社員" do
        admin = ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) }
        ActsAsTenant.with_tenant(org) do
          create(:monthly_attendance_summary, user: create(:user, employee_code: "E001"), year_month: "2026-03", status: :submitted)
          create(:monthly_attendance_summary, user: create(:user, employee_code: "E002"), year_month: "2026-03", status: :submitted)
        end
        sign_in admin
        get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-03" }, headers: host_headers
        expect(response.body).to include("E001").and include("E002")
      end

      it "未提出（集計中）の行は、0 時間として出力しない" do
        admin = ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) }
        ActsAsTenant.with_tenant(org) do
          create(:monthly_attendance_summary, user: create(:user, employee_code: "E001"), year_month: "2026-03", status: :submitted)
          create(:monthly_attendance_summary, user: create(:user, employee_code: "E002"), year_month: "2026-03")
        end
        sign_in admin
        get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-03" }, headers: host_headers
        expect(response.body).to include("E001")
        expect(response.body).not_to include("E002")
      end

      it "不正 year_month は 400" do
        get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-13" }, headers: host_headers
        expect(response).to have_http_status(:bad_request)
      end
    end

    describe "detail_csv（member）" do
      it "本人が自分の明細を DL（1 行=1 AR）" do
        period_day = Date.new(2026, 3, 5)
        summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-03") }
        ActsAsTenant.with_tenant(org) { create(:attendance_record, :done, user:, work_date: period_day) }
        get detail_csv_monthly_attendance_summary_path(summary), headers: host_headers
        expect(response).to have_http_status(:ok)
        expect(response.media_type).to eq("text/csv")
        expect(response.body).to include("2026-03-05")
      end

      it "scope 外 summary は 404（IDOR）" do
        other = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: create(:user), year_month: "2026-03") }
        get detail_csv_monthly_attendance_summary_path(other), headers: host_headers
        expect(response).to have_http_status(:not_found)
      end
    end

    describe "UI 導線" do
      def host_headers = { "HOST" => tenant_host(org) }

      it "index に月次サマリ CSV の DL リンクが出る" do
        get monthly_attendance_summaries_path, headers: host_headers
        expect(response.body).to include(summary_csv_monthly_attendance_summaries_path)
      end

      it "show に日別明細 CSV の DL リンクが出る" do
        summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-03") }
        get monthly_attendance_summary_path(summary), headers: host_headers
        expect(response.body).to include(detail_csv_monthly_attendance_summary_path(summary))
      end
    end
  end
end
