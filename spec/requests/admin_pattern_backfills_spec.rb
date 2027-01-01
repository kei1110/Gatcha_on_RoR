# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin::PatternBackfills", type: :request do
  let(:org) { create(:organization) }
  let(:hr) { in_org { create(:user, :hr_admin) } }
  let(:member) { in_org { create(:user, name: "未割当花子") } }
  let(:pattern) { in_org { create(:work_pattern, name: "日勤A") } }

  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def punch(day, **attrs) = in_org { create(:attendance_record, :done, user: member, work_date: Date.new(2026, 8, day), clock_in: Time.utc(2026, 8, day, 0), **attrs) }
  def assign = in_org { create(:user_work_pattern, user: member, work_pattern: pattern) }

  it "社員詳細で日を選び、確かめてから計算に入れる" do
    record = punch(3)
    assign
    sign_in hr
    get admin_user_path(member), headers: headers
    expect(page.at_css("#unassigned-days").text).to include("2026-08-03", "日勤A")
    expect(page.at_css("#unassigned-days input[name='dates[]']")["value"]).to eq("2026-08-03")

    get new_admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(page.at_css("#backfill-days").text).to include("日勤A（09:00〜18:00）", "60 分", "8.0 時間")
    expect(page.at_css("#backfill-periods").text).to include("2026-08", "0.0 → 8.0")
    expect(page.at_css("#backfill-notes").text).to include("取り消せません", "支払い済み")
    expect(record.reload.work_pattern_id).to be_nil

    fields = page.css("form[action$='pattern_backfill'] input[type=hidden]").group_by { _1["name"] }
    post admin_user_pattern_backfill_path(member), headers: headers,
         params: { dates: fields["dates[]"].map { _1["value"] }, digest: fields["digest"].sole["value"] }
    expect(response).to redirect_to(admin_user_path(member))
    expect(flash[:notice]).to eq("1 日を計算に入れました")
    expect(record.reload.actual_work_hours).to eq(8)
    follow_redirect!(headers: headers)
    expect(page.at_css("#unassigned-days")).to be_nil
  end

  it "入れられない日には、選ぶ欄を出さず、理由と先にすることを示す" do
    punch(3)
    punch(4, clock_out: nil, status: :working)
    in_org { create(:attendance_record, :done, user: member, work_date: Date.new(2026, 7, 6), clock_in: Time.utc(2026, 7, 6, 0)) }
    in_org { create(:monthly_attendance_summary, user: member, year_month: "2026-07", status: :submitted) }
    sign_in hr
    get admin_user_path(member), headers: headers
    expect(page.css("#unassigned-days tbody tr").map { _1.text.squish })
      .to match([ a_string_including("2026-07 の締めが提出済み"), a_string_including("有効な割当がありません"), a_string_including("退勤が未入力です。本人の打刻変更") ])
    expect(page.css("#unassigned-days input")).to be_empty
  end

  it "確かめたあとで内容が変われば、実行せず、新しい内容をもう一度示す" do
    record = punch(3)
    assign
    sign_in hr
    post admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ], digest: "old" }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("確認したあとで内容が変わりました")
    expect(page.at_css("#backfill-days").text).to include("2026-08-03")
    expect(record.reload.work_pattern_id).to be_nil
  end

  it "終わった期に締めがなければ、CSV に出ないことと、給与計算へ直接入れることを示す" do
    punch(3)
    assign
    sign_in hr
    get new_admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(page.at_css("#backfill-notes").text).to include("2026-08 は締めがないため、この期の労働時間は CSV に出ません", "給与計算へ直接入れてください")
    in_org { create(:monthly_attendance_summary, user: member, year_month: "2026-08") }
    get new_admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(page.at_css("#backfill-notes").text).not_to include("締めがないため")
  end

  it "対象でない日や空の選択は、一覧へ戻す" do
    assign
    sign_in hr
    [ {}, { dates: [ "2026-08-09" ] }, { dates: { a: "x" } } ].each do |params|
      get new_admin_user_pattern_backfill_path(member), params:, headers: headers
      expect(response).to redirect_to(admin_user_path(member, anchor: "unassigned-days"))
      expect(flash[:alert]).to include("選び直して")
    end
  end

  it "0 時間になる日とフレックスの日に注意を出し、退職者には別の方法で知らせるよう示す" do
    punch(3, clock_out: Time.utc(2026, 8, 3, 0, 30))
    assign
    in_org { pattern.update!(flextime: true, core_time_start: "10:00", core_time_end: "15:00"); member.update!(active: false) }
    sign_in hr
    get new_admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(page.at_css("#backfill-notes").text).to include("労働時間が 0 時間になります", "フレックスです")
    post admin_user_pattern_backfill_path(member), headers: headers,
         params: { dates: [ "2026-08-03" ], digest: page.at_css("input[name=digest]")["value"] }
    expect(flash[:notice]).to include("別の方法で知らせてください")
  end

  it "人事以外は 403、別の組織の社員は 404" do
    record = punch(3)
    assign
    sign_in(in_org { create(:user, :manager_role) })
    get new_admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(response).to have_http_status(:forbidden)
    post admin_user_pattern_backfill_path(member), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(response).to have_http_status(:forbidden)

    sign_in hr
    outsider = ActsAsTenant.with_tenant(create(:organization)) { create(:user) }
    post admin_user_pattern_backfill_path(outsider), params: { dates: [ "2026-08-03" ] }, headers: headers
    expect(response).to have_http_status(:not_found)
    expect(record.reload.work_pattern_id).to be_nil
  end
end
