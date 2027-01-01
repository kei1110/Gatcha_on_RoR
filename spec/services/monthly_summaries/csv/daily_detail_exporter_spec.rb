# frozen_string_literal: true

require "rails_helper"

RSpec.describe MonthlySummaries::Csv::DailyDetailExporter do
  let(:org) { create(:organization) }
  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  let(:user) { create(:user) }

  def csv(records, day_types: records.to_h { [ _1.work_date, :weekday ] }) = described_class.call(records: records, time_zone: "Tokyo", day_types:).to_a.join

  it "BOM + ヘッダ行で始まる" do
    expect(csv([])).to start_with("﻿日付,出勤,退勤,")
  end

  it "出勤日: 日付/時刻(組織TZ)/実労働/残業/深夜/遅刻早退/状態" do
    rec = create(:attendance_record, user:, work_date: Date.new(2026, 3, 5), status: :clocked_out,
                 clock_in: Time.utc(2026, 3, 5, 0), clock_out: Time.utc(2026, 3, 5, 9),
                 actual_work_hours: BigDecimal("8.0"), legal_overtime_hours: BigDecimal("0.0"),
                 scheduled_overtime_hours: 0, deep_night_hours: BigDecimal("0.0"),
                 is_late: true, late_minutes: 15, is_early_leave: false, early_leave_minutes: 0)
    row = csv([ rec ]).split("\r\n").last
    expect(row).to eq("2026-03-05,09:00,18:00,8.0,0.0,0.0,15,0,退勤済,自動判定,")
  end

  it "全休日: 計算 8 列 NULL は空セル・状態は全休" do
    rec = create(:attendance_record, user:, work_date: Date.new(2026, 3, 6), status: :on_leave, clock_in: nil)
    row = csv([ rec ]).split("\r\n").last
    expect(row).to eq("2026-03-06,,,,,,,,全休,,")
  end

  it "確定した欠勤日の「状態」列に「欠勤」を出力する（i18n 欠落で Translation missing を出さない）" do
    rec = create(:attendance_record, user:, work_date: Date.new(2026, 5, 1), status: :absent,
                 absence_reason: :unauthorized, clock_in: nil)
    row = csv([ rec ]).split("\r\n").last
    expect(row).to include("欠勤")
    expect(row).not_to include("Translation missing")
  end

  # 設計書 2027-01-01-late-early-confirmation-design.md §5 の事例 1〜8。時刻は JST・2026-03-05 は木曜
  describe "所定労働時間の列" do
    let(:pattern) { create(:work_pattern) }
    let(:date) { Date.new(2026, 3, 5) }

    def punch(from, to, work_pattern: pattern, status: :clocked_out, **attrs)
      zone = ActiveSupport::TimeZone["Tokyo"]
      create(:attendance_record, user:, work_date: date, status:, work_pattern:,
             clock_in: zone.parse("#{date} #{from}"), clock_out: zone.parse("#{date} #{to}"), **attrs)
        .tap { Clockings::Recalculate.call(record: _1) }
    end

    # [実労働, 遅刻分, 早退分, 所定]
    def figures(record, **) = CSV.parse_line(csv([ record ], **).split("\r\n").last).values_at(3, 6, 7, 10)

    it "見出しの末尾に足す" do
      expect(csv([]).split("\r\n").first).to end_with("遅刻早退の確認,所定労働時間（時間）")
    end

    {
      "遅く始めて遅く終えた日は、実労働と差がない（#1）" => [ "10:00", "19:00", :clocked_out, %w[8.0 60 0 8.0] ],
      "早く始めて早く終えた日も同じ（#2）" => [ "08:00", "17:00", :clocked_out, %w[8.0 0 60 8.0] ],
      "足りないのは早退分より少ない（#3）" => [ "07:00", "15:00", :clocked_out, %w[7.0 0 180 8.0] ],
      "午後半休は 1 日の半分（#4）" => [ "09:30", "15:00", :afternoon_half, %w[5.0 30 0 4.0] ],
      "午前半休も 1 日の半分（#5b）" => [ "14:00", "18:00", :morning_half, %w[3.5 0 0 4.0] ],
      "休憩を取らずに短く働いた日も、所定の休憩を引いた値になる（#5c）" => [ "13:00", "18:00", :clocked_out, %w[4.0 240 0 8.0] ],
      "残業した日（#6）" => [ "09:00", "20:00", :clocked_out, %w[10.0 0 0 8.0] ]
    }.each do |name, (from, to, status, expected)|
      it(name) { expect(figures(punch(from, to, status:))).to eq(expected) }
    end

    it "遅刻・早退が未確認の日にも所定を出す（#5・#5a）" do
      short = create(:work_pattern, end_time: "17:00", standard_work_hours: 7)
      expect(figures(punch("09:00", "18:00", work_pattern: short, late_early_status: :unconfirmed))).to eq([ "8.0", nil, nil, "7.0" ])
      record = punch("13:00", "18:00", late_early_status: :unconfirmed, user: create(:user))
      expect(figures(record)).to eq([ "4.0", nil, nil, "8.0" ])
    end

    it "登録された値をそのまま出し、半休の端数は 2 桁に丸める" do
      odd = create(:work_pattern, standard_work_hours: BigDecimal("7.75"))
      expect(figures(punch("09:00", "12:00", work_pattern: odd, status: :afternoon_half)).last).to eq("3.88")
    end

    it "平日でない日は空欄（#7）" do
      record = punch("10:00", "19:00")
      CompanyCalendarResolver::HOLIDAY_DAY_TYPES.each do |type|
        expect(figures(record, day_types: { date => type })).to eq([ "8.0", "60", "0", nil ])
      end
    end

    it "日の区分が渡されていなければ、平日とみなさず止める" do
      record = punch("09:00", "18:00")
      expect { csv([ record ], day_types: {}) }.to raise_error(KeyError)
    end

    it "休日出勤の日・フレックスの日・勤務パターンのない日は空欄" do
      flex = create(:work_pattern, flextime: true, core_time_start: "10:00", core_time_end: "15:00")
      record = punch("09:00", "18:00", is_holiday_work: true)
      expect(figures(record).last).to be_nil
      record.update!(is_holiday_work: false)
      expect(figures(record).last).to eq("8.0")
      record.update!(work_pattern: flex)
      expect(figures(record).last).to be_nil
      record.update!(work_pattern: nil)
      expect(figures(record).last).to be_nil
    end

    it "計算していない日は空欄" do
      record = create(:attendance_record, :done, user:, work_date: date, work_pattern: pattern)
      expect(figures(record)).to eq([ nil, nil, nil, nil ])
    end

    it "計算後に全休になった日は、遅刻分・早退分も空欄にし、実労働は残す（#8）" do
      record = punch("10:00", "19:00")
      record.update!(status: :on_leave, leave_type: create(:leave_type))
      expect(figures(record)).to eq([ "8.0", nil, nil, nil ])
    end
  end
end
