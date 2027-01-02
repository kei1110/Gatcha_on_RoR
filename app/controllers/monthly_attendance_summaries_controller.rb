# frozen_string_literal: true

# 月次締め（SPEC §6.6・3-2 設計 §4.2）。本人=提出、上長/hr_admin=確定/差戻し。
class MonthlyAttendanceSummariesController < ApplicationController
  before_action :set_summary, only: %i[show submit finalize defer detail_csv]

  def index
    authorize MonthlyAttendanceSummary
    @summaries = policy_scope(MonthlyAttendanceSummary).includes(:user, organization: :organization_setting).order(year_month: :desc, user_id: :asc)
    @unsettled_ids = unsettled(@summaries, previous_rows: @summaries).to_set(&:id)
    closed = @summaries.select(&:closed?)
    @uncounted_dates = uncounted_dates(closed)
    @previous_gaps = MonthlySummaries::PreviousPeriodGaps.call(summaries: closed)
  end

  def show
    authorize @summary
    @period = AttendancePeriod.new(organization: current_tenant, year_month: @summary.year_month)
    @pending = MonthlySummaries::PendingRequests.new(user: @summary.user, period: @period)
    @current_overtime_hours = @summary.current_overtime_hours if @summary.closed? && @summary.recalculation_needed?
    @outdated = @current_overtime_hours.present? && @current_overtime_hours != @summary.total_overtime_hours
    @previous = policy_scope(MonthlyAttendanceSummary).find_by(user_id: @summary.user_id, year_month: @period.prev.label)
    @uncounted = @summary.user.attendance_records.uncounted.where(work_date: @period.range).order(:work_date).to_a
    @previous_gaps = previous_gaps(@summary)
    @backfilled_dates = @summary.user.attendance_records.backfilled.where(work_date: @period.week_window).order(:work_date).pluck(:work_date)
    # 社員詳細の一覧に並ぶ日があるときだけ、リンクを出す（計算後に全休になった日などは並ばない）
    @late_early_days_listed = current_user.hr_admin? && @backfilled_dates.any? &&
                              %i[undecided waived].any? { Clockings::SettleLateEarly.public_send(_1, @summary.user).exists? }
    @previous_backfilled_dates = @backfilled_dates.reject { @period.range.cover?(_1) }
    @retiree_notes = retiree_notes([ @summary ], @period).fetch(@summary, [])
    @open_record = MonthlySummaries::Submit.open_record(user: @summary.user, period: @period)
    # 差戻し中は、提出できない上長にも見せる。まだ退勤を打てる日は、提出する人には下の案内で別に示す
    @uncounted -= [ @open_record ] if @summary.deferred? && policy(@summary).submit?
  end

  def submit
    authorize @summary, :submit?
    period = AttendancePeriod.new(organization: current_tenant, year_month: @summary.year_month)
    MonthlySummaries::Submit.call(user: @summary.user, period:)
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, notice: "締めを提出しました"
  rescue MonthlySummaries::Submit::PeriodNotEndedError
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other,
                alert: "締め期間が終わっていません。#{period.submittable_from} から提出できます"
  rescue MonthlySummaries::Submit::ShiftNotEndedError
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other,
                alert: "締め期間の最終日の勤務時間が終わっていません。終業時刻を過ぎてから提出してください"
  rescue MonthlySummaries::Submit::ClockOutPendingError
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other,
                alert: "退勤が記録されていない日があるため、まだ提出できません"
  rescue Approvals::ConflictError
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other,
                alert: "承認手続き中の申請があります。完了またはキャンセル後に提出してください"
  rescue AASM::InvalidTransition
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, alert: "この締めは提出できません"
  end

  def finalize
    authorize @summary, :finalize?
    MonthlySummaries::Finalize.call(summary: @summary)
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, notice: "締めを確定しました"
  rescue MonthlySummaries::Finalize::OutdatedError
    # 前の期に漏れがあるときに差し戻して再提出すると、正しい時間外まで消える
    guidance = previous_gaps(@summary).any? ? "前の期に集計に入っていない日があるため、差し戻す前に、下の案内を確かめてください" : "差し戻して、再提出を受けてから確定してください"
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other,
                alert: "総残業が現在の記録と一致しないため、確定できません。#{guidance}"
  rescue AASM::InvalidTransition
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, alert: "この締めは確定できません"
  end

  def defer
    authorize @summary, :defer?
    MonthlySummaries::Defer.call(summary: @summary, reason: params[:deferral_reason])
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, notice: "差戻しました"
  rescue ActiveRecord::RecordInvalid
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, alert: "差戻し理由を入力してください"
  rescue AASM::InvalidTransition
    redirect_to monthly_attendance_summary_path(@summary), status: :see_other, alert: "この締めは差戻しできません"
  end

  def bulk_finalize
    authorize MonthlyAttendanceSummary, :bulk_finalize?
    # 一括対象は per-record の finalize? で絞る（単一確定と同じ認可境界＝
    # manager の自己確定を除外・hr_admin の自己確定は許可・横断 divergence を構造的に消す）
    ids = policy_scope(MonthlyAttendanceSummary)
            .where(id: params[:summary_ids])
            .select { |s| policy(s).finalize? }
            .map(&:id)
    MonthlySummaries::BulkFinalizeJob.perform_later(organization_id: current_tenant.id, summary_ids: ids)
    redirect_to monthly_attendance_summaries_path, status: :see_other, notice: "#{ids.size} 件の確定を受け付けました"
  end

  def summary_csv
    authorize MonthlyAttendanceSummary, :summary_csv?
    return head(:bad_request) unless load_summary_csv_rows

    return render(:summary_csv_confirmation) unless csv_confirmed? && (@plain.any? || @backfilled.empty?)

    stream_summary_csv(@plain)
  end

  # 後から計算に入れた日のある行を、選んだ分だけ入れて出力する。選択は保存しない（出力のたびに選ぶ）
  def backfilled_summary_csv
    authorize MonthlyAttendanceSummary, :backfilled_summary_csv?
    return head(:bad_request) unless load_summary_csv_rows

    return reject_csv("確認したあとで内容が変わりました。もう一度確かめて、印を付け直してください") unless params[:confirmed] == @confirmation

    ids = Array(params[:summary_ids]).compact_blank.map { _1.to_s.to_i }.uniq
    return reject_csv("CSV に入れる社員に印を付けてください") if ids.empty?

    selected = @backfilled.select { _1.selectable? && ids.include?(_1.summary.id) }
    return reject_csv("CSV に入れられない社員が含まれています") unless selected.size == ids.size

    MonthlySummaries::RecordBackfilledExport.call(actor: current_user, rows: selected) # 出力より先に commit する
    stream_summary_csv((@plain + selected.map(&:summary)).sort_by(&:user_id))
  end

  def detail_csv
    authorize @summary, :detail_csv?
    period = AttendancePeriod.new(organization: current_tenant, year_month: @summary.year_month)
    records = AttendanceRecord.where(user_id: @summary.user_id, work_date: period.range).includes(:work_pattern).order(:work_date).to_a
    day_types = CompanyCalendarResolver.new(organization: current_tenant).day_types(period.range.first, period.range.last)
    stream_csv(MonthlySummaries::Csv::DailyDetailExporter.call(records:, time_zone: current_tenant.time_zone, day_types:),
               "daily_detail_#{@summary.user.employee_code}_#{period.label}.csv")
  end

  private

  # 出力する行は、確認の判定と同じ配列から作る（読み直すと、判定と違う値が出得る）
  # 対象月の書式が不正なら false を返す（ほかの ArgumentError はテナントの取り違えなので、握りつぶさない）
  def load_summary_csv_rows
    period, previous_period = csv_periods
    return false if period.nil?

    # 設定のない組織では最初の参照で設定を作る。締めの行が「設定なし」を読み込む前に済ませる（docs/RAILS_GOTCHAS.md）
    current_tenant.setting
    # 前の期を先に読む。間に前の期が再提出されても、「前の期が未提出」か「印あり」のどちらかで見つかる
    previous_rows = policy_scope(MonthlyAttendanceSummary).where(year_month: previous_period.label).to_a
    # 締めた行より先に読む。間に提出されても、どちらかで見つかる（集計中へ戻る遷移はない）
    unsubmitted = unsubmitted_retirees(period)
    # 集計中の行は値が未計算（0）ゆえ給与用 CSV に出さない（日次バッチが全員分を作る・§13.4）
    summaries = policy_scope(MonthlyAttendanceSummary).where.not(status: :aggregating)
                  .where(year_month: period.label).includes(:user, organization: :organization_setting).order(:user_id).to_a
    @year_month = period.label
    # 集計に入っていない日を、計算に入れた日より先に読む。間に計算に入れられても、値が変わる行はどちらかで見つかる
    @uncounted_dates = uncounted_dates(summaries)
    @previous_gap_dates = MonthlySummaries::PreviousPeriodGaps.call(summaries:).transform_values { |records| records.map(&:work_date) }
    backfilled = MonthlySummaries::BackfilledRows.call(summaries:, previous_rows:)
    @backfilled = backfilled.values
    @plain = summaries.reject { backfilled.key?(_1.id) }
    @unrequested_holidays = MonthlySummaries::UnrequestedHolidays.call(summaries:)
    @retirees = retiree_notes(summaries + unsubmitted.reject { |row| summaries.any? { _1.id == row.id } }, period)
    flag_rows(previous_rows)
    true
  end

  # [対象の期, 前の期, 次の期]。書式が不正か、前後の期を表せない（0000-01・9999-12）なら nil
  def csv_periods
    period = AttendancePeriod.new(organization: current_tenant, year_month: params[:year_month].to_s)
    [ period, period.prev, period.next ]
  rescue ArgumentError
    nil
  end

  # 古い値のまま給与計算へ渡さないよう、該当者がいれば氏名を示して確認を挟む（列は変えない・SPEC §6.4）。
  # 確認した顔ぶれが出力までに変わったら、もう一度確認する
  # 後から計算に入れた日のある行は別の枠で示すので、ほかの枠には出さない（漏れの日付は、その枠の中に添える）
  def flag_rows(previous_rows)
    @deferred, closed = @plain.partition(&:deferred?)
    @outdated, rest = closed.partition(&:recalculation_needed?)
    @unsettled = unsettled(rest, previous_rows:)
    # ほかの枠と重なっても示す（別の理由で、直し方も違う）
    @uncounted = @plain.select { @uncounted_dates.key?(_1.id) }
    @previous_gapped = @plain.select { @previous_gap_dates.key?(_1.id) }
    @unrequested = @plain.select { @unrequested_holidays.key?(_1.id) }
    flagged = [ @deferred, @outdated, @unsettled ].map { |rows| rows.map(&:id) } +
              [ @uncounted_dates.to_a, @previous_gap_dates.to_a, @backfilled.map(&:fingerprint), @retirees.map { |s, notes| [ s.id, notes ] },
                @unrequested_holidays.transform_values(&:to_h).to_a ]
    @nothing_to_confirm = flagged.all?(&:empty?)
    @confirmation = Digest::SHA256.hexdigest(flagged.to_json)
  end

  def csv_confirmed? = @nothing_to_confirm || params[:confirmed] == @confirmation

  def reject_csv(message)
    flash.now[:alert] = message
    render :summary_csv_confirmation, status: :unprocessable_entity
  end

  def stream_summary_csv(summaries)
    stream_csv(MonthlySummaries::Csv::SummaryExporter.call(summaries:), "monthly_summary_#{@year_month}.csv")
  end

  # 退職した社員に添える注意。{ 締め => [文] }・該当のない締めは含まない。summaries は policy_scope で絞った行を渡すこと
  def retiree_notes(summaries, period)
    following_rows = policy_scope(MonthlyAttendanceSummary).where(year_month: period.next.label, user_id: summaries.reject { _1.user.active? }.map(&:user_id)).to_a
    carryovers = MonthlySummaries::RetireeCarryovers.call(summaries:, following_rows:)
    summaries.index_with { helpers.retiree_notes(_1, carryovers.fetch(_1.id, [])) }.reject { |_, notes| notes.empty? }
  end

  # 未提出の締めは CSV に出ない。退職した人は本人が提出できず、行がないことにも気づきにくいので、締め日をまたぐ週の時間外があれば示す
  def unsubmitted_retirees(period)
    policy_scope(MonthlyAttendanceSummary).aggregating.where(year_month: period.label, user_id: User.where(active: false).select(:id))
      .includes(:user, organization: :organization_setting).order(:user_id).to_a
  end

  def previous_gaps(summary) = MonthlySummaries::PreviousPeriodGaps.call(summaries: [ summary ]).fetch(summary.id, [])

  # 前の期が締まっていないため、値が変わり得る行
  def unsettled(summaries, previous_rows:)
    previous = previous_rows.index_by { [ _1.user_id, _1.year_month ] }
    summaries.select { _1.may_change_by?(previous[[ _1.user_id, _1.period.prev.label ]]) }
  end

  # 出勤したのに集計に入っていない日（AttendanceRecord.uncounted）。{ 締めの id => [日付] }・該当のない締めは含まない。
  # summaries は policy_scope で絞った行を渡すこと。問い合わせは人数によらず 1 回
  def uncounted_dates(summaries)
    return {} if summaries.empty?

    ranges = summaries.map(&:year_month).uniq.index_with { AttendancePeriod.new(organization: current_tenant, year_month: _1).range }
    dates = AttendanceRecord.uncounted.where(user_id: summaries.map(&:user_id).uniq)
                            .where(work_date: ranges.values.map(&:first).min..ranges.values.map(&:last).max)
                            .order(:work_date).pluck(:user_id, :work_date).group_by(&:first)
    summaries.each_with_object({}) do |summary, result|
      found = dates.fetch(summary.user_id, []).map(&:last).select { ranges[summary.year_month].cover?(_1) }
      result[summary.id] = found if found.any?
    end
  end

  # 行は呼び出し側で .to_a 事前確定済（テナント文脈下）ゆえ body は文字列整形のみ＝DB 非依存・テナント安全（D7）
  def stream_csv(enumerator, filename)
    response.headers["Content-Type"] = "text/csv; charset=utf-8"
    response.headers["Content-Disposition"] = %(attachment; filename="#{filename}")
    self.response_body = enumerator
  end

  def current_tenant = ActsAsTenant.current_tenant

  def set_summary
    @summary = policy_scope(MonthlyAttendanceSummary).find(params[:id])
  end
end
