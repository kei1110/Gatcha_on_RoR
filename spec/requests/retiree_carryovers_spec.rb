# frozen_string_literal: true

require "rails_helper"

# 7/26（日）〜31（金）に各 8h 働いて退職した人の、週 40h 超 8 時間（8 月に付く）の案内（SPEC §6.4・社労士確認 #33）
RSpec.describe "締め日をまたぐ週の途中で退職した社員の締め", type: :request do
  let(:org) { create(:organization) }
  let(:manager) { in_org { create(:user, :manager_role) } }
  let(:hr) { in_org { create(:user, :hr_admin) } }
  let(:pattern) { in_org { create(:work_pattern) } }
  let(:member) { retiree("退職花子") }

  before { travel_to(Time.utc(2026, 8, 20, 0)) }

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def host_headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def text(selector) = page.at_css(selector)&.text&.squish

  def retiree(name, days: 26..31, manager: self.manager, **attrs)
    in_org do
      create(:user, name:, manager:, **attrs).tap do |who|
        days.each { work(who, format("07-%02d", _1)) }
        who.update!(active: false)
      end
    end
  end

  def work(who, day, hours: 8, work_pattern: pattern, **attrs)
    in_org do
      date = Date.parse("2026-#{day}")
      clock_in = ActiveSupport::TimeZone[org.time_zone].local(2026, date.month, date.day, 9)
      AttendanceRecord.where(user: who, work_date: date).delete_all
      record = create(:attendance_record, user: who, work_date: date, work_pattern:, clock_in:, clock_out: clock_in + (hours + 1).hours, status: :clocked_out, **attrs)
      work_pattern ? Clockings::Recalculate.call(record:) : Clockings::Recalculate.clear(record:)
      record
    end
  end

  def close(month, who: member, status: :submitted, **attrs)
    in_org { create(:monthly_attendance_summary, user: who, year_month: "2026-#{month}", status:, **attrs) }
  end

  def period(month) = AttendancePeriod.new(organization: org, year_month: "2026-#{month}")
  def submit(month, who: member) = in_org { MonthlySummaries::Submit.call(user: who, period: period(month)) }

  def note(summary, as: manager)
    sign_in as
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response).to have_http_status(:ok)
    text("#retiree-notes")
  end

  def csv(month = "08", as: manager, **params)
    sign_in as
    get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-#{month}", **params }, headers: host_headers
  end

  def confirmed = Rack::Utils.parse_query(URI(page.css("a").find { _1.text.include?("CSV をダウンロード") }["href"]).query)["confirmed"]

  # 行を作る日次バッチから、代理提出・確定・CSV まで
  it "無効化が日次バッチより先でも、8 時間が 8 月の締めと CSV に残る" do
    member
    in_org { MonthlySummaries::OpenPeriod.call(date: Date.new(2026, 8, 1)) }
    travel_to(Time.utc(2026, 9, 10, 0))
    august = in_org { MonthlyAttendanceSummary.find_by!(user: member, year_month: "2026-08") }
    expect(note(august, as: hr)).to include("この社員の 2026-08 の行は月次 CSV に出ません", "8.0 時間（現在の記録による値）が、この期に付きます")
    patch submit_monthly_attendance_summary_path(august), headers: host_headers
    expect(august.reload).to have_attributes(status: "submitted", work_days: 0, total_work_hours: 0, total_overtime_hours: 8)
    csv(as: hr)
    csv(as: hr, confirmed:)
    expect(response.media_type).to eq("text/csv")
    row = CSV.parse(response.body.delete_prefix("\uFEFF"), headers: true).find { _1["氏名"] == "退職花子" }
    expect(row.to_h).to include("実出勤日数" => "0", "総残業" => "8.0")
  end

  describe "前の期（7 月）の詳細" do
    let!(:july) { close("07", work_days: 6) }

    it "次の期の行がまだなければ、入る予定と、請求があれば 7 日以内に支払う定めを示す" do
      expect(note(july)).to include(
        "7/26〜8/1 の週の、週 40 時間を超えた 8.0 時間（現在の記録による値）は、2026-08 の締めに入る予定です。人事が 2026-09-01 以降に代理で提出すると、2026-08 の月次 CSV に出ます",
        "2026-07 の総労働にも入っています", "基本の賃金と割増のそれぞれ", "権利者から請求があれば、7 日以内に支払う定め", "2026-08 の CSV で重ねて支払わないよう、給与の記録に残して"
      )
    end

    it "締め日の翌日のうちは、次の期の行がまだ作られるので、入る予定と示す" do
      travel_to(Time.utc(2026, 9, 1, 0))
      expect(note(july)).to include("締めに入る予定です")
    end

    it "次の期の行がもう作られなければ、CSV に出ないと示す" do
      travel_to(Time.utc(2026, 9, 2, 0))
      expect(note(july)).to include("2026-08 の締めがないため、CSV の総残業に出ません", "済んでいない分があれば、人事が給与計算へ直接入れてください")
      expect(note(july)).not_to include("重ねて支払わない")
    end

    it "次の期の状態で、文を分ける" do
      august = close("08", status: :aggregating)
      expect(note(july)).to include("2026-08 の締めに入ります。人事が 2026-09-01 以降に代理で提出すると", "先に支払うときは、2026-08 の CSV で")
      expect(note(july)).not_to include("支払い済みのことがあります")
      { submitted: "締めたあとで記録が変わっていれば", finalized: "締めたあとで記録が変わっていれば", deferred: "2026-08 は差戻し中のため、再提出するまで" }.each do |status, message|
        in_org { august.update!(status:, deferral_reason: "確認") }
        expect(note(july)).to include("2026-08 の締めに付きます", message)
        expect(note(july)).to include("2026-08 の分として支払い済みのことがあります")
        expect(note(july)).not_to include("提出すると、2026-08")
      end
    end

    it "次の期の CSV に影響する計算に入れた日があれば、行ができる前から、人事が選んだときだけ入ると示す" do
      work(member, "07-31", late_early_status: :unconfirmed)
      message = "2026-08 の月次 CSV には、人事が選んだときだけこの社員の行が入ります"
      expect(note(july)).to include(message)
      close("08")
      expect(note(july)).to include(message)
    end

    it "行がもう作られなければ、人事が選べば入るとは言わない" do
      work(member, "07-31", late_early_status: :unconfirmed)
      travel_to(Time.utc(2026, 9, 2, 0))
      expect(note(july)).not_to include("人事が選んだときだけ")
    end

    it "申請のない法定休日の出勤が入っていれば、重ねて数えないよう示す" do
      in_org { create(:company_calendar, date: "2026-07-26", day_type: :legal_holiday, name: "法定休日") }
      expect(note(july)).to include("承認済みの休日出勤申請がない、法定休日の出勤（2026-07-26）を含みます。休日労働として支払うときは、同じ時間を重ねて数えないでください")
    end

    it "管理監督者には、支払いを促さず、社内の扱いを確かめるよう示す" do
      in_org { member.update!(exempt_from_overtime: true) }
      expect(note(july)).to include("管理監督者として登録されています", "深夜の割増は必要です", "社内の扱いを確かめてください")
      expect(note(july)).not_to match(/7 日以内|直接入れて|重ねて支払わない|支払いが済んでいるか/)
    end

    it "週 40h を超えない人と、在籍者には示さない" do
      expect(note(close("07", who: retiree("週五日", days: 27..31), work_days: 5))).to be_nil
      in_org { member.update!(active: true) }
      expect(note(july)).to be_nil
    end
  end

  describe "次の期（8 月）の詳細" do
    it "提出後は、支払い済みなら二重になることと、所定出勤日数の注意を示す" do
      august = close("08", total_overtime_hours: 8)
      expect(note(august)).to include("退職した社員です", "前の期（2026-07）から続く週（7/26〜8/1）の、週 40 時間を超えた 8.0 時間", "この期の総残業に付きます",
                                      "支払い済みの分があれば、月次 CSV の値で支払うと二重になります", "基本の賃金と割増のそれぞれ", "所定出勤日数には、退職後の日も含まれる")
      expect(note(august)).not_to include("7 日以内")
    end

    it "差戻し中と、締めた値が記録と違うときは、総残業に入っているとは言わない" do
      august = close("08", status: :deferred, deferral_reason: "確認")
      expect(note(august)).to include("再提出するまで、月次 CSV には差し戻す前の値が出ます")
      in_org { august.update!(status: :submitted, recalculation_needed_at: Time.current) }
      expect(note(august)).to include("締めの総残業と見比べてください")
      expect(note(august)).not_to include("この期の総残業に付きます")
    end

    it "出勤が 1 日もない締めの所定出勤日数の注意は、時間外がなくても示し、集計中・出勤あり・在籍者には示さない" do
      who = retiree("週五日", days: 27..31)
      august = close("08", who:)
      expect(note(august)).to include("所定と出勤の日数の差だけで、控除や支給を決めないでください")
      in_org { august.update!(work_days: 1) }
      expect(note(august)).to be_nil
      in_org { august.update!(work_days: 0, status: :aggregating) }
      expect(note(august)).to be_nil
      in_org { august.update!(status: :submitted); who.update!(active: true) }
      expect(note(august)).to be_nil
    end

    # 7/31 は勤務パターンが未割当のまま両方の期を締め、あとから人事が計算に入れた
    it "締めたあとで前の期が変わり不一致になったら、現在の記録の値と不一致の案内を示す" do
      work(member, "07-31", work_pattern: nil)
      travel_to(Time.utc(2026, 9, 10, 0))
      july = submit("07")
      august = submit("08")
      expect(august.total_overtime_hours).to eq(0)
      in_org { MonthlySummaries::Defer.call(summary: july, reason: "計算に入れる") }
      work(member, "07-31", late_early_status: :unconfirmed)
      submit("07")
      expect(note(august.reload)).to include("8.0 時間（現在の記録による値）が、この期に付きます", "締めの総残業と見比べてください")
      expect(text("#outdated-warning")).to include("0.0 時間", "8.0 時間")
    end

    it "申請中の申請が残っていれば、本人の取り消しではなく、承認者の承認か却下を案内する" do
      in_org do
        member.update!(active: true)
        create(:leave_request, requester: member, start_date: "2026-08-03", end_date: "2026-08-04")
        member.update!(active: false)
      end
      travel_to(Time.utc(2026, 9, 10, 0))
      note(close("08", status: :aggregating), as: hr)
      expect(response.body).to include("承認者が承認か却下をすると提出できます")
      expect(response.body).not_to include("キャンセルで提出可")
    end
  end

  describe "サマリ CSV の前" do
    before { travel_to(Time.utc(2026, 9, 10, 0)) }

    it "該当者を示し、確認すれば出力できる。文が変わったら、もう一度確認する" do
      august = close("08", total_overtime_hours: 8)
      csv
      expect(text("#retiree-summaries")).to include("退職花子", "8.0 時間", "二重になります")
      token = confirmed
      csv(confirmed: token)
      expect(response.media_type).to eq("text/csv")
      work(member, "07-31", hours: 7)
      csv(confirmed: token)
      expect(text("#retiree-summaries")).to include("7.0 時間")

      csv("07", confirmed: token)
      close("07")
      csv("07")
      token = confirmed
      in_org { august.update!(status: :deferred, deferral_reason: "確認") }
      csv("07", confirmed: token)
      expect(text("#retiree-summaries")).to include("2026-08 は差戻し中")
    end

    it "未提出の締めは、CSV に出ないことを示す。時間外がなければ示さない" do
      close("08", status: :aggregating)
      close("08", who: retiree("週五日", days: 27..31), status: :aggregating)
      csv
      expect(page.css("#retiree-summaries > ul > li").map { _1.text.squish }).to contain_exactly(a_string_including("退職花子", "この社員の 2026-08 の行は月次 CSV に出ません"))
    end

    it "前の期が未提出でも、その期の行が CSV に出ないことを示す" do
      close("07", status: :aggregating)
      csv("07")
      expect(text("#retiree-summaries")).to include("退職花子", "この社員の 2026-07 の行は月次 CSV に出ません", "2026-07 の総労働にも入っています")
    end

    it "未提出の行と締めた行を読む間に提出されても、確認から漏れない" do
      august = close("08", status: :aggregating)
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless payload[:sql].match?(/FROM "monthly_attendance_summaries".*"status" !?= /) && august.reload.aggregating?

        august.update_columns(status: 1, total_overtime_hours: 8)
      end
      csv
      expect(page.css("#retiree-summaries > ul > li").map { _1.text.squish }).to contain_exactly(a_string_including("退職花子", "この期の総残業に付きます"))
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    it "後から計算に入れた日のある社員も示す" do
      work(member, "07-31", late_early_status: :unconfirmed)
      close("08", total_overtime_hours: 8)
      csv(as: hr)
      expect(text("#backfilled-summaries")).to include("退職花子")
      expect(text("#retiree-summaries")).to include("退職花子", "8.0 時間")
    end

    it "部下以外の社員と、他組織の社員は出さない" do
      close("08", who: retiree("部下以外", manager: nil))
      close("08", who: retiree("部下以外の未提出", manager: nil), status: :aggregating)
      close("08")
      csv
      expect(text("#retiree-summaries")).to include("退職花子")
      expect(response.body).not_to include("部下以外")
      other_hr = ActsAsTenant.with_tenant(create(:organization)) do
        create(:monthly_attendance_summary, user: create(:user, name: "他社の退職者", active: false), year_month: "2026-08", status: :submitted)
        create(:user, :hr_admin)
      end
      sign_in other_hr
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-08" }, headers: { "HOST" => tenant_host(other_hr.organization) }
      expect(response).to have_http_status(:ok)
      expect(text("#retiree-summaries")).to include("他社の退職者")
      expect(response.body).not_to include("退職花子")
    end

    it "次の期を表せない年月は、不正な年月として扱う" do
      csv
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "9999-12" }, headers: host_headers
      expect(response).to have_http_status(:bad_request)
    end
  end
end
