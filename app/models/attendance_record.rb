# frozen_string_literal: true

class AttendanceRecord < ApplicationRecord
  acts_as_tenant(:organization)

  belongs_to :user
  # optional: 未割当打刻は NULL（SPEC §5.4 — 1-2 が計算スキップ）。
  # work_pattern_id を書くのは、出勤（ClockIn / ProxyClockIn）と、未割当の日を後から計算に入れるとき
  # （Clockings::BackfillPattern・NULL の記録だけ）に限る。どれもその日に有効な割当をサーバで引く
  belongs_to :work_pattern, optional: true
  belongs_to :leave_type, optional: true

  # §4.8 列挙順の予約整数。absent: 5 は 4-2 で追加。
  # plain enum は意図的逸脱: AASM 化は 2-2b 完了後に再判断 = D3 で据置確定（SPEC §13 実装注記）。
  enum :status, { working: 0, clocked_out: 1,
                  morning_half: 2, afternoon_half: 3, on_leave: 4, absent: 5 }, validate: true

  # 全休/半休 AR は打刻が無い（休暇承認の副作用が作成・2-2b）。working/clocked_out は従来必須。
  LEAVE_STATUSES = %w[morning_half afternoon_half on_leave].freeze

  # 半休。残り半日を働くため、休暇の status を保ったまま打刻の時刻を持つ（§13.1）
  HALF_DAY_STATUSES = %w[morning_half afternoon_half].freeze

  # 出勤打刻があり退勤が未入力なら「勤務中」とみなす status。status だけでは決まらない（半休は打刻の前後で変わらない）
  WORKING_STATUSES = (%w[working] + HALF_DAY_STATUSES).freeze

  # 月次の集計に入り得る status。全休・欠勤は入らない（3-1 設計 D10）
  WORKED_STATUSES = (WORKING_STATUSES + %w[clocked_out]).freeze

  # 「打刻なし」状態群 = 休暇 + 欠勤（4-2）。clock_in presence 検証のスキップ対象。
  # leave_type は休暇のみ（absent は leave_type なし）ゆえ LEAVE_STATUSES と別概念。
  NO_CLOCK_STATUSES = (LEAVE_STATUSES + %w[absent]).freeze

  # 欠勤確定時の理由（§6.10）。null = absent 以外。permit ゆえ毒入力のみ 422（allow_nil）
  # prefix: true で proxy_clock_reason の other? との衝突を回避（Rails enum idiom）
  enum :absence_reason, { unauthorized: 0, illness: 1, family: 2, investigating: 3, other: 4 },
       prefix: true, validate: { allow_nil: true }

  # 代理打刻の理由（§6.1）。NULL = 通常打刻。permit する enum ゆえ allow_nil: true で毒入力のみ 422 に
  # （NULL は一覧外だが許容する — validate: true のみだと nil が拒否される）
  enum :proxy_clock_reason,
       { system_failure: 0, unreachable: 1, forgot_punch: 2, other: 3 },
       validate: { allow_nil: true }

  # 遅刻・早退の確認の状態。unconfirmed = 後から計算に入れた日（割り当てる前の日なので、所定の時刻を本人が
  # 知らされていたか分からない）。計算し直しても遅刻・早退を付けない（Clockings::Recalculate・SPEC §6.1）。
  # waived = 人事が「問わない」と決めた日。遅刻がなかったという意味ではなく、判断しない（Clockings::SettleLateEarly）。
  # どちらも automatic へは戻さない（backfilled から外れ、月次 CSV の二重払い防止が効かなくなる）。
  # 整数は DB の CHECK が参照するため append-only
  enum :late_early_status, { automatic: 0, unconfirmed: 1, waived: 2 }, prefix: :late_early, validate: true

  # 後から計算に入れた日。「問わない」とした日も含む（外す理由は二重払いで、遅刻の確認とは別）
  scope :backfilled, -> { where.not(late_early_status: :automatic) }

  # 退勤対象・出勤ガード・ホーム表示の単一述語源（1-1 設計 §1 — 二度書き禁止）。
  # window = 夜勤の日付跨ぎ退勤を前日レコードに合流させる探索範囲（SPEC §4.8 勤務日の統一）。
  # 端なし Range も可（State の stale 探索が使う）。window は Date の Range を渡すこと
  # （Time を渡すと自身のゾーンの日付に縮約され 1 日ズレ得る）
  scope :working_within, ->(window) {
    where(status: WORKING_STATUSES, work_date: window, clock_out: nil).where.not(clock_in: nil)
  }

  # いま退勤できる勤務中の記録。より後の日に出勤の打刻がある記録は退勤忘れなので外す — 打刻変更の撤回などで
  # 前日が working へ戻ったとき、退勤の二度押しで前日に当日の時刻が入るのを防ぐ。直すのは打刻変更申請（§6.8）。
  # 休暇だけの日（clock_in なし）は数えない（翌日が休暇でも夜勤明けの退勤はできる）
  scope :awaiting_clock_out, ->(window) {
    working_within(window).where(<<~SQL.squish)
      NOT EXISTS (SELECT 1 FROM attendance_records later
                  WHERE later.organization_id = attendance_records.organization_id
                    AND later.user_id = attendance_records.user_id
                    AND later.work_date > attendance_records.work_date
                    AND later.clock_in IS NOT NULL)
    SQL
  }

  # 計算 8 列（SPEC §4.8・1-2 設計 §1）。書き込みは Clockings::Recalculate 限定 —
  # actual_work_hours が NULL = 未計算。時間の 3 列（実労働・法定時間外・深夜）は一括で NULL か非 NULL。
  # 残る 5 列（遅刻・早退・所定外残業）は、計算済みでも late_early_automatic でなければ NULL（判定していない）。
  # 未計算の除外は必ずこのスコープ経由。is_late 等の boolean を直接 where しないこと —
  # `where(is_late: false)` は SQL 3 値論理で NULL（未計算）行を黙って落とす（1-2 設計 R9）
  scope :calculated, -> { where.not(actual_work_hours: nil) }

  # 月次の集計（日次・週次とも）の母数。未計算の行を入れると「出勤日 +1・時間 0」の水増しになる。
  # 出勤したのに、ここに入らない記録は uncounted（status が対象外の日はどちらにも入らない・社労士確認 #28）
  scope :counted_in_summary, -> { where(status: WORKED_STATUSES).calculated }

  # 出勤したのに、労働時間が計算されていない記録。月次の集計に入らない（退勤が未入力・勤務パターンが未割当・計算の失敗）
  scope :uncounted, -> {
    where(status: WORKED_STATUSES, actual_work_hours: nil).where.not(clock_in: nil)
  }

  validates :work_date, presence: true
  validates :clock_in, presence: true, unless: :clockless_status?
  validates :actual_work_hours, :legal_overtime_hours, :scheduled_overtime_hours,
            :deep_night_hours, :late_minutes, :early_leave_minutes,
            numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  # 同日 uniqueness のモデル検証は意図的に置かない — TOCTOU で race に勝てないため
  # unique index [user_id, work_date] + RecordNotUnique rescue（Clockings::ClockIn）が一次防衛
  validate :clock_out_not_before_clock_in
  validate :late_early_columns_only_when_automatic
  validate :leave_type_only_on_leave_status
  validate :absence_reason_only_on_absent
  validate :user_must_belong_to_same_organization
  validate :work_pattern_must_belong_to_same_organization, if: :work_pattern_id_changed?

  # 勤務中か（working_within と同じ条件。行ロック後の再確認に使う）
  def on_duty? = WORKING_STATUSES.include?(status) && clock_in.present? && clock_out.nil?

  # 半休の承認で先に作られた、まだ出勤していない記録か。出勤打刻はこの行へ時刻を埋める
  def awaiting_clock_in? = HALF_DAY_STATUSES.include?(status) && clock_in.nil?

  # 集計に入らない理由（uncounted の記録に使う）
  def uncounted_reason
    return :clock_out_missing if clock_out.nil?

    work_pattern_id.nil? ? :pattern_unassigned : :not_calculated
  end

  # 集計に入らない日を、画面の手続き（打刻変更・差戻しと再提出）で直せるか。
  # 勤務パターンが未割当の日は、退勤があれば人事が後から計算に入れられる。退職した社員の退勤時刻は、入れる手段がない
  def uncounted_fixable? = clock_out.present? || user.active?

  # 退勤したときの status。半休は維持する（休暇の事実と半休の計算を失わない）
  def status_after_clock_out = working? ? "clocked_out" : status

  # 計算に渡す勤務の区分（ScheduledWindow・各 Calculator と同じ名前）
  def day_part = HALF_DAY_STATUSES.include?(status) ? status.to_sym : :full

  private

  def leave_status? = LEAVE_STATUSES.include?(status)
  def clockless_status? = NO_CLOCK_STATUSES.include?(status)

  # 自動判定でない日は、所定の時刻から決まる 5 列を持たない（DB の CHECK と対）
  def late_early_columns_only_when_automatic
    return if late_early_automatic?
    return if [ is_late, late_minutes, is_early_leave, early_leave_minutes, scheduled_overtime_hours ].all?(&:nil?)

    errors.add(:late_early_status, "が自動判定でない日に、遅刻・早退・所定外残業は入れられません")
  end

  def leave_type_only_on_leave_status
    return if leave_type_id.nil? || leave_status?

    errors.add(:leave_type, "は休暇ステータスの記録にのみ設定できます")
  end

  def absence_reason_only_on_absent
    return if absence_reason.nil? || absent?

    errors.add(:absence_reason, "は欠勤ステータスの記録にのみ設定できます")
  end

  # ID 基点 fail-closed（§3.6・複合 FK と二層）。他テナント ID の直接代入は acts_as_tenant が
  # association を nil 解決するため、user.nil? early return では fail-open になる。
  # attendance_history.rb / absence_candidate.rb と同型。:cross_tenant で presence 由来と判別可能にする
  def user_must_belong_to_same_organization
    return if user_id.nil?
    return if user&.organization_id == organization_id

    errors.add(:user, :cross_tenant, message: "は同一組織でなければなりません")
  end

  def work_pattern_must_belong_to_same_organization
    return if work_pattern_id.nil?
    return if work_pattern&.organization_id == organization_id

    errors.add(:work_pattern, "は同一組織でなければなりません")
  end

  def clock_out_not_before_clock_in
    return if clock_out.blank? || clock_in.blank? || clock_out >= clock_in

    errors.add(:clock_out, "は出勤時刻以降にしてください")
  end
end
