(ns ^:no-doc frontend.handler.editor
  (:require ["path" :as node-path]
            [clojure.set :as set]
            [clojure.string :as string]
            [clojure.walk :as w]
            [dommy.core :as dom]
            [frontend.commands :as commands]
            [frontend.components.block.comments-model :as comments-model]
            [frontend.components.block.selection :as block-selection]
            [frontend.config :as config]
            [frontend.context.i18n :refer [t]]
            [frontend.date :as date]
            [frontend.db :as db]
            [frontend.db.async :as db-async]
            [frontend.db.model :as db-model]
            [frontend.db.utils :as db-utils]
            [frontend.diff :as diff]
            [frontend.extensions.pdf.utils :as pdf-utils]
            [frontend.format.block :as block]
            [frontend.format.mldoc :as mldoc]
            [frontend.fs :as fs]
            [frontend.handler.assets :as assets-handler]
            [frontend.handler.block :as block-handler]
            [frontend.handler.common :as common-handler]
            [frontend.handler.common.editor :as editor-common-handler]
            [frontend.handler.db-based.editor :as db-editor-handler]
            [frontend.handler.export.html :as export-html]
            [frontend.handler.export.text :as export-text]
            [frontend.handler.notification :as notification]
            [frontend.handler.property :as property-handler]
            [frontend.handler.property.util :as pu]
            [frontend.handler.route :as route-handler]
            [frontend.handler.user :as user-handler]
            [frontend.mobile.util :as mobile-util]
            [frontend.modules.outliner.op :as outliner-op]
            [frontend.modules.outliner.tree :as tree]
            [frontend.modules.outliner.ui :as ui-outliner-tx]
            [frontend.search :as search]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [frontend.util.keycode :as keycode]
            [frontend.util.ref :as ref]
            [frontend.util.text :as text-util]
            [goog.dom :as gdom]
            [goog.dom.classes :as gdom-classes]
            [goog.object :as gobj]
            [goog.string :as gstring]
            [lambdaisland.glogi :as log]
            [logseq.common.config :as common-config]
            [logseq.common.util :as common-util]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.frontend.asset :as db-asset]
            [logseq.db.frontend.db :as db-db]
            [logseq.db.frontend.property :as db-property]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.mldoc :as gp-mldoc]
            [logseq.graph-parser.utf8 :as utf8]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.property :as outliner-property]
            [logseq.shui.dialog.core :as shui-dialog]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.ui :as shui]
            [medley.core :as medley]
            [promesa.core :as p]))

;; FIXME: should support multiple images concurrently uploading

(defonce *asset-uploading? (atom false))
(defonce *asset-uploading-process (atom 0))

(def clear-selection! state/clear-selection!)
(def edit-block! block-handler/edit-block!)

(defn- event-code
  [e]
  (or (gobj/getValueByKeys e "event_" "code")
      (gobj/get e "code")))

(defn- outliner-save-block!
  [block & {:as opts}]
  (outliner-op/save-block! block opts))

(defn get-block-own-order-list-type
  [block]
  (pu/lookup block :logseq.property/order-list-type))

(defn set-block-own-order-list-type!
  [block type]
  (when-let [uuid (:block/uuid block)]
    (property-handler/set-block-property! uuid :logseq.property/order-list-type (name type))))

(defn remove-block-own-order-list-type!
  [block]
  (when-let [uuid (:block/uuid block)]
    (property-handler/remove-block-property! uuid :logseq.property/order-list-type)))

(defn own-order-number-list?
  [block]
  (when-let [block (db/entity (:db/id block))]
    (= (get-block-own-order-list-type block) "number")))

(defn make-block-as-own-order-list!
  [block]
  (some-> block (set-block-own-order-list-type! "number")))

(defn toggle-blocks-as-own-order-list!
  [blocks]
  (when (seq blocks)
    (let [has-ordered?    (some own-order-number-list? blocks)
          blocks-uuids    (some->> blocks (map :block/uuid) (remove nil?))
          order-list-prop :logseq.property/order-list-type]
      (if has-ordered?
        (property-handler/batch-remove-block-property! blocks-uuids order-list-prop)
        (property-handler/batch-set-block-property! blocks-uuids order-list-prop "number")))))

