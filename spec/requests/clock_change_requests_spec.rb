# frozen_string_literal: true

require "rails_helper"

RSpec.describe "ClockChangeRequests", type: :request do
  let!(:org) { create(:organization, subdomain: "acme") }
  let!(:boss) { ActsAsTenant.with_tenant(org) { create(:user, :manager_role) } }
  let!(:user) { ActsAsTenant.with_tenant(org) { create(:user, manager: boss) } }
  let!(:record) do
    ActsAsTenant.with_tenant(org) do
      create(:attendance_record, :done, user:, work_date: Date.new(2026, 6, 1),
             clock_in: Time.utc(2026, 6, 1, 1), clock_out: Time.utc(2026, 6, 1, 9))
    end
  end

  before { sign_in user }

  describe "GET new" do
    it "自分の記録には新規申請フォームを表示" do
      get new_clock_change_request_url(host: tenant_host(org), attendance_record_id: record.id)
      expect(response).to have_http_status(:ok)
    end

    it "他人の記録は 404" do
      other = ActsAsTenant.with_tenant(org) { create(:user) }
      others_record = ActsAsTenant.with_tenant(org) { create(:attendance_record, :done, user: other) }
      get new_clock_change_request_url(host: tenant_host(org), attendance_record_id: others_record.id)
      expect(response).to have_http_status(:not_found)
    end
  end

  # リンクの有無だけを見る spec では「リンク先が 404」を検出できないため、リンクを実際にたどる
  describe "画面のリンクから申請まで" do
    let!(:open_record) do
      ActsAsTenant.with_tenant(org) do
        create(:attendance_record, user:, work_date: Date.new(2026, 5, 29), clock_in: Time.utc(2026, 5, 29, 0))
      end
    end

    def visit(path) = get("http://#{tenant_host(org)}#{path}")
    def links(prefix) = Nokogiri::HTML(response.body).css("a[href^='#{prefix}']").map { _1["href"] }

    around { |ex| travel_to(Time.utc(2026, 6, 1, 10)) { ex.run } }

    it "申請一覧 → 対象日の選択 → 退勤忘れの申請 → 承認で、退勤済みになる" do
      visit clock_change_requests_path
      visit links(new_clock_change_request_path).sole
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("2026-05-29").and include("退勤 未入力").and include("2026-06-01")

      visit links("#{new_clock_change_request_path}?attendance_record_id=#{open_record.id}").sole
      expect(response).to have_http_status(:ok)
      selected = Nokogiri::HTML(response.body).at_css("select[name='clock_change_request[change_type]'] option[selected]")
      expect(selected["value"]).to eq("clock_out")

      post clock_change_requests_url(host: tenant_host(org)),
           params: { clock_change_request: { attendance_record_id: open_record.id, change_type: "clock_out",
                                             new_clock_out: "2026-05-29T18:00", reason: "打刻忘れ" } }
      expect(response).to redirect_to(clock_change_requests_url(host: tenant_host(org)))

      sign_in boss
      visit approval_assignments_path
      expect(response.body).to include("退勤 未入力 → 18:00")
      assignment = ActsAsTenant.with_tenant(org) { ApprovalAssignment.sole }
      patch approve_approval_assignment_url(assignment, host: tenant_host(org))
      expect(ActsAsTenant.with_tenant(org) { open_record.reload })
        .to have_attributes(status: "clocked_out", clock_out: Time.utc(2026, 5, 29, 9))

      # 撤回申請 → 撤回承認で、退勤未入力へ戻る
      ccr = ActsAsTenant.with_tenant(org) { ClockChangeRequest.sole }
      sign_in user
      patch request_withdrawal_clock_change_request_url(ccr, host: tenant_host(org)),
            params: { clock_change_request: { withdrawal_reason: "誤申請" } }
      withdrawal = ActsAsTenant.with_tenant(org) { ApprovalAssignment.find_by!(purpose: :withdrawal) }
      sign_in boss
      patch approve_approval_assignment_url(withdrawal, host: tenant_host(org))
      expect(ActsAsTenant.with_tenant(org) { ccr.reload }).to be_withdrawn
      expect(ActsAsTenant.with_tenant(org) { open_record.reload })
        .to have_attributes(status: "working", clock_out: nil)
    end

    it "ホームの退勤済みの注記と退勤忘れのバナーから、その日の申請画面が開く" do
      visit root_path
      expect(links(new_clock_change_request_path)).to contain_exactly(
        new_clock_change_request_path(attendance_record_id: record.id),
        new_clock_change_request_path(attendance_record_id: open_record.id)
      )
      links(new_clock_change_request_path).each do |path|
        visit path
        expect(response).to have_http_status(:ok)
      end
    end

    it "前日の退勤忘れは、先に打刻を済ませてから申請する順序を案内する" do
      yesterday = ActsAsTenant.with_tenant(org) do
        record.destroy!
        create(:attendance_record, user:, work_date: Date.new(2026, 5, 31), clock_in: Time.utc(2026, 5, 31, 0))
      end
      order = "先にホームで退勤と出勤を打刻してください"
      caution = "ホームの「退勤」は押さないでください"
      # 出勤を許す時刻を過ぎたら、申請のあとに退勤を打たないよう注意する（打つと申請と食い違う）
      visit new_clock_change_request_path(attendance_record_id: yesterday.id)
      invite = "今日の勤務を始めるときは「出勤」を押してください"
      expect(response.body).to include(caution, invite)
      expect(response.body).not_to include(order)
      # 当日が全休なら出勤は打てないので、出勤は案内しない
      leave = ActsAsTenant.with_tenant(org) { create(:attendance_record, user:, work_date: org.today, status: :on_leave, clock_in: nil) }
      visit new_clock_change_request_path(attendance_record_id: yesterday.id)
      expect(response.body).to include(caution)
      expect(response.body).not_to include(invite)
      ActsAsTenant.with_tenant(org) { leave.destroy! }
      # まだ勤務中とみなす間は、先に退勤を打つ順序と、出勤できるようになる時刻を示す
      ActsAsTenant.with_tenant(org) { yesterday.update!(clock_in: 15.hours.ago) }
      visit new_clock_change_request_path(attendance_record_id: yesterday.id)
      expect(response.body).to include(order, 1.hour.from_now.in_time_zone(org.time_zone).strftime("%-m月%-d日 %-H:%M"))
      expect(response.body).not_to include(caution)
      ActsAsTenant.with_tenant(org) { yesterday.update!(status: :morning_half) } # 半休の日も同じ
      visit new_clock_change_request_path(attendance_record_id: yesterday.id)
      expect(response.body).to include(order)
      expect(response.body).not_to include(caution)
      # もう退勤を打てない古い記録には、どちらも出さない
      visit new_clock_change_request_path(attendance_record_id: open_record.id)
      expect(response.body).not_to include(order)
      expect(response.body).not_to include(caution)
    end

    it "選択画面は、他人の記録・打刻のない日・古い退勤済みを出さず、退勤忘れは古くても出す" do
      ids = ActsAsTenant.with_tenant(org) do
        others = create(:attendance_record, user: create(:user), work_date: Date.new(2026, 5, 28))
        absent = create(:attendance_record, user:, status: :absent, absence_reason: :illness, clock_in: nil,
                                            work_date: Date.new(2026, 5, 27))
        old_done = create(:attendance_record, :done, user:, work_date: Date.new(2026, 1, 5))
        old_open = create(:attendance_record, user:, work_date: Date.new(2026, 1, 6))
        { hidden: [ others, absent, old_done ].map(&:id), shown: [ old_open, open_record, record ].map(&:id) }
      end
      visit new_clock_change_request_path
      shown = links(new_clock_change_request_path).map { _1[/\d+\z/].to_i }
      expect(shown).to match_array(ids[:shown])
    end
  end

  describe "GET index" do
    it "新規申請リンクが出る（new への動線・LR/HWR と対称）" do
      get clock_change_requests_url(host: tenant_host(org))
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(new_clock_change_request_path)
      expect(response.body).to include("新規申請")
    end
  end

  describe "POST create" do
    it "申請を作成し original_* をサーバ snapshot（client 値を無視）" do
      expect {
        post clock_change_requests_url(host: tenant_host(org)),
             params: { clock_change_request: { attendance_record_id: record.id, change_type: "clock_in",
                                               new_clock_in: "2026-06-01T09:00", reason: "修正",
                                               original_clock_in: "1999-01-01T00:00" } }
      }.to change { ActsAsTenant.with_tenant(org) { ClockChangeRequest.count } }.by(1)
      ccr = ActsAsTenant.with_tenant(org) { ClockChangeRequest.last }
      expect(ccr.original_clock_in).to eq(record.clock_in)   # client の 1999 を無視
      expect(ccr.new_clock_in.in_time_zone(org.time_zone).strftime("%H:%M")).to eq("09:00")  # 組織 TZ parse
    end
  end

  describe "PATCH cancel" do
    it "本人申請を取り消す" do
      ccr = ActsAsTenant.with_tenant(org) do
        ClockChangeRequests::Create.call(requester: user, attendance_record: record, change_type: "clock_in",
                                         new_clock_in: Time.utc(2026, 6, 1, 0), new_clock_out: nil, reason: "x")
      end
      patch cancel_clock_change_request_url(ccr, host: tenant_host(org))
      ActsAsTenant.with_tenant(org) { expect(ccr.reload.approval_status).to eq("canceled") }
    end
  end
end
