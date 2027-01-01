# frozen_string_literal: true

module AttendanceAnomalies
  # 日次バッチの検知オーケストレーター（設計 §4・§10・§11）。with_tenant 前提（fail-closed）。
  # pass 1: 前日分を検知（退勤忘れ即時通知 / 休暇申請中無打刻 即時通知 / 欠勤候補 upsert）
  # pass 2: 既存候補を走査（AR/LR 出現で resolve・本人稼働日 run で notify-once）
  # 最後に、前々日の夜勤の退勤忘れを見る（前日の夜勤は、実行する 2:00 にはまだ勤務中のため）
  # 純粋判定は Detector（PORO）へ委譲（§10③）。副作用オーケストレーションに専念。
  class Detect
    # 休日集合の正（= Notifier::HOLIDAY_DAY_TYPES）。稼働日 = day_type ∉ この集合。
    HOLIDAY_DAY_TYPES = Notifier::HOLIDAY_DAY_TYPES

    def self.call(date:) = new(date:).call

    def initialize(date:)
      @date = date                      # 検知対象日（前日・org.today.prev_day）
      @org = ActsAsTenant.current_tenant # with_tenant 前提
    end

    def call
      raise ActsAsTenant::Errors::NoTenantSet, "Detect は with_tenant 内で呼ぶこと（§3.6）" if @org.nil?

      detect_prev_day
      process_candidates
      detect_night_shift # 要対応の欠勤予告を先に送る
      nil
    end

    private

    # ---- pass 1: 前日分の検知（§4.2） ----
    def detect_prev_day
      working = working_day?(@date)
      rows = []
      User.active.find_each do |user|
        ar = AttendanceRecord.find_by(user_id: user.id, work_date: @date)
        if ar
          notify_clock_out_missing(user) if clock_out_missing?(ar)
        else
          case no_clock_anomaly(user, working)
          when :leave_pending_no_clock then notify_leave_pending(user)
          when :absence_candidate then rows << candidate_row(user)
          end
        end
      rescue StandardError => e
        report(e, "detect_prev_day user_id=#{user.id}")
      end
      upsert_candidates(rows)
    end

    # 前々日に始まった夜勤の退勤忘れ（SPEC §6.8）。夜勤かどうかは、記録に写された勤務パターンで決める。
    # 退勤時刻を申請中の人には送らない。欠勤候補は前日分で見終えているので、ここでは見ない
    def detect_night_shift
      AttendanceRecord.working_within(@date.prev_day..@date.prev_day)
                      .where(work_pattern_id: WorkPattern.where(night_shift: true).select(:id), user_id: User.active.select(:id))
                      .includes(:user).find_each do |record|
        notify_night_shift_clock_out_missing(record) unless clock_out_requested?(record)
      rescue StandardError => e
        report(e, "detect_night_shift record_id=#{record.id}")
      end
    end

    def clock_out_requested?(record)
      ClockChangeRequest.exists?(attendance_record: record, approval_status: :applying, change_type: %i[clock_out both])
    end

    def clock_out_missing?(attendance_record)
      Detector.clock_out_missing?(
        status: attendance_record.status,
        clock_in_present: attendance_record.clock_in.present?,
        clock_out_present: attendance_record.clock_out.present?,
        night_shift: attendance_record.work_pattern&.night_shift? || false
      )
    end

    def no_clock_anomaly(user, working)
      lrs = covering_leave_requests(user.id, @date)
      Detector.no_clock_anomaly(
        covering_leave_applying: lrs.where(approval_status: :applying).exists?,
        has_covering_leave_request: lrs.exists?,
        working_day: working
      )
    end

    def upsert_candidates(rows)
      return if rows.empty?

      # §10⑨ atomic upsert / §11⑤ organization_id 明示（insert_all は acts_as_tenant 注入・検証を bypass）
      AbsenceCandidate.insert_all(rows, unique_by: %i[organization_id user_id target_date])
    end

    def candidate_row(user)
      now = Time.current
      { organization_id: @org.id, user_id: user.id, target_date: @date,
        notified_on: nil, created_at: now, updated_at: now }
    end

    # ---- pass 2: 既存候補の resolve / notify（§4.3/§4.4） ----
    def process_candidates
      today = @org.today
      today_working = working_day?(today)
      AbsenceCandidate.find_each do |candidate|
        if covered?(candidate)
          candidate.destroy
        elsif candidate.notified_on.nil? && today_working
          notify_candidate(candidate, today)
        end
      rescue StandardError => e
        report(e, "process_candidates candidate_id=#{candidate.id}")
      end
    end

    def covered?(candidate)
      AttendanceRecord.exists?(user_id: candidate.user_id, work_date: candidate.target_date) ||
        covering_leave_requests(candidate.user_id, candidate.target_date).exists?
    end

    def notify_candidate(candidate, today)
      user = candidate.user
      Notifier.call(
        target_user: user, priority: :action_required, source_type: :absence_candidate,
        title: "出勤記録がありません（欠勤確定の予告）",
        body: "#{candidate.target_date} の出勤記録がありません。#{deadline_text(today)}までに管理者へお申し出ください。" \
              "ご連絡が無い場合、欠勤として確定され賃金控除の対象となることがあります。"
      )
      candidate.update!(notified_on: today) # §11⑧ 本人 Notifier 成功後に確定（猶予起算アンカー保護）
      notify_candidate_manager(user, candidate.target_date) # 管理者は best-effort（notified_on の条件にしない）
    end

    # 猶予期限は notified_on（= today）の翌営業日 17:00。Absences::Confirm のガードと同一定義を共有する
    def deadline_text(today)
      due = grace.deadline(today)
      due ? due.strftime("%Y-%m-%d %H:%M") : "翌営業日 17:00"
    end

    def grace = @grace ||= Absences::GracePeriod.new(organization: @org)

    def notify_candidate_manager(user, target_date)
      manager = user.manager
      return if manager.nil?

      Notifier.call(
        target_user: manager, subject_user: user,
        priority: :informational, source_type: :absence_candidate,
        title: "部下の出勤記録がありません",
        body: "#{user.name} さんの #{target_date} の出勤記録がありません。"
      )
    end

    # ---- pass 1 の即時通知 ----
    def notify_clock_out_missing(user)
      Notifier.call(
        target_user: user, priority: :reference, source_type: :clock_out_missing,
        title: "退勤打刻がありません",
        body: "#{@date} の退勤打刻が記録されていません。退勤時刻の打刻変更申請をご確認ください。"
      )
    end

    # 翌々日には退勤も代理退勤も打てないので、打刻変更だけを案内する。締めた期は、差し戻すまで申請できない（§6.7）
    def notify_night_shift_clock_out_missing(record)
      Notifier.call(
        target_user: record.user, priority: :reference, source_type: :clock_out_missing,
        title: "退勤打刻がありません",
        body: "#{record.work_date} の退勤打刻が記録されていません。#{night_shift_guidance(record)}"
      )
    end

    def night_shift_guidance(record)
      user = record.user
      label = AttendancePeriod.containing(organization: @org, date: record.work_date).label
      locked = MonthlySummaries::ClosingLock.locked?(user:, dates: [ record.work_date ])
      return unset_manager_guidance(label, locked) if user.manager_id.nil?

      if locked
        "#{label} の締めを提出したあとのため、いまは打刻変更を申請できません。上長か人事に差戻しを依頼してください。" \
          "差し戻されたら、実際に退勤した時刻で打刻変更を申請し、承認されてから再提出してください。"
      else
        "実際に退勤した時刻での打刻変更を、#{label} の締めを提出する前に申請してください。" \
          "提出したあとは申請できないので、そのときは上長か人事に差戻しを依頼してください。"
      end
    end

    # 上長が未設定なら承認経路を決められず、申請できない（§7.2）。締めの状態によらず、先に上長の設定を頼んでもらう
    def unset_manager_guidance(label, locked)
      if locked
        "#{label} の締めを提出したあとで、上長も未設定のため、いまは打刻変更を申請できません。人事に上長の設定と差戻しを依頼してください。" \
          "どちらも済んだら、実際に退勤した時刻で打刻変更を申請し、承認されてから再提出してください。"
      else
        "上長が未設定のため、打刻変更を申請できません。人事に上長の設定を依頼してください。" \
          "設定されたら、実際に退勤した時刻での打刻変更を、#{label} の締めを提出する前に申請してください。" \
          "提出したあとは申請できないので、そのときは人事に差戻しを依頼してください。"
      end
    end

    def notify_leave_pending(user)
      manager = user.manager
      return if manager.nil?

      Notifier.call(
        target_user: manager, subject_user: user,
        priority: :informational, source_type: :leave_pending_no_clock,
        title: "部下の打刻がありません（休暇申請中）",
        body: "#{user.name} さんの #{@date} の出勤記録がありません（休暇申請が承認待ちです）。"
      )
    end

    # ---- 共通 ----
    # 対象日を覆う LR（start_date <= date <= end_date・status 不問）
    def covering_leave_requests(user_id, date)
      LeaveRequest.where(requester_id: user_id).where(start_date: ..date).where(end_date: date..)
    end

    def working_day?(date)
      !CompanyCalendarResolver.new(organization: @org).day_type(date).in?(HOLIDAY_DAY_TYPES)
    end

    def report(error, context)
      Rails.logger.error("[AttendanceAnomalies::Detect] #{context}: #{error.class} #{error.message}")
      Rails.error.report(error, handled: true) # 運用可視化（Sentry 連携前提・§10⑦）
    end
  end
end
