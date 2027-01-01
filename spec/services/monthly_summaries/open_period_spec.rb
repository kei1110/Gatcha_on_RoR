# frozen_string_literal: true

require "rails_helper"

RSpec.describe MonthlySummaries::OpenPeriod, type: :model do
  let(:org) { create(:organization) }

  def open(date) = ActsAsTenant.with_tenant(org) { described_class.call(date:) }
  def rows = ActsAsTenant.with_tenant(org) { MonthlyAttendanceSummary.order(:user_id, :year_month).to_a }

  it "在籍者全員に、日付を含む締め期間の集計中の行を作る（打刻が無くても作る）" do
    users = ActsAsTenant.with_tenant(org) { create_list(:user, 2) }
    open(Date.new(2026, 3, 10))
    expect(rows.map(&:user_id)).to match_array(users.map(&:id))
    expect(rows).to all(be_aggregating.and(have_attributes(year_month: "2026-03", organization_id: org.id)))
  end

  it "締め日の翌日からは次の期間の行を作る" do
    ActsAsTenant.with_tenant(org) do
      create(:user)
      org.setting.update!(closing_day: 20)
    end
    open(Date.new(2026, 3, 20))
    open(Date.new(2026, 3, 21))
    expect(rows.map(&:year_month)).to eq(%w[2026-03 2026-04])
  end

  it "既にある行は、状態も集計値も変えない" do
    summary = ActsAsTenant.with_tenant(org) do
      create(:monthly_attendance_summary, user: create(:user), year_month: "2026-03",
                                          status: :finalized, total_work_hours: 160)
    end
    expect { 2.times { open(Date.new(2026, 3, 31)) } }.not_to(change { summary.reload.attributes })
    expect(rows.size).to eq(1)
  end

  it "当期に勤怠のない退職者と、他テナントの社員には作らない" do
    active = ActsAsTenant.with_tenant(org) do
      retired = create(:user, active: false)
      create(:attendance_record, :done, user: retired, work_date: Date.new(2026, 2, 28))
      create(:user)
    end
    ActsAsTenant.with_tenant(create(:organization)) do
      create(:attendance_record, :done, user: create(:user), work_date: Date.new(2026, 3, 1))
    end
    open(Date.new(2026, 3, 10))
    expect(ActsAsTenant.without_tenant { MonthlyAttendanceSummary.pluck(:user_id) }).to eq([ active.id ])
  end

  it "当期に勤怠のある退職者には作る" do
    retired = ActsAsTenant.with_tenant(org) { create(:user, active: false) }
    ActsAsTenant.with_tenant(org) { create(:attendance_record, :done, user: retired, work_date: Date.new(2026, 3, 1)) }
    open(Date.new(2026, 3, 1))
    expect(rows.map(&:user_id)).to eq([ retired.id ])
  end

  # 7/26（日）〜31（金）は 8/1（土）の週。この週の週 40h 超は 8 月に付くので、8 月の行がないと消える（SPEC §6.4・#33）
  context "期初の週のうち前の期の側だけで働いた退職者" do
    def retiree(days, organization: org, active: false, **attrs)
      ActsAsTenant.with_tenant(organization) do
        create(:user, active:).tap do |user|
          days.each { create(:attendance_record, :done, user:, work_date: Date.parse(_1), **attrs) }
        end
      end
    end

    def days(from, count) = Array.new(count) { (Date.parse(from) + _1).to_s }

    it "6 日出勤していれば、翌期の行を作る" do
      user = retiree(days("2026-07-26", 6))
      open(Date.new(2026, 8, 1))
      expect(rows.map { [ _1.user_id, _1.year_month, _1.status ] }).to eq([ [ user.id, "2026-08", "aggregating" ] ])
    end

    it "無効化が遅れても、翌期の間なら作る" do
      user = retiree(days("2026-07-26", 6))
      open(Date.new(2026, 8, 31))
      expect(rows.map(&:user_id)).to eq([ user.id ])
    end

    it "5 日なら、週 40h を超えないので作らない" do
      retiree(days("2026-07-27", 5))
      open(Date.new(2026, 8, 1))
      expect(rows).to be_empty
    end

    it "期初の週より前の日は数えない" do
      retiree(days("2026-07-25", 6))
      open(Date.new(2026, 8, 1))
      expect(rows).to be_empty
    end

    it "計算されていない日も数える（あとから計算に入ることがある）" do
      user = retiree(days("2026-07-26", 5))
      ActsAsTenant.with_tenant(org) { create(:attendance_record, user:, work_date: Date.new(2026, 7, 31), clock_in: Time.utc(2026, 7, 31, 0), status: :working) }
      open(Date.new(2026, 8, 1))
      expect(rows.map(&:user_id)).to eq([ user.id ])
    end

    it "出勤のあとで全休になった日も数える（休暇を撤回すると、時間が戻る）" do
      user = retiree(days("2026-07-26", 5))
      ActsAsTenant.with_tenant(org) { create(:attendance_record, user:, work_date: Date.new(2026, 7, 31), clock_in: Time.utc(2026, 7, 31, 0), status: :on_leave) }
      open(Date.new(2026, 8, 1))
      expect(rows.map(&:user_id)).to eq([ user.id ])
    end

    it "出勤の打刻がない日は数えない" do
      user = retiree(days("2026-07-26", 5))
      ActsAsTenant.with_tenant(org) { create(:attendance_record, user:, work_date: Date.new(2026, 7, 31), clock_in: nil, status: :on_leave) }
      open(Date.new(2026, 8, 1))
      expect(rows).to be_empty
    end

    it "期初が日曜なら、前の期の週は対象にしない" do
      retiree(days("2026-10-25", 7)) # 11/1 は日曜
      open(Date.new(2026, 11, 1))
      expect(rows).to be_empty
    end

    it "締め日が月末でなくても、期初の週で数える" do
      ActsAsTenant.with_tenant(org) { org.setting.update!(closing_day: 20) }
      user = retiree(days("2026-11-15", 6)) # 11/20 は金曜
      open(Date.new(2026, 11, 21))
      expect(rows.map { [ _1.user_id, _1.year_month ] }).to eq([ [ user.id, "2026-12" ] ])
    end

    it "既にある行は変えず、ほかの組織の社員には作らない" do
      user = retiree(days("2026-07-26", 6))
      retiree(days("2026-07-26", 6), organization: create(:organization))
      summary = ActsAsTenant.with_tenant(org) { create(:monthly_attendance_summary, user:, year_month: "2026-08", status: :finalized, total_overtime_hours: 8) }
      expect { open(Date.new(2026, 8, 1)) }.not_to(change { summary.reload.attributes })
      expect(ActsAsTenant.without_tenant { MonthlyAttendanceSummary.pluck(:user_id) }).to eq([ user.id ])
    end
  end

  it "テナント未設定なら fail-closed で落ちる" do
    ActsAsTenant.without_tenant do
      ActsAsTenant.current_tenant = nil
      expect { described_class.call(date: Date.new(2026, 3, 10)) }.to raise_error(ActsAsTenant::Errors::NoTenantSet)
    end
  end
end
