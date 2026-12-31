# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Home", type: :request do
  let!(:org)  { create(:organization, subdomain: "acme") }
  let!(:user) { ActsAsTenant.with_tenant(org) { create(:user) } }

  before { sign_in user }

  def visit_home(params = {})
    get root_url(host: tenant_host(org)), params: params
  end

  it "未出勤: ステータスと出勤ボタンが出る + 未割当バナー（割当ゼロ）" do
    travel_to Time.utc(2026, 6, 1, 1) do
      visit_home

      expect(response.body).to include("未出勤")
      expect(response.body).to include("勤務パターンが割り当てられていません")
    end
  end

  it "有効割当があれば未割当バナーは出ない（対照）" do
    ActsAsTenant.with_tenant(org) do
      create(:user_work_pattern, user:, start_date: Date.new(2026, 1, 1))
    end
    travel_to Time.utc(2026, 6, 1, 1) do
      visit_home

      expect(response.body).not_to include("勤務パターンが割り当てられていません")
    end
  end

  it "出勤中: ステータスが変わる" do
    ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 6, 1),
             clock_in: Time.utc(2026, 6, 1, 0))
    end
    travel_to Time.utc(2026, 6, 1, 9) do
      visit_home

      expect(response.body).to include("出勤中")
    end
  end

  it "退勤済: 注記（打刻変更申請への誘導）が出る" do
    ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 6, 1), status: :clocked_out,
             clock_in: Time.utc(2026, 6, 1, 0), clock_out: Time.utc(2026, 6, 1, 9))
    end
    travel_to Time.utc(2026, 6, 1, 10) do
      visit_home

      expect(response.body).to include("退勤済")
      # 誘導が new への実リンクであること（リンク先が開くことは clock_change_requests_spec で確かめる）
      expect(response.body).to include("時刻の修正は")
      expect(response.body).to include(new_clock_change_request_path)
    end
  end

  it "半休: ホームから出勤と退勤を打刻でき、退勤後は打刻変更申請へ案内する" do
    record = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 6, 1), status: :morning_half, clock_in: nil)
    end
    buttons = -> { Nokogiri::HTML(response.body).css("button").to_h { [ _1.text.strip, _1.key?("disabled") ] } }
    host! tenant_host(org)
    travel_to Time.utc(2026, 6, 1, 4) do
      visit_home
      expect(buttons.call).to include("出勤" => false, "退勤" => true)
      post clock_in_clocking_path
      visit_home
      expect(response.body).to include("出勤中")
      expect(buttons.call).to include("出勤" => true, "退勤" => false)
    end
    travel_to Time.utc(2026, 6, 1, 4, 10) do # セッションの時間切れより前に退勤する
      post clock_out_clocking_path
      visit_home
      expect(response.body).to include("退勤済", new_clock_change_request_path(attendance_record_id: record.id))
      expect(buttons.call).to include("出勤" => true, "退勤" => true)
    end
  end

  it "前日の退勤忘れ: 出勤と退勤の両方を押せて選び方を案内し、出勤後は退勤忘れのバナーに変わる" do
    missed = ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 5, 31), clock_in: Time.utc(2026, 5, 31, 0))
    end
    host! tenant_host(org)
    travel_to Time.utc(2026, 6, 1, 0) do # JST 6/1 09:00
      visit_home
      disabled = Nokogiri::HTML(response.body).css("button").to_h { [ _1.text.strip, _1.key?("disabled") ] }
      expect(disabled).to include("出勤" => false, "退勤" => false)
      expect(response.body).to include("2026年5月31日 の退勤が記録されていません")
      post clock_in_clocking_path
      visit_home
      expect(response.body).not_to include("2026年5月31日 の退勤が記録されていません")
      expect(response.body).to include("2026年5月31日 の退勤記録がありません",
                                       new_clock_change_request_path(attendance_record_id: missed.id))
    end
  end

  it "夜勤で 0 時を過ぎた出勤: どの日の勤務になるかを示し、出勤したら消す" do
    ActsAsTenant.with_tenant(org) do
      night = create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true)
      create(:user_work_pattern, user:, work_pattern: night, start_date: Date.new(2026, 1, 1))
    end
    host! tenant_host(org)
    notice = "いま出勤すると、2026年5月31日 の勤務として記録されます"
    travel_to Time.utc(2026, 5, 31, 15, 30) do # JST 6/1 00:30
      visit_home
      expect(response.body).to include("2026年6月1日", notice)
      post clock_in_clocking_path
      visit_home
      expect(response.body).not_to include(notice)
    end
    expect(AttendanceRecord.unscoped.sole.work_date).to eq(Date.new(2026, 5, 31))
    travel_to(Time.utc(2026, 6, 1, 1)) { visit_home } # JST 6/1 10:00
    expect(response.body).not_to include("いま出勤すると")
  end

  it "退勤忘れ: window 外の取り残し working で警告バナー" do
    ActsAsTenant.with_tenant(org) do
      create(:attendance_record, user:, work_date: Date.new(2026, 5, 29),
             clock_in: Time.utc(2026, 5, 29, 0))
    end
    travel_to Time.utc(2026, 6, 1, 1) do
      visit_home

      expect(response.body).to include("2026年5月29日 の退勤記録がありません")
    end
  end

  describe "?month= パラメータ" do
    it "有効値で当該月・不正値/範囲外は当月へフォールバック" do
      travel_to Time.utc(2026, 6, 1, 1) do
        visit_home(month: "2026-05")
        expect(response.body).to include("2026年5月")

        visit_home(month: "garbage")
        expect(response.body).to include("2026年6月")

        visit_home(month: "1999-01")
        expect(response.body).to include("2026年6月")
      end
    end
  end
end
