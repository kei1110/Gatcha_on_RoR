# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin::LateEarlySettlements", type: :request do
  let(:org) { create(:organization) }
  let(:hr) { in_org { create(:user, :hr_admin) } }
  let(:member) { in_org { create(:user, name: "未確認花子") } }
  let(:pattern) { in_org { create(:work_pattern, name: "日勤A") } }

  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def section = page.at_css("#late-early-days")
  def path(who = member) = admin_user_late_early_settlement_path(who)

  def punch(day)
    in_org { create(:attendance_record, :done, user: member, work_date: Date.new(2026, 8, day), clock_in: Time.utc(2026, 8, day, 0)) }
  end

  def backfill(*days)
    in_org do
      create(:user_work_pattern, user: member, work_pattern: pattern)
      records = days.map { punch(_1) }
      dates = records.map { _1.work_date.to_s }
      digest = Clockings::BackfillPattern.preview(operator: hr, user: member, dates:).digest
      Clockings::BackfillPattern.call(operator: hr, user: member, dates:, digest:)
      records.each(&:reload)
    end
  end

  # 画面のフォームの送り先と値をそのまま使う
  def submit_form(id, **params)
    form = page.at_css("form##{id}")
    hidden = form.css("input[type=hidden]").to_h { [ _1["name"], _1["value"] ] }
    post form["action"], params: hidden.merge(params.stringify_keys), headers: headers
  end

  it "計算に入れる → 締めの詳細から社員詳細へ → 問わない → 日別明細 → 未確認へ戻す、を画面のリンクとフォームで通す" do
    first, second = backfill(3, 4)
    summary = in_org { MonthlySummaries::Submit.call(user: member, period: AttendancePeriod.new(organization: org, year_month: "2026-08")) }
    sign_in hr
    get monthly_attendance_summary_path(summary), headers: headers
    get page.at_css("#backfilled-days a")["href"], headers: headers
    expect(section.text).to include("2026-08-03", "日勤A（09:00〜18:00）", "8.0 時間", "賃金の控除や支払いをどうするかも、この操作では決まりません", "提出済みや確定した期の日でも行えます")
    expect(section.css("#waive-form input[type=checkbox]").map { _1["value"] }).to eq(%w[2026-08-03 2026-08-04])
    expect(section.at_css("#reopen-form")).to be_nil

    submit_form("waive-form", dates: [ "2026-08-03" ], reason: "not_informed", detail: "")
    expect(response).to redirect_to(admin_user_path(member, anchor: "late-early-days"))
    expect(flash[:notice]).to eq("1 日の遅刻・早退を「問わない」にしました")
    expect([ first, second ].map { _1.reload.late_early_status }).to eq(%w[waived unconfirmed])

    get detail_csv_monthly_attendance_summary_path(summary), headers: headers
    expect(response.body.split("\r\n").drop(1)).to match([ a_string_ending_with(",,,退勤済,問わない,8.0"), a_string_ending_with(",,,退勤済,未確認,8.0") ])
    get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-08" }, headers: headers
    expect(page.at_css("#backfilled-summaries").text).to include("未確認花子", "2026-08-03、2026-08-04")

    get admin_user_path(member), headers: headers
    expect(section.css("#reopen-form input[type=checkbox]").map { _1["value"] }).to eq([ "2026-08-03" ])
    submit_form("reopen-form", dates: [ "2026-08-03" ], reason: "決め直す")
    expect(flash[:notice]).to eq("1 日を「未確認」に戻しました")
    expect(first.reload).to be_late_early_unconfirmed
  end

  it "計算に入れた日がなければ、欄を出さない。すべて「問わない」なら、戻す欄だけを出す" do
    sign_in hr
    get admin_user_path(member), headers: headers
    expect(section).to be_nil
    backfill(3)
    post path, params: { dates: [ "2026-08-03" ], reason: "not_informed" }, headers: headers
    get admin_user_path(member), headers: headers
    expect(section.text).to include("決めていない日はありません")
    expect(section.at_css("#waive-form")).to be_nil
  end

  it "所定の欄に、休日と半休を示す。一覧に並ぶ日がなければ、締めの詳細にリンクを出さない" do
    sunday, half = backfill(2, 3)
    in_org do
      create(:company_calendar, date: sunday.work_date, day_type: :legal_holiday)
      half.update!(status: :afternoon_half, leave_type: create(:leave_type))
    end
    sign_in hr
    get admin_user_path(member), headers: headers
    expect(section.css("#waive-form tbody tr").map { _1.css("td")[4].text })
      .to match([ "日勤A（09:00〜18:00・カレンダーでは休日）", a_string_matching(/09:00〜1[34]:\d\d・午後半休/) ])

    in_org { half.update!(status: :morning_half) }
    get admin_user_path(member), headers: headers
    expect(section.text).to include("日勤A（〜18:00・午前半休）")

    summary = in_org { MonthlySummaries::Submit.call(user: member, period: AttendancePeriod.new(organization: org, year_month: "2026-08")) }
    in_org { [ sunday, half ].each { _1.reload.update!(status: :on_leave, leave_type: create(:leave_type)) } }
    get monthly_attendance_summary_path(summary), headers: headers
    expect(page.at_css("#backfilled-days")).to be_present
    expect(page.at_css("#backfilled-days a")).to be_nil
  end

  it "日や理由が足りなければ、変えずに一覧へ戻す" do
    record = backfill(3).sole
    sign_in hr
    { { reason: "not_informed" } => "選び直して", { dates: { a: "x" }, reason: "not_informed" } => "選び直して",
      { dates: [ "2026-08-03" ], reason: "other" } => "文字までで入力", { dates: [ "2026-08-03" ], reason: { a: 1 } } => "文字までで入力" }.each do |params, message|
      post path, params:, headers: headers
      expect(response).to redirect_to(admin_user_path(member, anchor: "late-early-days"))
      expect(flash[:alert]).to include(message)
    end
    expect(record.reload).to be_late_early_unconfirmed
  end

  it "退職者でも終えられ、別の方法で知らせるよう示す" do
    record = backfill(3).sole
    in_org { member.update!(active: false) }
    sign_in hr
    post path, params: { dates: [ "2026-08-03" ], reason: "retired" }, headers: headers
    expect(flash[:notice]).to include("別の方法で知らせてください")
    expect(record.reload).to be_late_early_waived
  end

  it "人事以外は 403、別の組織の社員は 404。締めの詳細のリンクも人事だけに出す" do
    record = backfill(3).sole
    summary = in_org { MonthlySummaries::Submit.call(user: member, period: AttendancePeriod.new(organization: org, year_month: "2026-08")) }
    sign_in member
    get monthly_attendance_summary_path(summary), headers: headers
    expect(page.at_css("#backfilled-days a")).to be_nil
    sign_in(in_org { create(:user, :manager_role) })
    post path, params: { dates: [ "2026-08-03" ], reason: "not_informed" }, headers: headers
    expect(response).to have_http_status(:forbidden)
    delete path, params: { dates: [ "2026-08-03" ], reason: "x" }, headers: headers
    expect(response).to have_http_status(:forbidden)

    sign_in hr
    outsider = ActsAsTenant.with_tenant(create(:organization)) { create(:user) }
    post path(outsider), params: { dates: [ "2026-08-03" ], reason: "not_informed" }, headers: headers
    expect(response).to have_http_status(:not_found)
    delete path(outsider), params: { dates: [ "2026-08-03" ], reason: "x" }, headers: headers
    expect(response).to have_http_status(:not_found)
    expect(record.reload).to be_late_early_unconfirmed
  end
end
