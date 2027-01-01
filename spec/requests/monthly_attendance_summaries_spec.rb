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

  it "集計に入らない日があれば、提出画面で理由とともに警告する（翌日に出勤済みなら提出はできる）" do
    travel_to(Time.utc(2026, 3, 31, 15, 30)) # 日本時間 4/1 0:30（3/31 は、4/1 の出勤で退勤忘れになっている）
    summary = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 31), clock_in: Time.utc(2026, 3, 31, 13))
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, 30), clock_in: Time.utc(2026, 3, 30, 0)) # 未割当
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, 29), clock_in: Time.utc(2026, 3, 29, 0), actual_work_hours: 8)
      create(:attendance_record, user:, work_date: Date.new(2026, 4, 1), clock_in: Time.utc(2026, 3, 31, 15)) # 期間外
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 27), status: :afternoon_half,
             leave_type: create(:leave_type), clock_in: Time.utc(2026, 3, 27, 0)) # 出勤後に午後半休が承認された日
      create(:attendance_record, user:, work_date: Date.new(2026, 3, 26), status: :on_leave,
             leave_type: create(:leave_type), clock_in: nil) # 打刻のない全休
      create(:attendance_record, user: create(:user), work_date: Date.new(2026, 3, 29)) # 他の社員
      create(:monthly_attendance_summary, user:, year_month: "2026-03")
    end
    get monthly_attendance_summary_path(summary), headers: host_headers
    warning = Nokogiri::HTML(response.body).at_css("#uncounted-warning")
    expect(warning.css("li").map(&:text)).to match([ a_string_including("2026-03-27: 退勤が未入力", "打刻変更を申請してください", "勤務パターンも未割当"),
                                                     a_string_including("2026-03-30: 勤務パターンが未割当"),
                                                     a_string_including("2026-03-31: 退勤が未入力") ])

    patch submit_monthly_attendance_summary_path(summary), headers: host_headers
    expect(summary.reload).to be_submitted

    ActsAsTenant.with_tenant(org) { user.update!(manager: create(:user, :manager_role)) }
    sign_in user.manager # 確定する人にも見せる
    get monthly_attendance_summary_path(summary), headers: host_headers
    warning = Nokogiri::HTML(response.body).at_css("#uncounted-warning")
    expect(warning.text).to include("この集計に入っていません", "上長か人事が差し戻してから、本人が打刻変更を申請")
    expect(warning.css("li").map { _1.text[0, 10] }).to eq(%w[2026-03-27 2026-03-30 2026-03-31])
  end

  describe "まだ退勤を打てる記録が残っているとき" do
    let(:open_record) do
      ActsAsTenant.with_tenant(org) { create(:attendance_record, user:, work_date: Date.new(2026, 3, 31), clock_in: Time.utc(2026, 3, 31, 0)) }
    end
    let(:summary) { ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-03") } }

    def page = Nokogiri::HTML(response.body)

    before do
      travel_to(Time.utc(2026, 4, 1, 0)) # 日本時間 4/1 9:00
      open_record
    end

    it "提出ボタンを出さず、忘れた人には退勤を押さずに申請するよう案内する" do
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#clock-out-pending").text).to include("2026-03-31", "「退勤」は押さず")
      expect(page.at_css("#clock-out-pending a")["href"]).to eq(new_clock_change_request_path(attendance_record_id: open_record.id))
      expect(response.body).not_to include(submit_monthly_attendance_summary_path(summary))

      patch submit_monthly_attendance_summary_path(summary), headers: host_headers
      expect(flash[:alert]).to include("退勤が記録されていない日がある")
      expect(summary.reload).to be_aggregating
    end

    it "人事が見るときは、本人への依頼を案内する（申請は本人しか出せない）" do
      sign_in(ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) })
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#clock-out-pending").text).to include("本人に", "代理退勤を使わないでください")
      expect(page.at_css("#clock-out-pending a")).to be_nil
    end

    it "まだ出勤できない間は、今日も出勤する場合の手順と時刻を示す" do
      get monthly_attendance_summary_path(summary), headers: host_headers # 3/31 9:00 の出勤から 16 時間は過ぎている
      expect(page.at_css("#clock-out-pending").text).not_to include("次の出勤は")
      open_record.update!(clock_in: Time.utc(2026, 3, 31, 11)) # 20:00 の呼び出し
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#clock-out-pending").text).to include("次の出勤は、4月1日 12:00 から")
    end

    it "退職した社員の分は、待たせずに提出でき、退勤時刻を入れられないことを示す" do
      sign_in(ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) })
      get monthly_attendance_summaries_path, headers: host_headers # 無効にする前に、人事への切り替えを済ませる
      ActsAsTenant.with_tenant(org) { user.update!(active: false) }
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#uncounted-warning").text).to include("このシステムでは入れられません")
      expect(response.body).to include(submit_monthly_attendance_summary_path(summary))
    end

    it "計算できていない日は、提出の前後で直し方を分けて示す" do
      ActsAsTenant.with_tenant(org) do
        open_record.update!(status: :clocked_out, clock_out: Time.utc(2026, 3, 31, 9), work_pattern: create(:work_pattern))
      end
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#uncounted-warning").text).to include("2026-03 を提出するときに計算し直します")
      summary.update!(status: :submitted)
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#uncounted-warning").text).to include("上長か人事が差し戻し、再提出すると計算し直します")
    end

    it "退勤時刻を申請中なら、申請を促さず、退勤を押さないよう示す" do
      ActsAsTenant.with_tenant(org) do
        create(:clock_change_request, requester: user, attendance_record: open_record, change_type: :clock_out, new_clock_in: nil,
                                      new_clock_out: Time.utc(2026, 3, 31, 9))
      end
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#clock-out-pending")).to be_nil
      expect(response.body).to include("承認を待つ間、2026-03-31 の勤務の「退勤」は押さないでください", "まだ勤務中なら、申請を取り消し")
      expect(response.body).not_to include("キャンセルで提出可")
      patch submit_monthly_attendance_summary_path(summary), headers: host_headers
      expect(flash[:alert]).to include("承認手続き中の申請")
    end
  end

  describe "集計に入っていない日がある社員" do
    let(:manager) { ActsAsTenant.with_tenant(org) { create(:user, :manager_role) } }
    let(:member) { ActsAsTenant.with_tenant(org) { create(:user, name: "漏れ太郎", manager:) } }
    let!(:summary) { close(member, "2026-03") }

    def page = Nokogiri::HTML(response.body)

    def close(who, month, status: :submitted, **attrs)
      ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: who, year_month: month, status:, **attrs) }
    end

    # hours を渡さなければ、退勤が未入力の日
    def work(who, date, hours: nil)
      ActsAsTenant.with_tenant(who.organization) do
        clock_in = Time.utc(*date.split("-").map(&:to_i), 0)
        create(:attendance_record, *(:done if hours), user: who, work_date: date, clock_in:, actual_work_hours: hours)
      end
    end

    def csv(**params)
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-03", **params }, headers: host_headers
    end

    def notes
      get monthly_attendance_summaries_path, headers: host_headers
      page.css("tbody tr").to_h { |tr| [ tr.css("td")[1..2].map { _1.text.split.last }.join(" "), tr.css("td")[4].text.squish ] }
    end

    before { sign_in manager }

    it "一覧に日数を示す（締め期間の外と、計算済みの日は数えない）。確定は止めない" do
      work(member, "2026-03-01")
      work(member, "2026-03-31")
      work(member, "2026-03-10", hours: 8)
      work(member, "2026-04-01")
      close(member, "2026-02")
      close(member, "2026-04", status: :aggregating)
      expect(notes).to eq("漏れ太郎 2026-02" => "", "漏れ太郎 2026-03" => "集計に入っていない日が 2 日", "漏れ太郎 2026-04" => "")
      expect(page.css("input[name='summary_ids[]']").map { _1["value"] }).to include(summary.id.to_s)
    end

    it "社員ごとに、本人の日だけを示す" do
      other = ActsAsTenant.with_tenant(org) { create(:user, name: "別人次郎", manager:) }
      close(other, "2026-03")
      work(member, "2026-03-31")
      work(other, "2026-03-05")
      csv
      expect(page.css("#uncounted-summaries li").map { _1.text.squish })
        .to contain_exactly(a_string_matching(/漏れ太郎（2026-03-31）/), a_string_matching(/別人次郎（2026-03-05）/))
    end

    it "締め日が月末でなければ、その締め期間で数える。確定済みにも示し、差戻し中の一覧には示さない" do
      ActsAsTenant.with_tenant(org) { org.setting.update!(closing_day: 20) }
      work(member, "2026-02-21") # 3 月の期の初日
      work(member, "2026-02-22")
      work(member, "2026-03-21") # 4 月の期の初日
      summary.update!(status: :finalized)
      close(member, "2026-04", status: :deferred, deferral_reason: "確認")
      expect(notes).to eq("漏れ太郎 2026-03" => "集計に入っていない日が 2 日", "漏れ太郎 2026-04" => "")
    end

    it "差戻し中の締めの詳細では、提出できない上長にも理由を示す" do
      work(member, "2026-03-31")
      summary.update!(status: :deferred, deferral_reason: "確認")
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.css("#uncounted-warning").map { _1.text.squish }).to contain_exactly(a_string_including("2026-03-31", "本人へ打刻変更の申請を依頼"))
      sign_in member
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.css("#uncounted-warning").map { _1.text.squish }).to contain_exactly(a_string_including("打刻変更を申請してください"))
    end

    it "差戻し中で、まだ退勤を打てる日は、本人には退勤待ちの案内だけを示す" do
      travel_to(Time.utc(2026, 4, 1, 0)) # 日本時間 4/1 9:00
      work(member, "2026-03-31")
      summary.update!(status: :deferred, deferral_reason: "確認")
      sign_in member
      get monthly_attendance_summary_path(summary), headers: host_headers
      expect(page.at_css("#clock-out-pending")).to be_present
      expect(page.at_css("#uncounted-warning")).to be_nil
    end

    it "一覧で、不一致の印と並べて示す" do
      work(member, "2026-03-31")
      summary.update!(recalculation_needed_at: Time.current)
      expect(notes["漏れ太郎 2026-03"]).to eq("照合時に記録と不一致 集計に入っていない日が 1 日")
    end

    it "人数が増えても、一覧の問い合わせは増えない" do
      count = lambda do
        n = 0
        ActiveSupport::Notifications.subscribed(->(*) { n += 1 }, "sql.active_record") { notes }
        n
      end
      work(member, "2026-03-31")
      notes
      before = count.call
      3.times do
        other = ActsAsTenant.with_tenant(org) { create(:user, manager:) }
        close(other, "2026-03")
        work(other, "2026-03-31")
      end
      expect(count.call).to eq(before)
    end

    it "サマリ CSV の前に、日付とともに示す。確認すれば出力でき、日が増えたらもう一度確認する" do
      work(member, "2026-03-31")
      csv
      expect(page.css("#uncounted-summaries li").map { _1.text.squish }).to contain_exactly(a_string_including("漏れ太郎", "2026-03-31"))
      confirmed = Rack::Utils.parse_query(URI(page.css("a").find { _1.text.include?("このまま CSV") }["href"]).query)["confirmed"]
      csv(confirmed:)
      expect(response.media_type).to eq("text/csv")
      work(member, "2026-03-30")
      csv(confirmed:)
      expect(response.media_type).to eq("text/html")
    end

    it "差戻し中や不一致の枠と重なっても示す" do
      work(member, "2026-03-31")
      summary.update!(status: :deferred, deferral_reason: "確認")
      csv
      expect(page.at_css("#deferred-summaries").text).to include("漏れ太郎")
      expect(page.at_css("#uncounted-summaries").text).to include("漏れ太郎")
    end

    it "部下以外と他組織の社員は、一覧にも確認画面にも出さない" do
      outsider = ActsAsTenant.with_tenant(org) { create(:user, name: "部下以外") }
      close(outsider, "2026-03")
      work(outsider, "2026-03-31")
      other_org = create(:organization)
      ActsAsTenant.with_tenant(other_org) do
        foreigner = create(:user, name: "他社四郎")
        create(:monthly_attendance_summary, user: foreigner, year_month: "2026-03", status: :submitted)
        work(foreigner, "2026-03-31")
      end
      expect(notes).to eq("漏れ太郎 2026-03" => "")
      csv
      expect(response.media_type).to eq("text/csv")
      expect(response.body).to include("漏れ太郎")
      expect(response.body).not_to include("部下以外")
      expect(response.body).not_to include("他社四郎")
    end
  end

  it "退勤がすべて入力済みで計算済みなら警告しない" do
    summary = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 3, 30), clock_in: Time.utc(2026, 3, 30, 0), actual_work_hours: 8)
      create(:monthly_attendance_summary, user:, year_month: "2026-03")
    end
    get monthly_attendance_summary_path(summary), headers: host_headers
    expect(response.body).to include(submit_monthly_attendance_summary_path(summary))
    expect(response.body).not_to include("uncounted-warning")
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

  describe "締めた値が現在の記録と一致しないとき" do
    let(:hr) { ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) } }
    let(:marked) do
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user: create(:user, name: "不一致花子", employee_code: "E501"), year_month: "2026-04",
               status: :submitted, total_overtime_hours: 4, recalculation_needed_at: Time.current)
      end
    end

    before { sign_in hr }

    def page = Nokogiri::HTML(response.body)

    it "詳細に両方の値を出し、確定ボタンを出さず、差戻しはできる" do
      get monthly_attendance_summary_path(marked), headers: host_headers
      expect(page.at_css("#outdated-warning").text).to include("4.0 時間").and include("0.0 時間")
      expect(response.body).not_to include(finalize_monthly_attendance_summary_path(marked))
      expect(response.body).to include(defer_monthly_attendance_summary_path(marked))
    end

    it "一覧に印を出し、一括確定の対象に選ばせない" do
      fine = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, year_month: "2026-04", status: :submitted) }
      marked
      get monthly_attendance_summaries_path, headers: host_headers
      expect(page.css("tr").find { _1.text.include?("不一致花子") }.text).to include("照合時に記録と不一致")
      expect(page.css("input[name='summary_ids[]']").map { _1["value"] }).to eq([ fine.id.to_s ])
    end

    it "上長の一覧には、部下の印だけを出す（部下以外・他組織は出さない）" do
      manager = ActsAsTenant.with_tenant(org) { create(:user, :manager_role) }
      ActsAsTenant.with_tenant(create(:organization)) do
        create(:monthly_attendance_summary, status: :submitted, recalculation_needed_at: Time.current)
      end
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user: create(:user, manager:, name: "部下三郎"), status: :submitted,
                                            recalculation_needed_at: Time.current)
      end
      marked
      sign_in manager
      get monthly_attendance_summaries_path, headers: host_headers
      rows = page.css("tr").map(&:text).select { _1.include?("照合時に記録と不一致") }
      expect(rows).to contain_exactly(a_string_including("部下三郎"))
    end

    it "差戻し中の社員は、印がなくても、サマリ CSV の前に別枠で示す" do
      marked.update!(status: :deferred, deferral_reason: "確認", recalculation_needed_at: nil)
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      expect(page.at_css("#deferred-summaries").text).to include("不一致花子")
      expect(page.at_css("#outdated-summaries")).to be_nil
    end

    it "差し戻した後は、一覧に不一致と出さない" do
      marked.update!(status: :deferred, deferral_reason: "確認")
      get monthly_attendance_summaries_path, headers: host_headers
      expect(response.body).not_to include("照合時に記録と不一致")
    end

    it "勤怠を元に戻して値が一致していれば、警告せず確定できる" do
      marked.update!(total_overtime_hours: 0)
      get monthly_attendance_summary_path(marked), headers: host_headers
      expect(page.at_css("#outdated-warning")).to be_nil
      expect(response.body).to include(finalize_monthly_attendance_summary_path(marked))
      patch finalize_monthly_attendance_summary_path(marked), headers: host_headers
      expect(marked.reload).to have_attributes(status: "finalized", recalculation_needed_at: nil)
    end

    it "確定を送っても拒み、理由を示す" do
      patch finalize_monthly_attendance_summary_path(marked), headers: host_headers
      expect(response).to redirect_to(monthly_attendance_summary_path(marked))
      expect(flash[:alert]).to include("一致しないため、確定できません")
      expect(marked.reload).to be_submitted
    end

    it "サマリ CSV は、氏名を示す確認を挟んでから出力する" do
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user: create(:user, name: "一致太郎"), year_month: "2026-04", status: :submitted)
      end
      marked
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      expect(response.media_type).to eq("text/html")
      expect(page.at_css("#outdated-summaries").text).to include("E501 不一致花子")
      expect(page.at_css("#outdated-summaries").text).not_to include("一致太郎")

      get page.css("a").find { _1.text.include?("このまま CSV") }["href"], headers: host_headers
      expect(response.media_type).to eq("text/csv")
      expect(response.body).to include("E501")
    end

    it "確認した後に該当者が増えたら、もう一度確認する" do
      marked
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      download = page.css("a").find { _1.text.include?("このまま CSV") }["href"]
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user: create(:user, name: "追加次郎"), year_month: "2026-04", status: :submitted,
                                            recalculation_needed_at: Time.current)
      end
      get download, headers: host_headers
      expect(response.media_type).to eq("text/html")
      expect(page.at_css("#outdated-summaries").text).to include("追加次郎")
    end

    it "前の期が未提出の社員も、サマリ CSV の前に別枠で示す" do
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user:, year_month: "2026-03", status: :deferred, deferral_reason: "x")
        create(:monthly_attendance_summary, user:, year_month: "2026-04", status: :finalized)
      end
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      expect(page.at_css("#unsettled-summaries").text).to include(user.name)
      expect(page.at_css("#outdated-summaries")).to be_nil
      get page.css("a").find { _1.text.include?("このまま CSV") }["href"], headers: host_headers
      expect(response.media_type).to eq("text/csv")
    end

    it "読み取りの間に前の期が再提出されても、確認を素通りしない" do
      previous = ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user: marked.user, year_month: "2026-03", status: :deferred, deferral_reason: "x")
      end
      marked.update!(recalculation_needed_at: nil)
      # 1 つ目の読み取りの直後に、前の期の再提出に当たる更新を割り込ませる
      done = false
      interrupt = lambda do |*, payload|
        next if done || !payload[:sql].match?(/SELECT "monthly_attendance_summaries"\.\*/)

        done = true
        previous.update_columns(status: MonthlyAttendanceSummary.statuses[:submitted])
        marked.update_columns(recalculation_needed_at: Time.current)
      end
      ActiveSupport::Notifications.subscribed(interrupt, "sql.active_record") do
        get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      end
      expect(done).to be(true)
      expect(response.media_type).to eq("text/html")
    end

    it "別の月に該当者がいても、確認は挟まない" do
      marked
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-03" }, headers: host_headers
      expect(response.media_type).to eq("text/csv")
    end

    it "上長の確認画面には、部下の該当者だけを出す（部下以外・他組織は出さない）" do
      manager = ActsAsTenant.with_tenant(org) { create(:user, :manager_role) }
      attrs = { year_month: "2026-04", status: :submitted, recalculation_needed_at: Time.current }
      ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user: create(:user, manager:, name: "部下三郎"), **attrs) }
      ActsAsTenant.with_tenant(create(:organization)) { create(:monthly_attendance_summary, user: create(:user, name: "他社四郎"), **attrs) }
      marked
      sign_in manager
      get summary_csv_monthly_attendance_summaries_path, params: { year_month: "2026-04" }, headers: host_headers
      expect(page.css("#outdated-summaries li").map { _1.text.split.last }).to eq([ "部下三郎" ])
    end
  end

  describe "前の期が未提出のまま、提出済みになっているとき" do
    before { sign_in ActsAsTenant.with_tenant(org) { create(:user, :hr_admin) } }

    def create_pair(previous_status, month: "2026-04", previous: "2026-03", status: :submitted, **attrs)
      ActsAsTenant.with_tenant(org) do
        create(:monthly_attendance_summary, user:, year_month: previous, status: previous_status, **attrs)
        create(:monthly_attendance_summary, user:, year_month: month, status:)
      end
    end

    def warned?(summary)
      get monthly_attendance_summary_path(summary), headers: host_headers
      detail = Nokogiri::HTML(response.body).at_css("#unsettled-warning").present?
      get monthly_attendance_summaries_path, headers: host_headers
      list = Nokogiri::HTML(response.body).css("td").any? { _1.text.strip == "前の期が未提出" }
      expect(list).to eq(detail)
      detail
    end

    it "差戻し中なら、詳細と一覧で警告する" do
      expect(warned?(create_pair(:deferred, deferral_reason: "x"))).to be(true)
    end

    it "確定済みでも警告する" do
      expect(warned?(create_pair(:deferred, deferral_reason: "x", status: :finalized))).to be(true)
    end

    it "まだ提出していない期と、前の期の行がない期では警告しない" do
      expect(warned?(create_pair(:aggregating, status: :aggregating))).to be(false)
      expect(warned?(ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, year_month: "2026-06", status: :submitted) }))
        .to be(false)
    end

    it "前の期が提出済みなら警告しない" do
      expect(warned?(create_pair(:submitted))).to be(false)
    end

    it "期初が日曜（またぐ週がない）なら警告しない" do
      expect(warned?(create_pair(:aggregating, previous: "2026-02", month: "2026-03"))).to be(false) # 3/1 は日曜
    end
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

      # 本文は応答を返すときに遅れて作られる。そこで初めて引くと、日数分の問い合わせか、途中で切れた CSV になる
      it "会社カレンダーと勤務パターンを使って所定を出し、問い合わせは日数で増えない" do
        summary = ActsAsTenant.with_tenant(org) do
          create(:company_calendar, date: Date.new(2026, 3, 6))
          create(:monthly_attendance_summary, user:, year_month: "2026-03")
        end
        add = lambda do |day|
          ActsAsTenant.with_tenant(org) do
            date = Date.new(2026, 3, day)
            record = create(:attendance_record, :done, user:, work_date: date, clock_in: Time.utc(2026, 3, day, 0), work_pattern: create(:work_pattern))
            Clockings::Recalculate.call(record:)
          end
        end
        queries = lambda do
          names = []
          subscriber = ->(*, payload) { names << payload[:sql] if payload[:sql].match?(/FROM "(work_patterns|company_calendars)"/) }
          ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
            get detail_csv_monthly_attendance_summary_path(summary), headers: host_headers
            response.body
          end
          names.size
        end
        [ 5, 6 ].each(&add)
        expect(queries.call).to eq(2)
        rows = response.body.split("\r\n").drop(1)
        expect(rows.map { _1.split(",", -1).last }).to eq([ "8.0", "" ])
        [ 9, 10, 11 ].each(&add)
        expect(queries.call).to eq(2)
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
        guidance = Nokogiri::HTML(response.body).at_css("#detail-csv-guidance").text
        expect(guidance).to include("遅刻分・早退分だけで決めず", "「未確認」か「問わない」の日と、半休の日", "重ねて支払わないでください", "所定が空欄の日", "差をそのまま控除せず", "管理監督者")
      end
    end
  end
end
