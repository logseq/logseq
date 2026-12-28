(ns ^:no-doc frontend.handler.history
  (:require [frontend.db :as db]
            [frontend.handler.editor :as editor]
            [frontend.handler.route :as route-handler]
            [frontend.persist-db.browser :as db-browser]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.functions :refer [debounce]]
            [lambdaisland.glogi :as log]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(defn- restore-cursor!
  "Returns, when there's `typed` (`editor/typed-after-press!`), what waits
   for it to be in the editor."
  [{:keys [editor-cursors block-content undo? typed]}]
  (let [cursor (if undo?
                 (first editor-cursors)
                 (or (last editor-cursors) (first editor-cursors)))
        {:keys [selected-block-uuids selection-direction block-uuid container-id start-pos end-pos]} cursor
        selected-blocks (when (seq selected-block-uuids)
                          (->> selected-block-uuids
                               (mapcat util/get-blocks-by-id)
                               vec))
        pos (if undo? (or start-pos end-pos) (or end-pos start-pos))]
    (if (seq selected-blocks)
      (state/exit-editing-and-set-selected-blocks! selected-blocks selection-direction)
      (when-let [block (db/pull [:block/uuid block-uuid])]
        ;; what's typed after the key, the undo or redo waiting, is in the
        ;; editor it opens: typed again there, as with no wait, or as typed
        (if-let [{typed-block :block typed-pos :pos :keys [content start] :as in-editor}
                 (when typed
                   (editor/typed-content block (or block-content (:block/title block)) pos container-id typed))]
          (p/do!
           (editor/edit-block! typed-block typed-pos
                               {:container-id (:container-id in-editor)
                                :custom-content content})
           (editor/typed-in! typed-block content typed-pos start (:more? typed)))
          (do
            (editor/edit-block! block pos
                                {:container-id container-id
                                 :custom-content block-content})
            nil))))))

(defn- restore-app-state!
  [state]
  (let [route-data (:route-data state)
        current-route (:route-match @state/state)
        current-route-data (db-browser/get-route-data current-route)]
    (when (and (not= route-data current-route-data) route-data
               (contains? #{:home :page :page-block :all-journals} (:to route-data)))
      (route-handler/redirect! route-data))
    (swap! state/state merge (dissoc state :route-data))))

(defn- restore-cursor-and-state!
  [result]
  (state/set-state! :history/paused? true)
  (let [{:keys [ui-state-str undo?] :as data} result
        restored (if ui-state-str
                   (let [{:keys [old-state new-state]} (ldb/read-transit-str ui-state-str)]
                     (if undo? (restore-app-state! old-state) (restore-app-state! new-state))
                     nil)
                   (restore-cursor! data))]
    (state/set-state! :history/paused? false)
    restored))

(defonce ^:private *last-action
  ;; The last undo or redo asked for, until it's done
  (atom nil))

(defn- history-action!
  "Runs `action!`, an undo or redo, its key pressed `pressed`
   (`editor/history-pressed!`), once the one asked for before it is done,
   however long that waited: each undoes or redoes what the one before
   left, as when each is quick, none taken twice or skipped. One not done,
   a save it waited on failed (`editor/<before-history!`), doesn't stop
   the next: that failure is the save's own, logged as it is."
  [action! pressed]
  (editor/history-begun! pressed)
  (let [action (p/handle (or @*last-action (p/resolved nil))
                         (fn [_ _] (action!)))]
    (reset! *last-action action)
    (p/handle action
              (fn [_ error]
                (when pressed
                  (editor/history-done! pressed error))
                (when error
                  (if (= ::editor/save-failed (:type (ex-data error)))
                    (log/warn :history-not-done {:reason :save-failed})
                    (log/error :history-failed error)))))
    action))

(defn- undo-aux!
  [e pressed]
  (when-not (:editor/code-block-context @state/state)
    (history-action!
     (fn []
       (when-let [repo (state/get-current-repo)]
         (util/stop e)
         (p/do!
          (state/set-state! [:editor/last-replace-ref-content-tx repo] nil)
          (editor/<before-history! true pressed)
          (state/clear-editor-action!)
          ;; from here on, the editor the undo leaves isn't noted as one
          ;; edited (`frontend.handler.editor.lifecycle`)
          (state/set-state! :editor/op :undo)
          (p/let [result (state/<invoke-db-worker :thread-api/undo-redo-undo repo)]
            (restore-cursor-and-state! (assoc result :typed (editor/typed-after-press! pressed)))))))
     pressed)))
(defonce ^:private undo-debounced (debounce undo-aux! 20))

(defn- redo-aux!
  [e pressed]
  (when-not (:editor/code-block-context @state/state)
    (history-action!
     (fn []
       (when-let [repo (state/get-current-repo)]
         (util/stop e)
         (p/do!
          (editor/<before-history! false pressed)
          (state/clear-editor-action!)
          (state/set-state! :editor/op :redo)
          (p/let [result (state/<invoke-db-worker :thread-api/undo-redo-redo repo)]
            (restore-cursor-and-state! (assoc result :typed (editor/typed-after-press! pressed)))))))
     pressed)))
(defonce ^:private redo-debounced (debounce redo-aux! 20))

(defn- pressed!
  "As the key is pressed, before the debounce: a way out of the editor
   waiting on a save leaves without saving what's typed meanwhile, and
   what's typed after the key is kept for the editor the undo or redo opens
   (`editor/<before-history!`, `editor/history-pressed!`)."
  [kind]
  (when-not (:editor/code-block-context @state/state)
    (editor/history-pressed! kind)))

(defn undo!
  ([] (undo! nil))
  ([e]
   (undo-debounced e (pressed! :undo))))

(defn redo!
  ([] (redo! nil))
  ([e]
   (redo-debounced e (pressed! :redo))))
