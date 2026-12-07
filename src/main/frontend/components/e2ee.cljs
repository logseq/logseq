(ns frontend.components.e2ee
  (:require [clojure.string :as string]
            [frontend.common.crypt :as crypt]
            [frontend.context.i18n :refer [t]]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]
            [io.factorhouse.hsx.core :as hsx]))

(hsx/defc e2ee-request-new-password
  [password-promise]
  (let [[password set-password!] (hooks/use-state "")
        [password-confirm set-password-confirm!] (hooks/use-state "")
        [matched? set-matched!] (hooks/use-state nil)
        on-submit (fn []
                    (p/resolve! password-promise password)
                    (shui/dialog-close!))]
    [:div.e2ee-password-modal-overlay
     [:div.encryption-password.max-w-2xl.e2ee-password-modal-content.flex.flex-col.gap-8.p-4
      [:div.text-2xl.font-medium (t :encryption/set-password-title)]

      [:div.init-remote-pw-tips.space-x-4.hidden.sm:flex
       [:div.flex-1.flex.items-center
        [:span.px-3.flex (ui/icon "key")]
        [:p (t :encryption/remember-password-rich)]]

       [:div.flex-1.flex.items-center
        [:span.px-3.flex (ui/icon "lock")]
        [:p (t :encryption/cloud-password-rich)]]]

      [:div.flex.flex-col.gap-4
       (shui/toggle-password
        {:placeholder (t :encryption/enter-password)
         :value password
         :on-change (fn [e] (set-password! (-> e .-target .-value)))
         :on-blur (fn []
                    (when-not (string/blank? password-confirm)
                      (set-matched! (= password-confirm password))))})

       [:div.flex.flex-col.gap-2
        (shui/toggle-password
         {:placeholder (t :encryption/enter-password-again)
          :value password-confirm
          :on-change (fn [e] (set-password-confirm! (-> e .-target .-value)))
          :on-blur (fn [] (set-matched! (= password-confirm password)))})

        (when (false? matched?)
          [:div.text-warning.text-sm
           (t :encryption/password-not-matched)])]

       (shui/button
        {:on-click on-submit
         :disabled (or (string/blank? password)
                       (false? matched?))}
        (t :ui/submit))]]]))

(defn- keep-enter-in-password-form
  [^js event]
  ;; The global shortcuts can cancel Enter's default form submission.
  (when (= "Enter" (.-key event))
    (.stopPropagation event)))

(hsx/defc e2ee-request-password
  [password-promise]
  (let [[password set-password!] (hooks/use-state "")
        blank-password? (string/blank? password)]
    [:div.e2ee-password-modal-overlay
     [:div.e2ee-password-modal-content.flex.flex-col.gap-8.p-4
      [:div.text-2xl.font-medium (t :encryption/enter-password-title)]
      [:form.flex.flex-col.gap-4
       {:on-key-down keep-enter-in-password-form
        :on-submit (fn [^js event]
                     (.preventDefault event)
                     (when-not blank-password?
                       (p/resolve! password-promise password)
                       (shui/dialog-close!)))}
       (shui/toggle-password
        {:value password
         :on-change (fn [e]
                      (set-password! (-> e .-target .-value)))})
       (shui/button
        {:type "submit"
         :disabled blank-password?}
        (t :ui/submit))]]]))

(hsx/defc e2ee-password-to-decrypt-private-key
  [encrypted-private-key private-key-promise]
  (let [[password set-password!] (hooks/use-state "")
        [decrypt-fail? set-decrypt-fail!] (hooks/use-state false)
        [submitting? set-submitting!] (hooks/use-state false)
        submit-disabled? (or submitting? (string/blank? password))
        on-submit (fn [^js event]
                    (.preventDefault event)
                    (when-not submit-disabled?
                      (set-submitting! true)
                      (->
                       (p/let [private-key (crypt/<decrypt-private-key password encrypted-private-key)]
                         (state/<invoke-db-worker :thread-api/save-e2ee-password password)
                         (p/resolve! private-key-promise private-key)
                         (shui/dialog-close!))
                       (p/catch (fn [e]
                                  (when (= "decrypt-private-key" (ex-message e))
                                    (set-decrypt-fail! true))))
                       (p/finally #(set-submitting! false)))))]
    [:div.e2ee-password-modal-overlay
     [:div.e2ee-password-modal-content.flex.flex-col.gap-8.p-4
      [:div.text-2xl.font-medium (t :encryption/enter-password-title)]
      [:form.flex.flex-col.gap-4
       {:on-key-down keep-enter-in-password-form
        :on-submit on-submit}
       [:div.flex.flex-col.gap-1
        (shui/toggle-password
         {:value password
          :on-change (fn [e]
                       (set-decrypt-fail! false)
                       (set-password! (-> e .-target .-value)))})
        (when decrypt-fail? [:p.text-warning.text-sm (t :encryption/wrong-password)])]
       (shui/button
        {:type "submit"
         :disabled submit-disabled?}
        (t :ui/submit))]]]))
