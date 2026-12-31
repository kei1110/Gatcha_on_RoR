# frozen_string_literal: true

module Clockings
  # いま出勤すると、どの日の勤務になるか（SPEC §6.1）。暦日のままだと、22:00 始業の人の 0:30 の出勤が翌日の
  # 勤務に、0:00 始業の人の 23:50 の出勤が前日の勤務になる。出勤の書き込み・ボタンの活性・未割当の案内は
  # 必ずこの日付を使う（割れると、押せるのに拒否される）。退勤は勤務中の記録を探すので使わない。
  # 「最も近い始業の日」にしないのは、9:00 始業の人が 21:01 に出勤すると翌日の勤務になるため
  class WorkDate
    # 始業のどれだけ前からその日の勤務とみなすか。法定値ではなく運用上の目安で、テナント設定にはしない
    EARLY_MARGIN = 3.hours

    def self.for(user, now: Time.current)
      for_users(user.organization, [ user.id ], now:).fetch(user.id)
    end

    # { user_id => 日付 }。まとめて引くので、人数が増えても問い合わせは増えない
    def self.for_users(organization, user_ids, now: Time.current)
      zone = ActiveSupport::TimeZone[organization.time_zone]
      today = now.in_time_zone(zone).to_date
      ActsAsTenant.with_tenant(organization) do
        shifts = [ today - 1, today, today + 1 ].map { |date| scheduled_windows(user_ids, date, zone) }
        dates = user_ids.index_with { |id| today + offset(now, *shifts.map { _1[id] }) }
        keep_on_today(organization, dates, today)
      end
    end

    # 勤務パターンはその日に有効な割当から取る（未割当の日は nil）。日付ごとに違ってよい
    def self.scheduled_windows(user_ids, date, zone)
      UserWorkPattern.effective_on(date).where(user_id: user_ids).includes(:work_pattern).to_h do |assignment|
        [ assignment.user_id, ScheduledWindow.for(pattern: assignment.work_pattern, work_date: date, zone:) ]
      end
    end

    def self.offset(now, previous, current, following)
      # 前日の夜勤がまだ終わっていない。ただし当日の始業が近いか過ぎていれば、当日の勤務とみなす
      return -1 if previous && now < previous.end_at && !(current && now >= current.start_at - EARLY_MARGIN)
      # 翌日の始業が近い。ただし当日の始業も近いか勤務時間中なら、当日の勤務とみなす
      return 1 if following && now >= following.start_at - EARLY_MARGIN &&
                  !(current && now >= current.start_at - EARLY_MARGIN && now < current.end_at)

      0
    end

    # 前日・翌日に寄せると記録や休日労働が失われる人は、当日の勤務に戻す（SPEC §6.1）。
    # 寄せる先が全休: 打刻できない日なので、呼び出されて働いた時間を記録できない。
    # 当日の休日出勤: 隣の日に寄せると休日労働に数えられない
    def self.keep_on_today(organization, dates, today)
      moved = dates.reject { |_, date| date == today }
      return dates if moved.empty?

      around = (today - 1)..(today + 1)
      records = AttendanceRecord.where(user_id: moved.keys, work_date: around).index_by { [ _1.user_id, _1.work_date ] }
      # 申請中も含める。出勤のあとで承認されると、その日の記録に休日出勤の印が付くため（HolidayWorkRequests::ApplyApproval）
      requested = HolidayWorkRequest.where(requester_id: moved.keys, work_date: around, approval_status: %i[applying approved])
                                    .pluck(:requester_id, :work_date).to_set
      day_types = CompanyCalendarResolver.new(organization:).day_types(around.first, around.last)
      moved.each do |id, date|
        punched = ->(day) { records[[ id, day ]]&.clock_in.present? }
        holiday_work = requested.include?([ id, today ]) &&
                       if date > today
                         !punched.(today) # 当日の休日出勤を済ませていれば、翌日の勤務に早く来たとみなす
                       else
                         # 前日が平日か休日出勤の日か出勤済みなら、前日の夜勤とみなす
                         day_types.fetch(date) != :weekday && !requested.include?([ id, date ]) && !punched.(date)
                       end
        dates[id] = today if records[[ id, date ]]&.on_leave? || holiday_work
      end
      dates
    end

    private_class_method :scheduled_windows, :offset, :keep_on_today
  end
end