(defn get-selection-and-format
  []
  (when-let [block (state/get-edit-block)]
    (when (:block/uuid block)
      (when-let [edit-id (state/get-edit-input-id)]
        (when-let [input (gdom/getElement edit-id)]
          (let [selection-start (util/get-selection-start input)
                selection-end (util/get-selection-end input)
                value (gobj/get input "value")
                selection (when (not= selection-start selection-end)
                            (subs value selection-start selection-end))
                selection-start (+ selection-start
                                   (count (take-while #(= " " %) selection)))
                selection-end (- selection-end
                                 (count (take-while #(= " " %) (reverse selection))))]
            {:selection-start selection-start
             :selection-end selection-end
             :selection (some-> selection
                                string/trim)
             :format (get block :block/format :markdown)
             :value value
             :block block
             :edit-id edit-id
             :input input}))))))

(defn- format-text!
  [pattern-fn]
  (when-let [m (get-selection-and-format)]
    (let [{:keys [selection-start selection-end format selection value edit-id input]} m
          pattern (pattern-fn format)
          pattern-count (count pattern)
          pattern-prefix (subs value (max 0 (- selection-start pattern-count)) selection-start)
          pattern-suffix (subs value selection-end (min (count value) (+ selection-end pattern-count)))
          already-wrapped? (= pattern pattern-prefix pattern-suffix)
          prefix (if already-wrapped?
                   (subs value 0 (- selection-start pattern-count))
                   (subs value 0 selection-start))
          postfix (if already-wrapped?
                    (subs value (+ selection-end pattern-count))
                    (subs value selection-end))
          inner-value (cond-> selection
                        (not already-wrapped?)
                        (#(str pattern % pattern)))
          new-value (str prefix inner-value postfix)]
      (state/set-edit-content! edit-id new-value)
      (cond
        already-wrapped? (cursor/set-selection-to input (- selection-start pattern-count) (- selection-end pattern-count))
        selection (cursor/move-cursor-to input (+ selection-end pattern-count))
        :else (cursor/set-selection-to input (+ selection-start pattern-count) (+ selection-end pattern-count))))))

(defn bold-format! []
  (format-text! config/get-bold))

(defn italics-format! []
  (format-text! config/get-italic))

(defn highlight-format! []
  (when-let [block (state/get-edit-block)]
    (let [format (get block :block/format :markdown)]
      (format-text! #(config/get-highlight format)))))

(defn strike-through-format! []
  (format-text! config/get-strike-through))

(defn html-link-format!
  ([]
   (html-link-format! nil))
  ([text]
   (when-let [m (get-selection-and-format)]
     (let [{:keys [selection-start selection-end format selection value edit-id input]} m
           empty-selection? (= selection-start selection-end)
           selection-link? (and selection (gp-mldoc/mldoc-link? format selection))
           [content forward-pos] (cond
                                   empty-selection?
                                   (config/get-empty-link-and-forward-pos format)

                                   (and text selection-link?)
                                   (config/with-label-link format text selection)

                                   text
                                   (config/with-label-link format selection text)

                                   selection-link?
                                   (config/with-default-link format selection)

                                   :else
                                   (config/with-default-label format selection))
           new-value (str
                      (subs value 0 selection-start)
                      content
                      (subs value selection-end))
           cur-pos (or selection-start (cursor/pos input))]
       (state/set-edit-content! edit-id new-value)
       (cursor/move-cursor-to input (+ cur-pos forward-pos))))))

(defn open-block-in-sidebar!
  [block-id]
  ; (assert (uuid? block-id) "frontend.handler.editor/open-block-in-sidebar! expects block-id to be of type uuid")
  (when block-id
    (when-let [block (db/entity (if (number? block-id) block-id [:block/uuid block-id]))]
      (let [page? (nil? (:block/page block))]
        (state/sidebar-add-block!
         (state/get-current-repo)
         (:db/id block)
         (if page? :page :block))))))

(defn reset-cursor-range!
  [node]
  (when node
    (state/set-cursor-range! (util/caret-range node))))

(defn restore-cursor-pos!
  [id markup]
  (when-let [node (gdom/getElement (str id))]
    (let [cursor-range (state/get-cursor-range)
          pos (or (state/get-editor-last-pos)
                  (and cursor-range
                       (diff/find-position markup cursor-range)))]
      (cursor/move-cursor-to node pos))))

(defn highlight-block!
  [block-uuid]
  (let [blocks (util/get-blocks-by-id block-uuid)]
    (doseq [block blocks]
      (dom/add-class! block "block-highlight"))))

(defn unhighlight-blocks!
  []
  (let [blocks (some->> (array-seq (js/document.getElementsByClassName "block-highlight"))
                        (repeat 2)
                        (apply concat))]
    (doseq [block blocks]
      (gdom-classes/remove block "block-highlight"))))

(defn wrap-parse-block
  [block]
  (db-editor-handler/wrap-parse-block block))

(defn- save-block-inner!
  [block value opts]
  (let [block {:block/uuid (:block/uuid block)
               :block/title value}
        block' (-> (wrap-parse-block block)
                   ;; :block/uuid might be changed when backspace/delete
                   ;; a block that has been refed
                   (assoc :block/uuid (:block/uuid block)))
        opts' (assoc opts :outliner-op :save-block)]
    (ui-outliner-tx/transact!
     opts'
     (outliner-save-block! block'))))

(defn save-block-if-changed!
  ([block value]
   (save-block-if-changed! block value nil))
  ([block value
    {:keys [force?]
     :as opts}]
   (let [content (:block/title (db/entity (:db/id block)))]
     (cond
       force?
       (save-block-inner! block value opts)

       :else
       (when content
         (let [content-changed? (not= (string/trim content) (string/trim value))]
           (when content-changed?
             (save-block-inner! block value opts))))))))

(defn- compute-fst-snd-block-text
  [value selection-start selection-end]
  (when (string? value)
    (let [fst-block-text (subs value 0 selection-start)
          snd-block-text (string/triml (subs value selection-end))]
      [fst-block-text snd-block-text])))

(declare save-current-block!)
(defn outliner-insert-block!
  [config current-block new-block {:keys [sibling? keep-uuid? ordered-list?
                                          replace-empty-target? outliner-op]}]
  (let [ref-query-top-block? (and (or (:ref? config)
                                      (:custom-query? config))
                                  (not (:ref-query-child? config)))
        has-children? (db/has-children? (:block/uuid current-block))
        library? (:library? config)
        sibling? (cond
                   ref-query-top-block?
                   false

                   (and library? (ldb/page? current-block))
                   true

                   (boolean? sibling?)
                   sibling?

                   (util/collapsed? current-block)
                   true

                   :else
                   (not has-children?))
        new-block' (if library?
                     (-> new-block
                         (-> (assoc :block/tags #{:logseq.class/Page}
                                    :block/name (util/page-name-sanity-lc (:block/title new-block)))
                             (dissoc :block/page)))
                     new-block)]
    (ui-outliner-tx/transact!
     (cond-> {:outliner-op :insert-blocks}
       (:editor/edit-block-fn-id config)
       (assoc :editor/edit-block-fn-id (:editor/edit-block-fn-id config)))
     (save-current-block! {:current-block current-block})
     (outliner-op/insert-blocks! [new-block'] current-block {:sibling? sibling?
                                                             :keep-uuid? keep-uuid?
                                                             :ordered-list? ordered-list?
                                                             :replace-empty-target? replace-empty-target?
                                                             :outliner-op outliner-op}))))

(defn- block-self-alone-when-insert?
  [config uuid]
  (let [current-page (state/get-current-page)
        block-id (or (some-> (:id config) parse-uuid)
                     (some-> current-page parse-uuid))]
    (= uuid block-id)))

(defn insert-new-block-before-block-aux!
  [config block value]
  (let [edit-input-id (state/get-edit-input-id)
        input (gdom/getElement edit-input-id)
        input-text-selected? (util/input-text-selected? input)
        new-m {:block/uuid (db/new-block-id)
               :block/title ""}
        prev-block (-> (merge (select-keys block [:block/parent :block/format :block/page])
                              new-m)
                       (wrap-parse-block))
        block' (db/entity (:db/id block))
        left-or-parent (or (ldb/get-left-sibling block') (:block/parent block'))]
    (when input-text-selected?
      (let [selection-start (util/get-selection-start input)
            selection-end (util/get-selection-end input)
            [_ new-content] (compute-fst-snd-block-text value selection-start selection-end)]
        (state/set-edit-content! edit-input-id new-content)))
    (let [sibling? (not= (:db/id left-or-parent) (:db/id (:block/parent block)))
          result (outliner-insert-block! config left-or-parent prev-block {:sibling? sibling?
                                                                           :keep-uuid? true})]
      [result sibling? prev-block])))

;; This used to be a list of file attributes. Unclear if remaining ones should be removed
(def retract-attributes
  #{:block/tags :block/alias :block/properties :block/warning})

(defn insert-new-block-aux!
  [config
   {:block/keys [uuid]
    :as block}
   value]
  (let [block-self? (block-self-alone-when-insert? config uuid)
        input (gdom/getElement (state/get-edit-input-id))
        selection-start (util/get-selection-start input)
        selection-end (util/get-selection-end input)
        [fst-block-text snd-block-text] (compute-fst-snd-block-text value selection-start selection-end)
        current-block (assoc block :block/title fst-block-text)
        current-block (apply dissoc current-block retract-attributes)
        new-m {:block/uuid (db/new-block-id)
               :block/title snd-block-text}
        next-block (-> (merge (select-keys block [:block/parent :block/format :block/page])
                              new-m)
                       (wrap-parse-block))
        sibling? (or (:block/collapsed? (:block/link block)) (when block-self? false))
        result (outliner-insert-block! config current-block next-block {:sibling? sibling?
                                                                        :keep-uuid? true})]
    [result sibling? next-block]))

(defn clear-when-saved!
  []
  (commands/restore-state))

(defn- start-pending-new-block!
  []
  (state/set-state! :editor/pending-new-block {:typed-text ""}))

(defn- pending-new-block
  []
  @(:editor/pending-new-block @state/state))

(defn- pending-new-block?
  []
  (some? (pending-new-block)))

(defn- append-pending-new-block-text!
  [text]
  (when (pending-new-block?)
    (state/update-state! :editor/pending-new-block
                         #(update % :typed-text str text))))

(defn- queue-pending-new-block-tab!
  [indent?]
  (when (pending-new-block?)
    (state/update-state! :editor/pending-new-block
                         #(assoc % :tab-indent? indent?))))

(defn- clear-pending-new-block!
  []
  (state/set-state! :editor/pending-new-block nil))

(declare get-new-container-id)

(defn- edit-pending-new-block!
  [next-block sibling?]
  (let [pending (pending-new-block)
        next-block' (db/entity [:block/uuid (:block/uuid next-block)])
        {:keys [typed-text tab-indent?]} pending
        container-id (get-new-container-id :insert {:sibling? sibling?})]
    (p/do!
     (when (some? tab-indent?)
       (block-handler/indent-outdent-blocks! [next-block'] tab-indent? nil))
     (edit-block! next-block' (count typed-text)
                  {:container-id container-id
                   :custom-content (str typed-text (:block/title next-block'))})
     (clear-pending-new-block!))))

(defn get-state
  []
  (let [[{:keys [on-hide block block-id block-parent-id format sidebar?]} id config] (state/get-editor-args)
        node (gdom/getElement id)]
    (when node
      (let [value (gobj/get node "value")
            pos (util/get-selection-start node)]
        {:config config
         :on-hide on-hide
         :sidebar? sidebar?
         :format format
         :id id
         :block (or (db/entity [:block/uuid (:block/uuid block)]) block)
         :block-id block-id
         :block-parent-id block-parent-id
         :node node
         :value value
         :pos pos
         :block-container (util/rec-get-node node "ls-block")}))))

(defn- get-node-container-id
  [node]
  (some-> (dom/attr node "containerid")
          util/safe-parse-int))

(defn- get-node-parent
  [node]
  (some-> (gobj/get node "parentNode")
          (util/rec-get-node "ls-block")))

(defn- get-node-prev-sibling
  [node]
  (let [parent (gobj/get node "parentNode")]
    (if (dom/attr parent "data-index")
      (some-> (.-previousSibling parent)
              (dom/sel1 ".ls-block"))
      (.-previousSibling node))))

(defn- get-node-next-sibling
  [node]
  (let [parent (gobj/get node "parentNode")]
    (if (dom/attr parent "data-index")
      (some-> (.-nextSibling parent)
              (dom/sel1 ".ls-block"))
      (.-nextSibling node))))

(defn- get-new-container-id
  [op data]
  (let [{:keys [block block-container]} (get-state)]
    (when block
      (let [node block-container
            linked? (some? (dom/attr node "originalblockid"))]
        (case op
          :insert
          (when (and linked? (not (false? (:sibling? data))))
            (some-> (util/rec-get-node node "blocks-container")
                    get-node-container-id))

          :indent
          ;; Get prev sibling's container id
          (when-let [prev (get-node-prev-sibling node)]
            (when (dom/attr prev "originalblockid")
              (get-node-container-id prev)))

          :move-up
          (let [parent (get-node-parent node)
                prev (when parent (get-node-prev-sibling parent))]
            (when (and prev (dom/attr prev "originalblockid"))
              (get-node-container-id prev)))

          :move-down
          (let [parent (get-node-parent node)
                next (when parent (get-node-next-sibling parent))]
            (when (and next (dom/attr next "originalblockid"))
              (get-node-container-id next)))

          :outdent
          ;; Get embed block's root container id
          (when-let [parent (some-> (gobj/get node "parentNode")
                                    (util/rec-get-node "ls-block"))]
            (when (dom/attr parent "originalblockid")
              (some-> (util/rec-get-node parent "blocks-container")
                      get-node-container-id))))))))

(defn insert-new-block!
  "Won't save previous block content - remember to save!"
  ([state right-sibling]
   (insert-new-block! state nil right-sibling))
  ([_state block-value right-sibling]
   (->
    (when (not config/publishing?)
      (when-let [state (get-state)]
        (start-pending-new-block!)
        (let [{:keys [block value config]} state
              edit-block-fn-id (random-uuid)
              value (if (string? block-value) block-value value)
              block-id (:block/uuid block)
              block-self? (block-self-alone-when-insert? config block-id)
              input-id (state/get-edit-input-id)
              input (gdom/getElement input-id)
              selection-start (util/get-selection-start input)
              selection-end (util/get-selection-end input)
              [fst-block-text snd-block-text] (compute-fst-snd-block-text value selection-start selection-end)
              insert-above? (and (string/blank? fst-block-text) (not (string/blank? snd-block-text)))
              right-sibling (if insert-above? block right-sibling)
              block' (or (db/entity [:block/uuid block-id]) block)
              original-block (:original-block config)
              block'' (or
                       (when original-block
                         (let [e (db/entity (:db/id block'))]
                           (if (and (some? (first (:block/_parent e)))
                                    (not (:block/collapsed? e)))
                          ;; object has children and not collapsed
                             block'
                             original-block)))
                       block')
              insert-fn (cond
                          block-self?
                          insert-new-block-aux!

                          insert-above?
                          insert-new-block-before-block-aux!

                          :else
                          insert-new-block-aux!)
              config (assoc config
                            :right-sibling right-sibling
                            :editor/edit-block-fn-id edit-block-fn-id)
              ;; the edit Enter is pressed in
              session (state/get-edit-session)
              [result-promise sibling? next-block] (insert-fn config block'' value)
              edit-block-f #(edit-pending-new-block! next-block sibling?)]
          (-> (p/do!
               (state/queue-edit-block-fn! edit-block-fn-id edit-block-f)
               result-promise
               ;; Only while the editor is still in that edit. The new block is
               ;; edited on the transaction's broadcast, which comes before the
               ;; db worker's reply, late when the worker is busy: a menu the
               ;; user opened there meanwhile ("#", "/") stays open.
               (when (and (= session (state/get-edit-session))
                          (= block-id (:block/uuid (state/get-edit-block))))
                 (clear-when-saved!)))
              (p/catch (fn [e]
                         (state/remove-edit-block-fn! edit-block-fn-id)
                         (throw e)))))))
    (p/catch (fn [e]
               (clear-pending-new-block!)
               (throw e))))))

(declare current-edit leave-once-saved)

(defn api-insert-new-block!
  [content {:keys [page block-uuid
                   sibling? before? start? end?
                   properties
                   custom-uuid replace-empty-target? edit-block? ordered-list? other-attrs
                   outliner-op]
            :or {sibling? false
                 before? false
                 edit-block? true}
            :as config}]
  (when (or page block-uuid)
    (let [before? (if page false before?)
          sibling? (boolean sibling?)
          sibling? (if before? true (if page false sibling?))
          block (if page
                  (db/get-page page)
                  (db/entity [:block/uuid block-uuid]))]
      (when block
        (if (ldb/recycled? block)
          (notification/show! (t :storage.recycle/readonly) :warning)
          (let [last-block (when (not sibling?)
                             (let [children (:block/_parent block)
                                   blocks (db/sort-by-order children)
                                   last-block-id (:db/id (last blocks))]
                               (when last-block-id
                                 (db/entity last-block-id))))
                new-block (-> (select-keys block [:block/page])
                              (assoc :block/title content))
                new-block (assoc new-block :block/page
                                 (if page
                                   (:db/id block)
                                   (:db/id (:block/page new-block))))
                new-block (-> new-block
                              (wrap-parse-block)
                              (assoc :block/uuid (or custom-uuid (db/new-block-id))))
                new-block (merge new-block other-attrs)
                block' (db/entity (:db/id block))
                [target-block sibling?] (cond
                                          before?
                                          (let [left-or-parent (or (ldb/get-left-sibling block)
                                                                   (:block/parent block))
                                                sibling? (if (= (:db/id (:block/parent block)) (:db/id left-or-parent))
                                                           false sibling?)]
                                            [left-or-parent sibling?])

                                          sibling?
                                          [block' sibling?]

                                          start?
                                          [block' false]

                                          end?
                                          (if last-block
                                            [last-block true]
                                            [block' false])

                                          last-block
                                          [last-block true]

                                          block
                                          [block' sibling?]

                                          :else
                                          nil)]
            (when target-block
              (let [;; text typed in the editor while the block is on its
                    ;; way is saved before the editor goes to it, and
                    ;; before whoever inserted it goes on
                    edit! (when edit-block?
                            (leave-once-saved
                             #(if (and replace-empty-target?
                                       (string/blank? (:block/title last-block)))
                                (edit-block! last-block :max)
                                (edit-block! new-block :max))
                             {:anyway? true}))]
                (p/do!
                 (let [new-block' (if (seq properties)
                                    (into new-block properties)
                                    new-block)]
                   (ui-outliner-tx/transact!
                    (cond->
                     {:outliner-op :insert-blocks}
                      (not= outliner-op :insert-blocks)
                      (assoc :source-outliner-op outliner-op))
                    (outliner-insert-block! config target-block new-block'
                                            {:sibling? sibling?
                                             :keep-uuid? true
                                             :ordered-list? ordered-list?
                                             :replace-empty-target? replace-empty-target?})))
                 (when edit! (edit!))
                 (when-let [id (:block/uuid new-block)]
                   (db/entity [:block/uuid id])))))))))))

(defn get-selected-blocks
  []
  (distinct (seq (state/get-selection-blocks))))

(defn db-based-cycle-todo!
  [block]
  (let [status-value (if (ldb/class-instance? (db/entity :logseq.class/Task) block)
                       (:logseq.property/status block)
                       (get block :logseq.property/status {}))
        next-status (case (:db/ident status-value)
                      :logseq.property/status.todo
                      :logseq.property/status.doing
                      :logseq.property/status.doing
                      :logseq.property/status.done
                      :logseq.property/status.done
                      nil
                      :logseq.property/status.todo)]
    (property-handler/set-block-property! (:block/uuid block)
                                          :logseq.property/status
                                          (:db/id (db/entity next-status)))))

(defn cycle-todos!
  []
  (when-let [blocks (seq (get-selected-blocks))]
    (let [ids (->> (distinct (map #(when-let [id (dom/attr % "blockid")]
                                     (uuid id)) blocks))
                   (remove nil?))]
      (ui-outliner-tx/transact!
       {:outliner-op :cycle-todos}
       (doseq [id ids]
         (when-let [block (db/entity [:block/uuid id])]
           (db-based-cycle-todo! block)))))))

(defn cycle-todo!
  []
  #_:clj-kondo/ignore
  (when-not (state/get-editor-action)
    (if-let [blocks (seq (get-selected-blocks))]
      (cycle-todos!)
      (when-let [edit-block (state/get-edit-block)]
        (let [edit-input-id (state/get-edit-input-id)
              current-input (gdom/getElement edit-input-id)]
          (when-let [block (db/entity (:db/id edit-block))]
            (let [pos (state/get-edit-pos)]
              (ui-outliner-tx/transact!
               {:outliner-op :cycle-todos}
               (db-based-cycle-todo! block)))))))))

(defn delete-block-aux!
  [{:block/keys [uuid] :as _block}]
  (let [block (db/entity [:block/uuid uuid])]
    (when block
      (let [blocks (block-handler/get-top-level-blocks [block])]
        (ui-outliner-tx/transact!
         {:outliner-op :delete-blocks}
         (outliner-op/delete-blocks! blocks {}))))))

(defn- move-to-prev-block
  [repo sibling-block value]
  (when (and repo sibling-block)
    (when-let [sibling-block-id (dom/attr sibling-block "blockid")]
      (when-let [sibling-entity (db/entity [:block/uuid (uuid sibling-block-id)])]
        (if (:block/name sibling-entity)
          {:prev-block sibling-entity
           :new-value (:block/title sibling-entity)
           :edit-block-f #(edit-block! sibling-entity :max)}
          (let [original-content (if (= (:db/id sibling-entity) (:db/id (state/get-edit-block)))
                                   (state/get-edit-content)
                                   (:block/title sibling-entity))
                value' original-content
                new-value (str value' value)
                tail-len (count value)
                pos (max
                     (if original-content
                       (gobj/get (utf8/encode original-content) "length")
                       0)
                     0)
                [edit-target container-id] [(db/entity (:db/id sibling-entity)) (some-> (dom/attr sibling-block "containerid")
                                                                                        util/safe-parse-int)]]
            {:prev-block sibling-entity
             :new-content new-value
             :pos pos
             :edit-block-f #(edit-block! edit-target
                                         pos
                                         {:custom-content new-value
                                          :tail-len tail-len
                                          :container-id container-id})}))))))

(declare save-block!)

(defn- one-page-another-block
  [block1 block2]
  (and
   (not (every? ldb/page? [block1 block2]))
   (or (ldb/page? block1)
       (ldb/page? block2))))

(defn- editor-block-preserved-on-empty-title-merge?
  [block]
  (or (ldb/asset? block)
      (comments-model/comments-area? block)))

(defn delete-block-inner!
  [repo {:keys [block-id value config block-container current-block next-block delete-concat?]}]
  (when (and block-id (not (one-page-another-block current-block next-block)))
    (when-let [block-e (db/entity [:block/uuid block-id])]
      (let [prev-block (db-model/get-prev (db/get-db) (:db/id block-e))
            input-empty? (string/blank? (state/get-edit-content))]
        (cond
          (and (nil? prev-block)
               (nil? (:block/parent block-e)))
          nil

          :else
          (let [has-children? (seq (:block/_parent block-e))
                block (db/entity (:db/id block-e))
                left (or (ldb/get-left-sibling block) (:block/parent block))
                left-has-children? (and left
                                        (when-let [block-id (:block/uuid left)]
                                          (let [block (db/entity [:block/uuid block-id])]
                                            (seq (:block/_parent block)))))]
            (when-not (and has-children? left-has-children?)
              (let [block-parent block-container
                    sibling-or-parent-block
                    (if (:embed? config)
                      (util/get-prev-block-non-collapsed
                       block-parent
                       {:container (util/rec-get-blocks-container block-parent)})
                      (util/get-prev-block-non-collapsed-non-embed block-parent))
                    {:keys [prev-block new-content edit-block-f]}
                    (move-to-prev-block repo sibling-or-parent-block value)
                    concat-prev-block? (boolean (and prev-block new-content))
                    transact-opts {:outliner-op :delete-blocks}]
                (cond
                  (and prev-block (:block/name prev-block)
                       (not= (:db/id prev-block) (:db/id (:block/parent block)))
                       (db-model/hidden-page? (:block/page block))) ; embed page
                  nil

                  (and concat-prev-block?
                       input-empty?
                       (not (editor-block-preserved-on-empty-title-merge? prev-block))
                       delete-concat?)
                  (let [children (:block/_parent (db/entity (:db/id current-block)))] ; del
                    (p/do!
                     (ui-outliner-tx/transact!
                      transact-opts

                      (when (seq children)
                        (outliner-op/move-blocks!
                         (remove (fn [c] (= (:db/id c) (:db/id next-block))) children)
                         next-block
                         {:sibling? false}))

                      (when (= (:db/id current-block) (:db/id (:block/parent next-block)))
                        (outliner-op/move-blocks!
                         [next-block]
                         current-block
                         {:sibling? true}))

                      (delete-block-aux! current-block))
                     (edit-block! (db/entity (:db/id next-block)) 0)))

                  (and concat-prev-block?
                       (string/blank? (:block/title prev-block))
                       (not= (:db/id prev-block) (:db/id (:block/parent block)))
                       (not (editor-block-preserved-on-empty-title-merge? prev-block))
                       (not delete-concat?)) ; backspace
                  (p/do!
                   (ui-outliner-tx/transact!
                    transact-opts
                    (when-not (= (:db/id (:block/parent block)) (:db/id (:block/parent prev-block)))
                      (outliner-op/move-blocks!
                       [block]
                       prev-block
                       {:sibling? true}))

                    (delete-block-aux! prev-block))
                   (edit-block! (db/entity (:db/id current-block)) 0))

                  concat-prev-block?
                  (let [children (:block/_parent (db/entity (:db/id block)))]
                    (p/do!
                     (mobile-util/mobile-focus-hidden-input)
                     (ui-outliner-tx/transact!
                      transact-opts
                      (when (seq children)
                        (outliner-op/move-blocks! children prev-block {:sibling? false}))
                      (delete-block-aux! block)
                      (save-block! repo prev-block new-content {}))
                     (when edit-block-f
                       (edit-block-f))))

                  :else
                  (p/do!
                   (delete-block-aux! block)
                   (when edit-block-f
                     (edit-block-f))))))))))))

(defn move-blocks!
  [blocks target opts]
  (when (comments-model/move-allowed? blocks target opts)
    (if (or (some ldb/recycled? blocks)
            (ldb/recycled? target))
      (notification/show! (t :storage.recycle/readonly) :warning)
      (ui-outliner-tx/transact!
       {:outliner-op :move-blocks}
       (outliner-op/move-blocks! blocks target opts)))))

(defn move-selected-blocks
  [e]
  (util/stop e)
  (let [block-ids (or (seq (state/get-selection-block-ids))
                      (when-let [id (:block/uuid (state/get-edit-block))]
                        [id]))]
    (if (seq block-ids)
      (let [blocks (->> (map (fn [id] (db/entity [:block/uuid id])) block-ids)
                        block-handler/get-top-level-blocks)]
        (route-handler/go-to-search! :nodes
                                     {:action :move-blocks
                                      :blocks blocks
                                      :trigger (fn [chosen]
                                                 (state/pub-event! [:editor/hide-action-bar])
                                                 (state/clear-selection!)
                                                 (move-blocks! blocks (:source-block chosen) {:bottom? true}))}))
      (notification/show! (t :editor/no-block-selected-warning) :warning))))

(defn delete-block!
  [repo]
  (delete-block-inner! repo (get-state)))

(defn delete-blocks!
  [repo block-uuids blocks dom-blocks mobile-action-bar?]
  (when (seq block-uuids)
    (let [uuid->dom-block (zipmap block-uuids dom-blocks)
          block (first blocks)
          block-parent (get uuid->dom-block (:block/uuid block))
          sibling-block (when block-parent (util/get-prev-block-non-collapsed-non-embed block-parent))
          blocks' (block-handler/get-top-level-blocks blocks)
          mobile? (util/capacitor?)
          edit-block-f (when (and sibling-block (not mobile?))
                         (:edit-block-f (move-to-prev-block repo sibling-block "")))]
      (p/do!
       (let [journals (and mobile? (filter ldb/journal? blocks'))
             blocks (remove (fn [b] (contains? (set (map :db/id journals)) (:db/id b))) blocks)]
         (when (or (seq journals) (seq blocks))
           (ui-outliner-tx/transact!
            {:outliner-op :delete-blocks
             :mobile-action-bar? mobile-action-bar?}
            (when (seq blocks)
              (outliner-op/delete-blocks! blocks nil))
            (when (seq journals)
              (doseq [journal journals]
                (outliner-op/delete-page! (:block/uuid journal)))))))
       (when edit-block-f
         (edit-block-f))))))

(defn copy-block-ref!
  ([block-id]
   (copy-block-ref! block-id #(str %)))
  ([block-id tap-clipboard]
   (copy-block-ref! block-id tap-clipboard nil))
  ([block-id tap-clipboard clipboard-opts]
   ;; The ref is known before the save: the clipboard has it first, so a
   ;; paste right after the copy doesn't wait for a late save. The save
   ;; goes even should the copy fail; then the copy fails once the save is
   ;; done, as before. A write that fails later (the native clipboard's
   ;; promise) is handled at once, not left unhandled while the save is on
   ;; its way.
   (let [copied (try
                  (p/promise (util/copy-to-clipboard! (tap-clipboard block-id) clipboard-opts))
                  (catch :default e
                    (p/rejected e)))]
     (p/do!
      (save-current-block!)
      copied))))

(defn select-block!
  [block-uuid]
  (block-handler/select-block! block-uuid))

(defn- compose-copied-blocks-contents
  [repo block-ids & {:as opts}]
  (let [blocks (map (fn [id] (db/entity [:block/uuid id])) block-ids)
        top-level-block-uuids (->> (block-handler/get-top-level-blocks blocks)
                                   (map :block/uuid))
        content (export-text/export-blocks-as-markdown
                 repo top-level-block-uuids
                 (merge
                  opts
                  {:indent-style (state/get-export-block-text-indent-style)
                   :remove-options (set (state/get-export-block-text-remove-options))}))]
    [top-level-block-uuids content]))

(defn- get-all-blocks-by-ids
  [repo ids]
  (loop [ids ids
         result []]
    (if (seq ids)
      (let [db-id (:db/id (db/entity [:block/uuid (first ids)]))
            blocks (tree/get-sorted-block-and-children repo db-id
                                                       {:include-property-block? true})
            result (vec (concat result blocks))]
        (recur (remove (set (map :block/uuid result)) (rest ids)) result))
      result)))

(defn copy-selection-blocks
  [html? & {:keys [selected-blocks] :as opts}]
  (let [repo (state/get-current-repo)
        selected-ids (state/get-selection-block-ids)
        ids (or (seq selected-ids) (map :block/uuid selected-blocks))
        [top-level-block-uuids content] (compose-copied-blocks-contents repo ids opts)
        block (db/entity [:block/uuid (first ids)])]
    (when block
      (let [html (export-html/export-blocks-as-html repo top-level-block-uuids nil)
            copied-blocks (cond->> (get-all-blocks-by-ids repo top-level-block-uuids)
                            true
                            (map (fn [block]
                                   (let [b (db/entity (:db/id block))]
                                     (->
                                      (->> (map (fn [[k v]]
                                                  (let [v' (cond
                                                             (and (map? v) (:db/id v))
                                                             [:block/uuid (:block/uuid (db/entity (:db/id v)))]
                                                             (and (coll? v) (every? #(and (map? %) (:db/id %)) v))
                                                             (set (map (fn [i] [:block/uuid (:block/uuid (db/entity (:db/id i)))]) v))
                                                             :else
                                                             v)]
                                                    [k v'])) b)
                                           (into {}))
                                      (assoc :db/id (:db/id b)))))))]
        (common-handler/copy-to-clipboard-without-id-property! repo content (when html? html) copied-blocks))
      (state/set-block-op-type! :copy)
      ;; (notification/show! "Copied!" :success)
      )))

(defn copy-block-refs
  []
  (when-let [selected-blocks (seq (get-selected-blocks))]
    (let [blocks (->> (distinct (map #(when-let [id (dom/attr % "blockid")]
                                        (let [level (dom/attr % "level")]
                                          {:id (uuid id)
                                           :level (int level)}))
                                     selected-blocks))
                      (remove nil?))
          first-block (first blocks)
          first-root-level-index (ffirst
                                  (filter (fn [[_ block]] (= (:level block) 1))
                                          (map-indexed vector blocks)))
          root-level (atom (:level first-block))
          adjusted-blocks (map-indexed
                           (fn [index {:keys [id level]}]
                             {:id id
                              :level (if (< index first-root-level-index)
                                       (if (< level @root-level)
                                         (do
                                           (reset! root-level level)
                                           1)
                                         (inc (- level @root-level)))
                                       level)})
                           blocks)
          copy-str (some->> adjusted-blocks
                            (map (fn [{:keys [id level]}]
                                   (str (string/join (repeat (dec level) "\t")) "- " (ref/->page-ref id))))
                            (string/join "\n\n"))]
      (util/copy-to-clipboard! copy-str))))

(defn get-selected-toplevel-block-uuids
  []
  (when-let [blocks (seq (get-selected-blocks))]
    (let [repo (state/get-current-repo)
          block-ids (->> (distinct (map #(when-let [id (dom/attr % "blockid")]
                                           (uuid id)) blocks))
                         (remove nil?))
          blocks (db-utils/pull-many repo '[*] (mapv (fn [id] [:block/uuid id]) block-ids))
          page-id (:db/id (:block/page (first blocks)))
          ;; filter out blocks not belong to page with 'page-id'
          blocks* (remove (fn [block] (some-> (:db/id (:block/page block)) (not= page-id))) blocks)]
      (->> (block-handler/get-top-level-blocks blocks*)
           (map :block/uuid)))))

(defn cut-selection-blocks
  [copy? & {:keys [mobile-action-bar?]}]
  (when copy? (copy-selection-blocks true))
  (state/set-block-op-type! :cut)
  (when-let [blocks (->> (get-selected-blocks)
                         (remove #(dom/has-class? % "property-value-container"))
                         (remove (fn [block] (or (= "true" (dom/attr block "data-query"))
                                                 (= "true" (dom/attr block "data-transclude")))))
                         seq)]
    ;; remove queries
    (let [dom-blocks (remove (fn [block] (= "true" (dom/attr block "data-query"))) blocks)]
      (when (seq dom-blocks)
        (let [repo (state/get-current-repo)
              block-uuids (distinct (keep #(when-let [id (dom/attr % "blockid")] (uuid id)) dom-blocks))
              lookup-refs (map (fn [id] [:block/uuid id]) block-uuids)
              blocks (map db/entity lookup-refs)
              top-level-blocks (block-handler/get-top-level-blocks blocks)]
          (when-not (every? ldb/recycled? top-level-blocks)
            (ui-outliner-tx/transact!
             {:outliner-op :delete-blocks}
             (when (seq top-level-blocks)
               (let [sorted-blocks (mapcat (fn [block]
                                             (tree/get-sorted-block-and-children repo (:db/id block)))
                                           top-level-blocks)]
                 (when (seq sorted-blocks)
                   (delete-blocks! repo (map :block/uuid sorted-blocks) sorted-blocks dom-blocks mobile-action-bar?)))))))))))

(def url-regex
  "Didn't use link/plain-link as it is incorrectly detects words as urls."
  #"[^\s\(\[]+://[^\s\)\]]+")

(defn extract-nearest-link-from-text
  [text pos & additional-patterns]
  (let [;; didn't use page-ref regexs b/c it handles page-ref and org link cases
        page-pattern #"\[\[([^\]]+)]]"
        tag-pattern #"#\S+"
        page-matches (util/re-pos page-pattern text)
        block-matches (util/re-pos block-ref/block-ref-re text)
        tag-matches (util/re-pos tag-pattern text)
        additional-matches (mapcat #(util/re-pos % text) additional-patterns)
        matches (->> (concat page-matches block-matches tag-matches additional-matches)
                     (remove nil?))
        [_ match] (first (sort-by
                          (fn [[start-pos content]]
                            (let [end-pos (+ start-pos (count content))]
                              (cond
                                (< pos start-pos)
                                (- pos start-pos)

                                (> pos end-pos)
                                (- end-pos pos)

                                :else
                                0)))
                          >
                          matches))]
    (when match
      (cond
        (some #(re-find % match) additional-patterns)
        match
        (string/starts-with? match "#")
        (subs match 1 (count match))
        :else
        (subs match 2 (- (count match) 2))))))

(defn- get-nearest-page-or-url
  "Return the nearest page-name (not dereferenced, may be an alias), block, tag or url"
  []
  (when-let [block (state/get-edit-block)]
    (when (:block/uuid block)
      (when-let [edit-id (state/get-edit-input-id)]
        (when-let [input (gdom/getElement edit-id)]
          (when-let [pos (cursor/pos input)]
            (let [value (gobj/get input "value")]
              (extract-nearest-link-from-text value pos url-regex))))))))

(defn get-nearest-page
  "Return the nearest page-name (not dereferenced, may be an alias), block or tag"
  []
  (when-let [block (state/get-edit-block)]
    (when (:block/uuid block)
      (when-let [edit-id (state/get-edit-input-id)]
        (when-let [input (gdom/getElement edit-id)]
          (when-let [pos (cursor/pos input)]
            (let [value (gobj/get input "value")]
              (extract-nearest-link-from-text value pos))))))))

(defn- <follow-page-link!
  [page]
  (state/clear-edit!)
  (if (util/uuid-string? page)
    (route-handler/redirect-to-page! page)
    (p/let [page-entity (or (db/get-page page)
                            (db-async/<get-block (state/get-current-repo) page {:children? false}))]
      (if page-entity
        (route-handler/redirect-to-page! page)
        (state/pub-event! [:page/create page])))))

(defn follow-link-under-cursor!
  []
  (when-let [page (get-nearest-page-or-url)]
    (when-not (string/blank? page)
      (let [url? (re-find url-regex page)
            follow! (leave-once-saved
                     #(if url?
                        (js/window.open page)
                        (<follow-page-link! page))
                     ;; a page followed leaves the editor
                     {:closes? (not url?)})]
        (p/do!
         (state/clear-editor-action!)
         (save-current-block!)
         (follow!))))))

(defn open-link-in-sidebar!
  []
  (when-let [page (get-nearest-page)]
    (let [page-name (string/lower-case page)
          block? (util/uuid-string? page-name)]
      (when-let [page (db/get-page page-name)]
        (if block?
          (state/sidebar-add-block!
           (state/get-current-repo)
           (:db/id page)
           :block)
          (state/sidebar-add-block!
           (state/get-current-repo)
           (:db/id page)
           :page))))))

;; FIXME: shortcut `mod+.` doesn't work on Web (Chrome)
(defn zoom-in! []
  (if (state/editing?)
    (when-let [id (some-> (state/get-edit-block)
                          :block/uuid
                          ((fn [id] [:block/uuid id]))
                          db/entity
                          :block/uuid)]
      (let [zoom! (leave-once-saved #(route-handler/redirect-to-page! id))]
        (state/clear-editor-action!)
        (state/set-editing-block-id! [:unknown-container id])
        (p/do!
         (save-current-block!)
         (zoom!))))
    (js/window.history.forward)))

(defn zoom-out!
  []
  (if (state/editing?)
    (let [page (state/get-current-page)
          block-id (and (string? page) (parse-uuid page))
          zoom! (leave-once-saved
                 #(when block-id
                    (state/set-editing-block-id! [:unknown-container (:block/uuid (state/get-edit-block))])
                    (let [block-parent (db/get-block-parent block-id)]
                      (if-let [id (and
                                   (nil? (:block/name block-parent))
                                   (:block/uuid block-parent))]
                        (route-handler/redirect-to-page! id)
                        (let [page-id (some-> (db/entity [:block/uuid block-id])
                                              :block/page
                                              :db/id)]
                          (when-let [page (db/entity page-id)]
                            (route-handler/redirect-to-page! (:block/uuid page))))))))]
      (p/do!
       (state/clear-editor-action!)
       (save-current-block!)
       (zoom!)))
    (js/window.history.back)))

(defn cut-block!
  [block-id]
  (when-let [block (db/entity [:block/uuid block-id])]
    (let [repo (state/get-current-repo)
          ;; TODO: support org mode
          [_top-level-block-uuids md-content] (compose-copied-blocks-contents repo [block-id])
          html (export-html/export-blocks-as-html repo [block-id] nil)
          sorted-blocks (tree/get-sorted-block-and-children repo (:db/id block))]
      (common-handler/copy-to-clipboard-without-id-property! repo md-content html sorted-blocks)
      (state/set-block-op-type! :cut)
      (delete-block-aux! block))))

(defn- selection-node-block-id
  [node]
  (let [id (cond
             (string? node)
             (some-> node
                     (string/replace #"^ls-block-" ""))

             (some-> node .-getAttribute)
             (or (dom/attr node "blockid")
                 (some-> node (dom/attr "id") (string/replace #"^ls-block-" ""))))]
    (when (and (string? id)
               (util/uuid-string? id))
      (uuid id))))

(defn- selection-node-for-block-id
  [block-id]
  (or (first (dom/sel (util/format "[blockid='%s']" block-id)))
      (let [node (.createElement js/document "div")]
        (.setAttribute node "blockid" (str block-id))
        (.setAttribute node "id" (str "ls-block-" block-id))
        node)))

(defn- selection-blocks-by-block-ids
  [block-ids start-node end-node]
  (when-let [range (and (seq block-ids)
                        (block-selection/block-id-range block-ids
                                                        (selection-node-block-id start-node)
                                                        (selection-node-block-id end-node)))]
    {:direction (:direction range)
     :blocks (mapv selection-node-for-block-id (:block-ids range))}))

(defn- selection-blocks-by-mounted-nodes
  [start-node end-node]
  (when-let [range (block-selection/mounted-node-range
                    (array-seq (js/document.getElementsByClassName "ls-block"))
                    start-node
                    end-node)]
    {:direction (:direction range)
     :blocks (:nodes range)}))

(defn- selection-blocks
  [block-ids start-node end-node]
  (when (seq block-ids)
    (if (block-selection/mounted-nodes? start-node end-node)
      (selection-blocks-by-mounted-nodes start-node end-node)
      (selection-blocks-by-block-ids block-ids start-node end-node))))

(defn highlight-selection-area!
  [end-block-id block-dom-element & {:keys [append? block-ids]}]
  (when-let [start-node (state/get-selection-start-block-or-first)]
    (let [end-block-node block-dom-element
          select-direction (state/get-selection-direction)
          selected-blocks (state/get-unsorted-selection-blocks)
          last-node (last selected-blocks)
          latest-visible-block (or last-node start-node)
          latest-block-id (when latest-visible-block (.-id latest-visible-block))]
      (if-let [{:keys [blocks direction]} (selection-blocks block-ids start-node end-block-node)]
        (state/exit-editing-and-set-selected-blocks! blocks direction)
        (if (and start-node end-block-node)
        (let [blocks (util/get-nodes-between-two-nodes start-node end-block-node "ls-block")
              direction (util/get-direction-between-two-nodes start-node end-block-node "ls-block")
              blocks (if (= direction :up) (reverse blocks) blocks)]
          (state/exit-editing-and-set-selected-blocks! blocks direction))
        (when latest-visible-block
          (let [blocks (util/get-nodes-between-two-nodes latest-visible-block end-block-node "ls-block")
                direction (if (= latest-block-id end-block-id)
                            select-direction
                            (util/get-direction-between-two-nodes latest-visible-block end-block-node "ls-block"))
                blocks (if (= direction :up) (reverse (util/sort-by-height blocks)) (util/sort-by-height blocks))]
            (if append?
              (do (state/clear-edit!)
                  (if (and select-direction (not= direction select-direction))
                    (state/drop-selection-blocks-starts-with! end-block-node)
                    (state/conj-selection-block! blocks direction)))
              (state/exit-editing-and-set-selected-blocks! blocks direction)))))))))

(defonce *action-bar-timeout (atom nil))

(declare navigable-sibling-block)

(defn popup-exists?
  [id]
  (some->> (shui-popup/get-popups)
           (some #(some-> % (:id) (str) (string/includes? (str id))))))

(defn dialog-exists?
  [id]
  (shui-dialog/get-modal id))

(defn show-action-bar!
  [& {:keys [delay]
      :or {delay 200}}]
  (when-not (popup-exists? :selection-action-bar)
    (when-let [timeout @*action-bar-timeout]
      (js/clearTimeout timeout))
    (state/pub-event! [:editor/hide-action-bar])
    (when (seq (remove (fn [b] (dom/has-class? b "ls-table-cell"))
                       (state/get-selection-blocks)))
      (let [timeout (js/setTimeout #(state/pub-event! [:editor/show-action-bar]) delay)]
        (reset! *action-bar-timeout timeout)))))

(defonce ^:private *selecting-edit-block
  ;; A select key's selection of the block being edited, which waits for the
  ;; block's save to land: the edit it's for (`current-edit`) and its
  ;; promise, until that settles
  (atom nil))

(defn- current-edit
  "The edit the editor is in, nil while there's none: the block, and which
   edit of it (each edit begun is a new one)."
  []
  (when (state/editing?)
    [(:block/uuid (state/get-edit-block)) (state/get-edit-session)]))

(defn- selecting-edit-block!
  [edit result]
  (let [selecting {:edit edit :result result}]
    (reset! *selecting-edit-block selecting)
    (p/handle result
              (fn [_ _]
                (swap! *selecting-edit-block #(when-not (identical? selecting %) %))))))

(defn- after-selecting-edit-block!
  "Runs `select!`, a select key's action, once no select key before it in
   the same edit waits for the save of the block edited to select that
   block (late when the db worker is busy). Each key then acts on the
   selection the one before made, as when the save is quick, instead of
   selecting that same block again. Should the editor leave that edit
   meanwhile (Esc, another block edited) and the block not be selected, the
   key, which was for that edit, does nothing. A key in another edit acts at
   once."
  [select!]
  (let [{:keys [edit result]} @*selecting-edit-block]
    (if (and result (= edit (current-edit)))
      (p/handle result
                (fn [selected _]
                  ;; the block selected, or still in that edit (the save failed)
                  (when (or (= ::selected selected) (= edit (current-edit)))
                    (after-selecting-edit-block! select!))))
      (select!))))

(defn- editor-text-unsaveable?
  "Whether the editor has text `save-current-block!` doesn't save yet: in
   an IME composition in progress, which a save would break, or in a menu
   open (`#`, `/`), which its choice may still change."
  []
  (boolean (or (state/editor-in-composition?) (state/get-editor-action))))

(defn- <editor-text-saveable
  "A promise that resolves once the editor, in `edit`, can save its text
   (the composition ended, the menu closed), or has left `edit`. However
   long that takes, the editor stays as usable as ever, its text in it.
   `unsaveable?`, if given, is what it waits on instead of
   `editor-text-unsaveable?`."
  ([edit]
   (<editor-text-saveable edit editor-text-unsaveable?))
  ([edit unsaveable?]
   (let [saveable (p/deferred)
         k [::text-saveable (random-uuid)]
         ;; the composition, the menu, the edit
         refs [state/state (:editor/action @state/state)
               (:editor/editing? @state/state) (:editor/session @state/state)]
         check (fn [& _]
                 (when (or (not= edit (current-edit)) (not (unsaveable?)))
                   (doseq [r refs] (remove-watch r k))
                   (p/resolve! saveable nil)))]
     (doseq [r refs] (add-watch r k check))
     (check)
     saveable)))

(defonce ^:private *click-into-another-block
  ;; The latest click into another block waiting for the IME composition in
  ;; the editor to end (`<save-to-edit-another-block!`)
  (atom nil))

(defonce ^:private *selections
  ;; How many times the blocks selected have changed: blocks selected, then
  ;; unselected again, are two changes, not none
  (let [selections (atom 0)
        ids (fn [blocks] (set (keep #(some-> % (dom/attr "blockid")) blocks)))]
    (add-watch (:selection/blocks @state/state) ::selections
               (fn [_ _ old new]
                 (when (not= (ids old) (ids new))
                   (swap! selections inc))))
    selections))

(defn <save-to-edit-another-block!
  "Saves the block being edited before a click into another block has the
   editor edit that one, and resolves to whether it still is to. Text in an
   IME composition in progress isn't the block's yet, and a save would
   break the composition; the editor, gone to the other block, would lose
   it. So the click waits for the composition to end (the browser commits
   it as the click takes the focus away, or the IME does), the editor open
   and as usable as ever, and saves the text committed then. However long
   that takes, nothing else waits on it. It's no longer to if, meanwhile,
   the editor has left that edit or its input is gone, or another such
   click came since: the user, or that click, moved on. Nor if blocks were
   selected (or unselected) meanwhile, even if as before again: the editor
   going to the block clicked would take the user from them; the text is
   saved all the same."
  []
  (if-not (and (state/editor-in-composition?) (state/get-input))
    (do (save-current-block!) true)
    (let [edit (current-edit)
          selections @*selections
          click (reset! *click-into-another-block (random-uuid))]
      (p/do!
       (<editor-text-saveable edit state/editor-in-composition?)
       (when (and (= edit (current-edit))
                  (= click @*click-into-another-block)
                  (state/get-input))
         (save-current-block!)
         (= selections @*selections))))))

(defonce ^:private *history-asked
  ;; How many undos and redos (Ctrl+Z, Ctrl+Shift+Z) were asked for
  (atom 0))

(defonce ^:private *saves-failed
  ;; How many of the editor's saves on their way (`saving!`) have failed
  (atom 0))

(defonce ^:private *way-out
  ;; A way out of the editor waiting on its save (`leave-once-saved`, a
  ;; select key), from when it begins until it leaves: the edit it's in, the
  ;; editor's text then, trimmed, and whether it leaves no editor
  ;; (`:closes?`: Esc, a select key) (`way-out-pending`)
  (atom nil))

(defonce ^:private *way-out-leaving
  ;; What a way out's `leave!` returned, until that settles
  (atom nil))

(defn- editor-text
  []
  (some-> (state/get-input) (gobj/get "value") string/trim))

(defn- way-out!
  "Notes the way out begun in `edit`, its text `value`, leaving no editor
   with `closes?`, until `result`, its leaving, settles (when given)."
  [edit value closes? result]
  (let [way-out {:edit edit :value value :closes? closes?}]
    (reset! *way-out way-out)
    (when result
      (p/handle result (fn [_ _] (swap! *way-out #(when-not (identical? way-out %) %)))))
    way-out))

(defn- way-out-leaving!
  [result]
  (when (p/promise? result)
    (reset! *way-out-leaving result)
    (p/handle result (fn [_ _] (swap! *way-out-leaving #(when-not (identical? result %) %)))))
  result)

(defonce ^:private *typed-after-press
  ;; Undos and redos pressed in the editor while a way out of it waits on
  ;; its save, as they wait for it too (`history-pressed!`): the edit
  ;; they're pressed in (`:edit`), its block (`:uuid`, `:container-id`),
  ;; and its textarea, listened to till they're done with it (`:input`,
  ;; `:unlisten`, `listen-typed!`); for each key, in turn (`:pressed`):
  ;; the editor's text and caret as it's pressed (`:value`, `:caret`),
  ;; what's typed after it till the next (`typing-synced`), and whether its
  ;; undo or redo is begun, and has taken that (`:begun?`, `:taken?`); what
  ;; the last key or input in the editor asked for (`:intent`); and the
  ;; editor's text and caret as it leaves that edit, or as the first of
  ;; them is done (`:end`, `:end-caret`); how many of the editor's saves
  ;; had failed as the first was pressed (`:failed`, `*saves-failed`); and
  ;; the save of the text typed before it, an undo's own (`:saved`)
  (atom nil))

(def ^:private simple-text-re
  ;; Text the editor puts in as it's typed, and nothing else (no pair, no
  ;; menu, no property, no list): letters, digits, spaces, some
  ;; punctuation, emoji
  (js/RegExp. "^[\\p{L}\\p{M}\\p{N} ,!?'\\p{Extended_Pictographic}\\p{Emoji_Modifier}\\p{Regional_Indicator}\\u200d\\ufe0f]+$" "u"))

(defn- simple-text?
  [s]
  (boolean (and (string? s) (not= "" s) (.test simple-text-re s))))

(defn- typed-op
  "The change of the editor's text from `text`, the caret at `at`, to
   `value`, `intent` what was asked for (`typing-synced`), when it's one
   that's done the same at any caret: a simple text (`simple-text?`) typed
   at the caret, or Backspace there deleting a simple character, as
   `[op caret]`, the caret after it. Nil if it's neither."
  [text at intent value]
  (let [{:keys [op data start end]} intent]
    (when (= at start end)
      (case op
        :insert
        (when (and (simple-text? data)
                   (= value (str (subs text 0 at) data (subs text at))))
          [[:insert data] (+ at (count data))])

        :backspace
        (when (pos? at)
          (let [from (util/safe-dec-current-pos-from-end text at)]
            (when (and (simple-text? (subs text from at))
                       (= value (str (subs text 0 from) (subs text at))))
              [[:backspace] from])))

        nil))))

(defn- last-pressed
  [t]
  (dec (count (:pressed t))))

(defn- typed-kept
  "What's typed after the last of the keys pressed `t` isn't typed again in
   the editor its undo or redo opens, but kept as typed (`typed-content`)."
  [t]
  (assoc-in t [:pressed (last-pressed t) :keep?] true))

(defn- typing-synced
  "The keys pressed `t` (`*typed-after-press`), what's typed after the last
   of them brought up to its textarea's text now: a change that's what
   the last key or input asked for (`:intent`, `typed-op`) is one more of
   its ops; any other, or a menu open, and it's kept as typed
   (`typed-kept`)."
  [t]
  (let [^js input (:input t)
        value (.-value input)
        k (last-pressed t)
        {:keys [text at keep?]} (get-in t [:pressed k])
        [op at'] (when (and (not= value text) (not keep?))
                   (typed-op text at (:intent t) value))
        t (cond
            (= value text) t
            op (update-in t [:pressed k] #(-> %
                                               (update :ops conj op)
                                               (assoc :text value :at at' :changed? true)))
            :else (-> t
                      (update-in [:pressed k] assoc :text value :changed? true)
                      (typed-kept)))]
    (cond-> (dissoc t :intent)
      (state/get-editor-action) (typed-kept))))

(defn- key-typed
  "A key down in the editor, `e`, after the keys pressed `t`
   (`typing-synced`): Backspace, asked for (`typed-op`); a key typing a
   simple text, its input's to tell; Ctrl+Z, Ctrl+Shift+Z, theirs
   (`history-pressed!`); a modifier, nothing; any other, and what's typed
   is kept as typed."
  [t ^js e]
  (let [key (.-key e)
        ^js input (:input t)
        ctrl? (or (.-ctrlKey e) (.-metaKey e))
        mod? (or ctrl? (.-altKey e))]
    (cond
      (contains? #{"Shift" "Control" "Alt" "Meta" "CapsLock"} key)
      t

      (and ctrl? (not (.-altKey e)) (contains? #{"z" "Z" "y" "Y"} key))
      t

      (and (= "Backspace" key) (not mod?) (not (.-shiftKey e)) (not (.-isComposing e)))
      (assoc t :intent {:op :backspace
                        :start (.-selectionStart input)
                        :end (.-selectionEnd input)})

      (and (not mod?) (not (.-isComposing e))
           (= 1 (.-length (js/Array.from key)))
           (simple-text? key))
      t

      :else
      (typed-kept t))))

(defn- input-asked
  "An input asked for in the editor, `e`, after the keys pressed `t`
   (`typing-synced`): a simple text typed (`typed-op`); any other, and
   what's typed is kept as typed."
  [t ^js e]
  (let [^js input (:input t)]
    (if (and (= "insertText" (.-inputType e))
             (not (.-isComposing e))
             (simple-text? (.-data e)))
      (assoc t :intent {:op :insert
                        :data (.-data e)
                        :start (.-selectionStart input)
                        :end (.-selectionEnd input)})
      (typed-kept t))))

(defn- caret-checked
  "The caret moved, the editor focused, other than by what's typed after
   the keys pressed `t`: what's typed is kept as typed."
  [t]
  (let [^js input (:input t)
        at (get-in t [:pressed (last-pressed t) :at])]
    (if (and (identical? input js/document.activeElement)
             (not (= at (.-selectionStart input) (.-selectionEnd input))))
      (typed-kept t)
      t)))

(defn- listen-typed!
  "Listens to the editor's textarea, `input`, for what's typed after the
   keys pressed `id` (`*typed-after-press`), till what's typed is no longer
   theirs: each key, input, change, composition, paste, cut, drop, blur
   and move of the caret there. Returns what stops it."
  [id ^js input]
  (let [on (fn [f]
             (fn [e]
               (swap! *typed-after-press
                      (fn [t]
                        (if (and (= id (:id t)) (nil? (:end t)))
                          (f (typing-synced t) e)
                          t)))))
        kept (on (fn [t _] (typed-kept t)))
        listeners [["keydown" (on key-typed)]
                   ["keyup" (on (fn [t _] t))]
                   ["beforeinput" (on input-asked)]
                   ["input" (on (fn [t _] (assoc-in t [:pressed (last-pressed t) :changed?] true)))]
                   ;; the editor's own changes to its text (Backspace, a
                   ;; pair, a paste) end with one
                   ["change" (on (fn [t _] t))]
                   ["compositionstart" kept]
                   ["compositionupdate" kept]
                   ["compositionend" kept]
                   ["paste" kept]
                   ["cut" kept]
                   ["drop" kept]
                   ["blur" kept]]
        selection (on (fn [t _] (caret-checked t)))]
    (doseq [[type f] listeners]
      (.addEventListener input type f true))
    (.addEventListener js/document "selectionchange" selection)
    (fn []
      (doseq [[type f] listeners]
        (.removeEventListener input type f true))
      (.removeEventListener js/document "selectionchange" selection))))

(defn- pressed-slot
  "An undo or redo, `kind`, pressed in the editor, its textarea `input`."
  [kind ^js input]
  (let [value (.-value input)
        caret (.-selectionStart input)]
    {:kind kind :value value :caret caret :text value :at caret :ops []}))

(defn- typing-ended
  "What's typed after the keys pressed `t` ends now, its textarea's text
   and caret now."
  [t]
  (let [t (typing-synced t)
        ^js input (:input t)]
    ((:unlisten t))
    (assoc t :end (.-value input) :end-caret (.-selectionStart input))))

(defn- typing-left!
  "The editor leaves `edit`: what's typed there after an undo or redo
   pressed in it (`*typed-after-press`) ends now."
  [edit]
  (let [t @*typed-after-press]
    (when (and t (nil? (:end t)) (= edit (:edit t)))
      (reset! *typed-after-press (typing-ended t)))))

(defn- leave-edit-once-saved!
  "Saves the block being edited, then, the editor still in that `edit`,
   runs `leave!`, which leaves it. The editor closes without saving: text
   typed while the save was on its way is saved first, and so on until the
   editor has nothing new. Text the editor can't save yet (an IME
   composition, a menu open) waits for it to end, the editor open, and is
   saved then.
   `closes?`: `leave!` leaves no editor (Esc, a select key). An undo or
   redo asked for (`history-pressed!`) since `asked` was the count then
   wins over the text typed meanwhile: had the save been quick, the editor
   would have left before it was typed, and the undo would undo the
   block's save. So that text isn't saved again (`resave?`, the save to
   come is for it) and the editor leaves at once. The block's own save
   isn't one of those. Nor is the text typed after the undo or redo was
   pressed: that's put in the editor it opens, once it's done
   (`history-pressed!`). Nor, for a way out that leaves an editor, an undo
   pressed meanwhile in `edit` (`history-pressed!`): that saved the text
   typed before it, as an undo does, and what's typed after it is put in
   the editor it opens. The editor leaves once that save of the undo's own
   is in, and stays, its text as typed, should it fail.
   `anyway?`: `leave!` isn't the editor's to skip, but what a command does
   once its block is saved (edit the block it inserted): it runs even if
   the editor has left `edit` meanwhile, as it would have without the
   text typed meanwhile."
  [edit leave! {:keys [closes? asked resave? anyway?] :as opts}]
  (let [opts (assoc opts :resave? true)
        ;; not if the editor has left this edit meanwhile (Esc, another
        ;; block edited): that editor isn't this one's to close
        left! #(when anyway? (leave!))]
    (cond
      (and resave?
           (not= asked @*history-asked)
           (or closes? (= edit (:edit @*typed-after-press))))
      (do (typing-left! edit)
          (if-let [saved (when-not closes? (:saved @*typed-after-press))]
            ;; the undo saved the text typed before it, a save of its own:
            ;; once that's in. Should it fail, the editor stays, its text
            ;; as typed
            (p/do! saved (leave!))
            (leave!)))

      (editor-text-unsaveable?)
      (p/do!
       (<editor-text-saveable edit)
       ;; a choice in the menu closes it, then puts its text in from a
       ;; promise of its own: that goes first
       (p/delay 0)
       (if (= edit (current-edit))
         (leave-edit-once-saved! edit leave! (assoc opts :resave? resave?))
         (left!)))

      :else
      (let [value (some-> (state/get-input) (gobj/get "value"))]
        (p/do!
         (save-current-block!)
         (if (= edit (current-edit))
           (if (and (= value (some-> (state/get-input) (gobj/get "value")))
                    (not (editor-text-unsaveable?)))
             (leave!)
             (leave-edit-once-saved! edit leave! opts))
           (left!)))))))

(defn- select-edit-block-once-saved!
  "Saves the block being edited, then, the editor still in that `edit`,
   leaves it and selects the block, `element`, as `leave-edit-once-saved!`."
  [edit element]
  (let [result (leave-edit-once-saved! edit
                                       (fn []
                                         (util/scroll-to-block element)
                                         (state/exit-editing-and-set-selected-blocks! [element])
                                         ::selected)
                                       {:closes? true :asked @*history-asked})]
    (way-out! edit (editor-text) true result)
    result))

(defn leave-once-saved
  "For a way out of the editor that saves the block being edited and, once
   that save has landed, leaves with `leave!`, or replaces the editor
   (Esc, a click outside, an arrow key to the block above or below,
   following a link, zooming, a command run on the block): the function to
   call once it has. The editor is still open while the save is on its
   way, and leaving would lose what's typed there meanwhile: the editor
   still in the edit it was in now, and its text changed since, that's
   saved first, as a select key saves it (`leave-edit-once-saved!`),
   waiting for an IME composition to end or a menu to close. Otherwise,
   `leave!` at once, as before. The text is compared as saved, trimmed: an
   arrow key's move runs within its own save (`save-edit-block-once!`'s
   `then`), and saving that same text again from there would wait for
   itself.
   `closes?`: `leave!` leaves no editor, the keys typed meanwhile, had the
   save been quick, going nowhere; an undo or redo asked for meanwhile
   then wins over them. `anyway?`: `leave!` runs even if the editor leaves
   the edit while that text is saved (`leave-edit-once-saved!`)."
  ([leave!]
   (leave-once-saved leave! nil))
  ([leave! {:keys [closes? anyway?]}]
   (let [edit (current-edit)
         value (editor-text)
         asked @*history-asked
         way-out (when edit (way-out! edit value (boolean closes?) nil))]
     (fn []
       (when way-out
         (swap! *way-out #(when-not (identical? way-out %) %)))
       (way-out-leaving!
        (if (and edit (= edit (current-edit)) (not= value (editor-text)))
          (leave-edit-once-saved! edit leave! {:closes? closes? :anyway? anyway? :asked asked :resave? true})
          (leave!)))))))

(defn save-current-block-then!
  "Saves the block being edited and, once that save has landed, runs
   `then!`, which leaves the editor or replaces it, as `leave-once-saved`:
   text typed while the save is on its way is saved first. `opts`: those
   of `leave-once-saved`."
  ([then!]
   (save-current-block-then! then! nil))
  ([then! opts]
   (let [then! (leave-once-saved then! opts)]
     (p/do!
      (save-current-block!)
      (then!)))))

(defn- select-block-up-down
  [direction]
  (cond
    ;; when editing, quit editing and select current block
    (state/editing?)
    (when-let [element (state/get-editor-block-container)]
      (when element
        (let [edit (current-edit)]
          (selecting-edit-block! edit (select-edit-block-once-saved! edit element)))))

    ;; when selection and one block selected, select next block
    (and (state/selection?) (== 1 (count (state/get-selection-blocks))))
    (let [f (if (= :up direction)
              util/get-prev-block-non-collapsed
              (fn [block _opts] (util/get-next-block-non-collapsed-skip block)))
          element (navigable-sibling-block (first (state/get-selection-blocks))
                                           f
                                           {:up-down? true
                                            :direction direction
                                            :exclude-property? true})]
      (when element
        (util/scroll-to-block element)
        (state/conj-selection-block! element direction)))

    ;; if same direction, keep conj on same direction
    (and (state/selection?) (= direction (state/get-selection-direction)))
    (let [f (if (= :up direction)
              util/get-prev-block-non-collapsed
              (fn [block _opts] (util/get-next-block-non-collapsed-skip block)))
          first-last (if (= :up direction) first last)
          element (navigable-sibling-block (first-last (state/get-selection-blocks))
                                           f
                                           {:up-down? true
                                            :direction direction
                                            :exclude-property? true})]
      (when element
        (util/scroll-to-block element)
        (state/conj-selection-block! element direction)))

    ;; if different direction, keep clear until one left
    (state/selection?)
    (let [f (if (= :up direction) util/get-prev-block-non-collapsed util/get-next-block-non-collapsed)
          last-first (if (= :up direction) last first)
          element (navigable-sibling-block (last-first (state/get-selection-blocks))
                                           f
                                           {:up-down? true
                                            :direction direction
                                            :exclude-property? true})]
      (when element
        (util/scroll-to-block element)
        (state/drop-last-selection-block!))))
  (show-action-bar! {:delay 500})
  nil)

(defn on-select-block
  [direction]
  (fn [_event]
    (after-selecting-edit-block! #(select-block-up-down direction))))

(defn save-block-aux!
  [block value opts]
  (let [entity (db/entity [:block/uuid (:block/uuid block)])]
    (when (and (:db/id entity) (not (ldb/built-in? entity)))
      (let [value (string/trim value)]
        ;; FIXME: somehow frontend.components.editor's will-unmount event will loop forever
        ;; maybe we shouldn't save in "will-unmount" event?
        (save-block-if-changed! block value opts)))))

(defn save-block!
  ([repo block-or-uuid content]
   (save-block! repo block-or-uuid content {}))
  ([repo block-or-uuid content opts]
   (let [block (if (or (uuid? block-or-uuid)
                       (string? block-or-uuid))
                 (db-model/query-block-by-uuid block-or-uuid) block-or-uuid)]
     (save-block!
      {:block block :repo repo :opts opts}
      content)))
  ([{:keys [block repo opts] :as _state} value]
   (let [repo (or repo (state/get-current-repo))]
     (when (db/entity repo [:block/uuid (:block/uuid block)])
       (save-block-aux! block value opts)))))

(defonce *auto-save-timeout (atom nil))
(defn- clear-block-auto-save-timeout!
  []
  (when @*auto-save-timeout
    (js/clearTimeout @*auto-save-timeout)))

(defonce ^:private *saving
  ;; The editor's save on its way to the db: [[block uuid, text] promise]
  (atom nil))

(defn- saving!
  "Makes `result` the save on its way for `k` until it settles. Should it
   fail, the way out waiting on it doesn't leave, nor waits any longer
   (`*way-out`), and the undos and redos waiting on it aren't done
   (`*saves-failed`, `<saves-landed`)."
  [k result]
  (reset! *saving [k result])
  (p/handle result
            (fn [_ error]
              (when error
                (swap! *saves-failed inc)
                (reset! *way-out nil))
              (swap! *saving #(when-not (identical? result (second %)) %)))))

(defonce ^:private *moved-once-saved
  ;; What the last `then` run once a save landed that moved the editor (an
  ;; arrow key's move, see `save-edit-block-once!`) did: [the edit it was
  ;; in, the edit it left the editor in] (`current-edit`)
  (atom nil))

(defn- save-edit-block-once!
  "Saves the editing block's text unless that same text is on its way
   already (a second Esc, a click into another block, or an arrow key held
   to move on, before the first save lands), and waits for that save
   instead. A second save would parse the text against a db without the
   first one's new pages, and make each new `#tag` in it again.
   `then`, if given, runs once the save has landed, whoever sent it; and
   whoever waits on the save from then on waits for it too: an Esc hard on
   an arrow key acts once the arrow has moved, as when each sent its own
   save (`*moved-once-saved` notes where to). Should `then` fail, they
   don't: they only wait on the save."
  ([db-block value opts]
   (save-edit-block-once! db-block value opts nil))
  ([db-block value opts then]
   (let [k [(:block/uuid db-block) (string/trim value)]
         [saving-k saving] @*saving
         and-then #(cond-> %
                     then (p/then (fn [_]
                                    (let [from (current-edit)]
                                      (p/catch (p/do! (then)
                                                      ;; not an arrow queued after the one
                                                      ;; that moved, which finds the editor
                                                      ;; gone from its block: that move stands
                                                      (let [to (current-edit)]
                                                        (when (not= from to)
                                                          (reset! *moved-once-saved [from to]))))
                                               (fn [e] (log/error :after-save-failed e)))))))]
     (if (= k saving-k)
       (let [result (and-then saving)]
         ;; those joining later wait for `then` too
         (when then (saving! k result))
         result)
       (let [saved (save-block-aux! db-block value opts)
             result (and-then saved)]
         ;; inside an outer transact! the save goes out with that batch
         (when (p/promise? saved)
           (saving! k result))
         result)))))

(defonce ^:private *asset-uploads
  ;; Each empty block being edited that an upload is turning into its asset,
  ;; by uuid, from the upload's start until it's done:
  ;; - :typed, the text last saved from an edit of the block that shows its
  ;;   text from before the upload is in the db: typed, the title not in it;
  ;; - once the upload's transaction is on its way, the asset's :title and
  ;;   :checksum, and :inserted, the block's title in that transaction;
  ;; - once that's in the db, :session, the block's edit then
  ;;   (`state/get-edit-session`).
  ;; Until the upload is in the db, every edit of the block shows its text
  ;; from before it; once it is, only the edit it came into does, and an
  ;; edit begun since shows the db's.
  ;;
  ;; The rule this keeps: lose neither side. The asset's title survives, and
  ;; text typed while the upload is on its way is saved as "<title> <typed>",
  ;; as if the upload had finished first (`text-with-asset-title`). That
  ;; merge may run more than once on the same text (a save, the upload's
  ;; transaction, the reply), so text already starting with "<title> " is
  ;; kept as it is and the title is never doubled. Deliberately, then, typing
  ;; that starts with the file's name, e.g. "zlib notes" for zlib.pdf, stays
  ;; "zlib notes" rather than "zlib zlib notes": nothing typed is lost. Don't
  ;; simplify either part away.
  (atom {}))

(defn- text-with-asset-title
  "The text of a block an upload turned into the asset titled `title`, for
  `typed`, the text typed into it while the upload was on its way, which
  its editor showed without the title: as had the upload come in first,
  what was typed goes after the title, \"<title> <typed>\", so neither the
  title nor what was typed is lost. Blank, as nothing was typed or it was
  deleted, leaves the title alone. Text that is the title, or starts with
  \"<title> \", is taken as it is: it has the title already, as this merge
  can run on the same text more than once, and doing so again must never
  double the title. By design, typing that starts with the file's name,
  e.g. \"zlib notes\" for zlib.pdf, stays \"zlib notes\" (not \"zlib zlib
  notes\"); nothing typed is lost. Keep both rules."
  [title typed]
  (let [typed (string/trim (or typed ""))]
    (cond
      (string/blank? typed) title
      (or (= typed title) (string/starts-with? typed (str title " "))) typed
      :else (str title " " typed))))

(defn- asset-upload-in-db?
  [db-block {:keys [checksum]}]
  (and (some? checksum)
       (= checksum (:logseq.property.asset/checksum db-block))))

(defn- note-asset-upload-edit!
  "Notes `session` as the edit of the block `id` when the upload turning it
  into its asset came into the db, unless one is noted already."
  [id session]
  (swap! *asset-uploads
         (fn [uploads]
           (if (and (contains? uploads id)
                    (not (contains? (get uploads id) :session)))
             (assoc-in uploads [id :session] session)
             uploads))))

(defn- asset-upload-typed-into
  "The upload turning `db-block`, the empty block being edited, into its
  asset, while the block's edit shows its text from before the upload is in
  the db, text typed: until the upload is, any edit; once it is, the edit it
  came into, while it's still the block's."
  [db-block]
  (let [id (:block/uuid db-block)
        upload (get @*asset-uploads id)]
    (cond
      (nil? upload)
      nil

      (not (asset-upload-in-db? db-block upload))
      upload

      :else
      (let [session (state/get-edit-session)]
        ;; no edit begun since the upload came in, or it'd be noted
        (note-asset-upload-edit! id session)
        (when (= session (get-in @*asset-uploads [id :session]))
          upload)))))

(defn- text-to-save-while-asset-upload!
  "The text to save for `db-block` from its editor's `value` while an
  upload turns the block into its asset. Text typed is noted, and once the
  upload's transaction is on its way, the db worker has it before what's
  saved now: that goes after the asset's title, which it would take away."
  [db-block value]
  (if-let [{:keys [title]} (asset-upload-typed-into db-block)]
    (let [id (:block/uuid db-block)]
      (swap! *asset-uploads #(cond-> % (contains? % id) (assoc-in [id :typed] value)))
      (if title
        (text-with-asset-title title value)
        value))
    value))

(defn save-current-block!
  ([]
   (save-current-block! {}))
  ([{:keys [force? current-block] :as opts}]
   (clear-block-auto-save-timeout!)
   ;; non English input method
   (when-not (or (state/editor-in-composition?)
                 (state/get-editor-action))
     (when (state/get-current-repo)
       (try
         (let [input-id (state/get-edit-input-id)
               block (state/get-edit-block)
               db-block (when-let [block-id (:block/uuid block)]
                          (db/entity [:block/uuid block-id]))
               ;; not another block's editor: right after a move to a block
               ;; whose editor isn't rendered yet, the one left is still
               ;; focused and found, and its text isn't this block's
               elem (and input-id
                         (= input-id (str "edit-block-" (:block/uuid block)))
                         (gdom/getElement input-id))
               db-content (:block/title db-block)
               db-content-without-heading (and db-content
                                               (common-util/safe-subs db-content (:block/level db-block)))
               value (if (= (:block/uuid current-block) (:block/uuid block))
                       (:block/title current-block)
                       (and elem (gobj/get elem "value")))
               ;; text typed while an upload turns the block into its asset
               value (when value
                       (text-to-save-while-asset-upload! db-block value))]
           (when value
             (cond
               force?
               (save-block-aux! db-block value opts)

               (and block value db-content-without-heading
                    (not= (string/trim db-content-without-heading)
                          (string/trim value)))
               (save-edit-block-once! db-block value opts))))
         (catch :default error
           (js/console.error error)
           (log/error :save-block-failed error)))))))

(defn- way-out-pending
  "The way out of the editor waiting on the save on its way, in the edit
   the editor is in (`*way-out`), if any."
  []
  (let [{:keys [edit] :as way-out} @*way-out]
    (when (and edit @*saving (= edit (current-edit)))
      way-out)))

(defn- closing-way-out-waits?
  "Whether a way out of the editor that leaves no editor
   (`leave-once-saved`'s `closes?`) waits on the save on its way, in the
   edit the editor is in, text typed there since it began."
  []
  (let [{:keys [closes? value]} (way-out-pending)]
    (boolean (and closes? (not= value (editor-text))))))

(defn- typing-held?
  "Whether what's typed in the editor now is typed after an undo or redo
   pressed in it that waits on a way out of it (`history-pressed!`): put in
   the editor the undo or redo opens once it's done, and saved then, not
   before."
  []
  (let [{:keys [edit end]} @*typed-after-press]
    (boolean (and edit (nil? end) (= edit (current-edit))))))

(defn history-pressed!
  "An undo or redo, `kind`, is asked for, as its key is pressed, before it
   waits for anything (`frontend.handler.history`): see
   `leave-edit-once-saved!`. Pressed while a way out of the editor waits
   on its save (`way-out-pending`), one that leaves no editor, or an undo
   while one that leaves an editor does, it waits for that save, and the
   way out leaves first, the editor's text with it (an undo saves the
   text typed before it at once, as it would have). Had the save been
   quick, the undo or redo would have been done at once, and the text
   typed after it typed in the editor it opens, then saved as typed text
   is. So it is: what's typed after each such key pressed, in the edit
   it's pressed in, till the next one or till the editor leaves that edit,
   is followed, each key and input there (`listen-typed!`), and once its
   undo or redo is done, typed again in the editor that opens, if it's
   text typed, or deleted with Backspace, at the caret, and nothing else;
   otherwise the editor's text is kept as typed, in that block
   (`typed-after-press!`, `typed-content`, `typed-in!`). Returns the
   key's place among them, for its undo or redo, nil if it's not one of
   them. Keys closer than the debounce (`frontend.handler.history`) make
   one undo or redo: the place is theirs, the text as the last is
   pressed. A redo while a way out that leaves an editor waits isn't one
   of them: it saves nothing, nor finds anything to redo, and that way
   out saves what's typed meanwhile, as before; nor an undo, the editor's
   text one it can't save yet (`editor-text-unsaveable?`)."
  [kind]
  (swap! *history-asked inc)
  (let [edit (current-edit)
        input (state/get-input)
        typed @*typed-after-press]
    (when (and edit input)
      (if (typing-held?)
        (let [{:keys [id pressed] :as t} (typing-synced typed)
              before (peek pressed)
              k (if (and (= kind (:kind before)) (not (:begun? before)))
                  (dec (count pressed))
                  (count pressed))]
          (reset! *typed-after-press (assoc-in t [:pressed k] (pressed-slot kind input)))
          {:typed id :k k :failed (:failed t)})
        (when-let [{:keys [closes?]} (way-out-pending)]
          (when (or closes?
                    ;; the text typed before it is saved now, if it can be
                    (and (= :undo kind) (not (editor-text-unsaveable?))))
            (let [id (random-uuid)
                  failed @*saves-failed
                  [_ on-its-way] @*saving
                  ;; the text typed before it, its own save, not the way
                  ;; out's on its way, whose `then` may be that way out
                  saved (when-not closes? (save-current-block!))]
              (when (and typed (nil? (:end typed)))
                ((:unlisten typed)))
              (reset! *typed-after-press {:id id
                                          :edit edit
                                          :uuid (:block/uuid (state/get-edit-block))
                                          :container-id (state/get-current-editor-container-id)
                                          :input input
                                          :unlisten (listen-typed! id input)
                                          :pressed [(pressed-slot kind input)]
                                          :failed failed
                                          :saved (when (and (p/promise? saved)
                                                            (not (identical? saved on-its-way)))
                                                   saved)})
              {:typed id :k 0 :failed failed})))))))

(defn history-begun!
  "The undo or redo of the key pressed `pressed` (`history-pressed!`) is
   begun: a key pressed from now on is another's."
  [pressed]
  (when-let [{:keys [typed k]} pressed]
    (swap! *typed-after-press
           #(if (= typed (:id %)) (assoc-in % [:pressed k :begun?] true) %))))

(defn typed-after-press!
  "Once the undo or redo of the key pressed `pressed` (`history-pressed!`)
   is done: what's typed after that key, in the edit it was pressed in,
   till the next of them or till the editor left that edit, for the editor
   it opens (`typed-content`): the editor's text and caret then, kept as
   typed, in its block (`:keep`, `:keep-caret`, `:uuid`); and, when it was
   all text typed, or deleted with Backspace, at the caret, nothing else
   (`typing-synced`), those to do again there (`:ops`); and whether
   another of them follows (`:more?`). Nil if nothing was typed. Taken
   once. From when the first of them is done, what's typed in the editor
   is no longer theirs."
  [pressed]
  (when-let [{:keys [typed k]} pressed]
    (let [t @*typed-after-press]
      (when (and (= typed (:id t)) (not (get-in t [:pressed k :taken?])))
        (let [t (-> (if (:end t) t (typing-ended t))
                    (assoc-in [:pressed k :taken?] true))
              {:keys [pressed end end-caret]} t
              {:keys [value text at ops keep? changed?]} (get pressed k)
              more? (< (inc k) (count pressed))
              [to to-caret] (if more?
                              ((juxt :value :caret) (get pressed (inc k)))
                              [end end-caret])]
          (reset! *typed-after-press (when-not (every? :taken? pressed) t))
          (when (or changed? (not= value to))
            (cond-> {:keep to
                     :keep-caret to-caret
                     :uuid (:uuid t)
                     :container-id (:container-id t)
                     :more? more?}
              (and (seq ops) (not keep?) (= text to) (= at to-caret))
              (assoc :ops ops))))))))

(declare auto-save-later!)

(defn history-done!
  "The undo or redo of the key pressed `pressed` (`history-pressed!`) is
   done, or has failed (`error`): what's typed after the key is no longer
   its own. Failed, the undo or redo not done (a save it waited on
   failed, `<before-history!`), that text is still in the editor, as
   typed, and saved as typed text is, as it would have been, once the
   editor is idle."
  [pressed error]
  (let [{:keys [uuid]} (typed-after-press! pressed)]
    (when-let [^js input (and error uuid
                              (= uuid (:block/uuid (state/get-edit-block)))
                              (state/get-input))]
      (auto-save-later! (state/get-current-repo) (.-value input))))
  nil)

(defn- replayed
  "The text `content`, the caret at `pos` (as `edit-block!` takes it), with
   `ops` (`typed-after-press!`) done at that caret, as the editor would:
   `[content caret]`. Nil should one of them do something else there:
   Backspace deleting other than a simple character (a pair, the block
   merged with the one above), or the text a numbered list's start."
  [content pos ops]
  (let [content (or content "")
        caret (if (and (number? pos) (< pos (count content)))
                (max 0 pos)
                (count content))]
    (reduce (fn [[text at] [op data]]
              (let [[text' :as done]
                    (case op
                      :insert
                      [(str (subs text 0 at) data (subs text at)) (+ at (count data))]

                      :backspace
                      (when (pos? at)
                        (let [from (util/safe-dec-current-pos-from-end text at)]
                          (when (simple-text? (subs text from at))
                            [(str (subs text 0 from) (subs text at)) from]))))]
                (if (and done (not= "1. " text'))
                  done
                  (reduced nil))))
            [content caret]
            ops)))

(defn typed-content
  "What the editor an undo or redo opens holds, `typed`
   (`typed-after-press!`) put in it, the undo or redo opening `block`, its
   text `content`, the caret at `pos` (as `edit-block!` takes it), in
   `container-id`: the text typed after its key typed again at that
   caret, or deleted with Backspace there, as had the undo or redo been
   done at once, when that's all it was and it can be (`replayed`).
   Otherwise, it's the editor's text as typed (`:keep`), in the block
   it's typed in. As `:block`, `:content`, `:pos`, `:container-id`, and
   the caret where the typing began, had it been typed there (`:start`,
   for `typed-in!`); nil if that block's gone."
  [block content pos container-id {:keys [ops keep-caret uuid] :as typed}]
  (let [content (or content "")
        start (if (and (number? pos) (< pos (count content)))
                (max 0 pos)
                (count content))]
    (if-let [[content pos] (when (seq ops) (replayed content pos ops))]
      {:block block :content content :pos pos :container-id container-id :start start}
      (when-let [kept-block (db/entity [:block/uuid uuid])]
        (let [same? (= uuid (:block/uuid block))]
          {:block kept-block
           :content (:keep typed)
           :pos keep-caret
           :container-id (if same? container-id (:container-id typed))
           :start (when same? start)})))))

(defn- <exactly-in-editor!
  "Once the editor of `block` is open, its text `content` exactly, the
   caret at `pos`: opening it trims its text, but what's typed keeps its
   whitespace, to type next to."
  [block content pos]
  (when (not= content (string/trim content))
    (p/loop [n 0]
      (let [^js input (state/get-input)]
        (cond
          (and input (= (:block/uuid block) (:block/uuid (state/get-edit-block))))
          (when (= (string/trim content) (.-value input))
            (util/set-change-value input content (count (subs content 0 (min pos (count content))))))

          (< n 60)
          (p/do! (p/delay 16) (p/recur (inc n))))))))

(defn typed-in!
  "Text was put in the editor of `block`, as typed (`typed-content`), its
   text now `content`, the caret at `pos`: it's in the editor exactly, and
   saved as typed text is, once the editor is idle; or at once, if another
   undo or redo follows (`more?`), which would have saved it first. Its
   typing began at `start`, if given, as the editor notes for the undo of
   that save (`state/get-editor-info`), as at the first key typed there."
  [block content pos start more?]
  (when start
    (state/set-state! :editor/start-pos start))
  (p/do!
   (<exactly-in-editor! block content pos)
   (if more?
     (when-let [db-block (db/entity [:block/uuid (:block/uuid block)])]
       (save-edit-block-once! db-block content {}))
     (auto-save-later! (state/get-current-repo) content))))

(defn- save-failed
  []
  (ex-info "A save the editor waited on failed" {:type ::save-failed}))

(defn- <saves-landed
  "Once no save is on its way, each one settled: resolves if none of the
   editor's saves has failed since `failed` of them had
   (`*saves-failed`), else rejects."
  [failed]
  (if-let [[_ saving] @*saving]
    (p/handle saving (fn [_ _] (<saves-landed failed)))
    (if (< failed @*saves-failed)
      (p/rejected (save-failed))
      (p/resolved nil))))

(defn <before-history!
  "Before an undo, `undo?`, or a redo, its key pressed `pressed`
   (`history-pressed!`): what it waits for. Pressed while a way out of the
   editor that leaves no editor waits on the block's save, text typed
   meanwhile (`closing-way-out-waits?`), or the first pressed while a way
   out waits (`history-pressed!`), it's as had that save been quick: the
   undo waits for the save, the way out leaves then without saving that
   text (`leave-edit-once-saved!`), and the undo undoes the block's save;
   a redo, after it, finds nothing to redo. Nor does the editor save that
   text on its own meanwhile (450 ms after the last key), nor what's typed
   after the key, which is put in the editor the undo opens
   (`typed-after-press!`). That waits for the save's reply, however long
   it takes, the editor as usable as ever meanwhile. Otherwise as before:
   an undo saves the block being edited first, which saves what's typed as
   its own step, and undoes it; pressed after the first while it waited,
   once that save has landed.
   Should a save it waits on fail, it rejects, and the undo or redo isn't
   done, nor any other pressed while that way out waited (`:failed`, the
   count of the editor's saves failed as the first was pressed,
   `*saves-failed`): the editor stays open, its text as typed, what was
   typed after the keys too, and the failure is the save's own
   (`:worker-request-failed`), as when the save fails at once, the undo's
   own save of the editor's text failing then. The history is as it was:
   once a save goes through, an undo or redo does what it does."
  [undo? pressed]
  (let [failed (or (:failed pressed) @*saves-failed)]
    (cond
      (or (closing-way-out-waits?) (= 0 (:k pressed)))
      (p/do!
       (clear-block-auto-save-timeout!)
       (<saves-landed failed)
       (some-> @*way-out-leaving (p/handle (fn [_ _] nil)))
       (<saves-landed failed))

      pressed
      (p/do!
       (when undo? (save-current-block!))
       (<saves-landed failed))

      :else
      (when undo? (save-current-block!)))))

(defn delete-asset-of-block!
  [{:keys [repo asset-block full-text block-id local? delete-local?] :as _opts}]
  (let [block (db-model/query-block-by-uuid block-id)
        _ (or block (throw (ex-info (str block-id " not exists")
                                    {:block-id block-id})))
        text (:block/title block)
        content (if asset-block
                  (string/replace text (ref/->page-ref (:block/uuid asset-block)) "")
                  (string/replace text full-text ""))]
    (save-block! repo block content)
    (when (and local? delete-local?)
      (when asset-block
        (delete-block-aux! asset-block)))))

(defn db-based-write-asset!
  [repo file-path file]
  (p/let [buffer (.arrayBuffer file)]
    (fs/write-asset-file! repo file-path buffer)))

(defn- new-asset-block
  [repo ^js file {:keys [external-url] :as opts}]
  ;; WARN file name maybe fully qualified path when paste file
  (p/let [[file title] (if (map? file) [(:src file) (:title file)] [file nil])
          [file external-url] (if (string? file) [nil file] [file external-url])
          file-name (node-path/basename (or (some-> file (.-name)) (str external-url)))
          file-name-without-ext* (db-asset/asset-name->title file-name)
          file-name-without-ext (if (= file-name-without-ext* "image")
                                  (date/get-date-time-string-2)
                                  file-name-without-ext*)
          checksum (some-> (or file external-url) (assets-handler/get-file-checksum))
          size (or (some-> file (.-size)) 0)
          existing-asset (some->> checksum (db-async/<get-asset-with-checksum repo))]
    (if existing-asset
      (do
        (notification/show! (t :asset/already-exists (:block/title existing-asset) (:block/uuid existing-asset))
                            :warning
                            false)
        nil)
      ;; new asset block
      (let [block-id (or (:block/uuid opts) (ldb/new-block-id))
            ext (when file-name (db-asset/asset-path->type file-name))
            _ (when (string/blank? ext)
                (throw (ex-info "File doesn't have a valid ext."
                                {:file-name file-name})))
            _ (when (some-> file (assets-handler/exceed-limit-size?))
                (notification/show! [:div (t :asset/size-too-large)]
                                    :warning
                                    false)
                (throw (ex-info "Asset size shouldn't be larger than 100M" {:file-name file-name})))]
        (p/do!
         (when file
           (let [file-path (str block-id "." ext)]
             (db-based-write-asset! repo file-path file)))
         {:block/title (or title file-name-without-ext)
          :block/uuid block-id
          :logseq.property.asset/type ext
          :logseq.property.asset/external-url external-url
          :logseq.property.asset/size size
          :logseq.property.asset/checksum checksum
          ;; Use stable class ident in tx payload to avoid leaking numeric eids
          ;; into outliner history ops shared with the worker sync pipeline.
          :block/tags #{:logseq.class/Asset}})))))

(defn- begin-asset-upload!
  "Notes the upload turning the block `id`, the empty block being edited,
  into its asset, and which edit of it is the one that upload comes into."
  [id]
  (swap! *asset-uploads assoc id {})
  ;; an edit begun once the upload is in the db: the one before was the
  ;; block's then
  (add-watch (:editor/session @state/state) [::asset-upload id]
             (fn [_ _ session _]
               (when-let [upload (get @*asset-uploads id)]
                 (when (asset-upload-in-db? (db/entity [:block/uuid id]) upload)
                   (note-asset-upload-edit! id session))))))

(defn- end-asset-upload!
  [id]
  (remove-watch (:editor/session @state/state) [::asset-upload id])
  (swap! *asset-uploads dissoc id))

(defn- edit-uploaded-asset-block!
  "Edits `block` once the upload that turned it, the empty block being
  edited, into its asset is done, from its title. Should text have been
  typed into its editor meanwhile, the editor keeps it, after the title,
  and it's saved: editing the block again would put its text from the db
  over what was typed and not saved yet. An edit of it begun since the
  upload came in already shows its title, and is left as it is. Text saved
  before the db worker had the upload's transaction, which took it away,
  is saved again, after the title. A block no longer edited (Esc, another
  block, away) isn't edited again: the user left it."
  [block]
  (let [id (:block/uuid block)
        {:keys [title typed inserted]} (get @*asset-uploads id)
        input-id (str "edit-block-" id)
        editing? (= input-id (state/get-edit-input-id))
        typed-into? (when editing? (asset-upload-typed-into block))
        input (when typed-into? (gdom/getElement input-id))]
    (cond
      (and editing? (not typed-into?))
      nil

      input
      (let [typed (gobj/get input "value")
            value (text-with-asset-title title typed)]
        (if (and (string/blank? typed) (= value (:block/title block)))
          (edit-block! block :max)
          (let [;; the caret as far from the end as it was
                pos (- (count value) (- (count typed) (util/get-selection-start input)))]
            ;; the editor now shows the asset's title
            (swap! *asset-uploads dissoc id)
            (state/set-edit-content! input-id value true (max 0 (min (count value) pos)))
            (save-current-block!))))

      :else
      (let [;; the text saved, should the upload's transaction have taken it away
            ;; Known residual, only when requests are reordered (the upload's
            ;; transaction held so that a save overtakes it; the worker
            ;; applies the app's requests in order otherwise): an edit begun
            ;; between the upload coming in and this reply shows the
            ;; transaction's title without the earlier text, and once it's
            ;; saved the block's title isn't the transaction's any more, so
            ;; that earlier text isn't saved again here. No normal use gets
            ;; here: in order, the transaction carries that text already.
            value (when (and (some? typed) (= inserted (:block/title block)))
                    (text-with-asset-title title typed))]
        ;; the block isn't edited: the user left it, and isn't brought back
        (when (and value (not= value inserted))
          (save-block! (state/get-current-repo) block value))))))

(defn db-based-save-assets!
  "Save incoming(pasted) assets to assets directory.

   Returns: asset entities"
  [repo files & {:keys [pdf-area? last-edit-block save-to-page target-block]}]
  (p/let [[repo-dir asset-dir-rpath] (assets-handler/ensure-assets-dir! repo)
          today-page-name (db-model/get-today-journal-title)
          today-page-e (db-model/get-journal-page today-page-name)
          today-page (if (nil? today-page-e)
                       (state/pub-event! [:page/create today-page-name])
                       today-page-e)
          state-edit-block (when-not target-block
                             (state/get-edit-block))
          edit-block (when-not target-block
                       (or state-edit-block last-edit-block))
          empty-target? (cond
                          target-block false
                          state-edit-block (string/blank? (state/get-edit-content))
                          last-edit-block (string/blank? (:block/title last-edit-block))
                          :else false)
          ;; the empty block being edited, which the first asset replaces
          upload-into (when empty-target? (:block/uuid edit-block))]
    (when upload-into
      (begin-asset-upload! upload-into))
    (p/finally
     (p/let [blocks* (p/all
                      (for [^js [idx file] (medley/indexed files)]
                        (new-asset-block repo file
                                         {:repo-dir repo-dir
                                          :asset-dir-rpath asset-dir-rpath
                                          :block/uuid (when (zero? idx) upload-into)})))
             blocks (remove nil? blocks*)
             insert-to-current-block-page? (boolean (and (not target-block) (:block/uuid edit-block) (not pdf-area?)))
             target (cond
                      target-block
                      target-block

                      insert-to-current-block-page?
                      edit-block
                      save-to-page
                      save-to-page
                      :else
                      today-page)]
       (when-not target
         (throw (ex-info "invalid target" {:files files
                                           :today-page today-page
                                           :edit-block edit-block})))
       (when (seq blocks)
         (let [edit-block-id (:block/uuid edit-block)
               replacing (some (fn [b] (when (and upload-into (= (:block/uuid b) upload-into)) b)) blocks)
               title (:block/title replacing)
               ;; what's typed into the block since the upload began: its
               ;; editor's text, else what was last saved from one
               input-id (str "edit-block-" upload-into)
               typed (when replacing
                       (if (= input-id (state/get-edit-input-id))
                         (some-> (gdom/getElement input-id) (gobj/get "value"))
                         (get-in @*asset-uploads [upload-into :typed])))
               inserted (when replacing (text-with-asset-title title typed))
               blocks (map (fn [b] (cond-> b (= b replacing) (assoc :block/title inserted))) blocks)]
           (when replacing
             (swap! *asset-uploads update upload-into assoc
                    :title title
                    :checksum (:logseq.property.asset/checksum replacing)
                    :inserted inserted))
           (p/do!
            (ui-outliner-tx/transact!
             {:outliner-op :insert-blocks}
             (outliner-op/insert-blocks! blocks target {:keep-uuid? true
                                                        :bottom? true
                                                        :sibling? (boolean (and edit-block (= edit-block target)))
                                                        :replace-empty-target? insert-to-current-block-page?}))
            (p/let [blocks (map (fn [b] (db/entity [:block/uuid (:block/uuid b)])) blocks)]
              (when-let [block (some (fn [block] (when (= (:block/uuid block) edit-block-id) block)) blocks)]
                (edit-uploaded-asset-block! block))
              blocks)))))
     (fn []
       (when upload-into
         (end-asset-upload! upload-into))))))

(def insert-command! editor-common-handler/insert-command!)

(defn db-upload-assets!
  "Paste asset for db graph and insert link to current editing block"
  [repo id ^js files format uploading? drop-or-paste?]
  (insert-command!
   id
   ""
   format
   {:last-pattern (if drop-or-paste? "" commands/command-trigger)
    :restore?     true
    :command      :insert-asset})
  (-> (db-based-save-assets! repo (js->clj files))
      (p/catch (fn [e]
                 (js/console.error e)))
      (p/finally
        (fn []
          (reset! uploading? false)
          (reset! *asset-uploading? false)
          (reset! *asset-uploading-process 0)))))

(defn upload-asset!
  "Paste asset and insert link to current editing block"
  [id ^js files format uploading? drop-or-paste?]
  (let [repo (state/get-current-repo)]
    (db-upload-assets! repo id ^js files format uploading? drop-or-paste?)))

;; Editor should track some useful information, like editor modes.
;; For example:
;; 1. Which file format is it, markdown or org mode?
;; 2. Is it in the properties area? Then we can enable the ":" autopair
(def autopair-map
  {"[" "]"
   "{" "}"
   "(" ")"
   "`" "`"
   "~" "~"
   "*" "*"
   "_" "_"
   "$" "$"
   "^" "^"
   "=" "="
   "/" "/"
   "+" "+"})
;; ":" ":"                              ; TODO: only properties editing and org mode tag

(def reversed-autopair-map
  (zipmap (vals autopair-map)
          (keys autopair-map)))

(def autopair-when-selected
  #{"*" "^" "_" "=" "+" "/"})

(def delete-map
  (assoc autopair-map
         ":" ":"))

(defn- autopair
  [input-id prefix _format _option]
  (let [suffix (get autopair-map prefix)
        selected (util/get-selected-text)
        postfix (str selected suffix)
        value (str prefix postfix)
        input (gdom/getElement input-id)]
    (when value
      (let [[prefix _pos] (commands/simple-replace! input-id value selected
                                                    {:backward-pos (count postfix)
                                                     :check-fn (fn [new-value prefix-pos]
                                                                 (when (>= prefix-pos 0)
                                                                   [(subs new-value prefix-pos (+ prefix-pos 2))
                                                                    (+ prefix-pos 2)]))})]
        (cond
          (= prefix page-ref/left-brackets)
          (do
            (commands/handle-step [:editor/search-page])
            (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)
                                            :selected selected}))

          (= prefix block-ref/left-parens)
          (notification/show!
           (t :editor/reference-node-use-page-ref)
           :warning)

          (= prefix block-ref/left-parens)
          (do
            (commands/handle-step [:editor/search-block :reference])
            (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)
                                            :selected selected})))))))

(defn surround-by?
  [input before end]
  (when input
    (let [value (gobj/get input "value")
          pos (cursor/pos input)]
      (text-util/surround-by? value pos before end))))

(defn- autopair-left-paren?
  [input key]
  (and (= key "(")
       (or (surround-by? input :start "")
           (surround-by? input "\n" "")
           (surround-by? input " " "")
           (surround-by? input "]" "")
           (surround-by? input "(" ""))))

(defn wrapped-by?
  [input before end]
  (when input
    (let [value (gobj/get input "value")
          pos (cursor/pos input)]
      (when (>= pos 0)
        (text-util/wrapped-by? value pos before end)))))

(defn get-matched-classes
  "Return matched classes except the root tag"
  [q]
  (let [editing-block (some-> (state/get-edit-block) :db/id db/entity)
        non-page-block? (and editing-block (not (ldb/page? editing-block)))
        all-classes (cond-> (db-model/get-all-classes (state/get-current-repo) {:except-root-class? true})
                      non-page-block?
                      (conj (db/entity :logseq.class/Page)))
        classes (->> all-classes
                     (mapcat (fn [class]
                               (conj (:block/alias class) class)))
                     (common-util/distinct-by :db/id)
                     (map (fn [e] (select-keys e [:block/uuid :block/title]))))]
    (search/fuzzy-search classes q {:extract-fn :block/title})))

(defn <get-matched-blocks
  "Return matched blocks that are not built-in"
  [q & [{:keys [nlp-pages? page-only?]}]]
  (p/let [block (state/get-edit-block)
          result (search/block-search (state/get-current-repo) q {:built-in? false
                                                                  :limit 20
                                                                  :search-limit 100
                                                                  :enable-snippet? false
                                                                  :page-only? page-only?})
          matched (remove (fn [b] (= (:block/uuid b) (:block/uuid block))) result)
          extract-fn #(str (:block/title %) " " (:nlp-original-title %))
          result' (-> (concat matched
                              (when nlp-pages?
                                (date/nlp-pages-i18n :nlp-date? true :page? true)))
                      (search/fuzzy-search q {:extract-fn extract-fn :limit 50}))
          result'' (let [ids (set (map :block/uuid result'))]
                     (concat result' (remove (fn [item] (ids (:block/uuid item))) matched)))]
    (sort-by (complement :page?) result'')))

(defn <get-matched-templates
  [q]
  (search/template-search q))

(defn get-last-command
  [input]
  (try
    (let [edit-content (or (gobj/get input "value") "")
          pos (cursor/pos input)
          last-slash-caret-pos (:pos (:pos (state/get-editor-action-data)))
          last-command (and last-slash-caret-pos (subs edit-content last-slash-caret-pos pos))]
      (when (> pos 0) last-command))
    (catch :default e
      (js/console.error e)
      nil)))

(defn get-matched-commands
  [command]
  (condp = command
    nil nil
    "" @commands/*initial-commands
    (commands/get-matched-commands command)))

(defn auto-complete?
  []
  (or @*asset-uploading?
      (state/get-editor-action)))

(defn in-shui-popup?
  []
  (or (some-> js/document.activeElement
              (.closest "[data-radix-menu-content]")
              (nil?)
              (not))
      (.querySelector js/document.body
                      "div[data-radix-popper-content-wrapper]")))

(defn get-current-input-char
  [input]
  (when-let [pos (cursor/pos input)]
    (let [value (gobj/get input "value")]
      (when (and (>= (count value) (inc pos))
                 (>= pos 1))
        (util/nth-safe value pos)))))

(defn- get-focused-root-block
  []
  (let [page (state/get-current-page)]
    (when (and page (util/uuid-string? page))
      (db/entity [:block/uuid (parse-uuid page)]))))

(defn- focused-root-block?
  [block root-block]
  (and block root-block
       (= (:db/id block) (:db/id root-block))))

(defn- outdent-past-focused-root?
  [block root-block]
  (= (:db/id (:block/parent block)) (:db/id root-block)))

(defn- block-eligible-for-indent-outdent?
  [block indent? root-block]
  (and block
       (not (comments-model/protected-comment-block? block))
       (not (focused-root-block? block root-block))
       (or indent?
           (not (outdent-past-focused-root? block root-block)))))

(defn- block-eligible-for-move-up-down?
  [block root-block]
  (and block
       (not (comments-model/protected-comment-block? block))
       (not (focused-root-block? block root-block))))

(defn move-up-down
  [up?]
  (fn [event]
    (util/stop event)
    (state/pub-event! [:editor/hide-action-bar])
    (let [edit-block-id (:block/uuid (state/get-edit-block))
          root-block (get-focused-root-block)
          move-nodes (fn [blocks]
                       (let [blocks' (block-handler/get-top-level-blocks blocks)
                             result (ui-outliner-tx/transact!
                                     {:outliner-op :move-blocks}
                                     (outliner-op/move-blocks-up-down! blocks' up?))]
                         (when-let [block-node (util/get-first-block-by-id (:block/uuid (first blocks)))]
                           (.scrollIntoView block-node #js {:behavior "smooth" :block "nearest"}))
                         result))]
      (if edit-block-id
        (when-let [block (db/entity [:block/uuid edit-block-id])]
          (let [blocks [(assoc block :block/title (state/get-edit-content))]
                blocks (filter #(block-eligible-for-move-up-down? % root-block) blocks)
                container-id (get-new-container-id (if up? :move-up :move-down) {})]
            (when (seq blocks)
              (p/do!
               (save-current-block!)
               (move-nodes blocks)
               (if container-id
                 (state/set-editing-block-id! [container-id edit-block-id])
                 (when-let [input (some-> (state/get-edit-input-id) gdom/getElement)]
                   (.focus input)
                   (util/scroll-editor-cursor input)))))))
        (let [ids (state/get-selection-block-ids)]
          (when (seq ids)
            (let [lookup-refs (map (fn [id] [:block/uuid id]) ids)
                  blocks (->> lookup-refs
                              (map db/entity)
                              (filter #(block-eligible-for-move-up-down? % root-block)))]
              (when (seq blocks)
                (move-nodes blocks)))))))))

(defn get-selected-ordered-blocks
  []
  (let [repo (state/get-current-repo)
        ids (state/get-selection-block-ids)
        lookup-refs (->> (map (fn [id] [:block/uuid id]) ids)
                         (remove nil?))]
    (db/pull-many repo '[*] lookup-refs)))

(defn on-tab
  "`direction` = :left | :right."
  [direction]
  (let [blocks (get-selected-ordered-blocks)
        indent? (= direction :right)
        root-block (get-focused-root-block)
        blocks (filter #(block-eligible-for-indent-outdent? % indent? root-block) blocks)]
    (when (seq blocks)
      (block-handler/indent-outdent-blocks! blocks indent? nil))))

(defn- get-link [format link label]
  (let [link (or link "")
        label (or label "")]
    (case (keyword format)
      :markdown (util/format "[%s](%s)" label link)
      nil)))

(defn- get-image-link
  [format link label]
  (let [link (or link "")
        label (or label "")]
    (case (keyword format)
      :markdown (util/format "![%s](%s)" label link))))

(defn handle-command-input-close [id]
  (state/set-editor-show-input! nil)
  (when-let [saved-cursor (state/get-editor-last-pos)]
    (when-let [input (gdom/getElement id)]
      (cursor/move-cursor-to input saved-cursor true))))

(defn handle-command-input [command id format m]
  ;; TODO: Add error handling for when user doesn't provide a required field.
  ;; (The current behavior is to just revert back to the editor.)
  (case command

    :link (let [{:keys [link label]} m]
            (when-not (or (string/blank? link) (string/blank? label))
              (insert-command!
               id
               (get-link format link label)
               format
               {:last-pattern (str commands/command-trigger "link")
                :command :link})))

    :image-link (let [{:keys [link label]} m]
                  (when (not (string/blank? link))
                    (insert-command!
                     id
                     (get-image-link format link label)
                     format
                     {:last-pattern (str commands/command-trigger "link")
                      :command :image-link})))

    nil)

  (handle-command-input-close id))

(defn restore-last-saved-cursor!
  ([] (restore-last-saved-cursor! (state/get-input)))
  ([input]
   (when-let [saved-cursor (and input (state/get-editor-last-pos))]
     (cursor/move-cursor-to input saved-cursor true))))

(defn- close-autocomplete-if-outside
  [input]
  (when (and input
             (contains? #{:page-search :page-search-hashtag :block-search} (state/get-editor-action))
             (not (wrapped-by? input page-ref/left-brackets page-ref/right-brackets))
             (not (wrapped-by? input block-ref/left-parens block-ref/right-parens))
             ;; wrapped-by? doesn't detect multiple beginnings when ending with "" so
             ;; use subs to correctly detect current hashtag
             (not (text-util/wrapped-by? (subs (.-value input) 0 (cursor/pos input)) (cursor/pos input) commands/hashtag ""))
             (not (= :block-search (state/get-editor-action))))
    (state/clear-editor-action!)))

(defn resize-image!
  [config block-id _metadata _full_text size]
  (let [asset (:asset-block config)]
    (property-handler/set-block-property! (if asset (:db/id asset) block-id)
                                          :logseq.property.asset/resize-metadata
                                          size)))

(defn- auto-save-later!
  "Saves the block being edited, its text `value`, once the editor is idle
   (450 ms after the last key). Not text typed after an undo or redo that
   waits (`typing-held?`): that's saved once it's done (`typed-in!`)."
  [repo value]
  (clear-block-auto-save-timeout!)
  (block-handler/mark-last-input-time! repo)
  (when-not (typing-held?)
    (reset! *auto-save-timeout
            (js/setTimeout
             (fn []
               (when (and (state/input-idle? repo :diff 450)
                          ;; don't auto-save block if it has tags
                          (not (re-find #"#\S+" value)))
                 ; don't auto-save for page's properties block
                 (save-current-block! {:skip-properties? true})))
             450))))

(defn edit-box-on-change!
  [e block id]
  (when (= (:db/id block) (:db/id (state/get-edit-block)))
    (let [value (util/evalue e)
          repo (state/get-current-repo)]
      (state/set-edit-content! id value false)
      (auto-save-later! repo value))))

(defn- start-of-new-word?
  [input pos]
  (contains? #{" " "\t"} (get (.-value input) (- pos 2))))

(defn handle-last-input []
  (let [input           (state/get-input)
        input-id        (state/get-edit-input-id)
        edit-block      (state/get-edit-block)
        [_ _ config]    (state/get-editor-args)
        pos             (cursor/pos input)
        content         (.-value input)
        last-input-char (util/nth-safe content (dec pos))
        last-prev-input-char (util/nth-safe content (dec (dec pos)))]

    ;; TODO: is it cross-browser compatible?
    ;; (not= (gobj/get native-e "inputType") "insertFromPaste")
    (cond
      (and (= content "1. ") (= last-input-char " ") input-id edit-block
           (not (own-order-number-list? edit-block)))
      (p/let [_ (state/pub-event! [:editor/toggle-own-number-list edit-block])]
        (state/set-edit-content! input-id ""))

      (and (not (:comment-editor? config))
           (= last-input-char commands/command-trigger)
           (or (re-find #"(?m)^/" (str (.-value input))) (start-of-new-word? input pos)))
      (do
        (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)})
        (commands/reinit-matched-commands!)
        (state/set-editor-show-commands!))

      (or (= last-input-char last-prev-input-char commands/hashtag)
          (and (= last-prev-input-char commands/hashtag)
               (= last-input-char " ")))
      (state/clear-editor-action!)

      ;; Open "Search page or New page" auto-complete
      (and (not (:comment-editor? config))
           (= last-input-char commands/hashtag)
             ;; Only trigger at beginning of a line, before whitespace or after a reference
           (or (re-find #"(?m)^#" (str (.-value input)))
               (start-of-new-word? input pos)
               (= page-ref/right-brackets (common-util/safe-subs (str (.-value input)) (- pos 3) (dec pos)))))
      (do
        (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)})
        (state/set-editor-last-pos! pos)
        (state/set-editor-action! :page-search-hashtag))

      :else
      nil)))

(defn get-selected-text
  []
  (let [text (:selected (state/get-editor-action-data))]
    (when-not (string/blank? text)
      text)))

(defn block-on-chosen-handler
  [id q format selected-text]
  (fn [chosen _click?]
    (state/clear-editor-action!)
    (let [uuid-string (str (:block/uuid chosen))]

      ;; block reference
      (insert-command! id
                       (ref/->block-ref uuid-string)
                       format
                       {:last-pattern (str block-ref/left-parens (if selected-text "" q))
                        :end-pattern block-ref/right-parens
                        :postfix-fn   (fn [s] (util/replace-first block-ref/right-parens s ""))
                        :forward-pos 3
                        :command :block-ref})

      (when-let [input (gdom/getElement id)]
        (.focus input)))))

(defn block-non-exist-handler
  [input]
  (fn []
    (state/clear-editor-action!)
    (cursor/move-cursor-forward input 2)))

(defn- paste-block-cleanup
  [_repo block page _exclude-properties _format content-update-fn keep-uuid?]
  (let [new-content
        (if content-update-fn
          (content-update-fn (:block/title block))
          (:block/title block))]
    (merge (apply dissoc block (conj (if-not keep-uuid? [:block/_refs] [])))
           {:block/page {:db/id [:block/uuid (:block/uuid page)]}
            :block/title new-content})))

(defn- edit-last-block-after-inserted!
  [result]
  (util/schedule
   (fn []
     (when-let [last-block (last (:blocks result))]
       (clear-when-saved!)
       (let [last-block' (db/entity [:block/uuid (:block/uuid last-block)])]
         (edit-block! last-block' :max))))))

(defn- nested-blocks
  [blocks]
  (let [ids (set (map :db/id blocks))]
    (some? (some #(ids (:db/id (:block/parent %))) blocks))))

(defn- unrecycle-tx-data
  [root]
  (let [root-id [:block/uuid (:block/uuid root)]]
    [[:db/retract root-id :logseq.property/deleted-at]
     [:db/retract root-id :logseq.property/deleted-by-ref]
     [:db/retract root-id :logseq.property.recycle/original-parent]
     [:db/retract root-id :logseq.property.recycle/original-page]
     [:db/retract root-id :logseq.property.recycle/original-order]]))

(defn paste-blocks
  "Given a vec of blocks, insert them into the target page.
   keep-uuid?: if true, keep the uuid provided in the block structure."
  [blocks {:keys [content-update-fn
                  exclude-properties
                  target-block
                  sibling?
                  keep-uuid?
                  revert-cut-txs
                  skip-empty-target?
                  ops-only?
                  outliner-real-op]
           :or {exclude-properties []}}]
  (let [editing-block (when-let [editing-block (state/get-edit-block)]
                        (some-> (db/entity [:block/uuid (:block/uuid editing-block)])
                                (assoc :block/title (state/get-edit-content))))
        has-unsaved-edits (and editing-block
                               (not= (:block/title (db/entity (:db/id editing-block)))
                                     (state/get-edit-content)))
        target-block (or target-block editing-block)
        block (db/entity (:db/id target-block))
        page (if (:block/name block) block
                 (when target-block (:block/page (db/entity (:db/id target-block)))))
        empty-target? (if (true? skip-empty-target?) false
                          (string/blank? (:block/title target-block)))
        paste-nested-blocks? (nested-blocks blocks)
        target-block-has-children? (db/has-children? (:block/uuid target-block))
        replace-empty-target? (and empty-target?
                                   (or (not target-block-has-children?)
                                       (and target-block-has-children? (= (count blocks) 1))))
        target-block' (if (and empty-target? target-block-has-children? paste-nested-blocks?)
                        (or (ldb/get-left-sibling target-block)
                            (:block/parent (db/entity (:db/id target-block))))
                        target-block)
        existing-blocks (keep (fn [block]
                                (when-let [id (:block/uuid block)]
                                  (db/entity [:block/uuid id])))
                              blocks)
        move-from-recycle? (and keep-uuid?
                                (seq existing-blocks)
                                (every? ldb/recycled? existing-blocks))
        sibling? (cond
                   (and paste-nested-blocks? empty-target?)
                   (= (:block/parent target-block') (:block/parent target-block))

                   (some? sibling?)
                   sibling?

                   target-block-has-children?
                   false

                   :else
                   true)
        transact-blocks! #(if move-from-recycle?
                            (ui-outliner-tx/transact!
                             {:outliner-op :move-blocks
                              :additional-tx revert-cut-txs}
                             (when target-block'
                               (let [top-level-blocks (block-handler/get-top-level-blocks existing-blocks)
                                     unrecycle-tx (mapcat unrecycle-tx-data top-level-blocks)]
                                 (when (seq unrecycle-tx)
                                   (outliner-op/transact! unrecycle-tx nil))
                                 (outliner-op/move-blocks! top-level-blocks target-block'
                                                           {:sibling? sibling?
                                                            :outliner-op :paste}))))
                            (ui-outliner-tx/transact!
                             {:outliner-op :insert-blocks
                              :additional-tx revert-cut-txs}
                             (when target-block'
                               (let [format (get target-block' :block/format :markdown)
                                     repo (state/get-current-repo)
                                     blocks' (map (fn [block]
                                                    (paste-block-cleanup repo block page exclude-properties format content-update-fn keep-uuid?))
                                                  blocks)]
                                 (outliner-op/insert-blocks! blocks' target-block' {:sibling? sibling?
                                                                                    :outliner-op :paste
                                                                                    :outliner-real-op outliner-real-op
                                                                                    :replace-empty-target? replace-empty-target?
                                                                                    :keep-uuid? keep-uuid?})))))]
    (if ops-only?
      (transact-blocks!)
      (p/let [_ (when has-unsaved-edits
                  (ui-outliner-tx/transact!
                   {:outliner-op :save-block}
                   (outliner-save-block! editing-block)))
              result (transact-blocks!)]
        (state/set-block-op-type! nil)
        (when result
          (edit-last-block-after-inserted! result)
          result)))))

(defn- block-tree->blocks
  "keep-uuid? - maintain the existing :uuid in tree vec"
  [tree-vec format keep-uuid? page-name]
  (->> (outliner-core/tree-vec-flatten tree-vec)
       (map (fn [block]
              (let [content (:content block)
                    content* (str (if (= :markdown format) "- " "* ") content)
                    ast (mldoc/->edn content* format)
                    blocks (->> (block/extract-blocks ast content* format {:page-name page-name})
                                (map wrap-parse-block))
                    fst-block (first blocks)
                    fst-block (if (and keep-uuid? (uuid? (:uuid block)))
                                (assoc fst-block :block/uuid (:uuid block))
                                fst-block)]
                (assert fst-block "fst-block shouldn't be nil")
                (assoc fst-block :block/level (:block/level block)))))))

(defn insert-block-tree
  "`tree-vec`: a vector of blocks.
   A block element: {:content :properties :children [block-1, block-2, ...]}"
  [tree-vec format {:keys [target-block keep-uuid?] :as opts}]
  (let [page-id (or (:db/id (:block/page target-block))
                    (when (ldb/page? target-block)
                      (:db/id target-block)))
        page-name (some-> page-id (db/entity) :block/name)
        blocks (block-tree->blocks tree-vec format keep-uuid? page-name)
        blocks (gp-block/with-parent-and-order page-id blocks)]

    (ui-outliner-tx/transact!
     {:outliner-op :paste-blocks}
     (paste-blocks blocks (merge opts {:ops-only? true})))))

(defn insert-block-tree-after-target
  "`tree-vec`: a vector of blocks.
   A block element: {:content :properties :children [block-1, block-2, ...]}"
  [target-block-id sibling? tree-vec format keep-uuid?]
  (insert-block-tree tree-vec format
                     {:target-block       (db/entity target-block-id)
                      :keep-uuid?         keep-uuid?
                      :skip-empty-target? true
                      :sibling?           sibling?}))

(defn insert-template!
  ([element-id db-id]
   (insert-template! element-id db-id {}))
  ([element-id db-id {:keys [target] :as opts}]
   (let [repo (state/get-current-repo)]
     (p/let [block (db-async/<get-block repo db-id {:children? false})]
       (when (:db/id block)
         (let [journal? (ldb/journal? target)
               target (or target (state/get-edit-block))
               format (get block :block/format :markdown)]
           (when element-id
             (insert-command! element-id "" format {:end-pattern commands/command-trigger}))
           (try
             (let [*result (volatile! nil)
                   ;; text typed while the template is on its way is saved
                   ;; before the editor goes to its last block (in the
                   ;; empty block it replaces, after what it put there,
                   ;; which the editor shows once it's in the db)
                   edit-last! (leave-once-saved #(edit-last-block-after-inserted! @*result)
                                                {:anyway? true})]
               (p/let [result (ui-outliner-tx/transact!
                               {:outliner-op :apply-template
                                :created-from-journal-template? journal?}
                               (when-not (string/blank? (state/get-edit-content))
                                 (save-current-block!))
                               (outliner-op/apply-template! db-id target opts))]
                 (when result
                   (vreset! *result result)
                   (edit-last!))))

             (catch :default ^js/Error e
               (notification/show!
                (t :editor/template-insert-error (.-message e))
                :error)))))))))

(defn template-on-chosen-handler
  [element-id]
  (fn [template-block]
    (when-let [db-id (:db/id template-block)]
      (insert-template! element-id db-id
                        {:replace-empty-target? true}))))

(declare indent-outdent)

(defn- last-top-level-child?
  [{:keys [id]} block]
  (when id
    (when-let [entity (if-let [id' (parse-uuid (str id))]
                        (db/entity [:block/uuid id'])
                        (db/get-page id))]
      (= (:block/uuid entity) (:block/uuid (:block/parent block))))))

(defn insert
  ([insertion]
   (insert insertion false))
  ([insertion auto-complete-enabled?]
   (when (or auto-complete-enabled?
             (not (auto-complete?)))
     (let [^js input (state/get-input)
           selected-start (util/get-selection-start input)
           selected-end (util/get-selection-end input)
           value (.-value input)
           s1 (subs value 0 selected-start)
           s2 (subs value selected-end)]
       (state/set-edit-content! (state/get-edit-input-id)
                                (str s1 insertion))
       ;; HACK: save scroll-pos of current pos, then add trailing content
       ;; This logic is also in commands/simple-insert!
       (let [scroll-container (util/nearest-scrollable-container input)
             scroll-pos (.-scrollTop scroll-container)]
         (state/set-edit-content! (state/get-edit-input-id)
                                  (str s1 insertion s2))
         (cursor/move-cursor-to input (+ selected-start (count insertion)))
         (set! (.-scrollTop scroll-container) scroll-pos))))))

(defn- keydown-new-line
  "Insert newline to current cursor position"
  []
  (insert "\n"))

(declare delete-and-update)

(defn toggle-list-checkbox
  [{:block/keys [title] :as block} item-content]
  (let [toggle-fn (fn [m x-mark]
                    (case (string/lower-case x-mark)
                      "[ ]" (str "[x] " item-content)
                      "[x]" (str "[ ] " item-content)
                      m))
        pattern (re-pattern (str "(\\[[xX ]\\])\\s+?" (gstring/regExpEscape item-content)))
        new-content (string/replace-first title pattern toggle-fn)]
    (save-block-if-changed! block new-content)))

(defn- keydown-new-block
  [state]
  (when-not (auto-complete?)
    (let [{:keys [block config]} (get-state)]
      (when block
        (let [block (db/entity (:db/id block))
              input (state/get-input)
              config (assoc config :keydown-new-block true)
              content (gobj/get input "value")
              right-sibling (ldb/get-right-sibling block)]
          (cond
            (and (string/blank? content)
                 (own-order-number-list? block)
                 (not (some-> (db-model/get-block-parent (:block/uuid block))
                              (own-order-number-list?))))
            (remove-block-own-order-list-type! block)

            (and
             (string/blank? content)
             (not right-sibling)
             (not (last-top-level-child? config block)))
            (indent-outdent false)

            :else
            (insert-new-block! state right-sibling)))))))

(defn- inside-of-single-block
  "When we are in a single block wrapper, we should always insert a new line instead of new block"
  [el]
  (some? (dom/closest el ".single-block")))

(defn- inside-of-editor-block
  [el]
  (some? (dom/closest el ".block-editor")))

(defn keydown-new-block-handler [^js e]
  (let [state (get-state)
        target (when e (.-target e))]
    (when (or (nil? target)
              (inside-of-editor-block target))
      (if (pending-new-block?)
        (when e (.preventDefault e))
        (if (or (state/doc-mode-enter-for-new-line?) (inside-of-single-block (:node state)))
          (keydown-new-line)
          (do
            (when e (.preventDefault e))
            (keydown-new-block state)))))))

(defn keydown-new-line-handler [e]
  (let [state (get-state)]
    (when (or (nil? (.-target e)) (inside-of-editor-block (.-target e)))
      (if (and (state/doc-mode-enter-for-new-line?) (not (inside-of-single-block (:node state))))
        (keydown-new-block state)
        (do
          (.preventDefault e)
          (keydown-new-line))))))

(defn- select-first-last
  "Select first or last block in viewport"
  [direction]
  (let [f (case direction :up last :down first)
        container (if (some-> js/document.activeElement
                              (.querySelector ".blocks-container"))
                    js/document.activeElement js/document.body)
        block (->> (util/get-blocks-noncollapse container)
                   (f))]
    (when block
      (util/scroll-to-block block)
      (state/exit-editing-and-set-selected-blocks! [block]))))

(declare property-value-node? property-value-inner-block focus-trigger)

(defn- select-up-down [direction]
  (let [selected-blocks (state/get-selection-blocks)
        selected (case direction
                   :up (first selected-blocks)
                   :down (last selected-blocks))
        f (case direction
            :up util/get-prev-block-non-collapsed
            :down util/get-next-block-non-collapsed)
        sibling-block (navigable-sibling-block selected
                                               f
                                               {:up-down? true
                                                :direction direction})
        property-value-container (when (property-value-node? sibling-block)
                                   sibling-block)
        sibling-block (or (property-value-inner-block property-value-container)
                          sibling-block)]
    (cond
      property-value-container
      (do
        (state/clear-selection!)
        (util/scroll-to-block property-value-container)
        (focus-trigger selected property-value-container {:edit-navigation? false}))

      (and sibling-block
           (or (dom/attr sibling-block "blockid") (dom/attr sibling-block "parentblockid")))
      (do
        (util/scroll-to-block sibling-block)
        (state/exit-editing-and-set-selected-blocks! [sibling-block])))))

(defn- property-value-node?
  [node]
  (some-> node (dom/has-class? "property-value-container")))

(defn- property-value-inner-block
  [node]
  (when (property-value-node? node)
    (some-> node (.querySelector ".ls-block[blockid]"))))

(defn- property-value-container-node
  [node]
  (or (when (property-value-node? node)
        node)
      (some-> node (.closest ".property-value-container"))))

(defn- bottom-properties-row-node
  [node]
  (some-> node (.closest ".bottom-properties-row")))

(defn- bottom-properties-row-in-block
  [block-node]
  (some-> block-node (.querySelector ".bottom-properties-row")))

(defn- focus-bottom-properties-row!
  [row]
  (when row
    (if-let [first-pill (.querySelector row "[data-bottom-pill-focusable='true']")]
      (.focus first-pill)
      (.focus row))))

(defn- node-attr
  [node attr]
  (or (some-> node (gobj/get attr))
      (when (and node (gobj/get node "getAttribute"))
        (dom/attr node attr))))

(defn- block-node-entity
  [node]
  (when-let [block-id (node-attr node "blockid")]
    (db/entity [:block/uuid (uuid block-id)])))

(defn- comment-item-node?
  [node]
  (boolean
   (when-let [block (block-node-entity node)]
     (comments-model/comment-block? block))))

(defn- comments-area-node?
  [node]
  (= "true" (node-attr node "data-comments-area")))

(defn- comments-area-ancestor-node
  [node]
  (or (when (comments-area-node? node) node)
      (some-> node (util/rec-get-node "is-comments-area"))))

(defn- comments-area-collapsed-node?
  [node]
  (= "true" (node-attr node "data-collapsed")))

(defn- node-contains?
  [parent child]
  (boolean
   (or (and (gobj/get parent "nodeType")
            (gdom/contains parent child))
       (when-let [contains-fn (gobj/get parent "contains")]
         (contains-fn child)))))

(defn- block-node-outside-comments-area
  [comments-node direction]
  (when direction
    (let [blocks (vec (util/get-blocks-noncollapse))
          index (first (keep-indexed (fn [idx node]
                                       (when (= comments-node node) idx))
                                     blocks))
          step (case direction
                 (:up :left) -1
                 (:down :right) 1
                 1)]
      (loop [idx (some-> index (+ step))]
        (when (and idx (<= 0 idx) (< idx (count blocks)))
          (let [node (nth blocks idx)]
            (if (node-contains? comments-node node)
              (recur (+ idx step))
              node)))))))

(defn- horizontal-direction?
  [direction]
  (contains? #{:left :right} direction))

(defn- comment-navigation-node?
  [node]
  (boolean
   (or (comments-area-ancestor-node node)
       (comment-item-node? node))))

(defn- block-node-outside-comments
  [node direction]
  (when (and node (horizontal-direction? direction))
    (let [blocks (vec (util/get-blocks-noncollapse))
          index (first (keep-indexed (fn [idx block-node]
                                       (when (= node block-node) idx))
                                     blocks))
          step (case direction
                 :left -1
                 :right 1)]
      (loop [idx index]
        (when (and idx (<= 0 idx) (< idx (count blocks)))
          (let [block-node (nth blocks idx)]
            (if (comment-navigation-node? block-node)
              (recur (+ idx step))
              block-node)))))))

(defn- navigable-sibling-block
  [block sibling-f {:keys [up-down? direction] :as opts}]
  (loop [sibling-block (sibling-f block opts)]
    (cond
      (nil? sibling-block)
      nil

      (comments-area-ancestor-node sibling-block)
      (let [comments-node (comments-area-ancestor-node sibling-block)]
        (if up-down?
          comments-node
          (or (block-node-outside-comments-area comments-node direction)
              (block-node-outside-comments sibling-block direction)
              (recur (sibling-f sibling-block opts)))))

      (comment-item-node? sibling-block)
      (if up-down?
        (recur (sibling-f sibling-block opts))
        (or (block-node-outside-comments sibling-block direction)
            (recur (sibling-f sibling-block opts))))

      :else
      sibling-block)))

(defn- comments-reply-input
  [comments-node]
  (some-> comments-node
          (.querySelector ".ls-comment-add textarea, .ls-comment-box textarea, .ls-comment-box input, .ls-comment-box [contenteditable='true']")))

(defn- comments-reply-placeholder
  [comments-node]
  (some-> comments-node
          (.querySelector ".ls-comment-reply-placeholder")))

(defn- enter-comments-area-node!
  [comments-node]
  (state/clear-edit!)
  (if (comments-area-collapsed-node? comments-node)
    (state/exit-editing-and-set-selected-blocks! [comments-node])
    (if-let [input (comments-reply-input comments-node)]
      (.focus input)
      (if-let [placeholder (comments-reply-placeholder comments-node)]
        (.click placeholder)
        (state/exit-editing-and-set-selected-blocks! [comments-node])))))

(defn- focus-trigger
  ([current-block sibling-block]
   (focus-trigger current-block sibling-block {:edit-navigation? true}))
  ([_current-block sibling-block {:keys [edit-navigation?]}]
   (if-let [trigger (first (dom/by-class sibling-block "jtrigger"))]
     (do
       (.setAttribute trigger "data-property-nav-mode" (if edit-navigation? "edit" "focus"))
       (state/clear-edit!)
       (if (or (dom/has-class? trigger "ls-number")
               (dom/has-class? trigger "ls-empty-text-property"))
         (.click trigger)
         (.focus trigger)))
     (when-let [row (bottom-properties-row-node sibling-block)]
       (focus-bottom-properties-row! row)))))

(defn move-property-focus-up-down
  [direction]
  (let [active-element js/document.activeElement
        f (case direction
            :up util/get-prev-block-non-collapsed
            :down util/get-next-block-non-collapsed)
        current-block (util/rec-get-node active-element "ls-block")
        sibling-block (navigable-sibling-block current-block
                                               f
                                               {:up-down? true
                                                :direction direction})
        property-value-container (property-value-container-node sibling-block)
        sibling-block (or (property-value-inner-block property-value-container)
                          sibling-block)
        bottom-properties-row (bottom-properties-row-node sibling-block)]
    (cond
      property-value-container
      (do
        (state/clear-selection!)
        (util/scroll-to-block property-value-container)
        (focus-trigger current-block property-value-container {:edit-navigation? false}))

      bottom-properties-row
      (do
        (state/clear-edit!)
        (focus-bottom-properties-row! bottom-properties-row))

      (comments-area-node? sibling-block)
      (enter-comments-area-node! sibling-block)

      :else
      (when-let [sibling-block-id (node-attr sibling-block "blockid")]
        (let [container-id (some-> (node-attr sibling-block "containerid") js/parseInt)
              block (db/entity [:block/uuid (cljs.core/uuid sibling-block-id)])]
          (edit-block! block 0 {:container-id container-id
                                :direction direction}))))))

(defn move-cross-boundary-up-down
  [direction move-opts]
  (let [input (if (contains? move-opts :input)
                (:input move-opts)
                (state/get-input))
        active-element js/document.activeElement
        input-or-active-element (or input active-element)]
    (when input-or-active-element
      (let [f (case direction
                :up util/get-prev-block-non-collapsed
                :down util/get-next-block-non-collapsed)
            current-block (util/rec-get-node input-or-active-element "ls-block")
            sibling-block (navigable-sibling-block current-block
                                                   f
                                                   (cond-> {:up-down? true
                                                            :direction direction}
                                                     (:exclude-property? move-opts)
                                                     (assoc :exclude-property? true)))
            {:block/keys [uuid title]} (state/get-edit-block)
            property-value-container (when (property-value-node? sibling-block)
                                       sibling-block)
            sibling-block (or (property-value-inner-block property-value-container)
                              sibling-block)
            current-bottom-properties-row (bottom-properties-row-in-block current-block)
            bottom-properties-row (bottom-properties-row-node sibling-block)
            sibling-bottom-properties-row (bottom-properties-row-in-block sibling-block)
            property-value-container? (and property-value-container
                                           (nil? (property-value-inner-block property-value-container)))]
        (if sibling-block
          (let [value (state/get-edit-content)
                move!
                (fn []
                  ;; not once editing left the block meanwhile (an Esc)
                  (when (= uuid (:block/uuid (state/get-edit-block)))
                    (cond
                      (and (= :down direction)
                           input
                           (= active-element input)
                           current-bottom-properties-row)
                      (do
                        (state/clear-edit!)
                        (focus-bottom-properties-row! current-bottom-properties-row))

                      (and (= :up direction)
                           sibling-bottom-properties-row)
                      (do
                        (state/clear-edit!)
                        (focus-bottom-properties-row! sibling-bottom-properties-row))

                      (and (dom/has-class? sibling-block "block-add-button")
                           (util/rec-get-node current-block "ls-page-title"))
                      (.click sibling-block)

                      bottom-properties-row
                      (do
                        (state/clear-edit!)
                        (focus-bottom-properties-row! bottom-properties-row))

                      property-value-container?
                      (focus-trigger current-block sibling-block {:edit-navigation? true})

                      (comments-area-node? sibling-block)
                      (enter-comments-area-node! sibling-block)

                      :else
                      (when-let [sibling-block-id (node-attr sibling-block "blockid")]
                        (let [container-id (some-> (node-attr sibling-block "containerid") js/parseInt)
                              new-uuid (cljs.core/uuid sibling-block-id)
                              block (db/entity [:block/uuid new-uuid])]
                          (edit-block! block
                                       (or (:pos move-opts)
                                           (when input [direction (util/get-line-pos (.-value input) (util/get-selection-start input))])
                                           0)
                                       {:container-id container-id
                                        :direction direction}))))))]
            (p/do!
             (if (and uuid
                      (not (state/block-component-editing?))
                      (not= title (string/trim value)))
               ;; an Esc meanwhile waits for the move too, then leaves the
               ;; block moved to; what's typed meanwhile is saved first
               (save-edit-block-once! (db-model/query-block-by-uuid uuid) value {}
                                      (leave-once-saved move!))
               (move!))))
          (case direction
            :up (if input
                  (cursor/move-cursor-to input 0)
                  (when current-block
                    (util/scroll-to-block current-block)
                    (state/exit-editing-and-set-selected-blocks! [current-block])))
            :down (when input
                    (cursor/move-cursor-to-end input))))))))

(defn keydown-up-down-handler
  [direction {:keys [_pos] :as move-opts}]
  (let [input (state/get-input)
        selected-start (util/get-selection-start input)
        selected-end (util/get-selection-end input)
        up? (= direction :up)
        down? (= direction :down)]
    (cond
      (not= selected-start selected-end)
      (if up?
        (cursor/move-cursor-to input selected-start)
        (cursor/move-cursor-to input selected-end))

      (and input
           (or (and up? (cursor/textarea-cursor-first-row? input))
               (and down? (cursor/textarea-cursor-last-row? input))))
      (move-cross-boundary-up-down direction move-opts)

      :else
      (when input
        (if up?
          (cursor/move-cursor-up input)
          (cursor/move-cursor-down input))))))

(defn move-to-block-when-cross-boundary
  [direction {:keys [block]}]
  (let [up? (= :left direction)
        pos (if up? :max 0)
        {:block/keys [uuid] :as block} (or block (state/get-edit-block))
        repo (state/get-current-repo)
        editing-block (state/get-editor-block-container)
        f (if up? util/get-prev-block-non-collapsed util/get-next-block-non-collapsed)
        sibling-block (navigable-sibling-block editing-block f {:direction direction})
        property-value-container (when (and sibling-block (property-value-node? sibling-block))
                                   sibling-block)
        sibling-block (or (when (and up? editing-block property-value-container
                                     (gdom/contains property-value-container editing-block))
                            (navigable-sibling-block property-value-container f {:direction direction}))
                          (property-value-inner-block property-value-container)
                          sibling-block)]
    (when sibling-block
      (let [content (:block/title block)
            value (state/get-edit-content)]
        (when (and value (not= content (string/trim value)))
          (save-edit-block-once! (db-model/query-block-by-uuid uuid) value {})))
      (let [sibling-block-id (node-attr sibling-block "blockid")]
        (cond
          sibling-block-id
          (let [container-id (some-> (node-attr sibling-block "containerid") js/parseInt)
                block (db/entity repo [:block/uuid (cljs.core/uuid sibling-block-id)])]
            (edit-block! block pos {:container-id container-id}))

          (property-value-node? sibling-block)
          (focus-trigger editing-block sibling-block)

          (and (dom/has-class? sibling-block "block-add-button")
               (util/rec-get-node editing-block "ls-page-title"))
          (.click sibling-block)

          :else
          nil)))))

(defn keydown-arrow-handler
  [direction]
  (let [input (state/get-input)
        element js/document.activeElement
        selected-start (util/get-selection-start input)
        selected-end (util/get-selection-end input)
        left? (= direction :left)
        right? (= direction :right)
        block (some-> (state/get-edit-block) :db/id db/entity)
        property? (ldb/property? block)]
    (cond
      (and input (not= input element))
      (.focus input)

      (= input element)
      (cond
        (and property? right? (not (cursor/end? input)))
        (cursor/move-cursor-to-end input)

        (and property? left? (not (cursor/start? input)))
        (cursor/move-cursor-to-start input)

        (not= selected-start selected-end)
        (cond
          left?
          (cursor/move-cursor-to input selected-start)
          :else
          (cursor/move-cursor-to input selected-end))

        (or (and left? (cursor/start? input))
            (and right? (cursor/end? input)))
        (move-to-block-when-cross-boundary direction {})

        :else
        (if left?
          (cursor/move-cursor-backward input)
          (cursor/move-cursor-forward input)))

      :else
      nil)))

(defn delete-and-update [^js input start end]
  (util/safe-set-range-text! input "" start end)
  (state/set-edit-content! (state/get-edit-input-id) (.-value input)))

(defn- delete-concat [current-block]
  (p/let [repo (state/get-current-repo)
          collapsed? (util/collapsed? current-block)
          next-block (when-not collapsed?
                       (let [db (db/get-db repo)]
                         (when-let [e (or
                                       ;; first child or next sibling
                                       (ldb/get-first-child db (:db/id current-block))
                                       (db-model/get-next db (:db/id current-block)))]
                           (db/entity (:db/id e)))))]
    (cond
      collapsed?
      nil

      (nil? next-block)
      nil

      :else
      (let [repo (state/get-current-repo)
            editor-state (assoc (get-state)
                                :block-id (:block/uuid next-block)
                                :value (:block/title next-block)
                                :block-container (util/get-next-block-non-collapsed
                                                  (util/rec-get-node (state/get-input) "ls-block")
                                                  {:exclude-property? true})
                                :current-block current-block
                                :next-block next-block
                                :delete-concat? true)]
        (delete-block-inner! repo editor-state)))))

(defn keydown-delete-handler
  [_e]
  (let [^js input (state/get-input)
        current-pos (cursor/pos input)
        value (gobj/get input "value")
        end? (= current-pos (count value))
        current-block (state/get-edit-block)
        selected-start (util/get-selection-start input)
        selected-end (util/get-selection-end input)]
    (when current-block
      (cond
        (not= selected-start selected-end)
        (delete-and-update input selected-start selected-end)

        (and end? current-block)
        (let [editor-state (get-state)
              custom-query? (get-in editor-state [:config :custom-query?])]
          (when-not custom-query?
            (delete-concat current-block)))

        :else
        (delete-and-update
         input current-pos (util/safe-inc-current-pos-from-start (.-value input) current-pos))))))

(defn delete-block-when-zero-pos!
  [^js e]
  (let [^js input (state/get-input)
        current-pos (cursor/pos input)]
    (when (zero? current-pos)
      (util/stop e)
      (let [repo (state/get-current-repo)
            block* (state/get-edit-block)
            block (db/entity (:db/id block*))
            value (gobj/get input "value")
            editor-state (get-state)
            custom-query? (get-in editor-state [:config :custom-query?])
            top-block? (= (:db/id (or (ldb/get-left-sibling block) (:block/parent block)))
                          (:db/id (:block/page block)))
            single-block? (if e (inside-of-single-block (.-target e)) false)
            root-block? (= (:block.temp/container block) (str (:block/uuid block)))]
        (when (and (not (and top-block? (not (string/blank? value))))
                   (not (editor-block-preserved-on-empty-title-merge? block))
                   (not root-block?)
                   (not single-block?)
                   (not custom-query?))
          (if (own-order-number-list? block)
            (p/do!
             (save-current-block!)
             (remove-block-own-order-list-type! block))
            (delete-block! repo)))))))

(defn keydown-backspace-handler
  [cut? e]
  (let [^js input (state/get-input)
        element js/document.activeElement]
    (if (= input element)
      (let [id (state/get-edit-input-id)
            current-pos (cursor/pos input)
            value (gobj/get input "value")
            deleted (and (> current-pos 0)
                         (util/nth-safe value (dec current-pos)))
            selected-start (util/get-selection-start input)
            selected-end (util/get-selection-end input)
            repo (state/get-current-repo)]
        (block-handler/mark-last-input-time! repo)
        (cond
          (not= selected-start selected-end)
          (do
            (util/stop e)
            (when cut?
              (js/document.execCommand "copy"))
            (delete-and-update input selected-start selected-end))

          (zero? current-pos)
          (when-not (mobile-util/native-ios?)
            ;; native iOS handled by `mobile.bottom-tabs/add-keyboard-hack-listener!`
            (delete-block-when-zero-pos! e))

          (and (> current-pos 0)
               (contains? #{commands/command-trigger commands/command-ask}
                          (util/nth-safe value (dec current-pos))))
          (do
            (util/stop e)
            (commands/restore-state)
            (delete-and-update input (dec current-pos) current-pos))

          ;; pair
          (and
           deleted
           (contains?
            (set (keys delete-map))
            deleted)
           (>= (count value) (inc current-pos))
           (= (util/nth-safe value current-pos)
              (get delete-map deleted)))

          (do
            (util/stop e)
            (commands/delete-pair! id)
            (cond
              (and (= deleted "[") (state/get-editor-show-page-search?))
              (state/clear-editor-action!)

              (and (= deleted "(") (state/get-editor-show-block-search?))
              (state/clear-editor-action!)

              :else
              nil))

          ;; deleting hashtag
          (and (= deleted "#") (state/get-editor-show-page-search-hashtag?))
          (do
            (state/clear-editor-action!)
            (delete-and-update input (dec current-pos) current-pos))

          ;; just delete
          :else
          (when (and input (not (mobile-util/native-ios?)))
            (util/stop e)
            (delete-and-update
             input (util/safe-dec-current-pos-from-end (.-value input) current-pos) current-pos))))
      false)))

(defn indent-outdent
  [indent?]
  (let [{:keys [block block-container]} (get-state)]
    (when block
      (let [node block-container
            prev-container-id (get-node-container-id node)
            container-id (get-new-container-id (if indent? :indent :outdent) {})
            root-block (get-focused-root-block)]
        (when (block-eligible-for-indent-outdent? block indent? root-block)
          (p/do!
           (block-handler/indent-outdent-blocks! [block] indent? save-current-block!)
           (when (and (not= prev-container-id container-id) container-id)
             (state/set-editing-block-id! [container-id (:block/uuid block)]))))))))

(defn keydown-tab-handler
  [direction]
  (fn [e]
    (cond
      (pending-new-block?)
      (do
        (util/stop e)
        (queue-pending-new-block-tab! (not (= :left direction))))

      (state/editing?)
      (when-not (state/get-editor-action)
        (util/stop e)
        (indent-outdent (not (= :left direction))))

      (state/selection?)
      (do
        (util/stop e)
        (state/pub-event! [:editor/hide-action-bar])
        (on-tab direction)))
    nil))

(defn- double-chars-typed?
  [value pos key sym]
  (and (= key sym)
       (>= (count value) 1)
       (> pos 0)
       (= (nth value (dec pos)) sym)
       (if (> (count value) pos)
         (not= (nth value pos) sym)
         true)))

(defn ^:large-vars/cleanup-todo keydown-not-matched-handler
  "NOTE: Keydown cannot be used on Android platform"
  [format]
  (fn [e _key-code]
    (let [input-id (state/get-edit-input-id)
          input (state/get-input)
          key (gobj/get e "key")
          value (gobj/get input "value")
          ctrlKey (gobj/get e "ctrlKey")
          metaKey (gobj/get e "metaKey")
          pos (cursor/pos input)
          hashtag? (or (surround-by? input "#" " ")
                       (surround-by? input "#" :end)
                       (= key "#"))]
      (when (or (not @(:editor/start-pos @state/state))
                (and key (string/starts-with? key "Arrow")))
        (state/set-state! :editor/start-pos pos))

      (cond
        (and (= :page-search (state/get-editor-action))
             (= key commands/hashtag))
        (do
          (util/stop e)
          (notification/show! (t :page.validation/name-no-hash) :warning))
        ;; stop accepting edits if the new block is not created yet
        (pending-new-block?)
        (do
          (when (= 1 (count (str key)))
            (append-pending-new-block-text! key))
          (util/stop e))

        (contains? #{"ArrowLeft" "ArrowRight"} key)
        (state/clear-editor-action!)

        (and (util/goog-event-is-composing? e true) ;; #3218
             (not hashtag?) ;; #3283 @Rime
             (not (state/get-editor-show-page-search-hashtag?))) ;; #3283 @MacOS pinyin
        nil

        (or ctrlKey metaKey)
        nil

        (and (= key "#")
             (> pos 0)
             (= "#" (util/nth-safe value (dec pos))))
        (state/clear-editor-action!)

        (and (= "$" key) (string/blank? (util/get-selected-text)))
        (do
          (util/stop e)
          (commands/simple-insert! input-id "$$" {:backward-pos 1}))

        (and (contains? (set/difference (set (keys reversed-autopair-map))
                                        #{"`"})
                        key)
             (= (get-current-input-char input) key))
        (do
          (util/stop e)
          (cursor/move-cursor-forward input))

        (and (autopair-when-selected key) (string/blank? (util/get-selected-text)))
        nil

        (some? @(:editor/action @state/state))
        nil

        (and (not (string/blank? (util/get-selected-text)))
             (contains? keycode/left-square-brackets-keys key))
        (do
          (autopair input-id "[" format nil)
          (util/stop e))

        (and (not (string/blank? (util/get-selected-text)))
             (contains? keycode/left-paren-keys key))
        (do (util/stop e)
            (autopair input-id "(" format nil))

          ;; If you type `xyz`, the last backtick should close the first and not add another autopair
          ;; If you type several backticks in a row, each one should autopair to accommodate multiline code (```)
        (-> (keys autopair-map)
            set
            (disj "(")
            (contains? key)
            (or (autopair-left-paren? input key)))
        (let [curr (get-current-input-char input)
              prev (util/nth-safe value (dec pos))]
          (util/stop e)
          (if (and (= key "`") (= "`" curr) (not= "`" prev))
            (cursor/move-cursor-forward input)
            (autopair input-id key format nil)))

        ; `;;` to add or change property for db graphs
        (let [sym ";"]
          (double-chars-typed? value pos key sym))
        (state/pub-event! [:editor/new-property])

        (let [sym "^"]
          (double-chars-typed? value pos key sym))
        (commands/simple-insert! input-id "^^" {:backward-pos 2})

        :else
        nil))))

(def ^:private block-ref-trigger-keys
  (conj keycode/left-square-brackets-keys "Process"))

(defn- block-ref-trigger-key?
  [k]
  (contains? block-ref-trigger-keys k))

(defn- replacement-edit
  [value replacement {:keys [start end]}]
  {:value (str (subs value 0 start) replacement (subs value end))
   :pos (+ start 2)})

(defn- double-left-trigger-edit
  [value current-pos left replacement]
  (let [start (- current-pos (* 2 (count left)))]
    (when (and (>= start 0)
               (= (subs value start current-pos) (str left left)))
      (replacement-edit value replacement {:start start :end current-pos}))))

(def ^:private fullwidth-block-ref-patterns
  #{"【【"
    "【【】"
    "【【】】"
    "【】【"
    "【】【】"})

(defn- fullwidth-block-ref-trigger-range
  [value current-pos]
  (let [min-start (max 0 (- current-pos 4))
        ;; Patterns can extend up to 3 chars past cursor (e.g. cursor at pos 1 in "【【】】").
        ;; Use +4 so the full 4-char pattern is always reachable.
        max-end (min (count value) (+ current-pos 4))
        candidates (for [start (range min-start current-pos)
                         end (range current-pos (inc max-end))
                         :let [text (subs value start end)]
                         :when (contains? fullwidth-block-ref-patterns text)]
                     {:start start
                      :end end})]
    (when (seq candidates)
      (apply max-key #(- (:end %) (:start %)) candidates))))

(defn- fullwidth-block-ref-trigger-edit
  [value current-pos]
  (when-let [range (fullwidth-block-ref-trigger-range value current-pos)]
    (replacement-edit value page-ref/left-and-right-brackets range)))

(defn- block-ref-trigger-edit
  [value current-pos k]
  (or (fullwidth-block-ref-trigger-edit value current-pos)
      (when (contains? keycode/left-square-brackets-keys k)
        (double-left-trigger-edit value current-pos "[" page-ref/left-and-right-brackets))))

(defn- apply-bracket-trigger!
  [input {:keys [value pos]} command-step]
  (state/set-block-content-and-last-pos! (.-id input) value pos)
  (commands/handle-step command-step)
  (cursor/move-cursor-to input pos)
  (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)}))

(defn- default-case-for-keyup-handler
  [input current-pos k code is-processed?]
  (let [blank-selected? (string/blank? (util/get-selected-text))
        non-enter-processed? (and is-processed? ;; #3251
                                  (not= code keycode/enter-code))  ;; #3459
        editor-action (state/get-editor-action)
        value (gobj/get input "value")
        block-ref-trigger? (and blank-selected? (block-ref-trigger-key? k))
        block-ref-edit (when block-ref-trigger?
                         (block-ref-trigger-edit value current-pos k))]
    (if (and (= editor-action :page-search-hashtag) block-ref-edit)
      (apply-bracket-trigger! input block-ref-edit [:editor/search-page-hashtag])
      (when-not editor-action
        (cond
          (and block-ref-edit
               (not (wrapped-by? input page-ref/left-brackets page-ref/right-brackets)))
          (apply-bracket-trigger! input block-ref-edit [:editor/search-page])

          ;; When you type text inside square brackets
          (and (not non-enter-processed?)
               (not (contains? #{"ArrowDown" "ArrowLeft" "ArrowRight" "ArrowUp" "Escape"} k))
               (wrapped-by? input page-ref/left-brackets page-ref/right-brackets))
          (let [orig-pos (cursor/get-caret-pos input)
                square-pos (string/last-index-of (subs value 0 (:pos orig-pos)) page-ref/left-brackets)
                pos (+ square-pos 2)
                _ (state/set-editor-last-pos! pos)
                pos (assoc orig-pos :pos pos)
                command-step (if (= \# (util/nth-safe value (dec square-pos)))
                               :editor/search-page-hashtag
                               :editor/search-page)]
            (commands/handle-step [command-step])
            (state/set-editor-action-data! {:pos pos}))

          :else
          nil)))))

(defn keyup-handler
  [_state input]
  (fn [e key-code]
    (when-not (util/goog-event-is-composing? e)
      (let [current-pos (cursor/pos input)
            value (gobj/get input "value")
            c (util/nth-safe value (dec current-pos))
            [key-code k code is-processed?]
            (if (and c
                     (mobile-util/native-android?)
                     (or (= key-code 229)
                         (= key-code 0)))
              [(.charCodeAt value (dec current-pos))
               c
               (cond
                 (= c " ")
                 "Space"

                 (parse-long c)
                 (str "Digit" c)

                 :else
                 (str "Key" (string/upper-case c)))
               false]
            [key-code
             (gobj/get e "key")
             (if (mobile-util/native-android?)
               (gobj/get e "key")
               (event-code e))
                ;; #3440
              (util/goog-event-is-composing? e true)])
            comment-editor? (:comment-editor? (last (state/get-editor-args)))]
        (cond
          (= value "``````") ; turn this block into a code block
          (do
            (state/set-edit-content! (.-id input) "")
            (state/pub-event! [:editor/upsert-type-block {:block (assoc (state/get-edit-block) :block/title "")
                                                          :type :code
                                                          :update-current-block? true}]))

          (and (not comment-editor?) (= value ">")) ; turn this block into a quote block
          (do
            (state/set-edit-content! (.-id input) "")
            (state/pub-event! [:editor/upsert-type-block {:block (assoc (state/get-edit-block) :block/title "")
                                                          :type :quote
                                                          :update-current-block? true}]))

          ;; When you type something after /
          (and (= :commands (state/get-editor-action)) (not= k commands/command-trigger))
          (if (= commands/command-trigger (second (re-find #"(\S+)\s+$" value)))
            (state/clear-editor-action!)
            (let [command (get-last-command input)
                  matched-commands (get-matched-commands command)]
              (if (seq matched-commands)
                (commands/set-matched-commands! command matched-commands)
                (if (> (- (count command) (count @commands/*latest-matched-command)) 2)
                  (state/clear-editor-action!)
                  (reset! commands/*matched-commands nil)))))

          :else
          (default-case-for-keyup-handler input current-pos k code is-processed?))

        (close-autocomplete-if-outside input)

        (when-not (or (= k "Shift") is-processed?)
          (state/set-last-key-code! {:key-code key-code
                                     :code code
                                     :key k
                                     :shift? (.-shiftKey e)}))
        (when-not (state/get-editor-action)
          (state/set-editor-last-pos! (cursor/pos input)))))))

(defn editor-on-click!
  [id]
  (fn [_e]
    (let [input (gdom/getElement id)]
      (util/scroll-editor-cursor input)
      (close-autocomplete-if-outside input))))

(defn editor-on-change!
  [block id search-timeout]
  (fn [e]
    (let [editor-action (state/get-editor-action)]
      (if (= :block-search editor-action)
        (let [timeout 50]
          (when @search-timeout
            (js/clearTimeout @search-timeout))
          (reset! search-timeout
                  (js/setTimeout
                   #(edit-box-on-change! e block id)
                   timeout)))
        (let [input (gdom/getElement id)]
          (edit-box-on-change! e block id)
          (when-not editor-action
            (util/scroll-editor-cursor input)))))))

(defn- cut-blocks-and-clear-selections!
  [copy?]
  (when-not (get-in @state/state [:ui/find-in-page :active?])
    (cut-selection-blocks copy?)
    (clear-selection!)))

(defn shortcut-copy-selection
  [_e]
  (copy-selection-blocks true))

(defn shortcut-cut-selection
  [e]
  (when-not (util/input? (.-target e))
    (util/stop e)
    (cut-blocks-and-clear-selections! true)))

(defn shortcut-delete-selection
  [e]
  (when-not (util/input? (.-target e))
    (util/stop e)
    (cut-blocks-and-clear-selections! false)))

(defn- copy-current-block-ref
  [format]
  (when-let [current-block (state/get-edit-block)]
    (when-let [block-id (:block/uuid current-block)]
      (if (= format "embed")
        (copy-block-ref! block-id ref/->page-ref
                         {:graph (state/get-current-repo)
                          :blocks [{:block/uuid (:block/uuid current-block)}]
                          :embed-block? true})
        (copy-block-ref! block-id ref/->page-ref)))))

(defn copy-current-block-embed []
  (copy-current-block-ref "embed"))

(defn shortcut-copy
  "shortcut copy action:
  * when in selection mode, copy selected blocks
  * when in edit mode but no text selected, copy current block ref
  * when in edit mode with text selected, copy selected text as normal
  * when text is selected on a PDF, copy the highlighted text"
  [e]
  (when-not (auto-complete?)
    (cond
      (state/selection?)
      (shortcut-copy-selection e)

      (and (state/editing?) (nil? (:editor/code-block-context @state/state)))
      (let [input (state/get-input)
            selected-start (util/get-selection-start input)
            selected-end (util/get-selection-end input)]
        (save-current-block!)
        (when (= selected-start selected-end)
          (copy-current-block-ref "ref")))

      (and (state/get-current-pdf)
           (.closest (.. js/window getSelection -baseNode -parentElement)  ".pdfViewer"))
      (util/copy-to-clipboard!
       (pdf-utils/fix-selection-text-breakline (.. js/window getSelection toString))
       nil))))

(defn shortcut-copy-text
  "shortcut copy action:
  * when in selection mode, copy selected blocks
  * when in edit mode with text selected, copy selected text as normal"
  [_e]
  (when-not (auto-complete?)
    (cond
      (state/selection?)
      (copy-selection-blocks false)

      :else
      (js/document.execCommand "copy"))))

(defn shortcut-cut
  "shortcut cut action:
  * when in selection mode, cut selected blocks
  * when in edit mode with text selected, cut selected text
  * otherwise nothing need to be handled."
  [e]
  (cond
    (state/selection?)
    (shortcut-cut-selection e)

    (and (state/editing?) (util/input-text-selected?
                           (gdom/getElement (state/get-edit-input-id))))
    (keydown-backspace-handler true e)

    :else
    nil))

(defn delete-selection
  [e]
  (cond
    (state/selection?)
    (shortcut-delete-selection e)

    :else
    nil))

(defn editor-delete
  [e]
  (when (state/editing?)
    (util/stop e)
    (keydown-delete-handler e)))

(defn editor-backspace
  [e]
  (when (state/editing?)
    (keydown-backspace-handler false e)))

(defn- in-page-preview?
  []
  (some-> js/document.activeElement
          (.closest ".ls-preview-popup")
          (nil?) (not)))

(defn shortcut-up-down [direction]
  (fn [e]
    (state/pub-event! [:editor/hide-action-bar])
    (when (and (not (auto-complete?))
               (or (in-page-preview?)
                   (not (in-shui-popup?)))
               (not (state/get-timestamp-block)))
      (util/stop e)
      (cond
        (state/editing?)
        (keydown-up-down-handler direction {})

        (state/selection?)
        (select-up-down direction)

        ;; if there is an edit-input-id set, we are probably still on editing mode,
        ;; that is not fully initialized
        (not (state/get-edit-input-id))
        (select-first-last direction)))
    nil))

(defn shortcut-select-up-down [direction]
  (fn [e]
    (util/stop e)
    (after-selecting-edit-block!
     (fn []
       (if (state/editing?)
         (let [input (state/get-input)
               selected-start (util/get-selection-start input)
               selected-end (util/get-selection-end input)
               [anchor cursor] (case (util/get-selection-direction input)
                                 "backward" [selected-end selected-start]
                                 [selected-start selected-end])
               cursor-rect (cursor/get-caret-pos input cursor)]
           (if
             ;; if the move is to cross block boundary, select the whole block
            (or (and (= direction :up) (cursor/textarea-cursor-rect-first-row? cursor-rect))
                (and (= direction :down) (cursor/textarea-cursor-rect-last-row? cursor-rect)))
             (select-block-up-down direction)
             ;; simulate text selection
             (cursor/select-up-down input direction anchor cursor-rect)))
         (select-block-up-down direction))))))

(defn editor-commands-popup-exists?
  []
  (popup-exists? "editor.commands"))

(defn open-selected-blocks-in-sidebar!
  []
  (doseq [id (state/get-selection-block-ids)]
    (state/sidebar-add-block! (state/get-current-repo) id :block)))

(defn open-selected-block!
  [direction e]
  (when-not (auto-complete?)
    (let [selected-blocks (state/get-selection-blocks)
          f (case direction :left first :right last)
          node (some-> selected-blocks f)]
      (if (some-> node (dom/has-class? "block-add-button"))
        (.click node)
        (when-let [block-id (some-> node (dom/attr "blockid") uuid)]
          (util/stop e)
          (let [block {:block/uuid block-id}
                left? (= direction :left)
                opts {:container-id (some-> node (dom/attr "containerid") (parse-long))
                      :event e}]
            (edit-block! block (if left? 0 :max) opts)))))))

(defn shortcut-left-right [direction]
  (fn [e]
    (when (and (not (auto-complete?))
               (not (state/get-timestamp-block)))
      (cond
        (state/editing?)
        (do
          (util/stop e)
          (keydown-arrow-handler direction))

        (state/selection?)
        (do
          (util/stop e)
          (open-selected-block! direction e))

        :else
        nil))))

(defn clear-block-content! []
  (save-current-block! {:force? true})
  (state/set-edit-content! (state/get-edit-input-id) ""))

(defn kill-line-before! []
  (save-current-block! {:force? true})
  (util/kill-line-before! (state/get-input)))

(defn kill-line-after! []
  (save-current-block! {:force? true})
  (util/kill-line-after! (state/get-input)))

(defn beginning-of-block []
  (cursor/move-cursor-to (state/get-input) 0))

(defn end-of-block []
  (cursor/move-cursor-to-end (state/get-input)))

(defn cursor-forward-word []
  (cursor/move-cursor-forward-by-word (state/get-input)))

(defn cursor-backward-word []
  (cursor/move-cursor-backward-by-word (state/get-input)))

(defn backward-kill-word []
  (let [input (state/get-input)]
    (save-current-block! {:force? true})
    (util/backward-kill-word input)
    (state/set-edit-content! (state/get-edit-input-id) (.-value input))))

(defn forward-kill-word []
  (let [input (state/get-input)]
    (save-current-block! {:force? true})
    (util/forward-kill-word input)
    (state/set-edit-content! (state/get-edit-input-id) (.-value input))))

(defn block-with-title?
  [format content semantic?]
  (and (string/includes? content "\n")
       (if semantic?
         (let [ast (mldoc/->edn content format)
               first-elem-type (first (ffirst ast))]
           (mldoc/block-with-title? first-elem-type))
         true)))

(defn- db-collapsable?
  [block & {:keys [page-title?]}]
  (let [class-properties (:classes-properties (outliner-property/get-block-classes-properties (db/get-db) (:db/id block)))
        db (db/get-db)
        attributes (set (remove #{:block/alias} db-property/db-attribute-properties))
        bottom-positioned-property-idents (when-not page-title?
                                            (->> (outliner-property/get-block-positioned-properties db (:db/id block) :block-below)
                                                 (map :db/ident)
                                                 set))
        properties (->> (:block.temp/property-keys block)
                        (map (partial entity-plus/entity-memoized db))
                        (concat class-properties)
                        (remove (fn [e] (attributes (:db/ident e))))
                        (remove (fn [property]
                                  (when-not page-title?
                                    (and (outliner-property/property-with-other-position? db block property)
                                         (not (contains? bottom-positioned-property-idents (:db/ident property)))))))
                        (remove (fn [e] (:logseq.property/hide? e)))
                        (remove nil?))]
    (or (seq properties)
        (ldb/class-instance? (entity-plus/entity-memoized db :logseq.class/Query) block))))

(defn collapsable?
  ([block-id]
   (collapsable? block-id {}))
  ([block-id {:keys [semantic? ignore-children? page-title?]
              :or {semantic? false
                   ignore-children? false}}]
   (when block-id
     (if-let [block (db/entity [:block/uuid block-id])]
       (or (if ignore-children? false (db-model/has-children? block-id))
           (db-collapsable? block {:page-title? page-title?})
           (and
            (:outliner/block-title-collapse-enabled? (state/get-config))
            (block-with-title? (get block :block/format :markdown)
                               (:block/title block)
                               semantic?)))
       false))))

(defn <all-blocks-with-level
  "Return all blocks associated with correct level
   if :root-block is not nil, only return root block with its children
   if :expanded? true, return expanded children
   if :collapse? true, return without any collapsed children
   if :incremental? true, collapse/expand will be step by step
   for example:
   - a
    - b (collapsed)
     - c
     - d
    - e
   return:
    blocks
    [{:block a :level 1}
     {:block b :level 2}
     {:block e :level 2}]"
  [{:keys [collapse? expanded? incremental? root-block page]
    :or {collapse? false expanded? false incremental? true root-block nil}}]
  (when-let [page (or page
                      (state/get-current-page)
                      (db-model/get-today-journal-title))]
    (p/let [block-id (or root-block (parse-uuid page))
            page-id (let [page-entity (db/get-page page)]
                      (when (ldb/page? page-entity)
                        (:block/uuid page-entity)))
            repo (state/get-current-repo)
            _ (db-async/<get-block repo (or block-id page-id)
                                   {:include-collapsed-children? true})
            entity (db/entity [:block/uuid (or block-id page-id)])
            result (or (:block/_page entity)
                       (rest (db/get-block-and-children repo (:block/uuid entity))))
            blocks (if page-id
                     result
                     (cons (db/entity [:block/uuid block-id]) result))
            root-block (or block-id root-block)]
      (if incremental?
        (let [blocks (tree/blocks->vec-tree blocks (or block-id page-id))]
          (->>
           (cond->> blocks
             root-block
             (map (fn find [root]
                    (if (= root-block (:block/uuid root))
                      root
                      (first (filter find (:block/children root []))))))

             collapse?
             (w/postwalk
              (fn [b]
                (if (and (map? b)
                         (util/collapsed? b)
                         (not= root-block (:block/uuid b)))
                  (assoc b :block/children []) b)))

             true
             (mapcat (fn [x] (tree-seq map? :block/children x)))

             expanded?
             (filter (fn [b] (collapsable? (:block/uuid b))))

             true
             (map (fn [x] (dissoc x :block/children))))
           (remove nil?)))

        (cond->> blocks
          collapse?
          (filter util/collapsed?)

          expanded?
          (filter (fn [b] (collapsable? (:block/uuid b))))

          true
          (remove nil?))))))

(defn- skip-collapsing-in-db?
  []
  (let [config (last (state/get-editor-args))]
    (:ref? config)))

(defn- collapse-block-opts
  []
  (let [config (last (state/get-editor-args))
        collapsable-page-title? (or (:page-title? config)
                                    (:collapsable-page-title? config))]
    {:page-title? collapsable-page-title?}))

(defn- current-editor-container-id
  []
  (some-> (state/get-editor-args) last :container-id))

(defn- comment-editor?
  []
  (:comment-editor? (last (state/get-editor-args))))

(defn set-blocks-collapsed!
  [block-ids value]
  (let [block-ids (map (fn [block-id] (if (string? block-id) (uuid block-id) block-id)) block-ids)
        repo (state/get-current-repo)
        value (boolean value)]
    (when repo
      (save-current-block!) ;; Save the input contents before collapsing
      (ui-outliner-tx/transact! ;; Save the new collapsed state as an undo transaction (if it changed)
       {:outliner-op :collapse-expand-blocks}
       (let [tx-data (map (fn [block-id]
                            {:block/uuid block-id
                             :block/collapsed? value}) block-ids)]
         (outliner-op/transact! tx-data {})))
      (doseq [block-id block-ids]
        (state/set-collapsed-block! block-id value)))))

(defn collapse-block!
  ([block-id]
   (collapse-block! block-id nil))
  ([block-id container-id]
   (when (collapsable? block-id (collapse-block-opts))
     (when-not (skip-collapsing-in-db?)
       (set-blocks-collapsed! [block-id] true))
     (state/set-collapsed-block! block-id true (or container-id (current-editor-container-id))))))

(defn expand-block! [block-id & {:keys [skip-db-collpsing? container-id]}]
  (let [repo (state/get-current-repo)]
    (p/do!
     (db-async/<get-block repo block-id {:include-collapsed-children? true})
     (when-not (or skip-db-collpsing? (skip-collapsing-in-db?))
       (set-blocks-collapsed! [block-id] false))
     (state/set-collapsed-block! block-id false (or container-id (current-editor-container-id))))))

(defn expand!
  ([e] (expand! e false))
  ([e clear-selection?]
   (util/stop e)
   (cond
     (state/editing?)
     (when-not (comment-editor?)
       (when-let [block-id (:block/uuid (state/get-edit-block))]
         (expand-block! block-id)))

     (state/selection?)
     (do
       (->> (get-selected-blocks)
            (map (fn [dom]
                   (let [block-id (some-> (dom/attr dom "blockid") uuid)
                         container-id (dom/attr dom "containerid")]
                     (when block-id
                       (expand-block! block-id :container-id container-id)))))
            doall)
       (and clear-selection? (clear-selection!)))

     :else
     ;; expand one level
     (p/let [blocks-with-level (<all-blocks-with-level {})
             max-level (or (apply max (map :block/level blocks-with-level)) 99)]
       (loop [level 1]
         (if (> level max-level)
           nil
           (let [blocks-to-expand (->> blocks-with-level
                                       (filter (fn [b] (= (:block/level b) level)))
                                       (filter util/collapsed?))]
             (if (empty? blocks-to-expand)
               (recur (inc level))
               (doseq [{:block/keys [uuid]} blocks-to-expand]
                 (expand-block! uuid))))))))))

(defn collapse!
  ([e] (collapse! e false))
  ([e clear-selection?]
   (when e (util/stop e))
   (cond
     (state/editing?)
     (when-not (comment-editor?)
       (when-let [block-id (:block/uuid (state/get-edit-block))]
         (collapse-block! block-id)))

     (state/selection?)
     (do
       (->> (get-selected-blocks)
            (map (fn [dom]
                   (let [block-id (some-> (dom/attr dom "blockid") uuid)
                         container-id (dom/attr dom "containerid")]
                     (when block-id
                       (collapse-block! block-id container-id)))))
            doall)
       (and clear-selection? (clear-selection!)))

     :else
     ;; collapse by one level from outside
     (p/let [blocks-with-level
             (<all-blocks-with-level {:collapse? true})
             max-level (or (apply max (map :block/level blocks-with-level)) 99)]
       (loop [level max-level]
         (if (zero? level)
           nil
           (let [blocks-to-collapse
                 (->> blocks-with-level
                      (filter (fn [b] (= (:block/level b) level)))
                      (filter (fn [b] (collapsable? (:block/uuid b)))))]
             (if (empty? blocks-to-collapse)
               (recur (dec level))
               (doseq [{:block/keys [uuid]} blocks-to-collapse]
                 (collapse-block! uuid))))))))))

(defn toggle-collapse!
  ([e] (toggle-collapse! e false))
  ([e clear-selection?]
   (when e (util/stop e))
   (cond
     (state/editing?)
     (when-let [block (when-not (comment-editor?)
                        (state/get-edit-block))]
        ;; get-edit-block doesn't track the latest collapsed state, so we need to reload from db.
       (let [block-id (:block/uuid block)
             block (db/entity [:block/uuid block-id])]
         (if (:block/collapsed? block)
           (expand! e clear-selection?)
           (collapse! e clear-selection?))))

     (state/selection?)
     (do
       (let [block-ids (map #(-> % (dom/attr "blockid") uuid) (get-selected-blocks))
             first-block-id (first block-ids)]
         (when first-block-id
            ;; If multiple blocks are selected, they may not have all the same collapsed state.
            ;; For simplicity, use the first block's state to decide whether to collapse/expand all.
           (let [first-block (db/entity [:block/uuid first-block-id])]
             (if (:block/collapsed? first-block)
               (doseq [block-id block-ids] (expand-block! block-id))
               (doseq [block-id block-ids] (collapse-block! block-id))))))
       (and clear-selection? (clear-selection!)))

     :else
      ;; If no block is being edited or selected, the "toggle" action doesn't make sense,
      ;; so we no-op here, unlike in the expand! & collapse! functions.
     nil)))

(defn collapse-all!
  ([]
   (collapse-all! nil {}))
  ([block-id {:keys [collapse-self?]
              :or {collapse-self? true}}]
   (p/let [blocks (<all-blocks-with-level {:incremental? false
                                           :expanded? true
                                           :root-block block-id})
           block-ids (cond->> (mapv :block/uuid blocks)
                       (not collapse-self?)
                       (remove #{block-id}))]
     (set-blocks-collapsed! block-ids true))))

(defn expand-all!
  ([]
   (expand-all! nil))
  ([block-id]
   (p/let [blocks (<all-blocks-with-level {:incremental? false
                                           :collapse? true
                                           :root-block block-id})
           block-ids (map :block/uuid blocks)]
     (set-blocks-collapsed! block-ids false))))

(defn collapse-all-selection!
  []
  (p/let [result (p/all
                  (map #(<all-blocks-with-level {:incremental? false
                                                 :expanded? true
                                                 :root-block %})
                       (get-selected-toplevel-block-uuids)))
          block-ids (->> result
                         (apply concat)
                         (map :block/uuid)
                         distinct)]
    (set-blocks-collapsed! block-ids true)))

(defn expand-all-selection!
  []
  (->
   (p/let [select-ids (get-selected-toplevel-block-uuids)
           result (p/all
                   (map #(<all-blocks-with-level {:incremental? false
                                                  :collapse? true
                                                  :root-block %})
                        select-ids))
           block-ids (->> result
                          (apply concat)
                          (map :block/uuid)
                          distinct)]
     (set-blocks-collapsed! block-ids false))
   (p/catch (fn [e]
              (js/console.error e)))))

(defn toggle-open! []
  (p/let [blocks (<all-blocks-with-level {:incremental? false
                                          :collapse? true})
          all-expanded? (empty? blocks)]
    (if all-expanded?
      (collapse-all!)
      (expand-all!))))

(defn toggle-open-block-children! [block-id]
  (p/let [blocks (<all-blocks-with-level {:incremental? false
                                          :expanded? true
                                          :root-block block-id})
          children-blocks (remove #(= block-id (:block/uuid %)) blocks)
          any-expanded? (seq (filter (complement util/collapsed?) children-blocks))]
    (if any-expanded?
      (collapse-all! block-id {:collapse-self? false})
      (expand-all! block-id))))

(defn select-all-blocks!
  [{:keys [page]}]
  (p/do!
   (if-let [current-input-id (state/get-edit-input-id)]
     (let [input (gdom/getElement current-input-id)
           blocks-container (util/rec-get-blocks-container input)
           blocks (dom/by-class blocks-container "ls-block")]
       (state/exit-editing-and-set-selected-blocks! blocks))
     (p/let [blocks (<all-blocks-with-level {:page page
                                             :collapse? true})]
       (->> blocks
            (map (fn [b] (or (some-> (:db/id (:block/link b)) db/entity) b)))
            (mapcat (fn [b] (util/get-blocks-by-id (:block/uuid b))))
            state/exit-editing-and-set-selected-blocks!)))
   (state/set-state! :selection/selected-all? true)))

(defn select-parent [e]
  (let [edit-input (some-> (state/get-edit-input-id) gdom/getElement)
        edit-block (state/get-edit-block)
        target-element (.-nodeName (.-target e))]
    (cond
      ;; editing block fully selected
      (and edit-block edit-input
           (= (util/get-selected-text) (.-value edit-input)))
      (do
        (util/stop e)
        (state/exit-editing-and-set-selected-blocks!
         [(util/get-first-block-by-id (:block/uuid edit-block))]))

      edit-block
      nil

      ;; Focusing other input element, e.g. when editing page title.
      (contains? #{"INPUT" "TEXTAREA"} target-element)
      nil

      :else
      (do
        (util/stop e)
        (when-not @(:selection/selected-all? @state/state)
          (if-let [block-id (some-> (first (state/get-selection-blocks))
                                    (dom/attr "blockid")
                                    uuid)]
            (when-let [block (db/entity [:block/uuid block-id])]
              (let [parent (:block/parent block)]
                (cond
                  (= (state/get-current-page) (str (:block/uuid block)))
                  nil

                  (and parent (:block/parent parent))
                  (state/exit-editing-and-set-selected-blocks!
                   [(util/get-first-block-by-id (:block/uuid parent))])

                  (:block/name parent)
                  ;; page block
                  (select-all-blocks! {:page (:block/name parent)}))))
            (select-all-blocks! {})))))))

(defn- editing-block-node
  "The block being edited, as rendered where it is edited: around its
   editor. Right after a move to another block, before that block's editor
   is rendered, the input found is the one left (focus is still in it);
   then the block moved to, by its uuid and container."
  []
  (let [uuid (:block/uuid (state/get-edit-block))
        input (state/get-input)
        around-input (some-> input (util/rec-get-node "ls-block"))]
    (or (when (and uuid input (not= (.-id input) (str "edit-block-" uuid)))
          (dom/sel1 (util/format ".ls-block[blockid='%s'][containerid='%s']"
                                 uuid (state/get-current-editor-container-id))))
        around-input)))

(defn- open-dialog
  "The dialog open on top (the search, Cmd+K, is one), if any."
  []
  (when (shui-dialog/has-modal?)
    (shui-dialog/get-last-modal-id)))

(defn- moved-on-since
  "For an Esc, whose select of the block being edited waits for the
   block's save: a function telling whether, since the Esc, the user has
   moved on, so that select, late, would take them from where they went
   (and close an editor they type in): editing another block, or the same
   block anew, blocks (un)selected, another page (route), a dialog or
   the search opened, even if undone again. The block an arrow key pressed
   before the Esc moves to once that save lands (`*moved-once-saved`) is
   the Esc's, as the arrow came first; so is a dialog the Esc's caller
   opens itself (`opens-dialog?`)."
  [opens-dialog?]
  (let [edit (current-edit)
        route (state/get-route-match)
        selections @*selections
        dialog (open-dialog)
        opened (shui-dialog/opened-count)]
    (fn []
      (let [now (current-edit)]
        (not (and (or (= edit now) (= [edit now] @*moved-once-saved))
                  (identical? route (state/get-route-match))
                  (= selections @*selections)
                  (or opens-dialog?
                      (and (= dialog (open-dialog))
                           (= opened (shui-dialog/opened-count))))))))))

(defn escape-editing
  "Leaves the editor once the block's save has landed, selecting the block
   with `select?`. `opens-dialog?`: the caller opens a dialog right after,
   on the same key (Cmd+K's search): that one isn't the user moving on."
  [& {:keys [select? save-block? editing-another-block? opens-dialog?]
      :or {save-block? true}}]
  (let [edit (current-edit)
        moved-on? (when select? (moved-on-since opens-dialog?))
        leave! (leave-once-saved
                #(if select?
                   ;; after the save, which an arrow key's move can be queued
                   ;; on; not once the user has moved on meanwhile, though:
                   ;; the editor, still in this edit, leaves it then, as Esc
                   ;; asks (another edit isn't Esc's)
                   (if-not (moved-on?)
                     (when-let [node (editing-block-node)]
                       (state/exit-editing-and-set-selected-blocks! [node]))
                     (when (and edit (= edit (current-edit)))
                       (state/clear-edit!)))
                   (when-not editing-another-block?
                     (state/clear-edit!)))
                {:closes? (or select? (not editing-another-block?))})]
    (p/do!
     (when save-block? (save-current-block!))
     (leave!))))

(defn copy-current-ref
  [block-id]
  (when block-id
    (util/copy-to-clipboard! (ref/->block-ref block-id))))

(defn delete-current-ref!
  [block ref-id]
  (when (and block ref-id)
    (let [content (string/replace (:block/title block) (ref/->page-ref ref-id) "")]
      (save-block! (state/get-current-repo)
                   (:block/uuid block)
                   content))))

(defn replace-ref-with-text!
  [block ref-id]
  (when (and block ref-id)
    (let [match (ref/->block-ref ref-id)
          ref-block (db/entity [:block/uuid ref-id])
          block-ref-content (or (:block/title ref-block) "")
          content (string/replace-first (:block/title block) match
                                        block-ref-content)]
      (save-block! (state/get-current-repo)
                   (:block/uuid block)
                   content))))

(defn replace-ref-with-embed!
  [block ref-id]
  (when (and block ref-id)
    (let [match (ref/->block-ref ref-id)
          content (string/replace-first (:block/title block) match
                                        (util/format "{{embed ((%s))}}"
                                                     (str ref-id)))]
      (save-block! (state/get-current-repo)
                   (:block/uuid block)
                   content))))

(defn block-default-collapsed?
  "Whether a block should be collapsed by default.
  Currently, this handles all the kinds of views."
  [block config]
  (let [block (or (db/entity (:db/id block)) block)]
    (if (:bidirectional? config)
      (if (:ref-query-child? config)
        (and (not (:ignore-block-collapsed? config))
             (util/collapsed? block))
        true)
      (or
       (and (not (:ignore-block-collapsed? config))
            (util/collapsed? block))
       (and (util/mobile?) (ldb/class-instance? (entity-plus/entity-memoized (db/get-db) :logseq.class/Query) block))
       (and (or (:list-view? config) (:ref? config))
            (or (:block/_parent block) (:block.temp/has-children? block))
            (integer? (:block-level config))
            (>= (:block-level config) (state/get-ref-open-blocks-level)))
       (:default-collapsed? config)
       (and (or (:view? config) (:popup? config))
            (or (ldb/page? block)
                (:table-block-title? config)))))))

(defn load-children?
  [block temporary-collapsed-state ignore-block-collapsed?]
  (or ignore-block-collapsed?
      (not (if-some [result temporary-collapsed-state]
             result
             (:block/collapsed? block)))))

(defn batch-set-heading!
  [block-ids heading]
  (db-editor-handler/batch-set-heading! block-ids heading))

(defn set-heading!
  [block-id heading]
  (batch-set-heading! [block-id] heading))

(defn remove-heading!
  [block-id]
  (set-heading! block-id nil))

(defn batch-remove-heading!
  [block-ids]
  (batch-set-heading! block-ids nil))

(defn block->data-transfer!
  "Set block or page name to the given event's dataTransfer. Used in dnd."
  [block-or-page-name event page?]
  (.setData (gobj/get event "dataTransfer")
            (if page? "page-name" "block-uuid")
            (str block-or-page-name)))

(defn run-query-command!
  []
  (when-let [block (some-> (state/get-edit-block)
                           :db/id
                           (db/entity))]
    ;; the block's text becomes the query: text typed while its save is on
    ;; its way is saved first, and is in it. The block becomes a query even
    ;; if the editor has left it meanwhile (`:anyway?`), as before; the
    ;; editor, if it's gone to another block, stays there
    (let [edit (current-edit)]
      (save-current-block-then!
       (fn []
         (when (= edit (current-edit))
           (state/clear-edit!))
         (p/let [query-block (or (:logseq.property/query block)
                                 (p/do!
                                  (property-handler/set-block-property! (:db/id block) :logseq.property/query "")
                                  (:logseq.property/query (db/entity (:db/id block)))))
                 current-query (:block/title (db/entity (:db/id block)))]
           (p/do!
            (ui-outliner-tx/transact!
             {:outliner-op :save-block}
             (property-handler/set-block-property! (:db/id block) :block/tags :logseq.class/Query)
             (when query-block
               (save-block-inner! query-block current-query {}))
             (save-block-inner! block "" {})))))
       {:closes? true :anyway? true}))))

(defn upload-global-asset!
  "Opens file picker and uploads selected files to #Asset page.
   Does NOT insert into current block - just saves to Asset class.
   Accepts all file types. Called from CMD K or mod+u shortcut."
  []
  (let [input (js/document.createElement "input")]
    (set! (.-type input) "file")
    (set! (.-multiple input) true)
    (set! (.-accept input) "*/*")
    (.addEventListener input "change"
                       (fn [e]
                         (let [files (array-seq (.-files (.-target e)))]
                           (when (seq files)
                             (let [repo (state/get-current-repo)
                                   asset-class (db/entity :logseq.class/Asset)]
                               (-> (db-based-save-assets! repo (js->clj files) {:save-to-page asset-class})
                                   (p/then (fn [results]
                                             (let [success-count (count (filter some? results))]
                                               (when (pos? success-count)
                                                 (notification/show!
                                                  (if (= success-count 1)
                                                    (t :asset/upload-success-one)
                                                    (t :asset/upload-success-many success-count))
                                                  :success)))))
                                   (p/catch (fn [e]
                                              (js/console.error e)
                                              (notification/show! (t :asset/upload-failed) :error)))))))))
    (.click input)))

(defn quick-add-ensure-new-block-exists!
  "Ensure the staging page has exactly one empty block ready for editing.
   Cleans up leftover empty childless blocks (e.g. trailing empties from a
   previous commit) while keeping one so the modal always opens with a clean
   slate and a focusable block — avoids the async delete-all/create cycle
   that can race with autofocus."
  []
  (let [graph (state/get-current-repo)]
    (p/do!
     (db-async/<get-block graph (date/today))
     (p/let [add-page (db-async/<get-block graph (:db/id (ldb/get-built-in-page (db/get-db) common-config/quick-add-page-name)))
             user-id (when-let [id-str (user-handler/user-uuid)] (uuid id-str))
             user-db-id (when user-id (:db/id (db/entity [:block/uuid user-id])))
             children (:block/_parent add-page)
             children' (if user-db-id
                         (filter (fn [block]
                                   (let [create-by-id (:db/id (:logseq.property/created-by-ref block))]
                                     (= user-db-id create-by-id))) children)
                         children)
             stale-empties (vec (ldb/sort-by-order
                                 (filter (fn [block]
                                           (and (string/blank? (:block/title block))
                                                (empty? (:block/_parent block))))
                                         children')))
             has-content? (some (fn [block]
                                  (or (not (string/blank? (:block/title block)))
                                      (seq (:block/_parent block))))
                                children')]
       (let [to-delete (if has-content?
                         ;; Content exists: delete all empties (content blocks remain)
                         stale-empties
                         ;; No content: keep first empty, delete the rest
                         (rest stale-empties))]
         (doseq [block to-delete]
           (delete-block-aux! block))
         ;; Only create a new block when no empties existed and no content
         (when (and (not has-content?) (empty? stale-empties))
           (api-insert-new-block! "" {:page (:block/uuid add-page)
                                      :container-id :unknown-container
                                      :replace-empty-target? false})))))))

(defn discard-capture-draft!
  "Delete all blocks on the staging page and close the dialog."
  []
  (let [add-page (ldb/get-built-in-page (db/get-db) common-config/quick-add-page-name)
        children (:block/_parent (db/entity (:db/id add-page)))]
    (when (seq children)
      (doseq [child children]
        (delete-block-aux! child)))
    (shui/dialog-close! :ls-dialog-cmdk)))

(defn quick-add-or-capture
  "Cmd+E handler: opens CMD+K in capture mode."
  []
  (state/pub-event! [:go/capture]))

(defn quick-add-blocks!
  []
  (let [today (db-model/get-today-journal-page)
        add-page (ldb/get-built-in-page (db/get-db) common-config/quick-add-page-name)]
    (p/do!
     (save-current-block!)
     (when (and today add-page)
       (let [children (:block/_parent (db/entity (:db/id add-page)))]
         (p/do!
          (when (seq children)
            (if-let [today-last-child (last (ldb/sort-by-order (:block/_parent today)))]
              (move-blocks! children today-last-child {:sibling? true})
              (move-blocks! children today {:sibling? false})))
          (state/close-modal!)
          (shui/popup-hide!)
          (when (seq children)
            (notification/show! (t :journal/add-blocks-to-today-success) :success))))))))

(defn get-user-quick-add-blocks
  "Get quick add blocks for the current user if logged in"
  []
  (let [db (db/get-db)
        user-id-str (user-handler/user-uuid)]
    (if-let [page (db-db/get-built-in-page db common-config/quick-add-page-name)]
      (let [children (:block/_parent page)]
        (if (and user-id-str (ldb/get-graph-rtc-uuid db))
          (let [user-id (uuid user-id-str)
                user-db-id (:db/id (db/entity [:block/uuid user-id]))]
            (if user-db-id
              (filter (fn [block]
                        (let [create-by-id (:db/id (:logseq.property/created-by-ref block))]
                          (or (= user-db-id create-by-id)
                              (nil? create-by-id)))) children)
              children))
          children))
      (throw (ex-info "Quick add page doesn't exists" {})))))

(defn quick-add-open-last-block!
  []
  (let [blocks (get-user-quick-add-blocks)]
    (when (seq blocks)
      (let [block (last (ldb/sort-by-order blocks))]
        (edit-block! block :max {:container-id :unknown-container})))))
