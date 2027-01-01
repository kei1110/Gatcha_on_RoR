# frozen_string_literal: true

require "rails_helper"

# 後から計算に入れた日のある社員の行は、月次 CSV に既定で入れず、人事が出力のたびに選ぶ（SPEC §6.4・設計書 §4 の #27〜#34）
RSpec.describe "後から計算に入れた日のある月次 CSV", type: :request do
  let(:org) { create(:organization) }
  let(:hr) { in_org { create(:user, :hr_admin, name: "人事") } }
  let(:manager) { in_org { create(:user, :manager_role) } }
  let(:pattern) { in_org { create(:work_pattern) } }
  let(:member) { in_org { create(:user, name: "補正太郎", manager:) } }
  let(:other) { in_org { create(:user, name: "通常花子", manager:) } }

  before do
    travel_to(Time.utc(2026, 9, 10, 0))
    in_org do
      create(:user_work_pattern, user: member, work_pattern: pattern)
      punch(member, "2026-08-04", work_pattern: pattern)
      punch(other, "2026-08-04", work_pattern: pattern)
      punch(member, "2026-08-03")
      backfill("2026-08-03")
      submit(other, "2026-08")
    end
  end

  def in_org(&) = ActsAsTenant.with_tenant(org, &)
  def headers = { "HOST" => tenant_host(org) }
  def page = Nokogiri::HTML(response.body)
  def box = page.at_css("#backfilled-summaries")
  def csv? = response.media_type == "text/csv"

  def punch(who, date, work_pattern: nil)
    create(:attendance_record, :done, user: who, work_date: Date.parse(date), clock_in: Time.utc(*date.split("-").map(&:to_i), 0), work_pattern:)
      .tap { Clockings::Recalculate.call(record: _1) }
  end

  def backfill(*dates)
    digest = Clockings::BackfillPattern.preview(operator: hr, user: member, dates:).digest
    Clockings::BackfillPattern.call(operator: hr, user: member, dates:, digest:)
  end

  def submit(who, month) = in_org { MonthlySummaries::Submit.call(user: who, period: AttendancePeriod.new(organization: org, year_month: month)) }

  def confirm(month = "2026-08", as: hr)
    sign_in as
    get summary_csv_monthly_attendance_summaries_path, params: { year_month: month }, headers: headers
  end

  def export(ids, confirmed: page.at_css("#backfilled-csv-form input[name=confirmed]")&.[]("value"), month: "2026-08")
    post backfilled_summary_csv_monthly_attendance_summaries_path, params: { year_month: month, confirmed:, summary_ids: ids }, headers: headers
  end

  it "印を付けなければ、その社員の行だけが抜ける（#27）" do
    submit(member, "2026-08")
    confirm
    expect(box.text).to include("補正太郎", "2026-08-03", "1 か月分", "不足分を別に支払って", "差だけで控除を決めないでください")
    expect(box.css("tbody tr").map { _1.css("td").map(&:text).first(2) }).to eq([ %w[締めの値 16.0], %w[計算に入れた日を除いた値 8.0] ])
    get page.css("a").find { _1.text.include?("1 人の行を除いて") }["href"], headers: headers
    expect(csv?).to be(true)
    expect(response.body).to include("通常花子")
    expect(response.body).not_to include("補正太郎")
    expect(in_org { AttendanceHistory.backfilled_summary_exported }).to be_empty
  end

  it "印を付ければ行が入り、監査に残る。次に出すときは既定に戻り、前回の出力を示す（#28・#29）" do
    summary = submit(member, "2026-08")
    confirm
    export([ summary.id ])
    expect(csv?).to be(true)
    expect(response.body).to include("補正太郎", "通常花子")
    history = in_org { AttendanceHistory.backfilled_summary_exported.sole }
    expect(history).to have_attributes(actor_id: hr.id, user_id: member.id, source_id: summary.id, event_date: Date.new(2026, 8, 31))
    expect(history.note).to include("2026-08 の月次 CSV", "2026-08-03", "総労働 16.0", "60h 超", "法定休日労働", "深夜", "遅刻 0 回・早退 0 回")
    expect(history.note).not_to include("本人による実行")

    confirm
    expect(csv?).to be(false)
    expect(box.text).to include("9/10 09:00 に、この社員を入れて出力しています（値は今と同じ）")
    expect(box.at_css("input[type=checkbox]")["checked"]).to be_nil
  end

  describe "前回の出力との比較（遅刻・早退の回数）" do
    let(:summary) { submit(member, "2026-08") }

    before do
      summary
      confirm
      export([ summary.id ])
    end

    it "時間が同じでも、回数が変われば「違います」と示す" do
      summary.update_columns(late_days: 1)
      confirm
      expect(box.text).to include("値は今と違います", "遅刻 0 回・早退 0 回", "締めの遅刻・早退の回数: 遅刻 1 回・早退 0 回")
    end

    it "時間が変われば「違います」と示す" do
      summary.update_columns(total_work_hours: 99)
      confirm
      expect(box.text).to include("値は今と違います")
    end

    it "回数を残す前の監査には、回数が記録されていないことを示す" do
      history = in_org { AttendanceHistory.backfilled_summary_exported.sole }
      old = history.note.sub("。遅刻 0 回・早退 0 回", "")
      allow_any_instance_of(AttendanceHistory).to receive(:note).and_return(old)
      confirm
      expect(box.text).to include("時間は今と同じ。遅刻・早退の回数は記録されていません")
      expect(box.text).not_to include("値は今と")
    end
  end

  it "確認のあとで遅刻・早退の回数だけが変わっても、出力せず確認に戻す" do
    summary = submit(member, "2026-08")
    confirm
    confirmed = page.at_css("#backfilled-csv-form input[name=confirmed]")["value"]
    summary.update_columns(early_leave_days: 1)
    export([ summary.id ], confirmed:)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("確認したあとで内容が変わりました")
  end

  describe "印を付けられない行（#30）" do
    def expect_blocked(summary, *texts)
      confirm
      expect(box.at_css("input[type=checkbox]")).to be_nil
      expect(box.text).to include(*texts)
      export([ summary.id ], confirmed: Rack::Utils.parse_query(URI(page.css("a").find { _1.text.include?("除いて") }["href"]).query)["confirmed"])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("CSV に入れられない社員")
    end

    it "差戻し中。その日が休暇になっても、古い値のまま戻らない（#34）" do
      summary = submit(member, "2026-08")
      in_org { MonthlySummaries::Defer.call(summary:, reason: "x") }
      expect_blocked(summary, "差戻し中", "現在の記録の値")
      in_org do
        record = AttendanceRecord.find_by(user: member, work_date: "2026-08-03")
        record.update!(status: :on_leave, leave_type: create(:leave_type))
      end
      expect_blocked(summary, "差戻し中", "2026-08-03 は、いま集計に入っていません")
      submit(member, "2026-08")
      confirm
      expect(box.at_css("input[type=checkbox]")).to be_present
    end

    it "締めの値が現在の記録と違う。不一致の印が付かない列でも見つける" do
      summary = submit(member, "2026-08")
      summary.update_columns(holiday_work_hours: 1)
      expect_blocked(summary, "締めの値が現在の記録と違うため（法定休日労働）", "差し戻して再提出すると選べます")
    end

    it "前の期が未提出" do
      summary = submit(member, "2026-08")
      in_org { create(:monthly_attendance_summary, user: member, year_month: "2026-07") }
      expect_blocked(summary, "前の期が未提出か差戻し中", "人事が代わりに提出")
    end
  end

  it "前の期の末尾の日でも、次の期の行を外す（#32・#33）" do
    in_org do
      punch(member, "2026-07-31")
      backfill("2026-07-31")
    end
    submit(member, "2026-08")
    confirm
    expect(box.text).to include("2026-07-31、2026-08-03", "2026-07-31 は前の期（2026-07）の日です", "その日の労働時間は 2026-07 の締めの行に入ります")
    get monthly_attendance_summary_path(in_org { MonthlyAttendanceSummary.find_by(user: member) }), headers: headers
    expect(page.at_css("#backfilled-days").text).to include("2026-07-31 は前の期（2026-07）の日です")
  end

  it "この期の日だけなら、前の期の注意は出さない" do
    submit(member, "2026-08")
    confirm
    expect(box.text).not_to include("前の期（")
  end

  # 前の期に締めの行がなく、当期の行はまだ古い値。読む順を逆にすると、どの確認にもかからず CSV に出る
  it "読んでいる間に計算に入れられても、確認なしで古い値を出さない" do
    in_org do
      AttendanceRecord.where(user: member, work_date: "2026-08-03").update_all(late_early_status: 0)
      %w[2026-07-27 2026-07-28 2026-07-29 2026-07-30 2026-08-01].each { punch(member, _1, work_pattern: pattern) } # 7/31 が入ると週 40 時間を超える
      punch(member, "2026-07-31")
      submit(member, "2026-08")
    end
    allow(MonthlySummaries::BackfilledRows).to receive(:call).and_wrap_original do |original, **args|
      original.call(**args).tap { backfill("2026-07-31") }
    end
    confirm
    expect(csv?).to be(false)
    expect(response.body).to include("2026-07-31")
  end

  it "別の組織の締めの id が混ざると拒み、監査も残さない" do
    summary = submit(member, "2026-08")
    foreign = ActsAsTenant.with_tenant(create(:organization)) { create(:monthly_attendance_summary, year_month: "2026-08") }
    confirm
    export([ summary.id, foreign.id ])
    expect(response).to have_http_status(:unprocessable_entity)
    expect(in_org { AttendanceHistory.backfilled_summary_exported }).to be_empty
  end

  it "対象月の書式が不正なら 400。組織の取り違えは 400 に紛れさせない" do
    %w[2026-8 0000-01].each do |month|
      confirm(month)
      expect(response).to have_http_status(:bad_request)
    end
    export([ 1 ], confirmed: "x", month: "x")
    expect(response).to have_http_status(:bad_request)
    allow(MonthlySummaries::BackfilledRows).to receive(:call).and_raise(ArgumentError, "締めの組織の with_tenant 内で呼ぶこと")
    expect { confirm }.to raise_error(ArgumentError, /with_tenant/)
  end

  it "service は、別の組織の文脈と、別の組織の人事を拒む" do
    summary = submit(member, "2026-08")
    rows = in_org { MonthlySummaries::BackfilledRows.call(summaries: [ summary ], previous_rows: []).values }
    other_org = create(:organization)
    ActsAsTenant.with_tenant(other_org) do
      expect { MonthlySummaries::BackfilledRows.call(summaries: [ summary ], previous_rows: []) }.to raise_error(ArgumentError, /with_tenant/)
      expect { MonthlySummaries::RecordBackfilledExport.call(actor: create(:user, :hr_admin), rows:) }.to raise_error(Pundit::NotAuthorizedError, /別の組織/)
    end
    expect { MonthlySummaries::RecordBackfilledExport.call(actor: manager, rows:) }.to raise_error(Pundit::NotAuthorizedError, /人事だけ/)
  end

  it "計算に入れた日が全休になれば、日別明細の「遅刻早退の確認」は空欄にする（D5）" do
    summary = submit(member, "2026-08")
    in_org { AttendanceRecord.find_by(user: member, work_date: "2026-08-03").update!(status: :on_leave, leave_type: create(:leave_type)) }
    sign_in hr
    get detail_csv_monthly_attendance_summary_path(summary), headers: headers
    expect(response.body.split("\r\n")[1]).to end_with("全休,,")
  end

  it "締めの詳細から、人事だけが社員詳細の未割当の日へ移れる" do
    in_org { punch(member, "2026-08-05") }
    summary = submit(member, "2026-08")
    { hr => true, member => false }.each do |viewer, shown|
      sign_in viewer
      get monthly_attendance_summary_path(summary), headers: headers
      expect(page.css("a").any? { _1["href"] == admin_user_path(member, anchor: "unassigned-days") }).to be(shown)
    end
  end

  it "確認のあとで値や状態が変われば、出力せず確認に戻す（#31）" do
    summary = submit(member, "2026-08")
    confirm
    confirmed = page.at_css("#backfilled-csv-form input[name=confirmed]")["value"]
    in_org { MonthlySummaries::Defer.call(summary:, reason: "x") }
    export([ summary.id ], confirmed:)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("確認したあとで内容が変わりました")
    expect(in_org { AttendanceHistory.backfilled_summary_exported }).to be_empty
  end

  it "印がない・対象でない社員の id が混ざると、黙って落とさず確認に戻す" do
    summary = submit(member, "2026-08")
    plain = in_org { MonthlyAttendanceSummary.find_by(user: other) }
    confirm
    confirmed = page.at_css("#backfilled-csv-form input[name=confirmed]")["value"]
    export([], confirmed:)
    expect(response.body).to include("印を付けてください")
    export([ summary.id, plain.id ], confirmed:)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "監査を残せなければ、出力しない" do
    summary = submit(member, "2026-08")
    confirm
    allow(AttendanceHistory).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    expect { export([ summary.id ]) }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it "上長には人事への依頼を示し、直接送っても拒む" do
    summary = submit(member, "2026-08")
    confirm(as: manager)
    expect(box.text).to include("人事に依頼")
    expect(box.at_css("input")).to be_nil
    export([ summary.id ], confirmed: "x")
    expect(response).to have_http_status(:forbidden)
  end

  it "全員が外れるときは、見出しだけの CSV を出さない" do
    submit(member, "2026-08")
    in_org { MonthlyAttendanceSummary.where(user: other).delete_all }
    confirm
    expect(response.body).to include("ほかに出力できる社員はいません")
    get summary_csv_monthly_attendance_summaries_path, headers: headers,
        params: { year_month: "2026-08", confirmed: page.at_css("#backfilled-csv-form input[name=confirmed]")["value"] }
    expect(csv?).to be(false)
  end

  it "自分の行を入れたときは、監査に本人による実行と残す" do
    sign_in hr
    in_org do
      create(:user_work_pattern, user: hr, work_pattern: pattern)
      punch(hr, "2026-08-03")
      digest = Clockings::BackfillPattern.preview(operator: hr, user: hr, dates: [ "2026-08-03" ]).digest
      Clockings::BackfillPattern.call(operator: hr, user: hr, dates: [ "2026-08-03" ], digest:)
    end
    summary = submit(hr, "2026-08")
    confirm
    export([ summary.id ])
    expect(in_org { AttendanceHistory.backfilled_summary_exported.sole.note }).to include("本人による実行")
  end

  it "締めの詳細に計算に入れた日を示し、日別明細 CSV では未確認と出る（#26）" do
    summary = submit(member, "2026-08")
    sign_in member
    get monthly_attendance_summary_path(summary), headers: headers
    expect(page.at_css("#backfilled-days").text).to include("2026-08-03", "遅刻・早退は判定していません")
    get detail_csv_monthly_attendance_summary_path(summary), headers: headers
    rows = response.body.split("\r\n")
    expect(rows[1]).to end_with("8.0,0.0,0.0,,,退勤済,未確認,8.0")
    expect(rows[2]).to end_with("退勤済,自動判定,8.0")
  end
end
