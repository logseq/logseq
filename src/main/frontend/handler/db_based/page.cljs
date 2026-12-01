(ns frontend.handler.db-based.page
  "DB graph only page util fns"
  (:require [clojure.string :as string]
            [frontend.context.i18n :refer [t]]
            [frontend.db.async :as db-async]
            [frontend.handler.common.page :as page-common-handler]
            [frontend.handler.db-based.property :as db-property-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.notification :as notification]
            [frontend.state :as state]
            [logseq.db :as ldb]
            [logseq.shui.ui :as shui]
            [promesa.core :as p]))

(defn- <valid-tag?
  "Returns a boolean indicating whether the new tag passes all valid checks.
   When returning false, this fn also displays appropriate notifications to the user"
  [repo block-id tag-id]
  (p/let [result (state/<invoke-db-worker :thread-api/validate-block-tag repo block-id tag-id)]
    (if (:valid? result)
      true
      (let [payload (:payload result)]
        (notification/show! (:message payload) (:type payload))
        false))))

(defn add-tag [repo block-id tag-entity]
  ;; Check after save-current-block to get most up to date block content.
  (-> (editor-handler/save-current-block!)
      (p/then (fn [_]
                (<valid-tag? repo block-id (:db/id tag-entity))))
      (p/then (fn [valid?]
                (when valid?
                  (db-property-handler/set-block-property! block-id :block/tags (:db/id tag-entity)))))))

(defn convert-page-to-tag!
  "Converts a Page to a Tag"
  [page-entity]
  (let [repo (state/get-current-repo)]
    (p/let [tag-exists? (db-async/<page-exists? repo (:block/title page-entity) #{:logseq.class/Tag})]
      (cond tag-exists?
            (notification/show! (t :page.convert/page-to-tag-duplicate (:block/title page-entity)) :warning false)
            (:block/parent page-entity)
            (notification/show! (t :page.convert/page-to-tag-namespaced) :error false)
            (ldb/built-in? page-entity)
            (notification/show! (t :page.convert/page-to-tag-built-in) :error)
            :else
            (state/<invoke-db-worker :thread-api/convert-page-to-tag repo (:db/id page-entity))))))

(defn convert-tag-to-page!
  [entity]
  (let [repo (state/get-current-repo)]
    (p/let [page-exists? (db-async/<page-exists? repo (:block/title entity) #{:logseq.class/Page})
            class-children (db-async/<get-structured-children repo (:db/id entity))]
      (cond page-exists?
            (notification/show! (t :page.convert/tag-to-page-duplicate (:block/title entity)) :warning false)
            (ldb/built-in? entity)
            (notification/show! (t :page.convert/tag-to-page-built-in) :error)
            :else
            (if (seq class-children)
              (notification/show! (t :page.convert/tag-to-page-has-children) :error false)
              (let [convert-fn
                    (fn convert-fn [_]
                      (state/<invoke-db-worker :thread-api/convert-tag-to-page repo (:db/id entity)))]
                (-> (shui/dialog-confirm!
                     (t :page.convert/tag-to-page-confirm-desc)
                     {:id :convert-tag-to-page
                      :data-reminder :ok
                      :data-reminder-label (t :ui/dont-remind-me-again)
                      :cancel-label (t :ui/cancel)
                      :ok-label (t :ui/confirm)})
                    (p/then convert-fn))))))))

(defn <create-class!
  "Creates a class page and provides class-specific error handling"
  [title options]
  (-> (page-common-handler/<create! title (assoc options :class? true))
      (p/catch (fn [e]
                 (when (= :notification (:type (ex-data e)))
                   (notification/show! (get-in (ex-data e) [:payload :message])
                                       (get-in (ex-data e) [:payload :type])))
                 ;; Re-throw as we don't want to proceed with a nonexistent class
                 (throw e)))))

(defn- adjacent-reference
  [edit-content current-pos last-pattern]
  (when-let [tag-start (string/last-index-of (subs edit-content 0 current-pos) last-pattern)]
    (let [[_ target] (re-find #"\[\[([^\[\]\r\n]+)\]\]$" (subs edit-content 0 tag-start))]
      (when-not (string/blank? target)
        (string/trim target)))))

(defn- <get-referenced-node
  [repo reference]
  (p/let [node (db-async/<get-case-page repo reference)]
    ;; Name lookup also resolves journal titles using the configured format.
    (or node (db-async/<get-block repo reference {:children? false}))))

(defn tag-on-chosen-handler
  [chosen chosen-result class? edit-content current-pos last-pattern]
  (let [repo (state/get-current-repo)
        tag (string/trim chosen)
        edit-block (state/get-edit-block)
        create-opts {:redirect? false}
        existing-result? (:db/id chosen-result)]
    (when (:block/uuid edit-block)
      (p/let [result (when-not existing-result? ; page not exists yet
                       (if class?
                         (<create-class! tag create-opts)
                         (page-common-handler/<create! tag create-opts)))]
        (when class?
          (let [tag-entity (or (when existing-result? chosen-result) result)]
            (if-let [reference (adjacent-reference edit-content current-pos last-pattern)]
              (p/let [node (<get-referenced-node repo reference)
                      node (or node (p/do! (editor-handler/save-current-block!)
                                           (<get-referenced-node repo reference)))]
                (when-let [node-id (:block/uuid node)]
                  (p/do! (add-tag repo node-id tag-entity)
                         (notification/show! (t :page/added-tag-to-node (:block/title tag-entity) (:block/title node))))))
              (add-tag repo (:block/uuid edit-block) tag-entity))))))))
