# frozen_string_literal: true

module Admin
  # 後から計算に入れた日の遅刻・早退を「問わない」で終える（create）・未確認へ戻す（destroy）（SPEC §6.1）
  class LateEarlySettlementsController < BaseController
    before_action :set_user

    rescue_from Clockings::SettleLateEarly::NotEligibleError do
      back_to_list "選んだ日がないか、すでに変わった日が含まれています。一覧から選び直してください"
    end
    rescue_from Clockings::SettleLateEarly::ReasonRequiredError do
      back_to_list "理由を #{Clockings::SettleLateEarly::REASON_LIMIT} 文字までで入力してください（「その他」を選んだときは、内容も要ります）。日も選び直してください"
    end

    def create
      dates = Clockings::SettleLateEarly.waive(operator: current_user, user: @user, dates: params[:dates],
                                               reason: params[:reason], detail: params[:detail])
      done "#{dates.size} 日の遅刻・早退を「問わない」にしました"
    end

    def destroy
      dates = Clockings::SettleLateEarly.reopen(operator: current_user, user: @user, dates: params[:dates], reason: params[:reason])
      done "#{dates.size} 日を「未確認」に戻しました"
    end

    private

    def done(message)
      contact = "。退職した社員には通知されません。別の方法で知らせてください" unless @user.active?
      redirect_to admin_user_path(@user, anchor: "late-early-days"), status: :see_other, notice: "#{message}#{contact}"
    end

    def back_to_list(message)
      redirect_to admin_user_path(@user, anchor: "late-early-days"), status: :see_other, alert: message
    end

    # 他テナント user_id は scope 経由 find で 404（IDOR・SPEC §3.4）
    def set_user
      @user = policy_scope([ :admin, User ]).find(params[:user_id])
      authorize [ :admin, @user ], :settle_late_early?
    end
  end
end
