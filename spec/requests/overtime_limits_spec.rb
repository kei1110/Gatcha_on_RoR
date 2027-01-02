# frozen_string_literal: true

require "rails_helper"

RSpec.describe "残業の上限の一覧", type: :request do
  let(:org) { create(:organization, subdomain: "acme", fiscal_year_end_month: 3) }
  let(:hr) { in_org { create(:user, :hr_admin, name: "人事 一郎") } }
  let(:manager) { in_org { create(:user, :manager_role, name: "上長 二郎") } }
  let(:subordinate) { in_org { create(:user, manager:, name: "部下 三郎") } }
  let(:stranger) { in_org { create(:user, name: "他部署 四郎") } }

  before do
    host! "acme.example.com"
    travel_to Time.utc(2026, 7, 10, 3)
    in_org { org.setting.update!(closing_day: 31) }
  end

  def in_org(&) = ActsAsTenant.with_tenant(org, &)

  # 平日 days 日に、1 日あたり overtime 時間の残業（休憩 60 分）
  def worked(user, year_month, overtime:, days: 15)
    in_org do
      pattern = create(:work_pattern)
      Date.strptime(year_month, "%Y-%m").all_month.select { (1..5).cover?(_1.cwday) }.first(days).each do |date|
        clock_in = date.to_time(:utc)
        create(:attendance_record, :done, user:, work_date: date, work_pattern: pattern, clock_in:, clock_out: clock_in + 9.hours + (overtime * 60).round.minutes,
               actual_work_hours: 8 + overtime, legal_overtime_hours: overtime, deep_night_hours: 0)
      end
    end
  end

  def missing_clock_out(user, date) = in_org { create(:attendance_record, user:, work_date: date, clock_in: date.to_time(:utc), work_pattern: create(:work_pattern)) }

  def show(**params) = get(overtime_limits_path, params:)

  it "超えた判定しかない人にも、集計に入っていない日の日付を示す（通知は件数だけを書く）" do
    worked(subordinate, "2026-06", overtime: 7)
    in_org { create(:attendance_record, :done, user: subordinate, work_date: Date.new(2026, 6, 26), work_pattern: nil, actual_work_hours: nil) }
    sign_in hr
    show(year_month: "2026-06")
    expect(response.body).not_to include("bg-yellow-100")
    expect(response.body).to include("2026-06-26: ")
  end

  describe "見られる人" do
    before { [ subordinate, stranger ].each { worked(_1, "2026-06", overtime: 7) } }

    it "人事は全員を見られる。退職者も入る" do
      in_org { stranger.update!(active: false) }
      sign_in hr
      show(year_month: "2026-06")
      expect(response.body).to include("部下 三郎", "他部署 四郎（退職）")
    end

    it "上長は直属の部下だけを見られる。自分も出ない" do
      worked(manager, "2026-06", overtime: 7)
      sign_in manager
      show(year_month: "2026-06")
      expect(response.body).to include("部下 三郎")
      expect(response.body).not_to include("他部署 四郎")
      expect(response.body.scan("上長 二郎").size).to eq(1) # メニューの自分の名前だけ
    end

    it "上長の一覧にも、退職した部下が出る" do
      in_org { subordinate.update!(active: false) }
      sign_in manager
      show(year_month: "2026-06")
      expect(response.body).to include("部下 三郎（退職）")
    end

    it "一般社員でも、直属の部下がいれば開ける。メニューにも出る" do
      in_org { subordinate.update_columns(manager_id: stranger.id) }
      sign_in stranger
      show(year_month: "2026-06")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("部下 三郎", %(href="#{overtime_limits_path}"))
    end

    it "部下のいない人は、役割が上長でも開けず、メニューにも出ない" do
      [ subordinate, in_org { create(:user, :manager_role) } ].each do |user|
        sign_in user
        show
        expect(response).to have_http_status(:forbidden)
        get root_path
        expect(response.body).not_to include(overtime_limits_path)
      end
    end

    it "別の組織の社員は出ない" do
      other = create(:organization)
      ActsAsTenant.with_tenant(other) do
        outsider = create(:user, organization: other, name: "他社 五郎")
        create(:attendance_record, :done, organization: other, user: outsider, work_date: Date.new(2026, 6, 1),
               actual_work_hours: 24, legal_overtime_hours: 120, deep_night_hours: 0) # 漏れれば名前が出る値
      end
      sign_in hr
      show(year_month: "2026-06")
      expect(response.body).not_to include("他社 五郎")
    end

    it "ログインしていなければ開けない" do
      show
      expect(response).to redirect_to(new_user_session_path)
    end
  end

  describe "期の指定" do
    before { sign_in hr }

    it "指定がないか、書式が違うか、まだ始まっていなければ当期を出す" do
      [ {}, { year_month: "2026-6" }, { year_month: "2026-08" }, { year_month: "0000-01" }, { year_month: [ "2026-06" ] }, { year_month: { a: 1 } } ].each do |params|
        show(**params)
        expect(response.body).to include("2026-07-01 〜 2026-07-31", "期間の途中です", "いまのところ上限以内")
      end
    end

    it "終わった期を選べる" do
      show(year_month: "2026-06")
      expect(response.body).to include("2026-06-01 〜 2026-06-30")
      expect(response.body).not_to include("期間の途中です")
    end

    it "選択肢より前の期を指定しても開け、選択肢に残る" do
      show(year_month: "2023-05")
      expect(response.body).to include("2023-05-01 〜 2023-05-31", %(<option selected="selected" value="2023-05">))
    end

    it "締め日が月末でない組織では、締め期間で区切る" do
      in_org { org.setting.update!(closing_day: 20) }
      worked(stranger, "2026-06", overtime: 7, days: 22) # 6/1〜6/30 の平日。6/20 までは 15 日
      show(year_month: "2026-06")
      expect(response.body).to include("2026-05-21 〜 2026-06-20", "105.00 時間")
      show
      expect(response.body).to include("2026-06-21 〜 2026-07-20", "49.00 時間")
    end
  end

  describe "中身" do
    before { sign_in hr }

    it "違反・超過を先に、要確認をあとに並べ、上限以内は人数だけを出す" do
      worked(stranger, "2026-06", overtime: 0)
      missing_clock_out(stranger, Date.new(2026, 6, 26))
      worked(subordinate, "2026-06", overtime: 7)
      worked(manager, "2026-06", overtime: 1)
      show(year_month: "2026-06")
      table = response.body[/id="overtime-limit-rows".*上限以内: /m]
      expect(table.index("部下 三郎")).to be < table.index("他部署 四郎")
      expect(table).to include("違反", "105.00 時間", "単月 100 時間未満の上限に達しています", "休憩を引かない値 120.00 時間")
      expect(table).not_to include("上長 二郎")
      expect(response.body).to include("上限以内: 1 人")
    end

    it "退勤忘れの直し方を、締めの状態に合わせて出す" do
      worked(stranger, "2026-06", overtime: 0)
      missing_clock_out(stranger, Date.new(2026, 6, 26))
      summary = in_org { create(:monthly_attendance_summary, user: stranger, year_month: "2026-06", status: :submitted) }
      show # 6 月の退勤忘れは、7 月の年の判定にも残る
      expect(response.body).to include("2026-06-26: 退勤が未入力。直すには、上長か人事が差し戻してから", monthly_attendance_summary_path(summary))
    end

    it "要確認（休憩）だけの人は、人数を出して畳む" do
      worked(stranger, "2026-06", overtime: 2.5)
      show(year_month: "2026-06")
      expect(response.body).to include("要確認（休憩）: 1 人", "（37.50 時間 → 52.50 時間）", "上限を超えた人はいません。休憩を確かめる人が下にいます")
      expect(response.body).not_to include("確かめる必要のある人はいません")
    end

    it "誰もいなければ、そう伝える" do
      show(year_month: "2026-06")
      expect(response.body).to include("上限を超えた人と、確かめる必要のある人はいません")
    end

    it "超過のある人の「要確認（休憩）」にも、何を確かめるかを書く" do
      worked(stranger, "2026-06", overtime: 3.5) # 52.5 時間。休憩を引かなければ 67.5 時間
      show(year_month: "2026-06")
      expect(response.body).to include("要確認（休憩）", "所定の休憩を取っていなかった場合は超えます")
    end

    it "読む最初の期より前の退勤忘れにも、その期の締めに合わせた直し方とリンクを出す" do
      missing_clock_out(stranger, Date.new(2026, 3, 31)) # 4/1 は水曜。4 月期の期初の週に入る
      worked(stranger, "2026-04", overtime: 0)
      summary = in_org { create(:monthly_attendance_summary, user: stranger, year_month: "2026-03", status: :submitted) }
      travel_to Time.utc(2026, 10, 10)
      show(year_month: "2026-09") # 読むのは 4 月期から
      expect(response.body).to include("2026-03-31: 退勤が未入力。直すには、上長か人事が差し戻してから", monthly_attendance_summary_path(summary))
    end

    it "上長も、締めの詳細へのリンクを開ける" do
      missing_clock_out(subordinate, Date.new(2026, 6, 26))
      summary = in_org { create(:monthly_attendance_summary, user: subordinate, year_month: "2026-06", status: :submitted) }
      sign_in manager
      show(year_month: "2026-06")
      expect(response.body).to include(monthly_attendance_summary_path(summary))
      get monthly_attendance_summary_path(summary)
      expect(response).to have_http_status(:ok)
    end

    it "勤務中の記録がある人は、要確認（休憩）と上限以内でも分かるようにする" do
      worked(stranger, "2026-07", overtime: 5.5, days: 7) # 38.5 時間。休憩を引かなければ 45.5 時間
      worked(subordinate, "2026-07", overtime: 0, days: 7)
      [ stranger, subordinate ].each { |user| missing_clock_out(user, Date.new(2026, 7, 10)) }
      show
      expect(response.body).to include("要確認（休憩）: 1 人", "いま勤務中の記録があります", "上限以内: 1 人（うち勤務中の記録がある人 1 人）")
    end

    it "フレックスの数え方と、途中で変わった期を説明する" do
      worked(stranger, "2026-06", overtime: 4)
      in_org do
        AttendanceRecord.where(user: stranger, work_date: Date.new(2026, 6, 8)..)
                        .update_all(work_pattern_id: create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00").id)
      end
      worked(subordinate, "2026-06", overtime: 7)
      show(year_month: "2026-06")
      expect(response.body).to include("総枠（暦日数 ÷ 7 × 40 時間）", "期の途中で通常とフレックスが変わった")
    end

    it "出勤のあとで全休になった日は、専用の文を出す" do
      worked(stranger, "2026-06", overtime: 3) # 45 時間ちょうど
      in_org do
        record = create(:attendance_record, :done, user: stranger, work_date: Date.new(2026, 6, 26), clock_in: Time.utc(2026, 6, 26, 0))
        record.update!(status: :on_leave, clock_out: record.clock_in + 10.hours)
      end
      show(year_month: "2026-06")
      expect(response.body).to include("2026-06-26: 休暇ですが打刻があります。働いた時間があるかを確かめてください")
    end

    it "期末の週の分と、期初の週の分を説明する" do
      worked(stranger, "2026-07", overtime: 6.5, days: 15)
      in_org do
        pattern = create(:work_pattern)
        (26..31).each { |d| create(:attendance_record, :done, user: stranger, work_pattern: pattern, work_date: Date.new(2026, 7, d), clock_in: Time.utc(2026, 7, d, 0), actual_work_hours: 8, legal_overtime_hours: 0, deep_night_hours: 0) }
      end
      worked(stranger, "2026-08", overtime: 6, days: 16)
      travel_to Time.utc(2026, 9, 10)
      show(year_month: "2026-07")
      expect(response.body).to include("7/26 からの週の 8.00 時間は 2026-08 の期に付けています")
      show(year_month: "2026-08")
      expect(response.body).to include("月 45 時間・月 100 時間（休日労働を含む）・月 60 時間（割増率）: 2026-07 の期に働いた 8.00 時間を含みます")
    end

    it "申請のない法定休日の労働を含むことを示す" do
      in_org do
        create(:company_calendar, date: Date.new(2026, 6, 28), day_type: :legal_holiday)
        create(:attendance_record, :done, user: stranger, work_date: Date.new(2026, 6, 28), clock_in: Time.utc(2026, 6, 28, 0),
               actual_work_hours: 8, legal_overtime_hours: 0, deep_night_hours: 0)
      end
      worked(stranger, "2026-06", overtime: 6.2)
      show(year_month: "2026-06")
      # 6/28 は週 40 時間を超えないので、時間外だけの判定には入らない
      expect(response.body).to include("月 100 時間（休日労働を含む）: 申請のない法定休日の労働（6/28）を 8.00 時間含みます。振替などで休日労働にあたらなければ")
      expect(response.body).not_to include("月 45 時間: 申請のない")
    end

    it "時間外だけの判定では、休日労働にあたる場合に減ると書く。前の期の日が週 40 時間超で入った分も含める" do
      in_org do
        [ Date.new(2026, 5, 31), Date.new(2026, 6, 14), Date.new(2026, 6, 28) ].each do |date|
          create(:company_calendar, date:, day_type: :legal_holiday)
          create(:attendance_record, :done, user: stranger, work_date: date, clock_in: date.to_time(:utc), actual_work_hours: 8, legal_overtime_hours: 0, deep_night_hours: 0)
        end
      end
      worked(stranger, "2026-06", overtime: 2.7)
      show(year_month: "2026-06")
      # 5/31 は 6/1〜5 と合わせて週 40 時間を超え、6 月に付く。6/28 の週は超えないので入らない
      expect(response.body).to include("56.50 時間", "申請のない法定休日の労働（5/31、6/14）を 16.00 時間含みます。休日労働にあたる場合は、この時間が外れて値が小さくなります")
    end

    it "計算に失敗した人を、上限以内に数えず、名前を出す" do
      worked(stranger, "2026-06", overtime: 0)
      allow(MonthlySummaries::PeriodFigures).to receive(:call).and_raise("壊れた記録")
      show(year_month: "2026-06")
      expect(response.body).to include("次の社員は計算できませんでした", "他部署 四郎", "上限以内: 0 人", "計算できた人の中に、")
    end

    it "設定行のない組織でも開ける" do
      OrganizationSetting.unscoped.where(organization_id: org.id).delete_all
      show
      expect(response).to have_http_status(:ok)
    end
  end

  it "人数を増やしても、問い合わせの数は変わらない" do
    sign_in hr
    count = lambda do
      queries = 0
      callback = ->(*, payload) { queries += 1 unless payload[:cached] || payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { show(year_month: "2026-06") }
      queries
    end
    add = lambda do
      user = in_org { create(:user) }
      worked(user, "2026-06", overtime: 7)
      missing_clock_out(user, Date.new(2026, 6, 26))
      in_org { create(:monthly_attendance_summary, user:, year_month: "2026-06", status: :submitted) }
    end
    add.call
    count.call
    before = count.call
    5.times { add.call }
    expect(count.call).to be <= before + 1 # 社員を 2 か所で読む。1 人のときは同じ問い合わせになり、1 本に数えられる
  end
end
