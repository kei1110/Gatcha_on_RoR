# frozen_string_literal: true

require "rails_helper"

# 期間は 2026-03（3/1 が日曜・week_window は 3/1〜3/31）
RSpec.describe MonthlySummaries::Calculate do
  let(:org) { create(:organization) }
  let(:user) { create(:user, organization: org) }
  let(:period) { AttendancePeriod.new(organization: org, year_month: "2026-03") }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { org.setting.update!(closing_day: 31) }

  def worked(day, actual:, legal_ot: 0, **attrs)
    date = Date.new(2026, 3, day)
    create(:attendance_record, :done, user:, work_date: date, clock_in: Time.utc(2026, 3, day, 0),
           actual_work_hours: actual, legal_overtime_hours: legal_ot, scheduled_overtime_hours: 0, deep_night_hours: 0,
           is_late: false, late_minutes: 0, is_early_leave: false, early_leave_minutes: 0, **attrs)
  end

  describe ".call" do
    # 3/1（法定休日・承認済み）10h。3/2〜3/7 は 12h + 9h × 5 = 57h・日次の時間外 4 + 1 × 5 = 9h
    # 週次 = 57 − 40 − 9 = 8h。時間外 = 9 + 8 = 17h
    it "9 列を計算し、締めの行は作らない" do
      create(:company_calendar, date: Date.new(2026, 3, 1), day_type: :legal_holiday)
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: true)
      worked(2, actual: 12, legal_ot: 4, deep_night_hours: 1.5, is_late: true)
      worked(3, actual: 9, legal_ot: 1, is_early_leave: true)
      (4..7).each { worked(_1, actual: 9, legal_ot: 1) }

      result = nil
      expect { result = described_class.call(user:, period:) }.not_to change(MonthlyAttendanceSummary, :count)
      expect(result).to eq(scheduled_work_days: 22, work_days: 7, total_work_hours: 67, total_deep_night_hours: 1.5,
                           holiday_work_hours: 10, total_overtime_hours: 17, overtime_hours_over_60: 0,
                           late_days: 1, early_leave_days: 1)
    end

    it "既にある締めの行を書き換えない" do
      summary = create(:monthly_attendance_summary, user:, year_month: "2026-03", total_work_hours: 99)
      worked(2, actual: 8)
      described_class.call(user:, period:)
      expect(summary.reload.total_work_hours).to eq(99)
    end

    it "返すキーは、サマリの集計列と同じ" do
      expect(described_class.call(user:, period:).keys).to match_array(MonthlyAttendanceSummary::AGGREGATE_COLUMNS)
    end

    # 欠けた日を、黙って「法定休日でない」「勤務日でない」と扱わない
    describe "day_types に欠けた日があるとき" do
      let(:partial) { (Date.new(2026, 3, 1)..Date.new(2026, 3, 31)).index_with { :weekday }.except(Date.new(2026, 3, 2)) }

      it "記録のない日でも、所定日数の計算で失敗する" do
        expect { described_class.call(user:, period:, day_types: partial) }.to raise_error(KeyError)
      end

      it "記録のある日なら、時間外の計算で失敗する" do
        worked(2, actual: 8)
        expect { described_class.new(user:, period:, day_types: partial).total_overtime_hours }.to raise_error(KeyError)
      end
    end
  end

  describe "別の組織の文脈" do
    let(:other) { create(:organization) }

    before { worked(2, actual: 11, legal_ot: 3) }

    it "クラスメソッドは、社員の組織の打刻から計算する" do
      ActsAsTenant.with_tenant(other) do
        expect(described_class.call(user:, period:)).to include(total_work_hours: 11, total_overtime_hours: 3)
        expect(described_class.overtime_hours(user:, period:)).to eq(3)
      end
    end

    it "インスタンスを直接使うと、0 時間を返さずに止まる" do
      calculate = described_class.new(user:, period:)
      ActsAsTenant.with_tenant(other) { expect { calculate.total_overtime_hours }.to raise_error(ArgumentError, /with_tenant/) }
    end
  end

  describe "記録を渡したとき" do
    let!(:record) { worked(2, actual: 11, legal_ot: 3) }

    it "渡された記録だけで計算する。期初の週より前の日は無視する" do
      outside = create(:attendance_record, :done, user:, work_date: Date.new(2026, 2, 27), actual_work_hours: 10,
                       legal_overtime_hours: 2, deep_night_hours: 0)
      worked(3, actual: 12, legal_ot: 4)
      expect(described_class.new(user:, period:, records: [ record, outside ]).total_overtime_hours).to eq(3)
    end

    it "別の組織の文脈では、作るときに止まる" do
      ActsAsTenant.with_tenant(create(:organization)) do
        expect { described_class.new(user:, period:, records: [ record ]) }.to raise_error(ArgumentError, /with_tenant/)
      end
    end

    it "別の社員の記録か、組織の違う記録が混ざっていれば止まる" do
      colleague = create(:user, organization: org)
      expect { described_class.new(user: colleague, period:, records: [ record ]) }.to raise_error(ArgumentError, /別の社員/)
      moved = record.dup.tap { _1.organization_id = create(:organization).id }
      expect { described_class.new(user:, period:, records: [ record, moved ]) }.to raise_error(ArgumentError, /別の社員/)
    end
  end

  describe "holiday_basis" do
    before { create(:company_calendar, date: Date.new(2026, 3, 1), day_type: :legal_holiday) }

    # 3/1（法定休日・申請なし）10h + 3/2〜3/5 各 8h = 42h
    it "申請のない法定休日労働は、approved では時間外、calendar では休日労働に入る" do
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: false)
      (2..5).each { worked(_1, actual: 8) }
      calculate = described_class.new(user:, period:)
      expect(calculate.total_overtime_hours).to eq(2) # 日次 2・週次 42 − 40 − 2 = 0
      expect(calculate.holiday_work_hours).to eq(0)
      expect(calculate.total_overtime_hours(holiday_basis: :calendar)).to eq(0)
      expect(calculate.holiday_work_hours(holiday_basis: :calendar)).to eq(10)
    end

    # 3/1 10h + 3/2〜3/6 各 7h = 45h。3/1 を週に数えると週次 45 − 40 − 2 = 3h
    it "週次の時間外にも同じ基準を使う" do
      worked(1, actual: 10, legal_ot: 2, is_holiday_work: false)
      (2..6).each { worked(_1, actual: 7) }
      calculate = described_class.new(user:, period:)
      expect(calculate.total_overtime_hours).to eq(5)
      expect(calculate.total_overtime_hours(holiday_basis: :calendar)).to eq(0)
    end

    it "法定休日でない日は、休日出勤が承認されていても休日労働にしない" do
      worked(7, actual: 8, is_holiday_work: true)
      calculate = described_class.new(user:, period:)
      expect(described_class::HOLIDAY_BASES.map { calculate.holiday_work_hours(holiday_basis: _1) }).to eq([ 0, 0 ])
    end

    it "知らない基準は受け付けない" do
      worked(2, actual: 8)
      expect { described_class.new(user:, period:).total_overtime_hours(holiday_basis: :other) }.to raise_error(ArgumentError)
    end
  end
end
