# frozen_string_literal: true

# 打刻系サービスの共有部品（1-1 設計 §2）
module Clockings
  # 0b-5 OrganizationSettings::Updater と同型の戻り値規約
  Result = Data.define(:success, :record, :error) do
    def success? = success
  end

  # 退勤探索・出勤ガードの window 幅（日）。夜勤の日付跨ぎ退勤を前日レコードへ合流させ、
  # それより前の取り残し working は 4-2 打刻漏れバッチの検出対象として温存する（SPEC §4.8）
  WINDOW_DAYS = 1

  # 打刻状態の探索範囲。ClockIn ガード・ClockOut 対象・State 表示で共有（述語の単一ソース）。
  # 翌日を含むのは、0:00 始業の人が前日の夜に出勤すると翌日の勤務になるため（Clockings::WorkDate）
  def self.window(today) = (today - WINDOW_DAYS)..(today + 1)

  # 退勤が未入力の勤務を「まだ勤務中」とみなす長さ。過ぎたら退勤忘れとみて次の出勤を止めない（SPEC §6.1）。
  # 法定値ではなく運用上の目安で、テナント設定にはしない
  CLOCK_IN_RELEASE_AFTER_SCHEDULED_END = 8.hours
  CLOCK_IN_RELEASE_AFTER_CLOCK_IN = 16.hours

  # 退勤が未入力の記録を残したまま、次の出勤ができるようになる時刻。所定の終業と実際の出勤から数えた遅いほう。
  # 終業だけで数えると、所定と離れた時刻に出勤した人（日勤で 23:00 に呼び出されたなど）は勤務中に過ぎてしまう。
  # 勤務パターンが未割当なら、終業が分からないので出勤だけから数える
  def self.clock_in_released_at(open_record)
    after_clock_in = open_record.clock_in + CLOCK_IN_RELEASE_AFTER_CLOCK_IN
    pattern = open_record.work_pattern
    return after_clock_in if pattern.nil?

    zone = ActiveSupport::TimeZone[open_record.organization.time_zone]
    scheduled_end = ScheduledWindow.for(pattern:, work_date: open_record.work_date, zone:).end_at_for(open_record.day_part)
    [ scheduled_end + CLOCK_IN_RELEASE_AFTER_SCHEDULED_END, after_clock_in ].max
  end

  # 退勤が未入力の記録（awaiting_clock_out。1 人につき高々 1 件・無ければ nil）が次の出勤を止めるか
  def self.blocks_clock_in?(open_record)
    open_record.present? && Time.current < clock_in_released_at(open_record)
  end

  # 出勤ボタンを出すか（ホーム・代理打刻一覧で共有）。出勤 service のガードと同じ条件。
  # target_record は、いま出勤すると書き込む日（Clockings::WorkDate）の記録
  def self.can_clock_in?(target_record:, open_record:)
    (target_record.nil? || target_record.awaiting_clock_in?) && !blocks_clock_in?(open_record)
  end

  # いま退勤できる記録をロックして返す（出勤のガード用・トランザクション内で呼ぶ）。出勤と退勤の両方を
  # 押せる間に退勤と競合しても、先に確定した方を見て判定する。休暇の承認と同じく古い日からロックするため、
  # lock_record_for_clock_in より先に呼ぶ（勤務中の記録は、ふつう出勤する日かそれより前の日になる）
  def self.lock_open_record(user, today)
    user.attendance_records.awaiting_clock_out(window(today)).lock.first
  end

  # 行ロックを取ったあとの再確認。待つ間に、退勤済みになったり後の日の出勤が確定したりしていないか。
  # id だけで引くため、record は対象ユーザーの記録に絞り込んだものを渡すこと
  def self.still_awaiting_clock_out?(record, today)
    AttendanceRecord.awaiting_clock_out(window(today)).exists?(record.id)
  end

  # 出勤打刻のパターンスナップショット単一ソース（ClockIn / ProxyClockIn 共有・§4.8）
  def self.snapshot_pattern_id(user, date)
    user.user_work_patterns.effective_on(date).pick(:work_pattern_id)
  end

  # 出勤打刻を書き込む記録（ClockIn / ProxyClockIn 共有・トランザクション内で呼ぶ）。
  # 半休の承認が先に作った行があればロックして返し、無ければ新しい working を返す。
  # nil = すでに打刻がある、または出勤できない日（全休・欠勤確定）。
  # ロックを取ってから読むので、同時の打刻で先に入った時刻を上書きしない
  def self.lock_record_for_clock_in(user, date)
    record = user.attendance_records.lock.find_by(work_date: date)
    return user.attendance_records.new(work_date: date, status: :working) if record.nil?

    record if record.awaiting_clock_in?
  end

  # 出勤打刻の 1 回だけのやり直し。当日の行が無いと確かめた直後に半休が承認されて行ができると
  # RecordNotUnique になるが、読み直せばその行へ出勤を入れられる。2 回目の失敗は呼び出し側が受ける。
  # 失敗した INSERT でトランザクションは使えなくなるため、必ずトランザクションの外側を包む
  def self.retry_once_on_conflict
    retried = false
    begin
      yield
    rescue ActiveRecord::RecordNotUnique
      raise if retried

      retried = true
      retry
    end
  end

  # note の ； 連結（SPEC §6.1・代理打刻 / 4-2 インターバル不足が共有）
  def self.append_note(existing, fragment)
    existing.present? ? "#{existing}；#{fragment}" : fragment
  end

  # 計算 8 列の再計算を打刻保全しつつ実行（ClockOut / ProxyClockOut 共有）。
  # 例外 = 実装バグだが打刻はブロックしない（8 列 NULL に閉じ Sentry へ・1-2 設計 R4）。恒久は 4-2 バッチ
  def self.recalculate_safely(record)
    # savepoint で囲む。トランザクションの中から呼ばれて SQL が失敗しても、外側は続けられる
    AttendanceRecord.transaction(requires_new: true) { Clockings::Recalculate.call(record:) }
  rescue StandardError => e
    Rails.error.report(e, severity: :error,
                          context: { attendance_record_id: record.id }, source: "clockings")
  end

  # 代理打刻 note 断片の単一実装（§6.1 の定型文・永続データ）
  def self.proxy_note_fragment(operator:, organization:, kind:, reason:)
    zone = ActiveSupport::TimeZone[organization.time_zone]
    at = Time.current.in_time_zone(zone).strftime("%Y-%m-%d %H:%M")
    label = I18n.t("activerecord.attributes.attendance_record.proxy_clock_reasons.#{reason}")
    "代理打刻（#{kind}）：#{operator.name} が #{at} に実施（理由: #{label}）"
  end

  # AttendanceHistory 追記の単一入口（proxy_clock・将来の承認系が合流・§4.14）。
  # status は AttendanceRecord.statuses で整数化（文字列誤投入防止）。
  # previous = 変更前スナップショット（create は nil）/ current = 確定後レコード
  # 呼び出し側は update! の前に record.dup で previous を取ること（同一オブジェクトを update! 後に渡すと before-values が壊れる）
  def self.record_history(event_type:, organization:, user:, actor:, source:, note:, previous:, current:)
    AttendanceHistory.create!(
      organization:, user:, actor:, source:, event_type:, note:,
      event_date: current.work_date,
      previous_status: previous && AttendanceRecord.statuses[previous.status],
      new_status: AttendanceRecord.statuses[current.status],
      previous_clock_in: previous&.clock_in,  new_clock_in: current.clock_in,
      previous_clock_out: previous&.clock_out, new_clock_out: current.clock_out,
      previous_is_late: previous&.is_late, new_is_late: current.is_late,
      previous_late_minutes: previous&.late_minutes, new_late_minutes: current.late_minutes,
      previous_is_early_leave: previous&.is_early_leave, new_is_early_leave: current.is_early_leave,
      previous_early_leave_minutes: previous&.early_leave_minutes,
      new_early_leave_minutes: current.early_leave_minutes
    )
  end

  # インターバル判定を打刻保全しつつ実行（ClockingsController / ProxyClockingsController が共有）。
  # 例外 = 実装バグだが打刻はブロックしない（recalculate_safely と同型・鉄則 6）。nil = 判定不能
  def self.check_interval_safely(record:, actor:)
    Clockings::IntervalCheck.call(record:, actor:)
  rescue StandardError => e
    Rails.error.report(e, severity: :error,
                          context: { attendance_record_id: record.id }, source: "clockings")
    nil
  end
end
