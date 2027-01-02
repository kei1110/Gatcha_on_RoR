# frozen_string_literal: true

require "rails_helper"

# 申請のない法定休日の出勤を、月次 CSV の確認画面で知らせる（SPEC §6.4・社労士確認 #30）。
# 事例の番号は docs/superpowers/specs/2027-01-02-unrequested-holiday-csv-warning-design.md §6
RSpec.describe "申請のない法定休日の出勤がある月次 CSV", type: :request do
  let(:org) { create(:organization) }
  let(:hr) { in_org { create(:user, :hr_admin) } }
  let(:manager) { in_org { create(:user, :manager_role) } }
  let(:pattern) { in_org { create(:work_pattern) } }
  let(:member) { in_org { create(:user, name: "休日太郎", manager:) } }

  before do
    travel_to(Time.utc(2026, 9, 10, 0))
    in_org { %w[2026-07-12 2026-07-26].each { |date| create(:company_calendar, date:, day_type: :legal_holiday) } }
  end

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def text(selector = "#unrequested-holidays") = page.at_css(selector)&.text&.squish
  def csv? = response.media_type == "text/csv"
  def rows = CSV.parse(response.body.dup.force_encoding("UTF-8").delete_prefix("\uFEFF"), headers: true).map(&:to_h)

  def work(date, who: member, hours: 8, work_pattern: pattern, **attrs)
    in_org do
      clock_in = ActiveSupport::TimeZone[org.time_zone].parse("#{date} 09:00")
      create(:attendance_record, user: who, work_date: date, work_pattern:, clock_in:, clock_out: clock_in + (hours + 1).hours, status: :clocked_out, **attrs)
        .tap { |record| Clockings::Recalculate.call(record:) if work_pattern }
    end
  end

  def week(first, **attrs) = 6.times { work((Date.parse(first) + _1).iso8601, **attrs) }
  def submit(month, who: member) = in_org { MonthlySummaries::Submit.call(user: who, period: AttendancePeriod.new(organization: org, year_month: "2026-#{month}")) }

  def csv(month = "07", as: hr, **params)
    sign_in as
    get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-#{month}", **params }, headers: headers
  end

  def download = get(page.css("a").find { _1.text.include?("CSV をダウンロード") }["href"], headers: headers)

  it "該当する人と日付・時間を示し、確認すれば、値を変えずに出力する（#1）" do
    week("2026-07-12")
    summary = submit("07")
    saved = summary.reload.attributes
    csv
    expect(csv?).to be(false)
    expect(text).to include(
      "次の社員は、会社カレンダーの法定休日に出勤していますが、承認済みの休日出勤申請がありません。この時間は、CSV の「法定休日労働」に入っていません。" \
      "休日労働にあたるかを確かめ、基本の賃金と割増のそれぞれについて、支払いが済んでいるかを確かめてください:",
      "休日太郎（2026-07-12: 8.00 時間）。このうち 8.00 時間が、この期の総残業に入ります",
      "休日労働として支払うときは、総残業と 60 時間を超える分に入っている同じ時間を、重ねて数えないでください。締め日をまたぐ週の分は、次の期の総残業に入ることがあります。",
      "その期の締めがないか未提出なら、CSV に出ません。", "差戻し中の社員など、締めた値と違うことがあります。", "あとから代休を取っただけの日は、振替と同じとは限りません。"
    )
    expect(text).not_to include("60 時間を超える分には", "重なる時間は")
    download
    expect(csv?).to be(true)
    expect(rows.sole).to include("総労働時間" => "48.0", "総残業" => "8.0", "60時間超残業" => "0.0", "法定休日労働" => "0.0")
    expect(summary.reload.attributes).to eq(saved)
  end

  it "総残業に入らない人と、60 時間を超える分にも入る人で、文を分ける（#3・#31）" do
    work("2026-07-12")
    submit("07")
    other = in_org { create(:user, name: "残業花子", manager:) }
    work("2026-07-12", who: other, hours: 10)
    (13..17).each { work("2026-07-#{_1}", who: other, hours: 19) }
    submit("07", who: other)
    csv
    expect(text).to include("休日太郎（2026-07-12: 8.00 時間）。この期の総残業には入りません",
                            "残業花子（2026-07-12: 10.00 時間）。このうち 10.00 時間が、この期の総残業に入ります（60 時間を超える分には 5.00 時間）")
  end

  it "該当する日が 2 日以上あれば、すべての日があたる場合と 1 日だけの場合の、重なる時間を並べる" do
    week("2026-07-12")
    5.times { work("2026-07-#{26 + _1}") }
    submit("07")
    csv
    expect(text).to include(
      "休日太郎（2026-07-12: 8.00 時間、2026-07-26: 8.00 時間）。このうち 8.00 時間が、この期の総残業に入ります。" \
      "この期の総残業と重なる時間は、すべての日が休日労働にあたるなら 8.00 時間、1 日だけなら、2026-07-12 は 8.00 時間、2026-07-26 は 0.00 時間です"
    )
    expect(text).not_to include("60 時間を超える分とは", "2 日以上（すべてを除く）")
  end

  it "60 時間を超える分と重なる日には、その時間も添える。3 日以上なら、示していない場合があると書く" do
    in_org { create(:company_calendar, date: "2026-07-19", day_type: :legal_holiday) }
    work("2026-07-12", hours: 10)
    (13..17).each { work("2026-07-#{_1}", hours: 19) }
    week("2026-07-19")
    work("2026-07-26")
    submit("07")
    csv
    expect(text).to include(
      "すべての日が休日労働にあたるなら 18.00 時間（60 時間を超える分とは 13.00 時間）、1 日だけなら、2026-07-12 は 10.00 時間（60 時間を超える分とは 10.00 時間）、" \
      "2026-07-19 は 8.00 時間（60 時間を超える分とは 8.00 時間）、2026-07-26 は 0.00 時間です。2 日以上（すべてを除く）があたるときの時間は、示していません。日ごとの時間を足しても、正しい時間にならないことがあります"
    )
  end

  it "2 日以上あっても、どれも総残業に入らなければ、日ごとの時間は示さない" do
    %w[2026-07-12 2026-07-26].each { work(_1) }
    submit("07")
    csv
    expect(text).to include("休日太郎（2026-07-12: 8.00 時間、2026-07-26: 8.00 時間）。この期の総残業には入りません")
    expect(text).not_to include("重なる時間は")
  end

  it "締め日をまたぐ週は、翌期の CSV でも、前の期の日として示す（#7）" do
    week("2026-07-26")
    submit("07")
    submit("08")
    csv
    expect(text).to include("休日太郎（2026-07-26: 8.00 時間）。この期の総残業には入りません")
    csv("08")
    expect(text).to include("休日太郎（前の期の 2026-07-26: 8.00 時間）。このうち 8.00 時間が、この期の総残業に入ります")
  end

  it "該当する人がいなければ、確認を挟まずに出力する（#4・#19）" do
    work("2026-07-12", is_holiday_work: true)
    submit("07")
    exempt = in_org { create(:user, manager:, exempt_from_overtime: true) }
    work("2026-07-12", who: exempt)
    submit("07", who: exempt)
    csv
    expect(csv?).to be(true)
    expect(rows.size).to eq(2)
  end

  it "差戻し中の人は、差戻し中の枠と両方に出る。未提出の人は出ない" do
    work("2026-07-12")
    summary = submit("07")
    in_org { MonthlySummaries::Defer.call(summary:, reason: "確認") }
    unsubmitted = in_org { create(:user, name: "未提出", manager:) }
    work("2026-07-12", who: unsubmitted)
    in_org { create(:monthly_attendance_summary, user: unsubmitted, year_month: "2026-07", status: :aggregating) }
    csv
    expect(text("#deferred-summaries")).to include("休日太郎")
    expect(text).to include("休日太郎")
    expect(text).not_to include("未提出（")
  end

  it "確認したあとで日付や時間が変われば、もう一度確かめる" do
    record = work("2026-07-12")
    submit("07")
    csv
    href = page.css("a").find { _1.text.include?("CSV をダウンロード") }["href"]
    in_org { record.update_columns(actual_work_hours: 7) }
    get href, headers: headers
    expect(csv?).to be(false)
    expect(text).to include("2026-07-12: 7.00 時間")
    download
    expect(csv?).to be(true)
  end

  it "該当する日の時間が同じでも、総残業に入る時間が変われば、もう一度確かめる" do
    week("2026-07-12")
    submit("07")
    csv
    href = page.css("a").find { _1.text.include?("CSV をダウンロード") }["href"]
    in_org { AttendanceRecord.find_by!(work_date: "2026-07-14").update_columns(actual_work_hours: 4) }
    get href, headers: headers
    expect(csv?).to be(false)
    expect(text).to include("（2026-07-12: 8.00 時間）。このうち 4.00 時間が")
  end

  it "合計が同じでも、日ごとの時間が変われば、もう一度確かめる" do
    in_org { create(:company_calendar, date: "2026-07-19", day_type: :legal_holiday) }
    week("2026-07-12")
    week("2026-07-19")
    in_org { AttendanceRecord.find_by!(work_date: "2026-07-21").update_columns(actual_work_hours: 4) }
    submit("07")
    csv
    expect(text).to include("すべての日が休日労働にあたるなら 12.00 時間、1 日だけなら、2026-07-12 は 8.00 時間、2026-07-19 は 4.00 時間です")
    href = page.css("a").find { _1.text.include?("CSV をダウンロード") }["href"]
    in_org do
      AttendanceRecord.find_by!(work_date: "2026-07-14").update_columns(actual_work_hours: 4)
      AttendanceRecord.find_by!(work_date: "2026-07-21").update_columns(actual_work_hours: 8)
    end
    get href, headers: headers
    expect(csv?).to be(false)
    expect(text).to include("すべての日が休日労働にあたるなら 12.00 時間、1 日だけなら、2026-07-12 は 4.00 時間、2026-07-19 は 8.00 時間です")
  end

  it "上長には直属の部下と自分だけ、一般社員には自分だけを示す" do
    outsider = in_org { create(:user, name: "他部署", manager: hr) }
    [ member, outsider, manager ].each do |who|
      work("2026-07-12", who:)
      submit("07", who:)
    end
    csv(as: hr)
    expect(page.css("#unrequested-holidays li").size).to eq(3)
    csv(as: manager)
    expect(page.css("#unrequested-holidays li").size).to eq(2)
    expect(response.body).not_to include("他部署")
    csv(as: member)
    expect(page.css("#unrequested-holidays li").size).to eq(1)
    expect(text).to include("休日太郎")
  end

  describe "後から計算に入れた日のある人" do
    before do
      in_org { create(:user_work_pattern, user: member, work_pattern: pattern) }
      work("2026-07-12", work_pattern: nil)
      (13..17).each { work("2026-07-#{_1}") }
      in_org do
        digest = Clockings::BackfillPattern.preview(operator: hr, user: member, dates: [ "2026-07-12" ]).digest
        Clockings::BackfillPattern.call(operator: hr, user: member, dates: [ "2026-07-12" ], digest:)
      end
      submit("07")
    end

    it "その枠の中に添え、共通の注意は 1 回だけ出す" do
      csv
      expect(text("#backfilled-summaries")).to include(
        "承認済みの休日出勤申請がない、法定休日の出勤があります（2026-07-12: 8.00 時間）。このうち 8.00 時間が、この期の総残業に入ります。この時間は「法定休日労働」に入っていません。" \
        "休日労働にあたるかを確かめ、基本の賃金と割増のそれぞれについて、支払いが済んでいるかを確かめてください。" \
        "休日労働として支払うときは、総残業と 60 時間を超える分に入っている同じ時間を、重ねて数えないでください"
      )
      expect(text).to include("承認済みの休日出勤申請がない、法定休日の出勤について:", "あとから代休を取っただけの日は")
      expect(text).not_to include("休日太郎")
    end

    it "該当する日が 2 日以上あれば、枠の中の文の最後に、日ごとの時間を添える" do
      5.times { work("2026-07-#{26 + _1}") }
      in_org { MonthlySummaries::Defer.call(summary: MonthlyAttendanceSummary.sole, reason: "確認") }
      submit("07")
      csv
      expect(text("#backfilled-summaries")).to include(
        "このうち 8.00 時間が、この期の総残業に入ります。この時間は「法定休日労働」に入っていません。",
        "重ねて数えないでください。この期の総残業と重なる時間は、すべての日が休日労働にあたるなら 8.00 時間、1 日だけなら、2026-07-12 は 8.00 時間、2026-07-26 は 0.00 時間です"
      )
    end

    it "内容が変われば、印を付けた出力も確認に戻す" do
      csv
      confirmed = page.at_css("#backfilled-csv-form input[name=confirmed]")["value"]
      in_org { CompanyCalendar.find_by!(date: "2026-07-12").destroy! }
      post backfilled_summary_csv_monthly_attendance_summaries_path,
           params: { year_month: "2026-07", confirmed:, summary_ids: [ in_org { MonthlyAttendanceSummary.sole.id } ] }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(text).to be_nil
    end
  end
end
