# frozen_string_literal: true

module MonthlySummaries
  # 締め確定（SPEC §6.6・3-2 設計 §1.3）。submitted → finalized。
  # 確定の唯一経路（単一・一括 BulkFinalizeJob の両方がここを通る・divergence 防止）。
  # D7: 集計値を書き換えない（保存する Aggregate.call は呼ばない）。
  # 締めた値が現在の勤怠と違えば、印を付けて確定を拒む（前の期が差戻し中で、まだ再提出されていない場合など）。
  class Finalize
    class OutdatedError < StandardError; end

    def self.call(summary:) = new(summary:).call

    def initialize(summary:)
      @summary = summary
    end

    def call
      check = @summary.with_lock do
        result = CheckOutdated.call(summary: @summary) if @summary.submitted?
        @summary.finalize! unless result&.outdated?
        result
      end
      return @summary unless check&.outdated?

      # 印を残すため、ロックの外（commit 後）で知らせる
      NotifyOutdated.call(summary: @summary, check:) if check.newly_marked?
      raise OutdatedError
    end
  end
end
