# frozen_string_literal: true

require "rails_helper"

# 前の期（7 月）の末尾の漏れを、次の期（8 月）の一覧・詳細・CSV の前で示す（SPEC §6.4）。
# 7/27（月）〜30（木）各 8h・7/31 は退勤忘れ・8/1（土）8h → 8 月に付くはずの 8h が 0h になる
RSpec.describe "前の期に集計に入っていない日があるときの、次の期の締め", type: :request do
  let(:org) { create(:organization) }
  let(:manager) { in_org { create(:user, :manager_role) } }
  let(:hr) { in_org { create(:user, :hr_admin) } }
  let(:pattern) { in_org { create(:work_pattern) } }
  let(:member) { create_member("漏れ太郎") }

  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def host_headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def text(selector) = page.at_css(selector)&.text&.squish

  def create_member(name, manager: self.manager)
    in_org do
      create(:user, name:, manager:).tap do |who|
        %w[07-27 07-28 07-29 07-30 08-01].each { work(who, _1) }
        work(who, "07-31", done: false)
      end
    end
  end

  def work(who, day, done: true, work_pattern: pattern)
    in_org do
      date = Date.parse("2026-#{day}")
      clock_in = ActiveSupport::TimeZone[org.time_zone].local(2026, date.month, date.day, 9)
      r = AttendanceRecord.find_or_initialize_by(user: who, work_date: date)
      r.update!(work_pattern:, clock_in:, clock_out: (clock_in + 9.hours if done), status: done ? :clocked_out : :working)
      done && work_pattern ? Clockings::Recalculate.call(record: r) : Clockings::Recalculate.clear(record: r)
    end
  end

  def close(month, who: member, status: :submitted, **attrs)
    in_org { create(:monthly_attendance_summary, user: who, year_month: "2026-#{month}", status:, **attrs) }
  end

  def submit(month) = in_org { MonthlySummaries::Submit.call(user: member, period: AttendancePeriod.new(organization: org, year_month: "2026-#{month}")) }

  def show(summary, as: manager)
    sign_in as
    get monthly_attendance_summary_path(summary), headers: host_headers
  end

  def notes
    sign_in manager
    get monthly_attendance_summaries_path, headers: host_headers
    page.css("tbody tr").to_h { |tr| [ tr.css("td")[1..2].map { _1.text.split.last }.join(" "), tr.css("td")[4].text.squish ] }
  end

  def csv(as: manager, **params)
    sign_in as
    get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-08", **params }, headers: host_headers
  end

  describe "一覧" do
    it "提出済・確定の期に示し、集計中・差戻し中には示さない。確定は止めない" do
      july = close("07")
      august = close("08")
      message = "前の期に集計に入っていない日があり、総残業の確認が必要"
      expect(notes).to eq("漏れ太郎 2026-07" => "集計に入っていない日が 1 日", "漏れ太郎 2026-08" => message)
      expect(page.css("input[name='summary_ids[]']").map { _1["value"] }).to include(august.id.to_s)

      in_org { july.update!(status: :aggregating) }
      in_org { august.update!(status: :finalized, recalculation_needed_at: Time.current) }
      expect(notes["漏れ太郎 2026-08"]).to eq("照合時に記録と不一致 #{message}")
      in_org { august.update!(status: :deferred, deferral_reason: "確認") }
      expect(notes["漏れ太郎 2026-08"]).to eq("")
      in_org { august.update!(status: :aggregating) }
      expect(notes["漏れ太郎 2026-08"]).to eq("")
    end

    it "漏れのある人と月が増えても、問い合わせは増えない" do
      count = lambda do
        n = 0
        ActiveSupport::Notifications.subscribed(->(*) { n += 1 }, "sql.active_record") { notes }
        n
      end
      close("08")
      notes
      before = count.call
      3.times { |i| create_member("追加#{i}").then { |who| close("08", who:); close("09", who:, status: :submitted) } }
      in_org { %w[08-31 09-01 09-02 09-03 09-04 09-05].each { work(member, _1, done: _1 != "08-31") } }
      close("09")
      expect(count.call).to eq(before)
      expect(notes.values.count { _1.include?("前の期に") }).to eq(5)
    end
  end

  describe "サマリ CSV の前" do
    it "氏名と日付を示す。確認すれば出力でき、日が増えたらもう一度確認する" do
      close("08")
      csv
      expect(page.css("#previous-gap-summaries li").map { _1.text.squish }).to contain_exactly(a_string_matching(/漏れ太郎（2026-07-31）/))
      expect(page.at_css("#uncounted-summaries")).to be_nil
      confirmed = Rack::Utils.parse_query(URI(page.css("a").find { _1.text.include?("このまま CSV") }["href"]).query)["confirmed"]
      csv(confirmed:)
      expect(response.media_type).to eq("text/csv")
      work(member, "07-30", done: false)
      csv(confirmed:)
      expect(text("#previous-gap-summaries li")).to include("2026-07-30、2026-07-31")
    end

    it "差戻し中の枠と重なっても示す" do
      close("08", status: :deferred, deferral_reason: "確認")
      csv
      expect(text("#deferred-summaries")).to include("漏れ太郎")
      expect(text("#previous-gap-summaries")).to include("漏れ太郎")
    end

    it "部下以外と他組織の社員は出さない" do
      close("08", who: create_member("部下以外", manager: nil))
      close("08")
      csv
      expect(page.css("#previous-gap-summaries li").size).to eq(1)
      expect(response.body).not_to include("部下以外")

      other = create(:organization)
      other_hr = ActsAsTenant.with_tenant(other) do
        create(:monthly_attendance_summary, user: create(:user, name: "他社の社員"), year_month: "2026-08", status: :submitted)
        create(:user, :hr_admin)
      end
      sign_in other_hr
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-08" }, headers: { "HOST" => tenant_host(other) }
      expect(response.media_type).to eq("text/csv")
      expect(response.body).to include("他社の社員")
      expect(response.body).not_to include("漏れ太郎")
    end
  end

  describe "詳細" do
    it "提出済なら、日付・理由と、先に前の期を直すことを示し、前の期へのリンクを付ける" do
      july = close("07")
      show(close("08"))
      expect(text("#previous-gap-warning")).to include("2026-07-31: 退勤が未入力。直すには、上長か人事が差し戻してから", "この期だけを差し戻しても直りません。先に前の期を直して提出")
      expect(page.at_css("#previous-gap-warning a")["href"]).to eq(monthly_attendance_summary_path(july))
      expect(page.at_css("#uncounted-warning")).to be_nil
    end

    it "差戻し中と、提出ボタンの出る画面では、前の期を先に提出するよう示す" do
      close("07", status: :aggregating)
      august = close("08", status: :deferred, deferral_reason: "確認")
      show(august)
      expect(text("#previous-gap-warning")).to include("2026-07 を提出する前に、本人へ打刻変更の申請を依頼", "先に前の期を直して提出してから、この期を提出")
      in_org { august.update!(status: :aggregating, deferral_reason: nil) }
      show(august, as: member)
      expect(page.css("#previous-gap-warning").map { _1.text.squish }).to contain_exactly(a_string_including("打刻変更を申請してください", "この期を提出"))
      expect(response.body).to include(submit_monthly_attendance_summary_path(august))
      show(august)
      expect(page.at_css("#previous-gap-warning")).to be_nil # 提出できない上長には、集計中の期の警告は出さない（従来と同じ）
    end

    it "前の期の締めがなければ、自動では照合されないことと、差戻しが要ることを示す" do
      show(close("08"))
      expect(text("#previous-gap-warning")).to include("直すには、本人が打刻変更を申請します", "自動では照合されません", "上の日の労働時間は CSV に出ません", "上長か人事がこの期を差し戻し、再提出してください")
      expect(page.at_css("#previous-gap-warning a")).to be_nil
    end

    it "直せない日だけなら差戻しを案内せず、総残業に加えるかの確認を促す" do
      close("07")
      august = close("08")
      in_org { member.update!(active: false) }
      show(august)
      expect(text("#previous-gap-warning")).to include("このシステムでは入れられません", "その日を入れてこの期の総残業を計算し直し")
      expect(text("#previous-gap-warning")).not_to include("先に前の期を直して")

      work(member, "07-30", work_pattern: nil)
      show(august)
      expect(text("#previous-gap-warning")).to include("先に前の期を直して", "画面から直せない日（2026-07-31）は、前の期を直したあとで、")
    end

    it "勤務パターンが未割当の日は、退職者でも、人事が計算に入れられると示す" do
      work(member, "07-31", work_pattern: nil)
      july = close("07")
      august = close("08")
      in_org { member.update!(active: false) }
      show(august)
      expect(text("#previous-gap-warning")).to include("上長か人事が 2026-07 を差し戻してから", "人事に、社員詳細で計算に入れるよう依頼", "先に前の期を直して")
      expect(text("#previous-gap-warning")).not_to include("計算し直し")
      show(august, as: hr)
      expect(text("#previous-gap-warning")).to include("割当がなければ割り当ててから計算に入れてください")

      in_org { july.destroy! }
      show(august)
      expect(text("#previous-gap-warning")).to include("この期を自動で照合します", "上の日の労働時間は CSV に出ません", "支払いが済んでいなければ、人事が給与計算へ直接入れてください")
      expect(text("#previous-gap-warning")).not_to include("自動では照合されません")
    end

    it "前の期の締めがない退職者は、計算できていない日も直せないと示し、記録された時刻を出す" do
      work(member, "07-31")
      in_org { Clockings::Recalculate.clear(record: AttendanceRecord.find_by(user: member, work_date: "2026-07-31")) }
      august = close("08")
      show(august)
      expect(text("#previous-gap-warning")).to include("本人が打刻変更を申請し、承認されると計算し直します", "自動では照合されません")
      in_org { member.update!(active: false) }
      show(august)
      expect(text("#previous-gap-warning")).to include("このシステムでは直せません", "7/31 09:00 〜 7/31 18:00", "その日を入れてこの期の総残業を計算し直し")
      expect(text("#previous-gap-warning")).not_to include("申請", "差し戻し、再提出してください")
    end

    # 前の期の締めがないとき、その日の労働時間はどの CSV にも出ない。在籍か退職か、直せるかによらず、1 度だけ示す
    it "前の期の締めがなければ、直せない日だけでも、直せる日が混ざっても、CSV に出ないと 1 度示す" do
      august = close("08")
      missing = "前の期の締めがないため、上の日の労働時間は CSV に出ません。支払いが済んでいなければ、人事が給与計算へ直接入れてください"
      show(august)
      expect(text("#previous-gap-warning").scan(missing).size).to eq(1)
      in_org { member.update!(active: false) }
      show(august)
      expect(text("#previous-gap-warning").scan(missing).size).to eq(1)
      work(member, "07-30", work_pattern: nil)
      show(august)
      expect(text("#previous-gap-warning")).to include("画面から直せない日（2026-07-31）")
      expect(text("#previous-gap-warning").scan(missing).size).to eq(1)

      close("07")
      show(august)
      expect(text("#previous-gap-warning")).not_to include("前の期の締めがない")
    end

    it "漏れがなければ示さない" do
      work(member, "07-31")
      show(close("08"))
      expect(page.at_css("#previous-gap-warning")).to be_nil
    end
  end

  # 7/31 を数えて両方を締めたあと、7 月を差し戻し、7/31 の退勤が消えた（打刻変更の撤回）。
  # 今の記録では 8 月は 0h。8 月を差し戻して再提出すると、正しい 8h が消える
  describe "正しく数えた時間外が、前の期の漏れで不一致になったとき" do
    let!(:august) do
      work(member, "07-31")
      july = submit("07")
      submit("08").tap do |row|
        expect(row.total_overtime_hours).to eq(8)
        in_org { MonthlySummaries::Defer.call(summary: july, reason: "撤回") }
        work(member, "07-31", done: false)
      end
    end

    it "確定を送ると拒み、差戻しではなく前の期の確認を案内する" do
      sign_in manager
      patch finalize_monthly_attendance_summary_path(august), headers: host_headers
      expect(flash[:alert]).to include("前の期に集計に入っていない日があるため、差し戻す前に")
      expect(flash[:alert]).not_to include("再提出を受けて")
      expect(august.reload).to be_submitted
    end

    it "通知でも、差し戻す前に確かめるよう案内する" do
      hr
      submit("07")
      body = in_org { Notification.where(source_type: :summary_outdated, target_user: hr).sole.body }
      expect(body).to include("8.0 時間", "0.0 時間", "2026-07-31", "差し戻す前に")
      expect(body).not_to include("差し戻して再提出すると更新されます")
    end

    it "詳細では、先に前の期を直すよう案内する。直して再提出すると、印も警告も消える" do
      july = submit("07")
      show(august)
      expect(text("#outdated-warning")).to include("8.0 時間", "この期を差し戻す前に、先に前の期を直してください")
      expect(text("#outdated-warning")).not_to include("更新されます")

      in_org { MonthlySummaries::Defer.call(summary: july, reason: "直す") }
      work(member, "07-31")
      submit("07")
      show(august)
      expect(august.reload).to have_attributes(recalculation_needed?: false, total_overtime_hours: 8)
      expect(page.css("#outdated-warning, #previous-gap-warning")).to be_empty
    end

    it "7 月の再提出前で印がなくても、締めた値にその日が入っていれば含まれていると示す" do
      show(august)
      expect(page.at_css("#outdated-warning")).to be_nil
      expect(text("#previous-gap-warning")).to include("締めたときにその日が入っていれば、すでに含まれています")
    end

    it "直せない日だけなら、再提出するとその日の分が消えることを示す。差戻し中も示す" do
      submit("07")
      in_org { member.update!(active: false) }
      show(august)
      expect(text("#outdated-warning")).to include("差し戻す前に、下の案内を確かめて")
      expect(text("#previous-gap-warning")).to include("その日を入れてこの期の総残業を計算し直し", "再提出しても、その日の分は入りません（締めたときに入っていた場合は消えます）")
      in_org { MonthlySummaries::Defer.call(summary: august.reload, reason: "確認") }
      show(august)
      expect(text("#previous-gap-warning")).to include("このまま提出すると", "締めたときに入っていた場合は消えます")
    end

    it "案内を作れなくても、不一致は知らせる" do
      hr
      allow(MonthlySummaries::PreviousPeriodGaps).to receive(:call).and_raise("x")
      submit("07")
      expect(in_org { Notification.where(source_type: :summary_outdated, target_user: hr).sole.body }).to include("8.0 時間", "差し戻す前に")
    end
  end

  # 7/31（退職者の退勤忘れ・実際は 8h）は一度も入っていない。7/30 を 8h → 4h に正しく直すと、8 月は 8h → 4h に減る。
  # 正しい値は 4 + 8 = 12h。締めた 8h に戻す案内も、8h に足す案内も誤りになる
  it "前の期のほかの日を直して総残業が減ったときも、締めた値を基準に補わせない" do
    work(member, "07-26")
    july = submit("07")
    august = submit("08")
    expect(august.total_overtime_hours).to eq(8)
    in_org { MonthlySummaries::Defer.call(summary: july, reason: "7/30 を直す") }
    record = in_org { AttendanceRecord.find_by(user: member, work_date: "2026-07-30") }
    in_org { record.update!(clock_out: record.clock_in + 5.hours); Clockings::Recalculate.call(record:) }
    submit("07")
    expect(in_org { august.reload.current_overtime_hours }).to eq(4)
    in_org { member.update!(active: false) }
    show(august)
    expect(text("#previous-gap-warning")).to include("その日を入れてこの期の総残業を計算し直し", "CSV の値との差", "重ねて数えません", "月 60 時間を超える分")
    expect(text("#previous-gap-warning")).not_to match(/控え|8\.0 時間/)
    work(member, "07-31")
    expect(in_org { august.reload.current_overtime_hours }).to eq(12)
  end

  # 7/26（日）〜29・8/1 は各 8h、7/30 と 7/31 は退勤忘れ。7/30 だけを直して退職すると、8 月は 0h → 8h になる
  it "直せない日が残っても、締めた値のほうが少なければ、差戻しと再提出を案内する" do
    work(member, "07-26")
    work(member, "07-30", done: false)
    july = submit("07")
    august = submit("08")
    expect(august.total_overtime_hours).to eq(0)
    in_org { MonthlySummaries::Defer.call(summary: july, reason: "直す") }
    work(member, "07-30")
    submit("07")
    in_org { member.update!(active: false) }
    show(august)
    expect(text("#outdated-warning")).to include("0.0 時間", "8.0 時間", "差し戻して再提出すると更新されますが")
    expect(text("#previous-gap-warning")).to include("2026-07-31", "少ない可能性")
    in_org { MonthlySummaries::Defer.call(summary: august.reload, reason: "更新") }
    expect(submit("08").total_overtime_hours).to eq(8)
  end
end
