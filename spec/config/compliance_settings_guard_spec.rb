# frozen_string_literal: true

require "rails_helper"

# 法定値の判定と計算が、テナントの設定を読まないこと（鉄則 5・SPEC §4.15）。
# 静的な検査なので、別名を経由した参照は見つけられない。値そのものは legal_limits_spec が確かめる。
# AttendancePeriod が締め日を読むのは対象外（期間の区切りであり、法定値ではない）
RSpec.describe "コンプライアンス判定と組織設定の分離" do
  forbidden = /OrganizationSetting|organization_setting|\.setting\b|overtime_calc_base/

  def code_without_comments(path)
    source = File.binread(path)
    Prism.parse_comments(source).reverse_each { |c| source[c.location.start_offset...c.location.end_offset] = "" }
    source.force_encoding(Encoding::UTF_8)
  end

  [
    "app/**/compliance/**/*.rb",
    "app/calculators/**/*.rb",
    "app/services/monthly_summaries/calculate.rb",
    "app/services/monthly_summaries/period_figures.rb"
  ].each do |pattern|
    it "#{pattern} は組織設定を参照しない" do
      files = Rails.root.glob(pattern)
      expect(files).not_to be_empty # 対象が 0 件のまま緑にしない
      expect(files.select { code_without_comments(_1).match?(forbidden) }).to be_empty
    end
  end
end
