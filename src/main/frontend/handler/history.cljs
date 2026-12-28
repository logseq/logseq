(ns ^:no-doc frontend.handler.history
  (:require [frontend.db :as db]
            [frontend.handler.editor :as editor]
            [frontend.handler.route :as route-handler]
            [frontend.persist-db.browser :as db-browser]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.functions :refer [debounce]]
            [logseq.db :as ldb]
            [promesa.core :as p]))

(defn- restore-cursor!
  [{:keys [editor-cursors block-content undo?]}]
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
        (editor/edit-block! block pos
                            {:container-id container-id
                             :custom-content block-content})))))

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
  (let [{:keys [ui-state-str undo?] :as data} result]
    (if ui-state-str
      (let [{:keys [old-state new-state]} (ldb/read-transit-str ui-state-str)]
        (if undo? (restore-app-state! old-state) (restore-app-state! new-state)))
      (restore-cursor! data)))
  (state/set-state! :history/paused? false))

(defonce ^:private *last-action
  ;; The last undo or redo asked for, until it's done
  (atom nil))

(defn- history-action!
  "Runs `action!`, an undo or redo, once the one asked for before it is
   done, however long that waited: each undoes or redoes what the one
   before left, as when each is quick, none taken twice or skipped."
  [action!]
  (let [action (p/handle (or @*last-action (p/resolved nil))
                         (fn [_ _] (action!)))]
    (reset! *last-action action)
    action))

(defn- undo-aux!
  [e]
  (when-not (:editor/code-block-context @state/state)
    (history-action!
     (fn []
       (when-let [repo (state/get-current-repo)]
         (util/stop e)
         (p/do!
          (state/set-state! [:editor/last-replace-ref-content-tx repo] nil)
          (editor/<before-history! true)
          (state/clear-editor-action!)
          ;; from here on, the editor the undo leaves isn't noted as one
          ;; edited (`frontend.handler.editor.lifecycle`)
          (state/set-state! :editor/op :undo)
          (p/let [result (state/<invoke-db-worker :thread-api/undo-redo-undo repo)]
            (restore-cursor-and-state! result))))))))
(defonce ^:private undo-debounced (debounce undo-aux! 20))

(defn- redo-aux!
  [e]
  (when-not (:editor/code-block-context @state/state)
    (history-action!
     (fn []
       (when-let [repo (state/get-current-repo)]
         (util/stop e)
         (p/do!
          (editor/<before-history! false)
          (state/clear-editor-action!)
          (state/set-state! :editor/op :redo)
          (p/let [result (state/<invoke-db-worker :thread-api/undo-redo-redo repo)]
            (restore-cursor-and-state! result))))))))
(defonce ^:private redo-debounced (debounce redo-aux! 20))

(defn- note-asked!
  "As the key is pressed, before the debounce: a way out of the editor
   waiting on a save leaves without saving what's typed meanwhile
   (`editor/<before-history!`)."
  []
  (when-not (:editor/code-block-context @state/state)
    (editor/note-history-asked!)))

(defn undo!
  ([] (undo! nil))
  ([e]
   (note-asked!)
   (undo-debounced e)))

(defn redo!
  ([] (redo! nil))
  ([e]
   (note-asked!)
   (redo-debounced e)))
