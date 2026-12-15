(ns frontend.handler.code
  "Codemirror editor related."
  (:require [clojure.string :as string]
            [frontend.db.async :as db-async]
            [frontend.fs :as fs]
            [frontend.handler.db-based.editor :as db-editor-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.global-config :as global-config-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.object :as gobj]
            [logseq.common.path :as path]
            [logseq.graph-parser.utf8 :as utf8]
            [promesa.core :as p]))

(defn- <graph-file?
  [repo path]
  (p/let [file (state/<invoke-db-worker :thread-api/pull repo [:db/id] [:file/path path])]
    (some? file)))

(defn- save-file!
  [repo path content]
  (p/let [graph-file? (<graph-file? repo path)]
    (if graph-file?
      ;; This fn assumes path is is already in db
      (db-editor-handler/save-file! path content)
      (when (util/electron?)
        (if (path/absolute? path)
          (do
            ;; Set global state first in case it's invalid edn
            (when (= path (global-config-handler/global-config-path))
              (global-config-handler/set-global-config-state! content)
              (state/pub-event! [:shortcut/refresh]))
            (fs/write-file! path content))
          (js/console.error "Saving relative file ignored" path content))))))

(defn- block-content
  [block]
  (or (:block/raw-title block)
      (:block/title block)
      (throw (js/Error. "Cannot save code editor block without block content"))))

(defn save-code-editor!
  []
  (let [{:keys [config state editor]} (get (state/get-state) :editor/code-block-context)]
    (when editor
      (state/set-block-component-editing-mode! false)
      (.save editor)
      (let [^js textarea (.getTextArea ^js editor)
            ^js ds (.-dataset textarea)
            value (gobj/get textarea "value")
            default-value (or (.-v ds) (gobj/get textarea "defaultValue"))
            repo (state/get-current-repo)
            block (or (:code-block config) (:block config))]
        (when (not= value default-value)
          ;; update default value for the editor initial state
          (set! ds -v value)
          (cond
            (= :code (:logseq.property.node/display-type block))
            (editor-handler/save-block-if-changed! block value)

            ;; save block content
            (:block/uuid config)
            (p/let [block (db-async/<get-block repo (:block/uuid config) {:children? false})]
              (let [content (block-content block)
                    {:keys [start_pos end_pos]} (:pos_meta @(:code-options state))
                    offset 2
                    raw-content (utf8/encode content) ;; NOTE: :pos_meta is based on byte position
                    prefix (utf8/decode (.slice raw-content 0 (- start_pos offset)))
                    surfix (utf8/decode (.slice raw-content (- end_pos offset)))
                    new-content (if (string/blank? value)
                                  (str prefix surfix)
                                  (str prefix value "\n" surfix))]
                ;; The block is fetched asynchronously: by now a click on another block
                ;; may have opened that block's editor, whose text must stay its own.
                (when (= (:block/uuid (state/get-edit-block)) (:block/uuid block))
                  (state/set-edit-content! (state/get-edit-input-id) new-content))
                (editor-handler/save-block-if-changed! block new-content)))

            (not-empty (:file-path config))
            (save-file! repo (:file-path config) value)

            :else
            nil))))))
