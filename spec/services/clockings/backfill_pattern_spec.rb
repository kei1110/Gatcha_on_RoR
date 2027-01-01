# frozen_string_literal: true

require "rails_helper"

# 設計書 2027-01-01-backfill-unassigned-pattern-design.md §4 の事例の表（括弧の # は行の番号）
RSpec.describe Clockings::BackfillPattern do
  let(:org) { create(:organization) }
  let(:hr) { create(:user, :hr_admin) }
  let(:user) { create(:user) }
  let(:day_shift) { create(:work_pattern) }
  let(:night_shift) { create(:work_pattern, start_time: "22:00", end_time: "07:00", night_shift: true) }

  around { |ex| ActsAsTenant.with_tenant(org) { ex.run } }
  before { travel_to(Time.utc(2026, 9, 10, 0)) }

  def zone = ActiveSupport::TimeZone[org.time_zone]
  def assign(pattern = day_shift, who: user, **attrs) = create(:user_work_pattern, user: who, work_pattern: pattern, **attrs)

  def punch(date, from, to, who: user, **attrs)
    clock_in = zone.parse("#{date} #{from}")
    clock_out = to && zone.parse("#{date} #{to}")
    clock_out += 1.day if clock_out && clock_out <= clock_in
    create(:attendance_record, user: who, work_date: Date.parse(date), clock_in:, clock_out:, status: to ? :clocked_out : :working, **attrs)
  end

  def close(label, status: :submitted, who: user, **attrs) = create(:monthly_attendance_summary, user: who, year_month: label, status:, **attrs)
  def preview(*dates, by: hr, who: user) = described_class.preview(operator: by, user: who, dates:)
  def run(*dates, by: hr, who: user) = described_class.call(operator: by, user: who, dates:, digest: preview(*dates, by:, who:).digest)

  describe "計算（#1〜#9）" do
    def hours(record) = record.reload.slice(:actual_work_hours, :legal_overtime_hours, :deep_night_hours).values.map(&:to_f)

    it "日勤で 2 時間の時間外が付き、所定の時刻から決まる 5 列は判定しない（#1）" do
      record = punch("2026-08-03", "09:00", "20:00")
      assign
      run("2026-08-03")
      expect(hours(record)).to eq([ 10.0, 2.0, 0.0 ])
      expect(record).to have_attributes(work_pattern: day_shift, late_early_status: "unconfirmed", is_late: nil, late_minutes: nil,
                                        is_early_leave: nil, early_leave_minutes: nil, scheduled_overtime_hours: nil)
    end

    it "夜勤は深夜も計算する（#2）" do
      record = punch("2026-08-03", "22:00", "07:00")
      assign(night_shift)
      run("2026-08-03")
      expect(hours(record)).to eq([ 8.0, 0.0, 6.23 ])
    end

    it "所定と違う時刻の出勤でも、遅刻・早退を付けない（#3・#4・#5）" do
      shifted = punch("2026-08-03", "13:00", "22:00")
      assign(start_date: Date.new(2026, 8, 3), end_date: Date.new(2026, 8, 3))
      early = punch("2026-08-04", "00:30", "07:00")
      assign(night_shift, start_date: Date.new(2026, 8, 4), end_date: Date.new(2026, 8, 4))
      midnight = punch("2026-08-05", "23:50", "09:00")
      assign(create(:work_pattern, start_time: "00:00", end_time: "09:00"), start_date: Date.new(2026, 8, 5))
      run("2026-08-03", "2026-08-04", "2026-08-05")
      expect(hours(shifted).first).to eq(8.0)
      expect(hours(early)).to eq([ 5.5, 0.0, 3.82 ])
      expect(hours(midnight).first(2)).to eq([ 8.17, 0.17 ])
      expect([ shifted, early, midnight ].map(&:is_late)).to all(be_nil)
    end

    it "週 6 日目なら、期の時間外に 8 時間が付く。フレックスなら付かない（#6）" do
      assign
      (3..7).each { punch("2026-08-0#{_1}", "09:00", "18:00", work_pattern: day_shift).then { |r| Clockings::Recalculate.call(record: r) } }
      punch("2026-08-08", "09:00", "18:00")
      change = preview("2026-08-08").periods.sole
      expect([ change.before, change.after ].map { _1[:total_overtime_hours].to_f }).to eq([ 0.0, 8.0 ])

      day_shift.update!(flextime: true, core_time_start: "10:00", core_time_end: "15:00")
      expect(preview("2026-08-08").periods.sole.after[:total_overtime_hours]).to eq(0)
    end

    it "休憩より短い勤務は 0 時間で計算済みになる（#7）" do
      record = punch("2026-08-03", "09:00", "09:30")
      assign
      run("2026-08-03")
      expect(hours(record)).to eq([ 0.0, 0.0, 0.0 ])
    end

    it "半休は半休の休憩で計算する（#8）" do
      record = punch("2026-08-03", "14:00", "18:30", status: :morning_half, leave_type: create(:leave_type))
      assign
      expect(run("2026-08-03").days.sole.break_minutes).to eq(30)
      expect(hours(record).first).to eq(4.0)
    end

    it "あとから計算し直しても、遅刻・早退を付けない" do
      record = punch("2026-08-03", "13:00", "22:00")
      assign
      run("2026-08-03")
      Clockings::Recalculate.call(record: record.reload)
      expect(record.reload).to have_attributes(is_late: nil, actual_work_hours: 8)
    end
  end

  describe "対象でない日は、全体を拒む" do
    before { punch("2026-08-04", "09:00", "18:00") }

    def expect_rejected(*dates, **)
      expect { preview(*dates, **) }.to raise_error(described_class::NotEligibleError)
      expect(AttendanceRecord.backfilled).to be_empty
    end

    it "退勤が未入力（#10）・割当がない（#11）" do
      expect_rejected("2026-08-04")
      assign
      punch("2026-08-03", "09:00", nil)
      expect_rejected("2026-08-03", "2026-08-04")
      expect { preview("2026-08-04") }.not_to raise_error
    end

    it "提出済・確定の期。開いた期の日と混ぜても全体を拒む（#15）" do
      assign
      punch("2026-07-06", "09:00", "18:00")
      row = close("2026-07")
      expect_rejected("2026-07-06", "2026-08-04")
      row.update!(status: :finalized)
      expect_rejected("2026-07-06")
      row.update!(status: :deferred, deferral_reason: "直す")
      expect { preview("2026-07-06", "2026-08-04") }.not_to raise_error # #16
    end

    it "パターンのある日（#20）・打刻のない日（#12）・空の選択・不正な日付" do
      assign
      punch("2026-08-05", "09:00", "18:00", work_pattern: day_shift)
      create(:attendance_record, user:, work_date: Date.new(2026, 8, 6), status: :on_leave, clock_in: nil, leave_type: create(:leave_type))
      expect_rejected("2026-08-05")
      expect_rejected("2026-08-06")
      expect_rejected("2026-08-04", "2026-08-09")
      expect_rejected
      expect_rejected("x")
    end

    it "別の社員の日は、同じ日付でも触らない" do
      other = create(:user)
      untouched = punch("2026-08-04", "09:00", "18:00", who: other)
      assign
      run("2026-08-04")
      expect(untouched.reload).to have_attributes(work_pattern_id: nil, actual_work_hours: nil)
    end
  end

  describe "パターン" do
    it "その勤務日に有効な割当を写す。パターンが今は無効でもよい（#25）" do
      record = punch("2026-08-03", "09:00", "18:00")
      assign(start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 3))
      assign(night_shift, start_date: Date.new(2026, 8, 4))
      day_shift.update!(active: false)
      run("2026-08-03")
      expect(record.reload.work_pattern).to eq(day_shift)
    end
  end

  describe "確認と実行" do
    let!(:record) { punch("2026-08-03", "09:00", "18:00") }
    let!(:assignment) { assign }

    it "確認だけでは、記録・印・履歴・通知のどれも変わらない（#35）" do
      punch("2026-07-31", "09:00", "18:00")
      august = close("2026-08", status: :deferred, deferral_reason: "x")
      expect { preview("2026-07-31", "2026-08-03") }
        .not_to change { [ record.reload.attributes, august.reload.attributes, AttendanceHistory.count, Notification.count ] }
    end

    it "確認のあとで割当・パターン・打刻が変われば、全体を取り消す（#18）" do
      digest = preview("2026-08-03").digest
      changes = [ -> { assignment.update!(work_pattern: create(:work_pattern)) }, -> { assignment.work_pattern.update!(break_minutes: 90) },
                  -> { record.update!(clock_out: record.clock_out + 1.hour) } ]
      changes.each do |change|
        change.call
        expect { described_class.call(operator: hr, user:, dates: [ "2026-08-03" ], digest:) }.to raise_error(described_class::StaleError)
        expect(record.reload).to have_attributes(work_pattern_id: nil, late_early_status: "automatic")
        digest = preview("2026-08-03").digest
      end
    end

    it "二度押しは拒む（#18）" do
      digest = preview("2026-08-03").digest
      call = -> { described_class.call(operator: hr, user:, dates: [ "2026-08-03" ], digest:) }
      call.call
      expect(&call).to raise_error(described_class::NotEligibleError)
      expect(AttendanceHistory.pattern_backfilled.count).to eq(1)
    end

    it "計算できなければ、先に計算した日も含めて取り消す" do
      punch("2026-08-04", "09:00", "18:00")
      digest = preview("2026-08-03", "2026-08-04").digest
      original = Clockings::Recalculate.method(:call)
      allow(Clockings::Recalculate).to receive(:call) { |record:| original.call(record:) if record.work_date.day == 3 }
      expect { described_class.call(operator: hr, user:, dates: %w[2026-08-03 2026-08-04], digest:) }.to raise_error(described_class::CalculationFailedError)
      expect(AttendanceRecord.backfilled).to be_empty
    end
  end

  describe "締めとの照合（R6）" do
    # 7/26（日）〜30 と 8/1（土）は計算済み。7/31 が未割当
    before do
      assign
      %w[07-27 07-28 07-29 07-30 08-01].each { |d| Clockings::Recalculate.call(record: punch("2026-#{d}", "09:00", "18:00", work_pattern: day_shift)) }
      punch("2026-07-31", "09:00", "18:00")
      hr
    end

    it "その日の期に締めの行がなく、次の期が締まっていれば、照合して印を付け、知らせる（#17）" do
      august = close("2026-08")
      change = preview("2026-07-31").periods
      expect(change.map { [ _1.label, _1.saved?, _1.after[:total_overtime_hours].to_f ] }).to eq([ [ "2026-07", false, 0.0 ], [ "2026-08", true, 8.0 ] ])
      run("2026-07-31")
      expect(august.reload).to be_recalculation_needed
      expect(Notification.summary_outdated.where(target_user: hr).count).to eq(1)
    end

    it "その日の期に締めの行があれば、再提出時の照合に任せる（#17）" do
      close("2026-07", status: :deferred, deferral_reason: "x")
      august = close("2026-08")
      run("2026-07-31")
      expect(august.reload).not_to be_recalculation_needed
      MonthlySummaries::Submit.call(user:, period: AttendancePeriod.new(organization: org, year_month: "2026-07"))
      expect(august.reload).to be_recalculation_needed
    end

    it "間の期だけ締まっていても、選んだ日の期が開いていれば受け付ける（#21）" do
      close("2026-07")
      punch("2026-06-10", "09:00", "18:00")
      punch("2026-08-10", "09:00", "18:00")
      expect(run("2026-06-10", "2026-08-10").days.size).to eq(2)
    end
  end

  describe "監査と通知（R12）" do
    it "日ごとに監査を残し、本人へ 1 通知らせる" do
      assign
      punch("2026-08-03", "09:00", "20:00")
      punch("2026-08-04", "09:00", "18:00")
      close("2026-08", status: :deferred, deferral_reason: "x", total_work_hours: 100, total_overtime_hours: 3)
      run("2026-08-03", "2026-08-04")
      history = AttendanceHistory.pattern_backfilled.order(:event_date)
      expect(history.map { [ _1.event_date.day, _1.actor, _1.user ] }).to eq([ [ 3, hr, user ], [ 4, hr, user ] ])
      expect(history.first.note).to include(day_shift.name, "09:00〜18:00", "休憩 60 分", "実労働 10.0", "遅刻・早退は未確認", "2026-08 の締めの保存値: 総労働 100.0・総残業 3.0")
      expect(history.first.note).not_to include("本人による実行")
      body = Notification.pattern_backfilled.where(target_user: user).sole.body
      expect(body).to include("2026-08-03（労働時間 10.0 時間・勤務パターンの休憩 60 分）", "2026-08-04", "遅刻・早退は判定していません", "提出する前に打刻変更", "人事へ")
    end

    it "人事が自分の記録に行えば、監査に残り、通知は送らない（#24）。退職者にも送らない（#36）" do
      assign(who: hr)
      punch("2026-08-03", "09:00", "18:00", who: hr)
      run("2026-08-03", who: hr)
      expect(AttendanceHistory.pattern_backfilled.sole.note).to include("本人による実行")

      assign
      punch("2026-08-03", "09:00", "18:00")
      user.update!(active: false)
      run("2026-08-03")
      expect(Notification.pattern_backfilled).to be_empty
    end

    it "通知に失敗しても、実行は成功のまま残る" do
      assign
      record = punch("2026-08-03", "09:00", "18:00")
      digest = preview("2026-08-03").digest
      allow(Notifier).to receive(:call).and_raise("x")
      described_class.call(operator: hr, user:, dates: [ "2026-08-03" ], digest:)
      expect(record.reload.actual_work_hours).to eq(8)
    end
  end

  describe "権限とテナント（R14）" do
    it "人事以外と、別の組織の人事は、どちらの入口でも拒む" do
      assign
      record = punch("2026-08-03", "09:00", "18:00")
      outsider = ActsAsTenant.with_tenant(create(:organization)) { create(:user, :hr_admin) }
      [ create(:user, :manager_role), outsider ].each do |operator|
        expect { preview("2026-08-03", by: operator) }.to raise_error(Pundit::NotAuthorizedError)
        expect { described_class.call(operator:, user:, dates: [ "2026-08-03" ], digest: "x") }.to raise_error(Pundit::NotAuthorizedError)
      end
      expect(record.reload.work_pattern_id).to be_nil
    end
  end

  it "未確認の日に遅刻などの値を入れると、DB が拒む" do
    assign
    record = punch("2026-08-03", "09:00", "18:00")
    run("2026-08-03")
    expect { AttendanceRecord.transaction(requires_new: true) { record.reload.update_columns(is_late: false) } }.to raise_error(ActiveRecord::StatementInvalid, /undetermined_late_early/)
  end

  it "別の組織の勤務パターンは、モデルの検証が拒む" do
    foreign = ActsAsTenant.with_tenant(create(:organization)) { create(:work_pattern) }
    record = build(:attendance_record, user:, work_pattern_id: foreign.id)
    record.validate
    expect(record.errors[:work_pattern]).to include("は同一組織でなければなりません") # gem の検証でも invalid になるため、文言で見分ける
  end

  it "長すぎる日付の文字列も、対象外として断る" do
    expect { preview("1" * 200) }.to raise_error(described_class::NotEligibleError)
  end

  it "無効になった人事は実行できない" do
    create(:user, :hr_admin) # 最後の人事は無効にできない
    hr.update!(active: false)
    expect { preview("2026-08-03") }.to raise_error(Pundit::NotAuthorizedError)
  end

  it "候補の一覧は、別の組織の文脈では「該当なし」と答えず止まる" do
    user
    ActsAsTenant.with_tenant(create(:organization)) do
      expect { Clockings::BackfillCandidates.call(user:) }.to raise_error(ArgumentError, /with_tenant/)
    end
  end

  it "終わった期に締めがなければ示す。まだ終わっていない期と、時間外だけが変わる次の期では示さない" do
    assign
    punch("2026-07-31", "09:00", "18:00")
    punch("2026-09-01", "09:00", "18:00")
    result = preview("2026-07-31", "2026-09-01")
    expect(result.periods.to_h { [ _1.label, _1.without_closing? ] }).to eq("2026-07" => true, "2026-08" => false, "2026-09" => false)
    close("2026-07", status: :deferred, deferral_reason: "x")
    expect(preview("2026-07-31").periods.first).not_to be_without_closing
  end

  # 日次処理は前日を含む期の行を作るので、締め日の翌日のうちは、まだ作られることがある
  it "締めがないと示すのは、締め日の翌々日から" do
    assign
    punch("2026-08-31", "09:00", "18:00")
    { [ 9, 1 ] => false, [ 9, 2 ] => true }.each do |(month, day), shown|
      travel_to(zone.local(2026, month, day, 1))
      expect(preview("2026-08-31").periods.first.without_closing?).to be(shown)
    end
  end

  describe "行ロック（R13）" do
    include ConcurrencyHelpers
    self.use_transactional_tests = false

    after { purge_append_only_and_truncate! }

    it "締めの行と勤怠の行が別の処理に押さえられていれば、空くのを待つ" do
      assign
      record = punch("2026-08-03", "09:00", "18:00")
      summary = close("2026-08", status: :deferred, deferral_reason: "x")
      digest = preview("2026-08-03").digest
      [ summary, record ].each do |held|
        hold_row_lock(held.class, held.id, org:) do
          expect do
            AttendanceRecord.transaction do
              ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '100ms'")
              described_class.call(operator: hr, user:, dates: [ "2026-08-03" ], digest:)
            end
          end.to raise_error(ActiveRecord::LockWaitTimeout) { |e| expect(e.sql).to match(/FROM "#{held.class.table_name}".*FOR UPDATE/m) } # 更新まで進んでから待つのでは、古い値で判定している
        end
      end
    end
  end
end
