# frozen_string_literal: true

Rails.application.routes.draw do
  devise_for :users, skip: [ :registrations ]

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Render dynamic PWA files from app/views/pwa/* (remember to link manifest in application.html.erb)
  # get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  # get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  namespace :admin do
    resources :users, except: :destroy do
      member do
        patch :deactivate
        patch :activate
        patch :resend_invitation
      end
      resources :user_work_patterns, only: %i[new create edit update] do
        member do
          patch :deactivate
          patch :activate
        end
      end
      resource :pattern_backfill, only: %i[new create] # 未割当の日を後から計算に入れる（SPEC §6.1）
      resource :late_early_settlement, only: %i[create destroy] # その日の遅刻・早退を「問わない」で終える・戻す（同）
      resources :leave_balances, only: %i[new create edit update]   # ← 追加（フラット controller）
    end
    resources :work_patterns, except: :destroy do
      member do
        patch :deactivate
        patch :activate
      end
    end
    resources :leave_types, except: :destroy do
      member do
        patch :deactivate
        patch :activate
      end
    end
    resources :company_calendars, except: :show
    namespace :company_calendars do
      resource :import, only: %i[new create]
      resource :legal_holiday_generation, only: %i[new create]
    end
    resources :reason_templates, except: :destroy do
      member do
        patch :deactivate
        patch :activate
      end
    end
    resource :organization_setting, only: %i[edit update] # singular（0b-5 設計 §4）
  end

  resource :clocking, only: [] do
    post :clock_in
    post :clock_out
  end

  resources :proxy_clockings, only: %i[index] do
    member do
      post :clock_in    # :id = 対象社員 id
      post :clock_out
    end
  end

  resources :leave_requests, only: %i[index new create] do
    collection { get :preview }   # ← Task 14 で使用（ここで定義しておく）
    member { patch :cancel; patch :request_withdrawal }
  end

  resources :clock_change_requests, only: %i[index new create] do
    member { patch :cancel; patch :request_withdrawal }
  end

  resources :holiday_work_requests, only: %i[index new create] do
    member { patch :cancel }
  end

  resources :approval_assignments, only: %i[index] do
    member do
      patch :approve
      patch :reject
    end
  end

  resources :overtime_limits, only: %i[index] # 残業の上限（SPEC §8.2）

  resources :monthly_attendance_summaries, only: %i[index show] do
    collection do
      patch :bulk_finalize
      get :summary_csv
      post :backfilled_summary_csv # 後から計算に入れた日のある行を、選んで入れる（監査を書く）
    end
    member do
      patch :submit
      patch :finalize
      patch :defer
      get :detail_csv
    end
  end

  # 欠勤確定（§6.10）。destroy = 却下(dismiss)・:id は AbsenceCandidate#id（候補は ephemeral・§11④）
  resources :absence_confirmations, only: %i[index create destroy]

  # 欠勤確定の取消（§6.10・4-2c-3b）。POST のみ — 確定済み AR を work_date で指す（:id 型衝突回避・設計 D3）
  resources :absence_cancellations, only: %i[create]

  resources :notifications, only: %i[index update]
  resource :notification_preferences, only: %i[edit update] # singular（current_user 自身の設定）

  root "home#show"
end
