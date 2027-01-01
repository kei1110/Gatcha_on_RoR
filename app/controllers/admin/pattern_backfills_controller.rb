# frozen_string_literal: true

module Admin
  # 勤務パターンが未割当のまま打刻した日を、後から計算に入れる（SPEC §6.1）。new = 確認・create = 実行
  class PatternBackfillsController < BaseController
    before_action :set_user

    rescue_from Clockings::BackfillPattern::NotEligibleError do
      redirect_to admin_user_path(@user, anchor: "unassigned-days"), status: :see_other,
                  alert: "計算に入れられない日か、すでに計算済みの日が含まれています。一覧から選び直してください"
    end
    rescue_from Clockings::BackfillPattern::CalculationFailedError do |e|
      Rails.error.report(e, handled: true)
      redirect_to admin_user_path(@user, anchor: "unassigned-days"), status: :see_other,
                  alert: "#{e.message} の労働時間を計算できなかったため、どの日も計算に入れていません"
    end

    def new
      @result = Clockings::BackfillPattern.preview(operator: current_user, user: @user, dates: params[:dates])
    end

    def create
      result = Clockings::BackfillPattern.call(operator: current_user, user: @user, dates: params[:dates], digest: params[:digest])
      contact = "。退職した社員には通知されません。別の方法で知らせてください" unless @user.active?
      redirect_to admin_user_path(@user), status: :see_other, notice: "#{result.days.size} 日を計算に入れました#{contact}"
    rescue Clockings::BackfillPattern::StaleError
      flash.now[:alert] = "確認したあとで内容が変わりました。もう一度確かめてください"
      new
      render :new, status: :unprocessable_entity
    end

    private

    # 他テナント user_id は scope 経由 find で 404（IDOR・SPEC §3.4）
    def set_user
      @user = policy_scope([ :admin, User ]).find(params[:user_id])
      authorize [ :admin, @user ], :backfill_pattern?
    end
  end
end
