# frozen_string_literal: true

require "rails_helper"

RSpec.describe MonthlySummaries::Submit, type: :model do
  let(:user) { create(:user) }
  let(:period) { AttendancePeriod.new(organization: user.organization, year_month: "2026-05") }

  it "summary 行が無くても初回提出で lazy 生成し submitted にする" do
    summary = described_class.call(user:, period:)
    expect(summary).to be_persisted
    expect(summary).to be_submitted
    expect(summary.year_month).to eq("2026-05")
  end

  it "deferred からの再提出も submitted にする" do
    create(:monthly_attendance_summary, user:, year_month: "2026-05", status: :deferred, deferral_reason: "x")
    summary = described_class.call(user:, period:)
    expect(summary).to be_submitted
  end

  it "締め日を過ぎるまでは提出できず、行も作らない" do
    travel_to(Time.utc(2026, 5, 31, 14, 59)) do # 日本時間 5/31 23:59
      expect(MonthlySummaries::Aggregate).not_to receive(:call)
      expect { described_class.call(user:, period:) }.to raise_error(described_class::PeriodNotEndedError)
      expect(MonthlyAttendanceSummary.count).to eq(0)
    end
  end

  it "締め日の夜勤が終わるまでは提出できない（0 時を過ぎた出勤は締め日の勤務になり、提出後だと集計から漏れる）" do
    night = create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true)
    create(:user_work_pattern, user:, work_pattern: night, start_date: Date.new(2026, 1, 1))
    travel_to(Time.utc(2026, 5, 31, 21, 59)) do # 日本時間 6/1 6:59
      expect { described_class.call(user:, period:) }.to raise_error(described_class::ShiftNotEndedError)
      expect(MonthlyAttendanceSummary.count).to eq(0)
    end
    travel_to(Time.utc(2026, 5, 31, 22)) { expect(described_class.call(user:, period:)).to be_submitted }
  end

  it "差戻された締めも、締め日を過ぎるまでは再提出できない" do
    summary = create(:monthly_attendance_summary, user:, year_month: "2026-05", status: :deferred, deferral_reason: "x")
    travel_to(Time.utc(2026, 5, 20)) do
      expect { described_class.call(user:, period:) }.to raise_error(described_class::PeriodNotEndedError)
    end
    expect(summary.reload).to be_deferred
  end

  it "締め日の翌日から提出できる" do
    travel_to(Time.utc(2026, 5, 31, 15, 0)) do # 日本時間 6/1 0:00
      expect(described_class.call(user:, period:)).to be_submitted
    end
  end

  it "in-flight 申請があれば ConflictError（fail-closed）" do
    create(:leave_request, requester: user, start_date: Date.new(2026, 5, 10),
           end_date: Date.new(2026, 5, 10), days_requested: 1) # applying
    expect { described_class.call(user:, period:) }.to raise_error(Approvals::ConflictError)
  end

  it "in-flight 検出時は Aggregate を呼ばない（再集計前に fail-closed）" do
    create(:leave_request, requester: user, start_date: Date.new(2026, 5, 10),
           end_date: Date.new(2026, 5, 10), days_requested: 1)
    expect(MonthlySummaries::Aggregate).not_to receive(:call)
    expect { described_class.call(user:, period:) }.to raise_error(Approvals::ConflictError)
  end

  it "Aggregate を 1 回呼び、その返り値に submit! する（順序・同一インスタンス）" do
    summary = create(:monthly_attendance_summary, user:, year_month: "2026-05")
    expect(MonthlySummaries::Aggregate).to receive(:call).with(user:, period:).once.and_return(summary)
    result = described_class.call(user:, period:)
    expect(result).to eq(summary)
    expect(result).to be_submitted
  end
end
