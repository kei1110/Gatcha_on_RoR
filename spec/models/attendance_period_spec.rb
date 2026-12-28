# frozen_string_literal: true

require "rails_helper"

RSpec.describe AttendancePeriod do
  let(:org) { create(:organization) } # fiscal_year_end_month は既定 3

  def period(year_month) = described_class.new(organization: org, year_month:)

  describe "#range（closing_day 尊重）" do
    it "closing_day=31（月末）は暦月に一致" do
      org.setting.update!(closing_day: 31)
      expect(period("2026-03").range).to eq(Date.new(2026, 3, 1)..Date.new(2026, 3, 31))
    end

    it "closing_day=31 は短い月で末日にクランプ（2 月・非うるう/うるう）" do
      org.setting.update!(closing_day: 31)
      expect(period("2026-02").range).to eq(Date.new(2026, 2, 1)..Date.new(2026, 2, 28))
      expect(period("2024-02").range).to eq(Date.new(2024, 2, 1)..Date.new(2024, 2, 29))
    end

    it "closing_day=25 は前月26日〜当月25日" do
      org.setting.update!(closing_day: 25)
      expect(period("2026-03").range).to eq(Date.new(2026, 2, 26)..Date.new(2026, 3, 25))
    end

    it "closing_day=30 は前月末がクランプされても start は連続する" do
      org.setting.update!(closing_day: 30)
      # 前ラベル月 Feb の period_end=2/28(クランプ) → start=3/1、当月 period_end=3/30
      expect(period("2026-03").range).to eq(Date.new(2026, 3, 1)..Date.new(2026, 3, 30))
    end
  end

  describe "#week_window" do
    it "range.first を含む週の日曜から range.last まで" do
      org.setting.update!(closing_day: 31)
      # 2026-03-01 は日曜ゆえ window_start == range.first
      expect(period("2026-03").week_window).to eq(Date.new(2026, 3, 1)..Date.new(2026, 3, 31))
    end

    it "range.first が週中なら前へ遡る（closing_day=25・2/26=木）" do
      org.setting.update!(closing_day: 25)
      # 2026-02-26 は木曜 → 直前日曜 2/22
      expect(period("2026-03").week_window).to eq(Date.new(2026, 2, 22)..Date.new(2026, 3, 25))
    end
  end

  describe "#ended?（組織の今日が締め日を過ぎたか）" do
    before { org.setting.update!(closing_day: 25) }

    it "締め日の当日はまだ終わっていない・翌日から終わっている（組織の時刻で判定）" do
      # 日本時間 3/25 23:59 と 3/26 0:00。UTC ではどちらも 3/25
      travel_to(Time.utc(2026, 3, 25, 14, 59)) { expect(period("2026-03")).not_to be_ended }
      travel_to(Time.utc(2026, 3, 25, 15, 0)) { expect(period("2026-03")).to be_ended }
    end
  end

  describe "#prev / #next（連続性＝全日が一意に 1 期間へ）" do
    it "prev.range.last + 1 == range.first・range.last + 1 == next.range.first" do
      org.setting.update!(closing_day: 25)
      p = period("2026-03")
      expect(p.prev.range.last + 1).to eq(p.range.first)
      expect(p.range.last + 1).to eq(p.next.range.first)
    end
  end

  describe "#fiscal_year（締め日基準・末日アンカー）" do
    it "fiscal_year_end_month=3 で 3 月締めは前年度、4 月締めは当年度" do
      org.setting.update!(closing_day: 31)
      expect(period("2026-03").fiscal_year).to eq("2025")
      expect(period("2026-04").fiscal_year).to eq("2026")
    end
  end

  describe ".containing（逆写像・3-2 設計 §2.1）" do
    let(:org) { create(:organization) }

    context "closing_day = 31（月末締め）" do
      before { org.setting.update!(closing_day: 31) }

      it "月内の任意日は同暦月期を返す（下限は常に満たす）" do
        period = described_class.containing(organization: org, date: Date.new(2026, 3, 31))
        expect(period.label).to eq("2026-03")
      end

      it "月初日も同暦月期" do
        period = described_class.containing(organization: org, date: Date.new(2026, 3, 1))
        expect(period.label).to eq("2026-03")
      end
    end

    context "closing_day = 20" do
      before { org.setting.update!(closing_day: 20) }

      it "期末日（3/20）は当期（2026-03）" do
        period = described_class.containing(organization: org, date: Date.new(2026, 3, 20))
        expect(period.label).to eq("2026-03")
      end

      it "期末日+1（3/21）は翌期（2026-04）" do
        period = described_class.containing(organization: org, date: Date.new(2026, 3, 21))
        expect(period.label).to eq("2026-04")
      end

      it "年跨ぎ（12/25 → 翌年 1 月期）" do
        period = described_class.containing(organization: org, date: Date.new(2026, 12, 25))
        expect(period.label).to eq("2027-01")
      end
    end
  end

  describe "不正 year_month（厳格 YYYY-MM・MonthlyAttendanceSummary 検証と同一・P3 回帰）" do
    it "月が範囲外なら ArgumentError" do
      expect { period("2026-13") }.to raise_error(ArgumentError)
      expect { period("2026-00") }.to raise_error(ArgumentError)
    end

    it "1 桁月は ArgumentError（strptime は '2026-3' を黙認するため値オブジェクトで弾く）" do
      expect { period("2026-3") }.to raise_error(ArgumentError)
    end

    it "末尾ゴミ付きは ArgumentError（strptime は '2026-03foo' を 03-01 と解釈するため弾く）" do
      expect { period("2026-03foo") }.to raise_error(ArgumentError)
    end
  end
end
