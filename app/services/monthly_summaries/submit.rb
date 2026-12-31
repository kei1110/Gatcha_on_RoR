# frozen_string_literal: true

module MonthlySummaries
  # 締め提出 / 再提出（SPEC §6.6・3-2 設計 §1.3・D2/D6/D7）。
  # ⓪ 締め期間が終わっていなければ PeriodNotEndedError（途中で締めると残りの日が集計から漏れる）
  #    最終日の夜勤がまだ終わっていなければ ShiftNotEndedError（0 時を過ぎた出勤は前日の勤務になる・§6.1）
  # ① 提出前チェック（in-flight 申請があれば ConflictError・再集計の前に fail-closed）
  #    まだ退勤を打てる記録が期内にあれば ClockOutPendingError（提出後に退勤すると、その日が集計から漏れる）
  #    申請中を先に見る（退勤時刻を申請済みの人に、もう一度申請するよう案内しない）
  # ② Aggregate.call（全件再集計・status 非干渉の純関数）→ ③ submit!（同一インスタンス・順序固定）。
  # ④ 次の期が締まっていれば照合する（期をまたぐ週の時間外は次の期に付くため・CheckOutdated）。
  #    前の期が提出済みの間はその勤怠を変えられないので、照合は提出のときだけで足りる。
  # 行は先に古い期から順にロックする。次の期の提出と重なっても、相手の確定を待ってから照合できる。
  # 副作用→遷移の順は §13.6 の唯一の例外（D7: locked 行は再集計しない＝集計は unlocked のうちに）。
  class Submit
    class PeriodNotEndedError < StandardError; end
    class ShiftNotEndedError < StandardError; end
    class ClockOutPendingError < StandardError; end

    # いま出勤すると、この期の勤務になるか。提出後に出勤すると、警告もなく集計から漏れる
    def self.shift_open?(user:, period:) = Clockings::WorkDate.for(user) <= period.range.last

    # まだ退勤を打てる期内の記録（無ければ nil）。退勤の対象と同じ述語なので、これが無いときに提出すれば、
    # あとから退勤が入ることはない。勤務中とみなす間（blocks_clock_in?）で見ると、そのあとに打った退勤が漏れる。
    # 窓は前日からなので、待つのは長くて締め日の翌日いっぱい。退職者の退勤は誰も打てないので待たない
    def self.open_record(user:, period:)
      return unless user.active?

      user.attendance_records.awaiting_clock_out(Clockings.window(user.organization.today)).find_by(work_date: period.range)
    end

    def self.call(user:, period:) = new(user:, period:).call

    def initialize(user:, period:)
      @user = user
      @period = period
    end

    def call
      # 別の組織の文脈では次の期の行が見えず、照合を黙って飛ばすため（§3.6）
      raise ArgumentError, "社員の組織の with_tenant 内で呼ぶこと" unless ActsAsTenant.current_tenant&.id == @user.organization_id
      raise PeriodNotEndedError unless @period.ended?
      raise ShiftNotEndedError if self.class.shift_open?(user: @user, period: @period)

      following = check = nil
      submitted = ActiveRecord::Base.transaction do
        following = lock_rows[@period.next.label]
        raise Approvals::ConflictError if PendingRequests.new(user: @user, period: @period).any?
        raise ClockOutPendingError if self.class.open_record(user: @user, period: @period)

        calculate_missing_hours
        summary = Aggregate.call(user: @user, period: @period)
        summary.submit!
        check = CheckOutdated.call(summary: following) if following&.closed?
        summary
      end
      NotifyOutdated.call(summary: following, check:) if check&.newly_marked? # commit 後
      submitted
    end

    private

    # 退勤の commit と労働時間の計算の間に提出が入った日や、計算に失敗した日を計算し直す。
    # また失敗しても提出は止めない（画面で警告する）。必ず submit! と同じトランザクションで行う: 締めた期への
    # 提出は submit! が拒むので、一緒に巻き戻る。外で行うと、集計から漏れたまま画面の警告だけが消える
    def calculate_missing_hours
      @user.attendance_records.uncounted.where(work_date: @period.range).where.not(clock_out: nil).where.not(work_pattern_id: nil)
           .order(:work_date) # 休暇の承認と同じく、古い日からロックする
           .each { Clockings.recalculate_safely(_1) }
    end

    def lock_rows
      MonthlyAttendanceSummary.where(user: @user, year_month: [ @period.label, @period.next.label ])
                              .order(:year_month).lock.index_by(&:year_month)
    end
  end
end
