# frozen_string_literal: true

module Clockings
  # 勤務パターンが未割当のまま打刻した日へ、その日に有効な割当を写して計算に入れる（SPEC §6.1・人事の操作）。
  # 遅刻・早退は判定しない（late_early_status = unconfirmed）。全件か無か。
  # preview は同じ処理をして巻き戻し、値だけを返す。call は preview の digest と一致するときだけ確定する。
  # 行は締め（古い期から）→ 勤怠（古い日から）の順にロックする（MonthlySummaries::Submit と同じ向き）
  class BackfillPattern
    class NotEligibleError < StandardError; end      # 対象でない日・計算済みの日が混ざる、日付が不正、空の選択
    class StaleError < StandardError; end            # 確認したときと内容が違う
    class CalculationFailedError < StandardError; end

    # 計算済みなら必ず値がある列。Recalculate は条件に合わないと何もせずに返るため、計算後に確かめる
    HOURS_COLUMNS = %i[actual_work_hours legal_overtime_hours deep_night_hours].freeze

    Day = Data.define(:record_id, :work_date, :clock_in, :clock_out, :status, :pattern_id, :pattern_name,
                      :start_time, :end_time, :break_minutes, :flextime, *HOURS_COLUMNS)
    # before = 一度でも提出した期は締めに保存された値、それ以外は現在の記録から計算した値
    # without_closing = 選んだ日の期の締めの行がなく、もう作られない（その期の時間は CSV に出ない）
    PeriodChange = Data.define(:label, :before, :after, :saved, :without_closing) do
      def saved? = saved
      def without_closing? = without_closing
    end
    Result = Data.define(:days, :periods) do
      # 期の合計は入れない。無関係な日の承認で、やり直しになるため
      def digest = Digest::SHA256.hexdigest(days.map(&:to_h).to_json)
    end

    def self.preview(operator:, user:, dates:) = new(operator, user, dates).preview
    def self.call(operator:, user:, dates:, digest:) = new(operator, user, dates).call(digest)

    def initialize(operator, user, dates)
      @operator = operator
      @user = user
      @dates = parse(dates)
    end

    def preview
      in_tenant do
        result = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          result = backfill
          raise ActiveRecord::Rollback
        end
        result
      end
    end

    def call(digest)
      in_tenant do
        checks = {}
        result = ActiveRecord::Base.transaction do
          backfill.tap do |r|
            raise StaleError unless r.digest == digest

            record_histories(r)
            checks = check_following_periods
          end
        end
        # ここから commit 後
        checks.each { |summary, check| MonthlySummaries::NotifyOutdated.call(summary:, check:) if check.newly_marked? }
        notify_user(result)
        result
      end
    end

    private

    # with_tenant は昇格であって境界ではない。入る前に、操作者と対象の組織の一致を独立に確かめる（§3.6）
    def in_tenant(&)
      raise Pundit::NotAuthorizedError, "人事だけが実行できます" unless @operator.hr_admin? && @operator.active?
      raise Pundit::NotAuthorizedError, "別の組織の社員です" unless @operator.organization_id == @user.organization_id

      ActsAsTenant.with_tenant(@user.organization, &)
    end

    def parse(dates)
      parsed = Array(dates).map { Date.iso8601(_1.to_s) }.uniq.sort
      raise NotEligibleError if parsed.empty?

      parsed
    rescue ArgumentError # Date::Error の親。128 文字を超える文字列は Date::Error にならない
      raise NotEligibleError
    end

    def backfill
      @summaries = lock_summaries
      records = BackfillCandidates.scope(@user).where(work_date: @dates).order(:work_date).lock.to_a
      raise NotEligibleError unless records.map(&:work_date) == @dates

      rows = BackfillCandidates.rows(user: @user, records:, summaries: @summaries)
      raise NotEligibleError unless rows.all?(&:eligible?)

      before = affected_periods.index_with { figures_before(_1) }
      @changes = rows.map { |row| [ row.record.dup, calculate(row) ] }
      Result.new(days: rows.map { day(_1) },
                 periods: before.map { |period, values| period_change(period, values) })
    end

    def period_change(period, before)
      PeriodChange.new(label: period.label, before:, after: current_figures(period), saved: submitted_before?(period),
                       without_closing: periods.any? { _1.label == period.label } && closing_never_made?(period))
    end

    # 締めの行を作るのは、前日を含む期を対象にする日次処理（MonthlySummaries::OpenPeriod）だけ。
    # 締め日の翌日のうちは、まだ作られることがある
    def closing_never_made?(period) = !@summaries.key?(period.label) && @user.organization.today > period.submittable_from

    def periods = @periods ||= @dates.map { BackfillCandidates.period_of(@user, _1) }.uniq(&:label)

    # 選んだ日の時間が入る期と、週 40h 超だけが変わり得る次の期
    def affected_periods
      @affected_periods ||= periods.flat_map { [ _1, _1.next ] }.uniq(&:label)
                                   .select { |period| @dates.any? { period.week_window.cover?(_1) } }.sort_by(&:label)
    end

    def lock_summaries
      labels = periods.flat_map { [ _1.label, _1.next.label ] }.uniq
      MonthlyAttendanceSummary.where(user: @user, year_month: labels).order(:year_month).lock.index_by(&:year_month)
    end

    def calculate(row)
      record = row.record
      record.update!(work_pattern_id: row.pattern.id, late_early_status: :unconfirmed)
      # recalculate_safely は例外を握りつぶすので使わない
      Recalculate.call(record:)
      raise CalculationFailedError, record.work_date.to_s if HOURS_COLUMNS.any? { record.public_send(_1).nil? }

      record
    end

    def day(row)
      record = row.record
      zone = ActiveSupport::TimeZone[@user.organization.time_zone]
      window = ScheduledWindow.for(pattern: row.pattern, work_date: record.work_date, zone:)
      Day.new(record_id: record.id, work_date: record.work_date, status: record.status,
              clock_in: record.clock_in.utc.iso8601(6), clock_out: record.clock_out.utc.iso8601(6),
              pattern_id: row.pattern.id, pattern_name: row.pattern.name,
              start_time: window.start_at.strftime("%H:%M"), end_time: window.end_at.strftime("%H:%M"),
              break_minutes: window.break_minutes_for(record.day_part), flextime: row.pattern.flextime?,
              **HOURS_COLUMNS.index_with { record.public_send(_1) })
    end

    def submitted_before?(period) = @summaries[period.label].present? && !@summaries[period.label].aggregating?

    def figures_before(period) = submitted_before?(period) ? @summaries[period.label].payroll_hours : current_figures(period)

    def current_figures(period) = MonthlySummaries::Calculate.call(user: @user, period:).slice(*MonthlyAttendanceSummary::PAYROLL_HOURS)

    # その日の期に締めの行がなければ、再提出による照合が起きない。次の期が締まっていれば、ここで照合する
    def check_following_periods
      orphans = periods.reject { @summaries.key?(_1.label) }.map(&:next)
      orphans.select { |following| @dates.any? { following.week_window.cover?(_1) } }
             .filter_map { @summaries[_1.label] }.select(&:closed?)
             .index_with { MonthlySummaries::CheckOutdated.call(summary: _1) }
    end

    def record_histories(result)
      @changes.zip(result.days) do |(previous, current), day|
        Clockings.record_history(event_type: :pattern_backfilled, organization: @user.organization, user: @user,
                                 actor: @operator, source: current, note: note(day), previous:, current:)
      end
    end

    def note(day)
      saved = @summaries.values.reject(&:aggregating?).select { _1.period.week_window.cover?(day.work_date) }
                        .map { "#{_1.year_month} の締めの保存値: #{_1.payroll_hours_text}" }
      [ "勤務パターン「#{day.pattern_name}」（id #{day.pattern_id}・#{day.start_time}〜#{day.end_time}・休憩 #{day.break_minutes} 分）で計算に入れた",
        "実労働 #{day.actual_work_hours}・時間外 #{day.legal_overtime_hours}・深夜 #{day.deep_night_hours} 時間", "遅刻・早退は未確認",
        ("本人による実行" if @operator.id == @user.id), *saved ].compact.join("。")
    end

    # 通知の失敗で、済んだ実行を失敗に見せない。退職者はログインできないので送らない（人事の画面で示す）
    def notify_user(result)
      return if !@user.active? || @operator.id == @user.id

      Notifier.call(target_user: @user, subject_user: @operator, priority: :informational, source_type: :pattern_backfilled,
                    title: "勤務パターンが未割当だった日を計算に入れました", body: notification_body(result))
    rescue StandardError => e
      Rails.logger.error("[Notifier] producer 通知失敗 source_type=pattern_backfilled user=#{@user.id}: #{e.class}: #{e.message}")
    end

    def notification_body(result)
      days = result.days.map { "#{_1.work_date}（労働時間 #{_1.actual_work_hours} 時間・勤務パターンの休憩 #{_1.break_minutes} 分）" }.join("、")
      "#{@operator.name} さんが次の日を計算に入れました: #{days}。遅刻・早退は判定していません。" \
        "出退勤の時刻が違うときは、その月の締めを提出する前に打刻変更を申請してください（提出後は申請できないので、人事へ申し出てください）。" \
        "休憩や勤務パターンが違うときも、人事へ申し出てください。"
    end
  end
end
