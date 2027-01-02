# frozen_string_literal: true

require "rails_helper"

# 事例の番号は 4-3b 設計 §6
RSpec.describe Compliance::NotifyOvertimeLimits do
  include_context "残業の記録"

  let!(:hr) { create(:user, :hr_admin, name: "人事 花子") }
  let!(:manager) { create(:user, name: "上長 次郎") }
  let(:user) { create(:user, name: "山田 太郎", manager:) }

  # その期の締め日の、次の月曜 3 時（日本時間）に動かす
  def run(year_month)
    last = AttendancePeriod.new(organization: org, year_month:).range.last
    run_on(last.next_occurring(:monday))
  end

  def run_on(date) = travel_to(Time.utc(date.year, date.month, date.day) - 6.hours) { described_class.call }

  # 直前の実行で送ったものを [種類の分かる題の一部, 相手] で返す
  def sent
    before = Notification.maximum(:id).to_i
    yield
    Notification.where("id > ?", before).order(:id).map { [ _1.title, _1.target_user ] }
  end

  def kinds = ComplianceNotice.where(user:).order(:period_key, :kind).map { [ _1.kind.to_sym, _1.period_key ] }
  def body(title) = Notification.where("title LIKE ?", "%#{title}%").first!.body

  describe "送る条件（§5.1）" do
    before { expect(Rails.error).not_to receive(:report) } # 途中で失敗しても 0 件になる

    {
      "1: 残業なし" => [ -> { month("2026-06", 0, days: 20) }, [] ],
      "3: 残業 45.00" => [ -> { month("2026-06", 45) }, [] ],
      "4: 残業 45.02" => [ -> { month("2026-06", 45.02) }, %i[monthly_45] ],
      "5: 月 60 時間超は知らせない" => [ -> { month("2026-06", 60.02) }, %i[monthly_45] ],
      "6: 残業 99.98" => [ -> { month("2026-06", 99.98) }, %i[monthly_45] ],
      "7: 残業 100.00" => [ -> { month("2026-06", 100) }, %i[monthly_45 monthly_100] ],
      "8: 退勤忘れだけの要確認" => [ -> { month("2026-06", 0); work(Date.new(2026, 6, 26), out: false) }, [] ],
      "12: 未割当の日を足すと超える" => [ -> { month("2026-06", 44.5); work(Date.new(2026, 6, 26), work_pattern: nil) }, [] ],
      "29: 入社した月だけ 90" => [ -> { month("2026-06", 90) }, %i[monthly_45] ]
    }.each do |name, (setup, expected)|
      it "事例 #{name}" do
        instance_exec(&setup)
        run("2026-06")
        expect(kinds).to eq(expected.map { [ _1, "2026-06" ] })
      end
    end

    it "事例 16: 期末の週を足して 45 時間を超えても、知らせない" do
      month("2026-07", 40, days: 10)
      last_week_of_july
      run("2026-07")
      expect(kinds).to eq([])
    end

    it "事例 18: 100 時間は、確定値に期末の週の分を足して届いたら知らせる" do
      month("2026-07", 95)
      last_week_of_july
      run("2026-07")
      expect(kinds).to eq([ [ :monthly_45, "2026-07" ], [ :monthly_100, "2026-07" ] ])
    end

    it "集計に入っていない日と期末の週の、両方を足して 100 時間に届く人には知らせない" do
      month("2026-07", 91)
      last_week_of_july
      work(Date.new(2026, 7, 24), work_pattern: nil, hours: 10) # 91 + 3 + 8 = 102。確定値には 8 だけを足す
      verdict = Compliance::OvertimeLimits.call(users: [ user ], year_month: "2026-07").first.verdicts.find { _1.kind == :monthly_100 }
      expect(verdict).to have_attributes(status: :needs_review, reasons: %i[uncounted next_week])
      run("2026-07")
      expect(kinds).to eq([ [ :monthly_45, "2026-07" ] ])
    end

    it "事例 21・22: 年 360 時間" do
      months("2026-04", 8, 45)
      run("2026-11")
      expect(kinds).to eq([])
      month("2026-12", 1)
      run("2026-12")
      expect(kinds).to eq([ [ :annual_360, "2026" ] ])
    end

    it "事例 24: 年 720 時間と 6 回" do
      months("2026-04", 9, 80)
      month("2027-01", 1)
      run("2027-01")
      expect(kinds).to eq(%i[annual_360 annual_720 months_over_45].map { [ _1, "2026" ] })
    end

    it "事例 27: 年度をまたぐ平均" do
      month("2026-03", 85)
      month("2026-04", 76)
      run("2026-04")
      expect(kinds).to eq([ [ :monthly_45, "2026-04" ], [ :average_80, "2026-04" ] ])
    end

    it "平均は、確定値に期末の週の分を足して超えたら知らせる" do
      month("2026-06", 80)
      month("2026-07", 76)
      last_week_of_july
      run("2026-07")
      expect(kinds).to include([ :average_80, "2026-07" ])
      expect(body("平均")).to start_with(
        "時間外と法定休日の労働は、2026-06〜2026-07 の合計で 156.00 時間、1 か月あたり 78.00 時間です。" \
        "2026-08 の期に付けた 8.00 時間（7/26 からの週）を含めると、合計 164.00 時間、1 か月あたり 82.00 時間です。"
      )
    end

    it "期の途中の超過も、当期の判定で知らせる" do
      month("2026-06", 100, days: 10)
      run_on(Date.new(2026, 6, 22))
      expect(kinds).to eq([ [ :monthly_45, "2026-06" ], [ :monthly_100, "2026-06" ] ])
      expect(body("45 時間")).to include("期間の途中の値で、この後の勤務で増えることがあります。")
    end
  end

  describe "相手（§5.1）" do
    before { month("2026-06", 100) }

    it "45 時間は上長にベルで、100 時間は人事全員と上長に必須対応で知らせる" do
      other_hr = create(:user, :hr_admin)
      create(:user, :hr_admin, active: false)
      create(:user)
      run("2026-06")
      monthly, combined = Notification.order(:id).partition { _1.title.include?("45 時間") }
      expect(monthly).to contain_exactly(have_attributes(target_user: manager, subject_user: user, priority: "reference", source_type: "overtime_limit"))
      expect(combined.map(&:target_user)).to contain_exactly(hr, other_hr, manager)
      expect(combined).to all(have_attributes(subject_user: user, priority: "action_required", source_type: "overtime_limit"))
      expect(NotificationDelivery.email.count).to eq(3)
    end

    it "上長がいなければ、45 時間も人事全員に知らせる" do
      user.update!(manager: nil)
      expect(sent { run("2026-06") }.map(&:last)).to eq([ hr, hr ])
    end

    it "上長が退職していても、人事に知らせる" do
      manager.update_columns(active: false)
      expect(sent { run("2026-06") }.map(&:last)).to eq([ hr, hr ])
    end

    it "上長が人事を兼ねていれば、1 回だけ知らせる" do
      user.update!(manager: hr)
      expect(sent { run("2026-06") }.map(&:last)).to eq([ hr, hr ])
    end

    it "人事本人が超えても、人事全員（本人を含む）に知らせる。ほかに誰もいなければ、本人にだけ届く" do
      user.update!(role: :hr_admin, manager: nil)
      expect(sent { run("2026-06") }.map(&:last)).to contain_exactly(hr, user, hr, user)
      ComplianceNotice.destroy_all
      hr.update_columns(active: false)
      expect(sent { run("2026-06") }.map(&:last)).to eq([ user, user ])
    end

    it "退職した人の超過も知らせる" do
      user.update!(active: false)
      expect(sent { run("2026-06") }.map(&:last)).to eq([ manager, hr, manager ])
    end

    it "管理監督者は知らせない" do
      user.update!(exempt_from_overtime: true)
      expect(sent { run("2026-06") }).to eq([])
      expect(ComplianceNotice.count).to eq(0)
    end

    it "あとで管理監督者になっても、前の記録は消さない" do
      run("2026-06")
      user.update!(exempt_from_overtime: true)
      expect { expect(sent { run("2026-06") }).to eq([]) }.not_to change(ComplianceNotice, :count)
    end

    it "相手がいなければ記録せず、相手ができたら知らせる" do
      user.update!(manager: nil)
      hr.update_columns(active: false)
      run("2026-06")
      expect(kinds).to eq([])
      hr.update_columns(active: true)
      expect(sent { run("2026-06") }.size).to eq(2)
    end
  end

  describe "同じ超過は 1 回だけ（§5.3）" do
    it "設計 §6 の記録の表" do
      months("2026-04", 5, 70)
      titles = ->(date) { sent { run_on(date) }.map(&:first) }
      expect(titles.(Date.new(2026, 9, 7))).to contain_exactly(include("2026-08 の時間外労働が 45 時間"))
      month("2026-09", 15, days: 5)
      expect(titles.(Date.new(2026, 9, 14)).uniq).to contain_exactly(include("2026 年度の時間外労働が 360 時間"))
      expect(titles.(Date.new(2026, 9, 21))).to eq([])
      expect(titles.(Date.new(2026, 9, 28))).to eq([])
      september = AttendanceRecord.where(user:, work_date: Date.new(2026, 9, 1)..)
      september.update_all(legal_overtime_hours: 0)
      expect(titles.(Date.new(2026, 10, 5))).to eq([])
      expect(kinds).to eq([ [ :monthly_45, "2026-08" ] ])
      september.update_all(legal_overtime_hours: 3)
      expect(titles.(Date.new(2026, 10, 12)).uniq).to contain_exactly(include("360 時間"))
    end

    it "当期と直後の期で年度が違えば、前の年度は直後の期で判定し、毎週送り直さない" do
      months("2026-04", 12, 40)
      expect(sent { run("2027-03") }.map(&:first).uniq).to contain_exactly(include("2026 年度の時間外労働が 360 時間"))
      expect(sent { run_on(Date.new(2027, 4, 12)) }).to eq([])
      expect(kinds).to eq([ [ :annual_360, "2026" ] ])
    end

    it "「要確認」に下がったら記録を消し、もう一度超えたら知らせる" do
      month("2026-06", 100)
      run("2026-06")
      records = AttendanceRecord.where(user:).order(:work_date)
      records.first.update_columns(actual_work_hours: nil) # 集計から外れた日になる
      expect(sent { run("2026-06") }).to eq([])
      expect(kinds).to eq([ [ :monthly_45, "2026-06" ] ])
      records.first.update_columns(actual_work_hours: 18)
      expect(sent { run("2026-06") }.map(&:first).uniq).to contain_exactly(include("100 時間以上"))
    end

    it "別の実行が先に記録していたら、その記録を残して続ける" do
      month("2026-06", 100)
      allow(Notifier).to receive(:call).and_wrap_original do |original, **args|
        ComplianceNotice.find_or_create_by!(user:, kind: :monthly_45, period_key: "2026-06")
        original.call(**args)
      end
      expect(Rails.error).not_to receive(:report)
      run("2026-06")
      expect(kinds).to eq([ [ :monthly_45, "2026-06" ], [ :monthly_100, "2026-06" ] ])
    end
  end

  describe "失敗（§5.3・§13）" do
    let(:other) { create(:user, name: "鈴木 一郎", manager:) }

    before do
      month("2026-06", 100)
      AttendanceRecord.where(user:).find_each { |r| r.dup.tap { _1.user = other }.save!(validate: false) }
      allow(Rails.error).to receive(:report)
    end

    def fail_for(&condition)
      allow(Notifier).to receive(:call).and_wrap_original { |original, **args| condition.(args) ? raise("送信") : original.call(**args) }
    end

    it "1 人の相手に送れなくても、ほかの相手に送り、記録する" do
      fail_for { _1[:target_user] == hr }
      run("2026-06")
      expect(Notification.pluck(:target_user_id).uniq).to eq([ manager.id ])
      expect(ComplianceNotice.count).to eq(4)
    end

    it "誰にも送れなければ記録せず、次の回に送り直す" do
      fail_for { _1[:subject_user] == user }
      run("2026-06")
      expect(kinds).to eq([])
      expect(ComplianceNotice.where(user: other).count).to eq(2)
      allow(Notifier).to receive(:call).and_call_original
      expect(sent { run("2026-06") }.size).to eq(3)
    end

    it "1 人の文を作れなくても、ほかの人には知らせる" do
      allow(Compliance::OvertimeNoticeText).to receive(:new).and_wrap_original do |original, **args|
        args[:user] == user ? raise("文") : original.call(**args)
      end
      run("2026-06")
      expect(ComplianceNotice.pluck(:user_id).uniq).to eq([ other.id ])
    end

    it "計算に失敗した人の記録は消さず、ほかの人には知らせる" do
      run("2026-06")
      ComplianceNotice.where(user: other).destroy_all
      allow(MonthlySummaries::PeriodFigures).to receive(:call).and_wrap_original do |original, **args|
        args[:user] == user ? raise("壊れた記録") : original.call(**args)
      end
      expect(sent { run("2026-06") }.map(&:first)).to all(include("鈴木 一郎"))
      expect(ComplianceNotice.group(:user_id).count).to eq(user.id => 2, other.id => 2)
    end

    it "当期だけ計算に失敗したら、年の判定を直後の期で代用しない" do
      months("2026-07", 4, 70)
      run("2026-10")
      expect(kinds).to include([ :annual_360, "2026" ])
      allow(MonthlySummaries::PeriodFigures).to receive(:call).and_wrap_original do |original, **args|
        args[:period].label == "2026-11" ? raise("当期") : original.call(**args)
      end
      AttendanceRecord.where(user:, work_date: Date.new(2026, 10, 1)..).update_all(legal_overtime_hours: 0) # 10 月までで 310
      expect(sent { run_on(Date.new(2026, 11, 9)) }).to eq([])
      expect(kinds).to include([ :annual_360, "2026" ])
    end

    # 先に見るのは直後の期なので、そちらの失敗で確かめる
    it "直後の期を読めなくても、当期は知らせ、最後に失敗として返す" do
      allow(Compliance::OvertimeLimits).to receive(:call).and_wrap_original do |original, **args|
        args[:year_month] == "2026-05" ? raise("直後の期") : original.call(**args)
      end
      expect { run_on(Date.new(2026, 6, 29)) }.to raise_error("直後の期")
      expect(ComplianceNotice.pluck(:period_key).tally).to eq("2026-06" => 4)
    end
  end

  describe "テナント" do
    it "ほかの組織の超過を見ず、ほかの組織の人に知らせない。文脈の組織だけを扱う" do
      month("2026-06", 100)
      other_org = create(:organization)
      outsider = ActsAsTenant.with_tenant(other_org) do
        create(:user, :hr_admin)
        create(:user, manager: create(:user)).tap do |person|
          AttendanceRecord.insert_all!(ActsAsTenant.without_tenant { AttendanceRecord.where(user:).map { _1.attributes.except("id", "work_pattern_id") } }
                                                   .map { _1.merge("organization_id" => other_org.id, "user_id" => person.id) })
        end
      end
      # ほかの組織の人を選んでも、Notification の検証で落ちて 0 件に見える
      expect(Rails.error).not_to receive(:report)
      run("2026-06")
      ActsAsTenant.without_tenant do
        expect(ComplianceNotice.pluck(:organization_id).uniq).to eq([ org.id ])
        expect(Notification.pluck(:organization_id, :target_user_id).uniq).to contain_exactly([ org.id, hr.id ], [ org.id, manager.id ])
      end
      ActsAsTenant.with_tenant(other_org) { run_on(Date.new(2026, 7, 6)) }
      ActsAsTenant.without_tenant do
        expect(ComplianceNotice.where(organization: other_org).pluck(:user_id).uniq).to eq([ outsider.id ])
        expect(Notification.where(subject_user_id: outsider.id).map { _1.target_user.organization_id }.uniq).to eq([ other_org.id ])
        expect(Notification.where(organization: org).count).to eq(3)
      end
    end

    it "文脈がなければ NoTenantSet" do
      default = ActsAsTenant.test_tenant
      ActsAsTenant.test_tenant = nil
      ActsAsTenant.with_tenant(nil) { expect { described_class.call }.to raise_error(ActsAsTenant::Errors::NoTenantSet) }
    ensure
      ActsAsTenant.test_tenant = default
    end
  end

  describe "文（§5.2）" do
    guide = ->(label) { "現在の打刻から計算した値です。メニューの「残業の上限」で、締め期間に #{label} を選ぶと内訳を確かめられます。" }

    it "100 時間に届いた人" do
      month("2026-06", 103.5)
      expect(sent { run("2026-06") }.map(&:first).uniq).to eq(
        [ "山田 太郎 さんの 2026-06 の時間外労働が 45 時間を超えました", "山田 太郎 さんの 2026-06 の時間外・休日労働が 100 時間以上です" ]
      )
      expect(body("100 時間")).to eq("時間外と法定休日の労働が、合わせて 103.50 時間です。単月 100 時間未満の上限に達しています。#{guide.("2026-06")}")
      expect(body("45 時間")).to eq("時間外労働が 103.50 時間です。#{Compliance::OvertimeText::AGREEMENT_CHECK}。#{guide.("2026-06")}")
    end

    it "事例 18: 期末の週の分で届く人には、翌期の判定と重なることを書く" do
      month("2026-07", 95)
      last_week_of_july
      expect(sent { run("2026-07") }.map(&:first)).to include("山田 太郎 さんの 2026-07 の時間外・休日労働は、翌期に付けた時間を含めると 100 時間以上です")
      expect(body("100 時間")).to eq(
        "2026-07 の期は 95.00 時間です。2026-08 の期に付けた 8.00 時間（7/26 からの週）を含めると 103.00 時間です。" \
        "この時間を 2026-07 の期の時間とみると、単月 100 時間未満の上限に達しています。" \
        "同じ時間は 2026-08 の期の判定にも入ります。どちらか一方の期の時間です。#{guide.("2026-07")}"
      )
      expect(body("45 時間")).to include("7/26 からの週の 8.00 時間は 2026-08 の期に付けており、この値には入っていません。")
    end

    it "年の判定は、当期までの範囲と年度を書く" do
      months("2026-04", 9, 80)
      month("2027-01", 1)
      run("2027-01")
      expect(Notification.where(target_user: hr).order(:id).pluck(:title)).to eq(
        [ "山田 太郎 さんの 2026 年度の時間外労働が 360 時間を超えました", "山田 太郎 さんの 2026 年度の時間外労働が 720 時間を超えました",
          "山田 太郎 さんの 2026 年度に、時間外労働が 45 時間を超えた月が 9 回あります" ]
      )
      expect(body("720 時間")).to start_with("2026-04〜2027-02 の時間外労働が、合わせて 721.00 時間です。#{Compliance::OvertimeText::SPECIAL_CLAUSE_CHECK}。")
      expect(body("9 回")).to start_with("2026-04〜2027-02 の 11 か月のうち、9 回です。上限は年 6 回です。")
    end

    it "平均は、数えた期の範囲と合計を書く" do
      month("2026-03", 85)
      month("2026-04", 76)
      run("2026-04")
      expect(Notification.pluck(:title)).to include("山田 太郎 さんの 2026-03〜2026-04 の時間外・休日労働が、平均 80 時間を超えました")
      expect(body("平均")).to start_with("時間外と法定休日の労働は、2026-03〜2026-04 の合計で 161.00 時間、1 か月あたり 80.50 時間です。複数月平均 80 時間以内の上限を超えています。")
    end

    it "退職した人には、この後の勤務で増えるとは書かない" do
      month("2026-06", 100, days: 10)
      user.update!(active: false)
      run_on(Date.new(2026, 6, 22))
      expect(body("100 時間")).to include("期間の途中の値です。")
    end

    it "平均の合計は、割り切れない平均から戻さずに出す" do
      { "2026-05" => 81, "2026-06" => 80, "2026-07" => 81 }.each { |label, hours| month(label, hours) }
      run("2026-07")
      expect(body("2026-05〜2026-07")).to start_with("時間外と法定休日の労働は、2026-05〜2026-07 の合計で 242.00 時間、1 か月あたり 80.67 時間です。")
    end

    it "回数の通知には、期初の週の時間を書かない" do
      org.update!(fiscal_year_end_month: 7)
      last_week_of_july
      months("2026-08", 7, 46)
      verdict = Compliance::OvertimeLimits.call(users: [ user ], year_month: "2027-02").first.verdicts.find { _1.kind == :months_over_45 }
      expect(verdict.figures.first.from_previous.overtime).to eq(8)
      run("2027-02")
      expect(body("7 回")).not_to include("2026-07")
    end

    it "集計に入っていない日・期初の週・申請のない法定休日・フレックスを、送る判定に添える" do
      legal_holiday(Date.new(2026, 8, 9))
      last_week_of_july
      month("2026-08", 92, days: 20)
      work(Date.new(2026, 8, 9))
      work(Date.new(2026, 8, 29), out: false)
      run("2026-08")
      expect(body("100 時間")).to include("ほかに、集計に入っていない日が 1 日あります。実際の時間はこれより長いことがあります。")
        .and include("2026-07 の期に働いた 8.00 時間を含みます。2026-07 の判定でも同じ時間を足していることがあり、どちらか一方の期の時間です。")
        .and include("申請のない法定休日の労働（8/9）を 8.00 時間含みます。振替などで休日労働にあたらなければ、値が変わります。")
      expect(body("45 時間")).to include("休日労働にあたる場合は、この時間が外れて値が小さくなります。")
    end

    it "フレックスの人には、月次サマリと一致しないことを書く" do
      dates("2026-06", days: 1..6).first(26).each { work(_1, hours: 10.5, work_pattern: flex) }
      run("2026-06")
      expect(body("100 時間")).to include("フレックスの日は、期間の総枠")
    end
  end
end
