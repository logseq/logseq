(ns ^:no-doc frontend.handler.editor
  (:require [clojure.set :as set]
            [clojure.string :as string]
            [clojure.walk :as w]
            [dommy.core :as dom]
            [frontend.commands :as commands]
            [frontend.components.block.comments-model :as comments-model]
            [frontend.components.block.selection :as block-selection]
            [frontend.config :as config]
            [frontend.context.i18n :refer [t]]
            [frontend.date :as date]
            [frontend.db.async :as db-async]
            [frontend.db.subs :as db-subs]
            [frontend.extensions.pdf.utils :as pdf-utils]
            [frontend.format.block :as block]
            [frontend.format.mldoc :as mldoc]
            [frontend.handler.block :as block-handler]
            [frontend.handler.common :as common-handler]
            [frontend.handler.common.editor :as editor-common-handler]
            [frontend.handler.db-based.editor :as db-editor-handler]
            [frontend.handler.editor.autopair :as editor-autopair]
            [frontend.handler.export.html :as export-html]
            [frontend.handler.export.text :as export-text]
            [frontend.handler.notification :as notification]
            [frontend.handler.property :as property-handler]
            [frontend.handler.property.util :as pu]
            [frontend.handler.route :as route-handler]
            [frontend.mobile.util :as mobile-util]
            [frontend.modules.outliner.op :as outliner-op]
            [frontend.modules.outliner.tree :as tree]
            [frontend.modules.outliner.ui :as ui-outliner-tx]
            [frontend.search :as search]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [frontend.util.entity :as entity]
            [frontend.util.keycode :as keycode]
            [frontend.util.ref :as ref]
            [frontend.util.text :as text-util]
            [goog.dom :as gdom]
            [goog.object :as gobj]
            [goog.string :as gstring]
            [lambdaisland.glogi :as log]
            [logseq.common.util :as common-util]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.frontend.property :as db-property]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.utf8 :as utf8]
            [logseq.outliner.core :as outliner-core]
            [logseq.shui.dialog.core :as shui-dialog]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.ui :as shui]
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
  (= (get-block-own-order-list-type block) "number"))

(defn make-block-as-own-order-list!
  [block]
  (some-> block (set-block-own-order-list-type! "number")))

(def ^:private number-list-prefix "1. ")

(defn toggle-blocks-as-own-order-list!
  [blocks]
  (when (seq blocks)
    (let [all-ordered?    (every? own-order-number-list? blocks)
          blocks-uuids    (some->> blocks (map :block/uuid) (remove nil?))
          order-list-prop :logseq.property/order-list-type]
      (if all-ordered?
        (property-handler/batch-remove-block-property! blocks-uuids order-list-prop)
        (property-handler/batch-set-block-property! blocks-uuids order-list-prop "number")))))

(defn wrap-parse-block
  [block]
  (db-editor-handler/wrap-parse-block block))

(defonce ^:private *pending-page-refs (atom {}))

(defn <track-page-ref!
  [repo block-uuid creation]
  (swap! *pending-page-refs assoc creation [repo block-uuid])
  (p/finally creation #(swap! *pending-page-refs dissoc creation)))

(defn- save-block-with-refs!
  [block value opts refs]
  (let [block (cond-> (assoc (select-keys block [:block/uuid :logseq.property.node/display-type])
                             :block/title value)
                (seq refs) (assoc :block/refs refs))
        block' (-> (wrap-parse-block block)
                   ;; :block/uuid might be changed when backspace/delete
                   ;; a block that has been refed
                   (assoc :block/uuid (:block/uuid block)))
        opts' (assoc opts :outliner-op :save-block)]
    (ui-outliner-tx/transact!
     opts'
     (outliner-save-block! block'))))

(defn- save-block-inner!
  [block value opts]
  (let [repo (state/get-current-repo)
        owner [repo (:block/uuid block)]
        pending (keep (fn [[creation source]] (when (= owner source) creation))
                      @*pending-page-refs)]
    (if (seq pending)
      (p/let [refs (p/all pending)]
        (when (= repo (state/get-current-repo))
          (save-block-with-refs! block value opts refs)))
      (save-block-with-refs! block value opts nil))))

(defn- latest-renderer-block
  [block]
  (let [{:keys [status value]} (db-subs/block-snapshot (:block/uuid block))]
    (if (= :ready status) value block)))

(defonce ^:private *pending-block-save-titles (atom {}))

(defn- clear-pending-block-save-title!
  [block-uuid value]
  (swap! *pending-block-save-titles
         (fn [pending-titles]
           (if (= value (get pending-titles block-uuid))
             (dissoc pending-titles block-uuid)
             pending-titles))))

(defn- save-block-with-pending-title!
  [block value opts]
  (let [block-uuid (:block/uuid block)]
    (swap! *pending-block-save-titles assoc block-uuid value)
    (try
      (let [result (save-block-inner! block value opts)]
        (if (p/promise? result)
          (-> result
              (p/then (fn [_]
                        (clear-pending-block-save-title! block-uuid value)))
              (p/catch (fn [_]
                         (clear-pending-block-save-title! block-uuid value))))
          (clear-pending-block-save-title! block-uuid value))
        result)
      (catch :default error
        (clear-pending-block-save-title! block-uuid value)
        (throw error)))))

(defn save-block-if-changed!
  ([block value]
   (save-block-if-changed! block value nil))
  ([block value
    {:keys [force?]
     :as opts}]
   (let [block (latest-renderer-block block)
         content (get @*pending-block-save-titles
                      (:block/uuid block)
                      (:block/title block))]
     (cond
       force?
       (save-block-with-pending-title! block value opts)

       :else
       (when content
         (let [content-changed? (not= (string/trim content) (string/trim value))]
           (when content-changed?
             (save-block-with-pending-title! block value opts))))))))

(defn- compute-fst-snd-block-text
  [value selection-start selection-end]
  (when (string? value)
    (let [fst-block-text (subs value 0 selection-start)
          snd-block-text (string/triml (subs value selection-end))]
      [fst-block-text snd-block-text])))

(defn- block-map-has-children?
  [block]
  (boolean (or (:block.temp/has-children? block)
               (seq (:block/children block)))))

(defn ref-db-id
  [x]
  (if (map? x) (:db/id x) x))

(defn- block-parent-id
  [block]
  (ref-db-id (:block/parent block)))

(defn- block-page-id
  [block]
  (ref-db-id (:block/page block)))

(defn worker-children
  [block]
  (or (:children block) (:block/children block)))

(defn worker-block-with-children
  [result]
  (if (:block result)
    (assoc (:block result) :children (:children result))
    result))

(defn- worker-has-children?
  [block]
  (boolean (or (seq (worker-children block))
               (:block.temp/has-children? block))))

(defn- block-with-worker-children
  [block result]
  (if-let [loaded-block (some-> result worker-block-with-children)]
    (let [children (vec (worker-children loaded-block))]
      (assoc block
             :children children
             :block.temp/has-children? (boolean (seq children))))
    block))

(defn- boundary-merge-allowed?
  [source-block target-block]
  (and source-block
       target-block
       (not (comments-model/protected-comment-block? source-block))
       (not (comments-model/protected-comment-block? target-block))
       (or (= (block-parent-id source-block) (block-parent-id target-block))
           (not (worker-has-children? source-block)))))

(declare save-block-aux! save-current-block! <left-sibling-or-parent escape-editing)

(defn- insert-as-sibling?
  "Library Enter always creates a sibling of the current page block. Do not
  use entity/page? here: insert-new-block-aux! retracts :block/tags first."
  [config current-block sibling?]
  (let [ref-query-top-block? (and (or (:ref? config)
                                      (:custom-query? config))
                                  (not (:ref-query-child? config)))
        has-children? (block-map-has-children? current-block)
        library? (:library? config)]
    (cond
      ref-query-top-block?
      false

      (and library? (not (ldb/library? current-block)))
      true

      (boolean? sibling?)
      sibling?

      (util/collapsed? current-block)
      true

      :else
      (not has-children?))))

(defn outliner-insert-block!
  [config current-block new-block {:keys [sibling? keep-uuid? ordered-list?
                                          replace-empty-target? outliner-op
                                          skip-save-current-block?]}]
  (let [library? (:library? config)
        sibling? (insert-as-sibling? config current-block sibling?)
        new-block' (if library?
                     (-> new-block
                         (-> (assoc :block/tags #{:logseq.class/Page}
                                    :block/name (util/page-name-sanity-lc (:block/title new-block)))
                             (dissoc :block/page)))
                     new-block)
        insert-opts {:sibling? sibling?
                     :keep-uuid? keep-uuid?
                     :ordered-list? ordered-list?
                     :replace-empty-target? replace-empty-target?
                     :outliner-op outliner-op}]
    (ui-outliner-tx/transact!
     (cond-> (merge {:outliner-op :insert-blocks}
                    (block-handler/outliner-tx-meta current-block config))
       (and outliner-op (not= outliner-op :insert-blocks))
       (assoc :source-outliner-op outliner-op)

       (:editor/edit-block-fn config)
       (assoc :editor/edit-block-fn (:editor/edit-block-fn config)))
     ;; Auto view inserts must not ride a pending editor save. A refused
     ;; page-title (e.g. "/") would fail the whole create-view transaction.
     (when-not skip-save-current-block?
       (save-current-block! {:current-block current-block}))
     (outliner-op/insert-blocks! [new-block'] current-block insert-opts))))

(defn- block-self-alone-when-insert?
  [config uuid]
  (let [current-page (state/get-current-page)
        block-id (or (some-> (:id config) parse-uuid)
                     (some-> current-page parse-uuid))]
    (= uuid block-id)))

(defn- url-property-value-insert-blocked?
  [config block]
  (and (entity/url-property-value? block)
       (or (not= :db.cardinality/many
                 (:db/cardinality (:logseq.property/created-from-property block)))
           (block-self-alone-when-insert? config (:block/uuid block)))))

(defn- leaf-property-value-insert-blocked?
  "Default-value blocks and single URL values keep the editor but reject children."
  [config block]
  (or (entity/default-value-block? block)
      (url-property-value-insert-blocked? config block)))

(defn- skip-insert-for-url-property-value!
  "Save and exit when insertion would create a URL child or a single-value sibling."
  [config block]
  (when (leaf-property-value-insert-blocked? config block)
    (escape-editing)
    (p/resolved [nil nil nil])))

(defonce ^:private *pending-new-block-done
  ;; Resolves when the pending Enter (insert-new-block!) has moved the editor
  ;; to the new block, or failed
  (atom nil))

(defn- start-pending-new-block!
  "Marks an Enter as running; returns its token for settle-pending-new-block!."
  []
  (let [resolve! (atom nil)
        done (p/create (fn [resolve _reject] (reset! resolve! resolve)))
        token {:promise done :resolve! @resolve! :callback-started? (atom false)}]
    (reset! *pending-new-block-done token)
    (state/set-state! :editor/pending-new-block
                      {:id (random-uuid)
                       :typed-text ""
                       :source-uuid (:block/uuid (state/get-edit-block))})
    token))

(defn <pending-new-block
  "Settles when the pending Enter, if any, has moved the editor to the new
  block."
  []
  (or (:promise @*pending-new-block-done) (p/resolved nil)))

(defn- pending-new-block
  []
  (state/get-state :editor/pending-new-block))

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

(defn- pending-new-block-delete-on-backspace?
  "Backspace deletes the pending block only once the editor has moved off
  the source block and the caret is at 0. Until then .-target is still the
  source textarea (an empty source always reports caret 0), including
  while a queued Tab indent is still in flight."
  [pending current-edit-uuid e]
  (boolean
   (and (:source-uuid pending)
        current-edit-uuid
        (not= current-edit-uuid (:source-uuid pending))
        (zero? (util/get-selection-start (.-target e))))))

(defn- apply-pending-new-block-backspace
  "Before landing, Backspace trims the last buffered character and is a no-op
  when there is nothing to trim (it does not delete the in-flight block).
  After landing, caret 0 still deletes the new block."
  [pending delete-block?]
  (cond
    delete-block?
    (assoc pending :delete? true)

    (seq (:typed-text pending))
    (assoc pending :typed-text (subs (:typed-text pending) 0 (dec (count (:typed-text pending)))))

    :else
    pending))

(defn- backspace-pending-new-block!
  [delete-block?]
  (when (pending-new-block?)
    (state/update-state!
     :editor/pending-new-block
     #(apply-pending-new-block-backspace % delete-block?))))

(defn- clear-pending-new-block!
  []
  (state/set-state! :editor/pending-new-block nil)
  (when-let [{:keys [resolve!]} @*pending-new-block-done]
    (reset! *pending-new-block-done nil)
    (resolve! nil)))

(defn- settle-pending-new-block!
  "Ends the Enter of `token` if it is still the running one. The insertion's
  transaction can succeed without its editor callback (the route or graph
  changed meanwhile), which would leave Enter blocked and moves waiting."
  [token]
  (when (identical? token @*pending-new-block-done)
    (clear-pending-new-block!)))

(declare get-new-container-id)
(declare delete-block-aux!)
(declare expand-collapsed-indent-target!)

(defn- <start-pending-number-list!
  [block]
  (when-let [text (:typed-text (pending-new-block))]
    (when (and (string/starts-with? text number-list-prefix)
               (string/blank? (:block/title block))
               (not (own-order-number-list? block)))
      ;; Buffered text bypasses the textarea's input handler. Consume the
      ;; prefix here and keep accepting text while the property is saved.
      (state/update-state! :editor/pending-new-block
                           #(update % :typed-text subs (count number-list-prefix)))
      (make-block-as-own-order-list! block))))

(defn- inserted-block-edit-fn
  [source-block block container-id]
  (fn [rows]
    (some-> @*pending-new-block-done :callback-started? (reset! true))
    (let [block' (or (some #(when (= (:block/uuid block) (:block/uuid %)) %) rows)
                     block)
          source-block' (or (some #(when (= (:block/uuid source-block) (:block/uuid %)) %) rows)
                            source-block)
          {:keys [id typed-text tab-indent? delete?]} (pending-new-block)]
      (if delete?
        (let [source-title (:block/title source-block')
              block-title (:block/title block')]
          (p/do!
           (edit-block! source-block' (+ (count source-title) (count typed-text))
                        {:container-id container-id
                         :custom-content (str source-title typed-text block-title)
                         :keep-whitespace? true
                         :tail-len (count block-title)
                         :save-code-editor? false
                         :save-current-block? false
                         :skip-load? true})
           (delete-block-aux! block')
           (let [latest-text (:typed-text (pending-new-block))]
             (edit-block! source-block' (+ (count source-title) (count latest-text))
                          {:container-id container-id
                           :custom-content (str source-title latest-text block-title)
                           :keep-whitespace? true
                           :tail-len (count block-title)
                           :save-code-editor? false
                           :save-current-block? false
                           :skip-load? true}))
           (clear-pending-new-block!)))
        (-> (p/do!
             (when (true? tab-indent?)
               (expand-collapsed-indent-target! block'))
             (when (some? tab-indent?)
               (block-handler/indent-outdent-blocks! [block'] tab-indent? nil))
             (when (= id (:id (pending-new-block)))
               (<start-pending-number-list! block'))
             (let [{pending-id :id :keys [typed-text]} (pending-new-block)]
               (when (= id pending-id)
                 (edit-block! (latest-renderer-block block') (count typed-text)
                              (cond-> {:container-id container-id
                                       :save-code-editor? false
                                       :save-current-block? false
                                       :skip-load? true}
                                (seq typed-text)
                                (assoc :custom-content (str typed-text (:block/title block'))
                                       :keep-whitespace? true))))))
            (p/finally (fn []
                         (when (= id (:id (pending-new-block)))
                           (clear-pending-new-block!)))))))))

(defn insert-new-block-before-block-aux!
  [config block value]
  (or (skip-insert-for-url-property-value! config block)
      (let [edit-input-id (state/get-edit-input-id)
            input (gdom/getElement edit-input-id)
            input-text-selected? (util/input-text-selected? input)
            new-m {:block/uuid (ldb/new-block-id)
                   :block/title ""}
            list-type-id (get-in (latest-renderer-block block)
                                 [:logseq.property/order-list-type :db/id])
            prev-block (cond-> (wrap-parse-block
                                (merge (select-keys block [:block/parent :block/format :block/page])
                                       new-m))
                         list-type-id (assoc :logseq.property/order-list-type list-type-id))
            repo (state/get-current-repo)]
        (when input-text-selected?
          (let [selection-start (util/get-selection-start input)
                selection-end (util/get-selection-end input)
                [_ new-content] (compute-fst-snd-block-text value selection-start selection-end)]
            (state/set-edit-content! edit-input-id new-content)))
        (p/let [left-or-parent (<left-sibling-or-parent repo block)]
          (let [sibling? (not= (:db/id left-or-parent) (block-parent-id block))
                container-id (or (get-new-container-id :insert {:sibling? sibling?})
                                 (:container-id config))
                config (assoc config :editor/edit-block-fn
                              (inserted-block-edit-fn block prev-block container-id))
                result (outliner-insert-block! config left-or-parent prev-block {:sibling? sibling?
                                                                                 :ordered-list? false
                                                                                 :keep-uuid? true})]
            [result sibling? prev-block])))))

;; This used to be a list of file attributes. Unclear if remaining ones should be removed
(def retract-attributes
  #{:block/tags :block/alias :block/properties :block/warning})

(defn- current-block-with-title
  [block title]
  (assoc block :block/title title :block/raw-title title))

(defn insert-new-block-aux!
  "Split the edited block at the selection and insert the remainder.
  With `:preserve-current-block?`, keep its title and insert `value` unchanged."
  [config
   {:block/keys [uuid]
    :as block}
   value]
  (or (skip-insert-for-url-property-value! config block)
      (let [repo (state/get-current-repo)
            block-self? (block-self-alone-when-insert? config uuid)
            input (gdom/getElement (state/get-edit-input-id))
            selection-start (util/get-selection-start input)
            selection-end (util/get-selection-end input)]
        (p/let [worker-result (when-let [block-id (:db/id block)]
                                (db-async/<get-block-with-children
                                 repo block-id {:children? true}))]
          (let [block (block-with-worker-children block worker-result)
                [fst-block-text snd-block-text] (if (:preserve-current-block? config)
                                                 [(:block/title block) value]
                                                 (compute-fst-snd-block-text value selection-start selection-end))
                current-block (current-block-with-title block fst-block-text)
                current-block (apply dissoc current-block retract-attributes)
                new-m {:block/uuid (ldb/new-block-id)
                       :block/title snd-block-text}
                next-block (-> (merge (select-keys block [:block/parent :block/format :block/page])
                                      new-m)
                               (wrap-parse-block))
                sibling? (or (get-in block [:block/link :block/collapsed?]) (when block-self? false))
                container-id (or (get-new-container-id :insert {:sibling? sibling?})
                                 (:container-id config))
                config (assoc config :editor/edit-block-fn
                              (inserted-block-edit-fn current-block next-block container-id))
                result (outliner-insert-block! config current-block next-block {:sibling? sibling?
                                                                                :keep-uuid? true})]
            [result sibling? next-block])))))

(defn clear-when-saved!
  []
  (commands/restore-state))

(defn get-state
  []
  (let [[{:keys [on-hide block block-id format sidebar?] block-parent-dom-id :block-parent-id} id config] (state/get-editor-args)
        node (gdom/getElement id)]
    (when node
      (let [value (gobj/get node "value")
            pos (util/get-selection-start node)]
        {:config config
         :on-hide on-hide
         :sidebar? sidebar?
         :format format
         :id id
         :block block
         :block-id block-id
         :block-parent-id block-parent-dom-id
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
    (if-not (dom/has-class? parent "blocks-list-wrap")
      (some-> (.-previousSibling parent)
              (dom/sel1 ".ls-block"))
      (.-previousSibling node))))

(defn- get-node-next-sibling
  [node]
  (let [parent (gobj/get node "parentNode")]
    (if-not (dom/has-class? parent "blocks-list-wrap")
      (some-> (.-nextSibling parent)
              (dom/sel1 ".ls-block"))
      (.-nextSibling node))))

(defn- expand-collapsed-indent-target!
  "Indenting under a collapsed block expands it in the db, but the
  `:ui/collapsed-blocks` override written when collapsing it takes precedence
  and would keep hiding the indented blocks, unmounting the editor. Clear the
  override on the new parent in every view that renders `block`."
  [block]
  (doseq [node (util/get-blocks-by-id (:block/uuid block))
          :when (dom/has-class? node "ls-block")
          :let [target (get-node-prev-sibling node)
                target-id (some-> target (dom/attr "blockid") uuid)
                container-id (some-> target get-node-container-id)]
          :when (and target-id
                     container-id
                     (true? (state/get-block-collapsed target-id container-id)))]
    (state/set-collapsed-block! target-id false container-id)))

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
  ([state _right-sibling]
   (insert-new-block! state nil nil))
  ([state block-value _right-sibling]
   (when (not config/publishing?)
     (when state
       (if (leaf-property-value-insert-blocked? (:config state) (:block state))
         (escape-editing)
         (let [pending-token (start-pending-new-block!)
               {:keys [block value config]} state
                 value (if (string? block-value) block-value value)
                 block-id (:block/uuid block)
                 block-self? (block-self-alone-when-insert? config block-id)
                 input (:node state)
                 selection-start (util/get-selection-start input)
                 selection-end (util/get-selection-end input)
                 [fst-block-text snd-block-text] (compute-fst-snd-block-text value selection-start selection-end)
                 insert-above? (and (string/blank? fst-block-text) (not (string/blank? snd-block-text)))
                 block' block
                 original-block (:original-block config)
                 block'' (or
                          (when original-block
                            (let [e block']
                              (if (and (worker-has-children? e)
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
                             insert-new-block-aux!)]
             (-> (p/let [insert-result (insert-fn config block'' value)
                         _ (first insert-result)]
                   (clear-when-saved!))
                 (p/catch (fn [error]
                            (settle-pending-new-block! pending-token)
                            (throw error)))
                 (p/finally (fn []
                              ;; the transaction is done: when its editor
                              ;; callback did not run (the route or graph
                              ;; changed), nothing else will end this Enter
                              (when-not @(:callback-started? pending-token)
                                (settle-pending-new-block! pending-token)))))))))))

(defn api-insert-new-block!
  [content {:keys [page block-uuid
                   sibling? before? start? end?
                   properties
                   custom-uuid replace-empty-target? edit-block? ordered-list? other-attrs
                   outliner-op skip-save-current-block?]
            :or {sibling? false
                 before? false
                 edit-block? true}
            :as config}]
  (when (or page block-uuid)
    (let [before? (if page false before?)
          sibling? (boolean sibling?)
          sibling? (if before? true (if page false sibling?))]
      (p/let [repo (state/get-current-repo)
              block (db-async/<get-block repo (or page block-uuid) {:children? false})]
        (when block
          (if (ldb/recycled? block)
            (notification/show! (t :storage.recycle/readonly) :warning)
            (p/let [left-or-parent (when before?
                                     (<left-sibling-or-parent repo block))
                    last-block (when (and (not sibling?) (not start?))
                                 (db-async/<get-block-sibling repo (:db/id block) :last-child))]
              (let [new-block (-> (select-keys block [:block/page])
                                  (assoc :block/title content))
                    new-block (assoc new-block :block/page
                                     (if page
                                       (:db/id block)
                                       (block-page-id new-block)))
                    new-block (-> new-block
                                  (wrap-parse-block)
                                  (assoc :block/uuid (or custom-uuid (ldb/new-block-id))))
                    new-block (merge new-block other-attrs)
                    block' block
                    [target-block sibling?] (cond
                                              before?
                                              (let [sibling? (if (= (block-parent-id block) (:db/id left-or-parent))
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
                                              nil)
                    edit-existing-block? (and edit-block?
                                              replace-empty-target?
                                              (string/blank? (:block/title last-block)))
                    config (cond-> config
                             (and edit-block? (not edit-existing-block?))
                             (assoc :editor/edit-block-fn
                                    (fn [_rows]
                                      (edit-block! new-block :max
                                                   {:save-code-editor? false}))))]
                (when target-block
                  (p/do!
                   (let [new-block' (if (seq properties)
                                      (into new-block properties)
                                      new-block)]
                     (outliner-insert-block! config target-block new-block'
                                             {:sibling? sibling?
                                              :keep-uuid? true
                                              :ordered-list? ordered-list?
                                              :replace-empty-target? replace-empty-target?
                                              :outliner-op outliner-op
                                              :skip-save-current-block? skip-save-current-block?}))
                   (when edit-existing-block?
                     (edit-block! last-block :max))
                   (when-let [id (:block/uuid new-block)]
                     (db-async/<get-block repo id {:children? false}))))))))))))

(defn get-selected-blocks
  []
  (distinct (seq (state/get-selection-blocks))))

(defn unwrap-block-results
  [results]
  (vec (keep :block results)))

(defn db-based-cycle-todo!
  [block]
  (let [status-value (:logseq.property/status block)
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
                                          next-status)))

(defn cycle-todos!
  []
  (when-let [blocks (seq (get-selected-blocks))]
    (let [ids (->> (distinct (map #(when-let [id (dom/attr % "blockid")]
                                     (uuid id)) blocks))
                   (remove nil?))]
      (p/let [results (db-async/<get-blocks (state/get-current-repo) ids {:children? false})]
        (ui-outliner-tx/transact!
         {:outliner-op :cycle-todos}
         (doseq [block (unwrap-block-results results)]
           (when block
             (db-based-cycle-todo! block))))))))

(defn cycle-todo!
  []
  #_:clj-kondo/ignore
  (when-not (state/get-editor-action)
    (if-let [blocks (seq (get-selected-blocks))]
      (cycle-todos!)
      (when-let [edit-block (state/get-edit-block)]
        ;; `edit-block` is a snapshot taken when edit mode started, so its
        ;; :logseq.property/status can be stale after an earlier toggle in
        ;; the same edit session (see db-test#1177). Re-fetch the block so
        ;; the status cycles from its current value instead of repeating
        ;; the same transition every time.
        (p/let [block (db-async/<get-block (state/get-current-repo) (:block/uuid edit-block)
                                           {:children? false})]
          (when block
            (ui-outliner-tx/transact!
             {:outliner-op :cycle-todos}
             (db-based-cycle-todo! block))))))))

(defn- blank-library-entry?
  [config block value]
  (and (:library? config)
       (string/blank? value)
       (string/blank? (:block/title block))
       (= "" (:block/name block))))

(defn delete-block-aux!
  ([block]
   (delete-block-aux! block nil))
  ([block edit-block-f]
   (when block
     (let [blocks (block-handler/get-top-level-blocks [block])
           [_ _ config] (state/get-editor-args)
           discard? (blank-library-entry? config block (:block/title block))]
       (ui-outliner-tx/transact!
        (cond-> (merge {:outliner-op :delete-blocks}
                       (block-handler/outliner-tx-meta block))
          edit-block-f
          (assoc :editor/edit-block-fn (fn [_rows] (edit-block-f))))
        (outliner-op/delete-blocks! blocks (if discard? {:discard-empty-library-page? true} {})))))))

(defn- previous-block-edit
  [block value container-id node]
  (if (:block/name block)
    {:prev-block block
     :new-value (:block/title block)
     :edit-block-f (if (entity/journal? block)
                     ;; Journal titles are read-only (date-derived) — focus them as a
                     ;; selection rather than opening the title editor. The title can
                     ;; be mounted multiple times (e.g. main pane + sidebar), so select
                     ;; the node adjacent to the deleted block.
                     #(when (and node (.-isConnected node))
                        (state/exit-editing-and-set-selected-blocks! [node]))
                     #(edit-block! block :max {:save-code-editor? false
                                               :save-current-block? false
                                               :skip-load? true}))}
    (let [original-content (if (= (:db/id block) (:db/id (state/get-edit-block)))
                             (state/get-edit-content)
                             (:block/title block))
          new-value (str original-content value)
          tail-len (count value)
          pos (max (if original-content
                     (gobj/get (utf8/encode original-content) "length")
                     0)
                   0)]
      {:prev-block block
       :new-content new-value
       :pos pos
       :edit-block-f #(edit-block! block pos {:custom-content new-value
                                              :tail-len tail-len
                                              :container-id container-id
                                              :save-code-editor? false
                                              :save-current-block? false
                                              :skip-load? true})})))

(defn- previous-block-node
  [block-container config]
  (if (:embed? config)
    (util/get-prev-block-non-collapsed
     block-container
     {:container (util/rec-get-blocks-container block-container)})
    (util/get-prev-block-non-collapsed-non-embed block-container)))

(defn- mounted-block
  [node]
  (when node
    (gobj/get node "__logseqBlock")))

(defn- move-to-prev-block
  [repo sibling-block value]
  (when (and repo sibling-block)
    (when-let [sibling-block-id (dom/attr sibling-block "blockid")]
      (p/let [block (or (mounted-block sibling-block)
                        (db-async/<get-block repo (uuid sibling-block-id) {:children? false}))]
        (when block
          (previous-block-edit block value
                               (some-> (dom/attr sibling-block "containerid")
                                       util/safe-parse-int)
                               sibling-block))))))

(defn- edit-previous-window-block-fn
  [sibling-block]
  (when-let [block-id (some-> (dom/attr sibling-block "blockid") uuid)]
    (let [container-id (some-> (dom/attr sibling-block "containerid")
                               util/safe-parse-int)
          mounted (mounted-block sibling-block)]
      (fn [rows]
        (when-let [block (or (some #(when (= block-id (:block/uuid %)) %) rows)
                             mounted)]
          (when-let [edit-block-f (:edit-block-f (previous-block-edit block "" container-id sibling-block))]
            (edit-block-f)))))))

(defn- loaded-block-edit
  [block value container-id]
  (when block
    (previous-block-edit block value container-id nil)))

(declare save-block!)

(defn- one-page-another-block
  [block1 block2]
  (and
   (not (every? entity/page? [block1 block2]))
   (or (entity/page? block1)
       (entity/page? block2))))

(defn- editor-block-preserved-on-empty-title-merge?
  [block]
  (or (ldb/asset? block)
      (comments-model/comments-area? block)))

(defn- block-ref-key
  [block-ref]
  (if (map? block-ref)
    (or (:db/id block-ref) (:block/uuid block-ref))
    block-ref))

(defn- mounted-left-sibling-or-parent
  [block previous-block]
  (let [parent-key (block-ref-key (:block/parent block))]
    (when (and parent-key previous-block
               (not= (block-ref-key block) (block-ref-key previous-block))
               (or (= parent-key (block-ref-key previous-block))
                   (= parent-key (block-ref-key (:block/parent previous-block)))))
      previous-block)))

(defn- <left-sibling-or-parent
  ([repo block]
   (<left-sibling-or-parent repo block nil))
  ([repo block previous-block]
   (or (mounted-left-sibling-or-parent block previous-block)
       (p/let [left (when-let [block-id (:db/id block)]
                      (db-async/<get-block-sibling repo block-id :left))]
         (or left (:block/parent block))))))

(defn- delete-block-with-previous!
  [{:keys [block current-block next-block prev-block new-content edit-block-f
           input-empty? delete-concat?]}]
  (let [concat-prev-block? (boolean (and prev-block new-content))]
    (cond
      (and prev-block (:block/name prev-block)
           (not= (:db/id prev-block) (block-parent-id block))
           (ldb/hidden? (:block/page block)))
      nil

      (and concat-prev-block?
           input-empty?
           (not (editor-block-preserved-on-empty-title-merge? prev-block))
           delete-concat?)
      (let [children (worker-children current-block)]
        (ui-outliner-tx/transact!
         (assoc (merge {:outliner-op :delete-blocks}
                       (block-handler/outliner-tx-meta current-block))
                :editor/edit-block-fn
                (fn [_rows]
                  (edit-block! next-block 0 {:save-code-editor? false
                                             :save-current-block? false
                                             :skip-load? true})))
         (when (seq children)
           (outliner-op/move-blocks!
            (remove #(= (:db/id %) (:db/id next-block)) children)
            next-block
            {:sibling? false}))
         (when (= (:db/id current-block) (block-parent-id next-block))
           (outliner-op/move-blocks! [next-block] current-block {:sibling? true}))
         (delete-block-aux! current-block)))

      (and concat-prev-block?
           (string/blank? (:block/title prev-block))
           (not= (:db/id prev-block) (block-parent-id block))
           (not (editor-block-preserved-on-empty-title-merge? prev-block))
           (not delete-concat?))
      (ui-outliner-tx/transact!
       (assoc (merge {:outliner-op :delete-blocks}
                     (block-handler/outliner-tx-meta prev-block))
              :editor/edit-block-fn
              (fn [_rows]
                (edit-block! (current-block-with-title current-block new-content)
                             0
                             {:save-code-editor? false
                              :save-current-block? false
                              :skip-load? true})))
       (when-not (= (block-parent-id block) (block-parent-id prev-block))
         (outliner-op/move-blocks! [block] prev-block {:sibling? true}))
       (delete-block-aux! prev-block))

      concat-prev-block?
      (let [preserve-prev-block? (editor-block-preserved-on-empty-title-merge? prev-block)
            delete-target (cond
                            delete-concat? next-block
                            (and preserve-prev-block? next-block
                                 (= (:db/id prev-block) (:db/id block))) next-block
                            :else block)
            children (worker-children delete-target)]
        (p/do!
         (mobile-util/mobile-focus-hidden-input)
         (ui-outliner-tx/transact!
          (cond-> (merge {:outliner-op :delete-blocks}
                         (block-handler/outliner-tx-meta delete-target))
            edit-block-f
            (assoc :editor/edit-block-fn (fn [_rows] (edit-block-f))))
          (when (seq children)
            (outliner-op/move-blocks! children prev-block {:sibling? false}))
          (delete-block-aux! delete-target)
          (save-block-aux! prev-block
                           new-content
                           (cond-> {}
                             preserve-prev-block?
                             (assoc :retract-attributes? false))))))

      :else
      (delete-block-aux! block edit-block-f))))

(defonce ^:private *pending-editor-move
  ;; The running ArrowUp/ArrowDown move into another block (move-cross-boundary-up-down),
  ;; until the editor is on that block. It first saves the block it leaves and loads the
  ;; one it enters, two worker round trips (a second or more on a busy worker); until
  ;; then the editor is still on the block it leaves.
  (atom nil))

(defn- track-editor-move!
  "Registers the move that `p` finishes as running; returns `p`."
  [p]
  (let [;; settles when the move is done or failed, never rejects
        settled (-> (p/resolved p) (p/catch (constantly nil)))]
    (reset! *pending-editor-move settled)
    (p/then settled (fn [_]
                      (when (identical? @*pending-editor-move settled)
                        (reset! *pending-editor-move nil))))
    p))

(defn- after-pending-editor-move
  "Runs `f` once the running ArrowUp/ArrowDown move, if any, has put the editor on
  the block it moves to: a Delete or Backspace pressed right after ArrowUp joins the
  block the user moved to, not the one being left (Delete at the end of the last
  block did nothing, and the move then landed)."
  [f]
  (if-let [pending @*pending-editor-move]
    (p/then pending (fn [_] (f)))
    (f)))

(defonce ^:private *pending-block-delete
  ;; The running delete-block-inner! (Backspace at the start of a block,
  ;; Delete at its end), until it has moved the editor to the joined block.
  ;; Until then the edit state names the deleted block.
  (atom nil))

(defn <pending-block-delete
  "Settles when the running Backspace or Delete join, if any, has moved the
  editor."
  []
  (or @*pending-block-delete (p/resolved nil)))

(declare delete-block-inner-aux!)

(defn- track-block-delete!
  "Registers the join that `p` (a promise or value) finishes as running, so
  moves wait for it; returns `p`. A join tracked from its keydown registers
  again in delete-block-inner!; a move then waits for whichever is newest,
  and the outer one settles last."
  [p]
  (let [;; settles when the join is done or failed, never rejects
        settled (-> (p/resolved p) (p/catch (constantly nil)))]
    (reset! *pending-block-delete settled)
    (p/then settled (fn [_]
                      (when (identical? @*pending-block-delete settled)
                        (reset! *pending-block-delete nil))))
    p))

(defn delete-block-inner!
  [repo editor-state]
  (track-block-delete! (delete-block-inner-aux! repo editor-state)))

(defn- delete-block-inner-aux!
  [repo {:keys [block block-id value config block-container current-block next-block delete-concat?]}]
  (when (and block-id
             (not (comments-model/protected-comment-block? (or current-block block)))
             (not (and delete-concat?
                       (comments-model/protected-comment-block? next-block)))
             (not (one-page-another-block current-block next-block)))
    (let [input-empty? (string/blank? (state/get-edit-content))
          loaded-block (if delete-concat?
                         current-block
                         nil)]
      (p/let [loaded-previous-edit (loaded-block-edit loaded-block value (:container-id config))
              editor-block (or current-block block)
              persisted-source (when-not delete-concat?
                                 (p/let [result (db-async/<get-block-with-children
                                                          repo block-id {:children? true})]
                                   (worker-block-with-children result)))
              source-block (if delete-concat?
                             next-block
                             (if persisted-source
                               (merge persisted-source
                                      (dissoc editor-block
                                              :children
                                              :block/children
                                              :block.temp/has-children?))
                               editor-block))]
        (when (:block/parent source-block)
          (let [current-block (or current-block source-block)
                sibling-or-parent-node (previous-block-node block-container config)]
            (p/let [{:keys [prev-block new-content edit-block-f]}
                    (or loaded-previous-edit
                        (move-to-prev-block repo sibling-or-parent-node value))]
              (when (boundary-merge-allowed? source-block prev-block)
                (delete-block-with-previous!
                 {:block source-block
                  :current-block current-block
                  :next-block next-block
                  :prev-block prev-block
                  :new-content new-content
                  :edit-block-f edit-block-f
                  :input-empty? input-empty?
                  :delete-concat? delete-concat?})))))))))

(defn move-blocks!
  [blocks target opts]
  (when (comments-model/move-allowed? blocks target opts)
    (if (or (some ldb/recycled? blocks)
            (ldb/recycled? target))
      (notification/show! (t :storage.recycle/readonly) :warning)
      (ui-outliner-tx/transact!
       (merge {:outliner-op :move-blocks}
              (block-handler/outliner-tx-meta (first blocks)))
       (outliner-op/move-blocks! blocks target opts)))))

(defn move-selected-blocks
  [e]
  (util/stop e)
  (let [block-ids (seq (state/get-selection-block-ids))
        edit-block (when-not block-ids
                     (state/get-edit-block))]
    (if (or block-ids edit-block)
      (p/let [loaded-blocks (if edit-block
                              [edit-block]
                              (p/let [results (db-async/<get-blocks
                                               (state/get-current-repo)
                                               block-ids
                                               {:children? false})]
                                (unwrap-block-results results)))
              blocks (vec (block-handler/get-top-level-blocks loaded-blocks))]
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
  "Deletes the selected rows `dom-blocks`, whose block uuids are `block-uuids`
  in selection order. The worker resolves the selection in the op (top-level
  blocks, recycle roots, journal pages on mobile), so nothing is read first.
  The editor moves to the row above the first selected row when the op is
  sent; the rows themselves leave when the worker's delta arrives. `opts`
  (e.g. `:cut?`) go to the worker's delete."
  [_repo block-uuids dom-blocks mobile-action-bar? & [opts]]
  (when (seq block-uuids)
    (let [block-parent (first dom-blocks)
          sibling-block (when block-parent
                          (util/get-prev-block-non-collapsed-non-embed block-parent))
          mobile? (util/capacitor?)
          edit-block-fn (when (and sibling-block (not mobile?))
                          (edit-previous-window-block-fn sibling-block))
          selection (cond-> {:original-ids (block-handler/dom-original-block-ids block-uuids)}
                      mobile?
                      (assoc :delete-journals? true))]
      (ui-outliner-tx/transact!
       (cond-> {:outliner-op :delete-blocks
                :mobile-action-bar? mobile-action-bar?}
         edit-block-fn
         (assoc :editor/edit-block-fn edit-block-fn
                :editor/edit-block-on-send? true))
       (outliner-op/delete-blocks! block-uuids (assoc opts :selection selection))))))

(defn copy-block-ref!
  ([block-id]
   (copy-block-ref! block-id #(str %)))
  ([block-id tap-clipboard]
   (p/do!
    (save-current-block!)
    (util/copy-to-clipboard! (tap-clipboard block-id)))))

(defn select-block!
  [block-uuid]
  (block-handler/select-block! block-uuid))

(defn- compose-copied-blocks-contents
  [repo block-ids & {:as opts}]
  (p/let [blocks (db-async/<get-block-summaries repo block-ids)]
    (if-not (seq blocks)
      [[] "" []]
      (let [top-level-blocks (block-handler/get-top-level-blocks blocks)
            top-level-block-uuids (map :block/uuid top-level-blocks)]
        (p/let [content (export-text/export-blocks-as-markdown
                         repo
                         top-level-block-uuids
                         (merge (dissoc opts :quick-copy?)
                                {:indent-style (state/get-export-block-text-indent-style)
                                 :remove-options (set (state/get-export-block-text-remove-options))}))]
          [top-level-block-uuids content blocks])))))

(defn- copy-cached-selection-text!
  [block-uuids]
  (let [blocks (mapv #(let [snapshot (db-subs/block-snapshot %)]
                        (when (= :ready (:status snapshot))
                          (:value snapshot)))
                     block-uuids)]
    (when (every? some? blocks)
      (let [content (->> (block-handler/get-top-level-blocks blocks)
                         (keep :block/title)
                         (remove string/blank?)
                         (string/join "\n"))]
        (when-not (string/blank? content)
          (util/copy-to-clipboard! content))))))

(defn- <sorted-block-and-children
  [repo block & {:as opts}]
  (when-let [block-uuid (:block/uuid block)]
    (p/let [result (db-async/<get-block-with-children repo block-uuid opts)]
      (let [root (:block result)
            children (:children result)]
        (cond
          ;; Deleted after the selection was read (Backspace or a cut right
          ;; after Control+c): a nil root would reach the clipboard as an
          ;; untitled block without a uuid.
          (nil? root)
          nil

          (entity/page? root)
          children

          :else
          (cons root children))))))

(defn- <get-all-blocks-by-ids
  [repo ids]
  (p/let [loaded-blocks (db-async/<get-blocks repo ids {:children? false})]
    (let [loaded-blocks (unwrap-block-results loaded-blocks)
          blocks-by-uuid (zipmap (map :block/uuid loaded-blocks) loaded-blocks)]
      (p/loop [ids ids
               result []
               seen #{}]
        (if (seq ids)
          (let [block-id (first ids)]
            (if (contains? seen block-id)
              (p/recur (rest ids) result seen)
              (p/let [blocks (<sorted-block-and-children
                              repo
                              (get blocks-by-uuid block-id)
                              {:all? true
                               :include-collapsed-children? true
                               :include-property-block? true
                               :render-data? nil})]
                (p/recur (rest ids)
                         (into result blocks)
                         (into seen (keep :block/uuid) blocks)))))
          result)))))

(def ^:private copied-block-derived-attrs
  #{:block/alias-source-page-class?
    :block/alias-source-page-id
    :block/alias-source-page-uuid
    :block/comment-threads
    :block/link-id
    :block/page-id
    :block/page-name
    :block/page-uuid
    :block/parent-id
    :block/parent-uuid
    :block/raw-title
    :logseq.property/description-title
    :logseq.property/query-block?
    :logseq.property/query-id
    :logseq.property.recycle/original-page-title
    :logseq.property/view-for-id
    :logseq.property/views
    :logseq.property.view/gallery-asset-property-ident
    :logseq.property.view/type-id
    :logseq.property.view/type-ident})

(defn- copied-block-canonical-attrs
  [block]
  (into {}
        (remove (fn [[attr]]
                  (or (contains? copied-block-derived-attrs attr)
                      (= "block.temp" (namespace attr)))))
        block))

(defn- blocks-for-clipboard
  [blocks]
  (mapv (fn [block]
          (let [b (copied-block-canonical-attrs block)]
            (-> (into {}
                      (map (fn [[k v]]
                             [k (cond
                                  (= :logseq.property/order-list-type k)
                                  (get-block-own-order-list-type b)

                                  (and (map? v) (:db/id v))
                                  [:block/uuid (:block/uuid v)]

                                  (and (coll? v) (every? #(and (map? %) (:db/id %)) v))
                                  (set (map (fn [i] [:block/uuid (:block/uuid i)]) v))

                                  :else
                                  v)]))
                      b)
                (assoc :db/id (:db/id b)))))
        blocks))

(defn- selection-copy-ids
  [selected-blocks selected-ids]
  (or (seq (keep (comp :block/uuid entity/as-block-map) selected-blocks))
      (seq selected-ids)
      (seq (state/get-selection-block-ids))))

(defn copy-selection-blocks
  [html? & {:keys [selected-blocks selected-ids op] :as opts}]
  (let [repo (state/get-current-repo)
        ids (selection-copy-ids selected-blocks selected-ids)
        block-op (or op :copy)]
    (when (seq ids)
      (copy-cached-selection-text! ids))
    (p/let [[top-level-block-uuids content blocks]
            (compose-copied-blocks-contents
             repo ids (assoc (dissoc opts :selected-blocks :selected-ids :op)
                             :quick-copy? true))]
      (when (seq blocks)
        (util/copy-to-clipboard! content)
        (p/let [copied-source-blocks (<get-all-blocks-by-ids repo top-level-block-uuids)
                html (export-html/export-blocks-as-html repo top-level-block-uuids nil)]
          (common-handler/copy-to-clipboard-without-id-property!
           repo content (when html? html) (blocks-for-clipboard copied-source-blocks) :op block-op)
          (state/set-block-op-type! block-op))
        ;; (notification/show! "Copied!" :success)
        ))))

(defn copy-block-refs
  []
  (when-let [selected-blocks (seq (get-selected-blocks))]
    (let [blocks (->> (distinct (map (fn [node]
                                        (when-let [id (util/selection-node-block-id node)]
                                          (let [level (dom/attr (util/unwrap-property-value-container node) "level")]
                                            {:id id
                                             :level (int level)})))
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
          block-ids (->> (distinct (keep util/selection-node-block-id blocks))
                         (remove nil?))]
      (p/let [results (db-async/<get-blocks repo block-ids {:children? false})
              blocks (unwrap-block-results results)
              page-id (block-page-id (first blocks))
              ;; filter out blocks not belong to page with 'page-id'
              blocks* (remove (fn [block] (some-> (block-page-id block) (not= page-id))) blocks)]
        (->> (block-handler/get-top-level-blocks blocks*)
             (map :block/uuid))))))

(defn cut-selection-blocks
  [copy? & {:keys [mobile-action-bar?]}]
  (let [selected-ids (state/get-selection-block-ids)
        selected-blocks (->> (get-selected-blocks)
                             (map util/unwrap-property-value-container)
                             (remove nil?)
                             (remove (fn [block] (or (= "true" (dom/attr block "data-query"))
                                                     (= "true" (dom/attr block "data-transclude")))))
                             distinct
                             seq)]
    (p/do!
     (when copy?
       (copy-selection-blocks true :selected-ids selected-ids :op :cut))
     (state/set-block-op-type! :cut)
     (when-let [blocks selected-blocks]
       ;; remove queries
       (let [dom-blocks (remove (fn [block] (= "true" (dom/attr block "data-query"))) blocks)]
         (when (seq dom-blocks)
           (let [repo (state/get-current-repo)
                 block-uuids (distinct (keep util/selection-node-block-id dom-blocks))]
             ;; Page nodes unlink without deleting their content.
             ;; Asset-containing cuts preserve the subtree and its incoming references.
             ;; Not awaited: the selection ends when the op is sent, and
             ;; the next key belongs to the editor that moved with it.
             (p/catch (p/do! (delete-blocks! repo block-uuids dom-blocks mobile-action-bar?
                                             {:cut? copy?}))
                      (fn [error]
                        (log/error :editor/delete-selection-failed {:error error})))
             nil)))))))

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
    (p/let [page-entity (db-async/<get-block (state/get-current-repo) page {:children? false})]
      (if page-entity
        (route-handler/redirect-to-page! page)
        (state/pub-event! [:page/create page])))))

(defn follow-link-under-cursor!
  []
  (when-let [page (get-nearest-page-or-url)]
    (when-not (string/blank? page)
      (p/do!
       (state/clear-editor-action!)
       (save-current-block!)
       (if (re-find url-regex page)
         (js/window.open page)
         (<follow-page-link! page))))))

(defn- sidebar-link-lookup-ref
  [page-name]
  (if (util/uuid-string? page-name)
    [:block/uuid (uuid page-name)]
    [:block/name page-name]))

(defn open-link-in-sidebar!
  []
  (when-let [page (get-nearest-page)]
    (let [page-name (string/lower-case page)
          block? (util/uuid-string? page-name)
          repo (state/get-current-repo)]
      (p/let [page (state/<invoke-db-worker :thread-api/pull
                                            repo
                                            [:db/id]
                                            (sidebar-link-lookup-ref page-name))]
        (when-let [db-id (:db/id page)]
          (state/sidebar-add-block! repo db-id (if block? :block :page)))))))

;; FIXME: shortcut `mod+.` doesn't work on Web (Chrome)
(defn zoom-in! []
  (if (state/editing?)
    (when-let [id (:block/uuid (state/get-edit-block))]
      (state/clear-editor-action!)
      (state/set-editing-block-id! [:unknown-container id])
      (p/do!
       (save-current-block!)
       (route-handler/redirect-to-page! id)))
    (js/window.history.forward)))

(defn zoom-out!
  []
  (if (state/editing?)
    (let [repo (state/get-current-repo)
          page (state/get-current-page)
          block-id (and (string? page) (parse-uuid page))]
      (state/clear-editor-action!)
      (let [saved (save-current-block!)]
        (p/let [_ saved]
          (when block-id
            (state/set-editing-block-id! [:unknown-container (:block/uuid (state/get-edit-block))])
            (p/let [block (db-async/<get-block repo block-id {:children? false})
                    block-parents (db-async/<get-block-parents repo (:db/id block) 1)
                    block-parent (first block-parents)]
              (if-let [id (and
                           (nil? (:block/name block-parent))
                           (:block/uuid block-parent))]
                (route-handler/redirect-to-page! id)
                (when-let [page-id (get-in block [:block/page :db/id])]
                  (p/let [page (db-async/<get-block repo page-id {:children? false})]
                    (when-let [page-uuid (:block/uuid page)]
                      (route-handler/redirect-to-page! page-uuid))))))))))
    (js/window.history.back)))

(defn cut-block!
  [block-id]
  (let [repo (state/get-current-repo)]
    (p/let [block (db-async/<get-block repo block-id {:children? false})]
      (when block
        ;; TODO: support org mode
        (p/let [[_top-level-block-uuids md-content] (compose-copied-blocks-contents repo [block-id])
                html (export-html/export-blocks-as-html repo [block-id] nil)
                copied-source-blocks (<get-all-blocks-by-ids repo [block-id])]
          (common-handler/copy-to-clipboard-without-id-property!
           repo md-content html (blocks-for-clipboard copied-source-blocks) :op :cut)
          (state/set-block-op-type! :cut)
          (delete-block-aux! block))))))

(defn- selection-node-block-id
  [node]
  (or (util/selection-node-block-id node)
      (let [id (cond
                 (string? node)
                 (some-> node
                         (string/replace #"^ls-block-" ""))

                 (some-> node .-getAttribute)
                 (some-> node (dom/attr "id") (string/replace #"^ls-block-" "")))]
        (when (and (string? id)
                   (util/uuid-string? id))
          (uuid id)))))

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
     :block-ids (:block-ids range)
     :blocks (mapv selection-node-for-block-id (:block-ids range))}))

(defn highlight-selection-area!
  [end-block-id block-dom-element & {:keys [append? block-ids]}]
  (when-let [start-node (state/get-selection-start-block-or-first)]
    (let [end-block-node block-dom-element
          select-direction (state/get-selection-direction)
          selected-blocks (state/get-unsorted-selection-blocks)
          block-id-set (set block-ids)
          boundary-id (some block-id-set
                            (reverse (keep selection-node-block-id selected-blocks)))
          appended-selection (when (and append? boundary-id)
                               (selection-blocks-by-block-ids
                                block-ids
                                (selection-node-for-block-id boundary-id)
                                end-block-node))
          selection (selection-blocks-by-block-ids block-ids start-node end-block-node)
          last-node (last selected-blocks)
          latest-visible-block (or last-node start-node)
          latest-block-id (when latest-visible-block (.-id latest-visible-block))]
      (cond
        selection
        (state/exit-editing-and-set-selected-blocks! (:blocks selection) (:direction selection))

        appended-selection
        (let [{:keys [block-ids direction]} appended-selection
              selected-block-ids (keep selection-node-block-id selected-blocks)
              block-ids (block-selection/unselected-block-ids selected-block-ids
                                                              (rest block-ids))]
          (state/clear-edit!)
          (when (seq block-ids)
            (state/conj-selection-block! (mapv selection-node-for-block-id block-ids)
                                         (or select-direction direction))))

        (and start-node end-block-node)
        (let [blocks (util/get-nodes-between-two-nodes start-node end-block-node "ls-block")
              direction (util/get-direction-between-two-nodes start-node end-block-node "ls-block")
              blocks (if (= direction :up) (reverse blocks) blocks)]
          (state/exit-editing-and-set-selected-blocks! blocks direction))

        latest-visible-block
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
            (state/exit-editing-and-set-selected-blocks! blocks direction)))))))

(defonce *action-bar-timeout (atom nil))

(declare navigable-sibling-block)

(defn popup-exists?
  [id]
  (some->> (shui-popup/get-popups)
           (some #(some-> % (:id) (str) (string/includes? (str id))))))

(defn dialog-exists?
  [id]
  (shui-dialog/get-dialog id))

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

(defn- still-editing?
  "Whether the editor open now is `input-id`, the one an exit started from.
  An exit saves the block first, and the save waits for the worker: a click
  meanwhile opens another block's editor, which the exit must leave open."
  [input-id]
  (or (nil? input-id) (= input-id (state/get-edit-input-id))))

(defn- select-block-up-down
  [direction]
  (cond
    ;; when editing, quit editing and select current block
    (state/editing?)
    (when-let [element (state/get-editor-block-container)]
      (when element
        (let [input-id (state/get-edit-input-id)]
          (p/do!
           (save-current-block!)
           (when (still-editing? input-id)
             (util/scroll-to-block element)
             (state/exit-editing-and-set-selected-blocks! [element]))))))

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
  (show-action-bar! {:delay 200})
  nil)

(declare after-pending-move)

(defn on-select-block
  [direction]
  (fn [_event]
    (after-pending-move #(select-block-up-down direction))))

(defn save-block-aux!
  [block value opts]
  (let [entity block]
    (when (and (:db/id entity) (not (ldb/built-in? entity)))
      (let [value (string/trim value)]
        ;; FIXME: somehow frontend.components.editor's will-unmount event will loop forever
        ;; maybe we shouldn't save in "will-unmount" event?
        (save-block-if-changed! block value opts)))))

(defn save-block!
  ([repo block-or-uuid content]
   (save-block! repo block-or-uuid content {}))
  ([repo block-or-uuid content opts]
   (p/let [block (if (or (uuid? block-or-uuid)
                         (string? block-or-uuid))
                   (db-async/<get-block repo block-or-uuid {:children? false})
                   block-or-uuid)]
     (save-block!
      {:block block :repo repo :opts opts}
      content)))
  ([{:keys [block repo opts] :as _state} value]
   (let [repo (or repo (state/get-current-repo))]
     (when (and repo (:db/id block))
       (save-block-aux! block value opts)))))

(defonce *auto-save-timeout (atom nil))
(defn- clear-block-auto-save-timeout!
  []
  (when @*auto-save-timeout
    (js/clearTimeout @*auto-save-timeout)))

(defn- editor-input-value
  [input-id]
  (when-let [elem (and input-id (gdom/getElement input-id))]
    (gobj/get elem "value")))

(defn- current-editor-value
  [input-id current-block edit-block]
  (if (= (:block/uuid current-block) (:block/uuid edit-block))
    (:block/title current-block)
    (editor-input-value input-id)))

(defn save-current-block!
  ([]
   (save-current-block! {}))
  ([{:keys [current-block flush-input?] :as opts}]
   (clear-block-auto-save-timeout!)
   ;; non English input method
   (when-not (or (state/editor-in-composition?)
                 (and (not flush-input?)
                      (state/get-editor-action)))
     (when (state/get-current-repo)
       (try
         (let [input-id (state/get-edit-input-id)
               block (state/get-edit-block)
               value (if flush-input?
                       (editor-input-value input-id)
                       (current-editor-value input-id current-block block))]
           (when value
             (save-block-aux! block value (dissoc opts :flush-input?))))
         (catch :default error
           (js/console.error error)
           (log/error :save-block-failed error)))))))

(defn save-current-block-before-navigate!
  "Closes any open editor popup so the raw textarea value is persisted,
   then exits editing."
  []
  (state/clear-editor-action!)
  (save-current-block!)
  (state/clear-edit!))

(def insert-command! editor-common-handler/insert-command!)


(defn- titled-class-alias
  [alias]
  (when (and (map? alias)
             (:db/id alias)
             (not (string/blank? (:block/title alias))))
    (cond-> {:db/id (:db/id alias)
             :block/title (:block/title alias)}
      (:block/uuid alias) (assoc :block/uuid (:block/uuid alias)))))

(defn- class-search-choice
  [class]
  (select-keys class [:db/id :db/ident :block/uuid :block/title :block/tags]))

(defn- class-alias-search-choice
  [class alias]
  (when-let [alias-summary (titled-class-alias alias)]
    (assoc (class-search-choice class) :alias alias-summary)))

(defn- class-search-text
  [class]
  (string/trim
   (str (:block/title class)
        " "
        (get-in class [:alias :block/title]))))

(defn classes-for-tag-completion
  [repo classes]
  (if (state/enable-flashcards? repo)
    classes
    (when classes
      (into [] (remove (comp #{:logseq.class/Card :logseq.class/Cards} :db/ident)) classes))))

(defn get-matched-classes
  "Return matched classes except the root tag.

  Alias titles are searchable, but the chosen item is always the source class
  so `#<alias>` tags the tag, not the alias page."
  [q]
  (let [repo (state/get-current-repo)
        editing-block (state/get-edit-block)
        non-page-block? (and editing-block (not (entity/page? editing-block)))]
    (p/let [all-classes (db-async/<get-all-classes repo {:except-root-class? true})
            private-classes (when non-page-block?
                              (db-async/<get-all-classes repo
                                                         {:except-root-class? true
                                                          :except-private-tags? false}))]
      (let [page-class (some #(when (= :logseq.class/Page (:db/ident %)) %) private-classes)
            all-classes (cond-> all-classes
                          (and non-page-block? page-class)
                          (conj page-class))
            choices (mapcat (fn [class]
                              (concat [(class-search-choice class)]
                                      (keep #(class-alias-search-choice class %)
                                            (:block/alias class))))
                            (classes-for-tag-completion repo all-classes))]
        (->> (search/fuzzy-search choices q {:extract-fn class-search-text
                                           :limit (count choices)})
             (common-util/distinct-by :db/id)
             (take 20))))))

(defn <get-matched-blocks
  "Return matched blocks, optionally including public built-ins"
  [q & [{:keys [page-ref? page-only? built-in?]}]]
  (p/let [block (state/get-edit-block)
          result (search/block-search (state/get-current-repo) q {:built-in? (boolean built-in?)
                                                                  :limit 20
                                                                  :search-limit 100
                                                                  :enable-snippet? false
                                                                  :include-breadcrumb? true
                                                                  :page-ref? page-ref?
                                                                  :page-only? page-only?})
          matched (remove (fn [b] (= (:block/uuid b) (:block/uuid block))) result)
          extract-fn #(str (:block/title %) " " (:nlp-original-title %))
          result' (-> (concat matched
                              (when page-ref?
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

(defn- update-command-matches!
  [input]
  ;; Delete can change the text after the caret without changing the query.
  (if (= commands/command-trigger (second (re-find #"(\S+)\s+$" (.-value input))))
    (state/clear-editor-action!)
    (let [command (get-last-command input)
          latest @commands/*latest-matched-command]
      ;; After a miss, backspacing to the last match must restore its results.
      (when-not (and (= command latest) @commands/*matched-commands)
        (if-let [matches (seq (get-matched-commands command))]
          (commands/set-matched-commands! command matches)
          (if (> (- (count command) (count latest)) 2)
            (state/clear-editor-action!)
            (reset! commands/*matched-commands nil)))))))

(defn auto-complete?
  []
  (or @*asset-uploading?
      (state/get-editor-action)))

(defn- focus-in-shui-popup?
  []
  (some-> js/document.activeElement
          (.closest ".ui__dropdown-menu-content, .ui__popover-content, .ui__context-menu-content")))

(defn- focus-in-shui-menu?
  "True when Tab should leave a menu instead of indenting. The selection
  action bar is a popover, so it is intentionally excluded."
  []
  (some-> js/document.activeElement
          (.closest ".ui__dropdown-menu-content, .ui__dropdown-menu-sub-content, .ui__context-menu-content, .ui__context-menu-sub-content")))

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
      (db-async/<get-block (state/get-current-repo) (parse-uuid page) {:children? false}))))

(defn- focused-root-block?
  [block root-block]
  (and block root-block
       (= (:db/id block) (:db/id root-block))))

(defn- outdent-past-focused-root?
  [block root-block]
  (= (block-parent-id block) (:db/id root-block)))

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

(defn- row-container-id
  [node]
  (some-> (util/rec-get-node node "blocks-container") get-node-container-id))

(defn- row-container-ids
  "block id -> the container its selected row is drawn in (a block can also
  be drawn in an embed or the sidebar)."
  [rows]
  (into {} (keep (fn [node]
                   (when-let [id (dom/attr node "blockid")]
                     [id (row-container-id node)])))
        rows))

(defn- row-in-container
  "Of `rows` (the rows drawn for block `id`), the one in the container the
  block was selected in, else the first."
  [id rows container-ids]
  (let [container-id (get container-ids id)]
    (or (when container-id
          (some #(when (= container-id (row-container-id %)) %) rows))
        (first rows))))

(defn- edit-row-container-id
  "The container of the row being edited (the editor's own row, not a copy of
  the block drawn first elsewhere)."
  []
  (some-> (state/get-edit-input-id) gdom/getElement row-container-id))

(defn- selection-container-id
  "The container the first of `blocks` was selected in."
  [container-ids blocks]
  (get container-ids (str (:block/uuid (first blocks)))))

(defn- move-scroll-context
  []
  [(state/get-current-repo) (state/get-route-match)])

(defn- moved-row
  "The row of block `block-id` in container `container-id`, else its first."
  [block-id container-id]
  (let [rows (util/get-blocks-by-id block-id)]
    (or (when container-id
          (some #(when (= container-id (row-container-id %)) %) rows))
        (first rows))))

(defn- reselect-moved-rows?
  "Select the moved rows only when each was found and the selection is still
  the one that was moved: a click or Escape during the move wins."
  [ids nodes selected-before selected-now]
  (and (= (count nodes) (count ids))
       (identical? selected-before selected-now)))

(defn- <move-up-down!
  [up?]
  (let [repo (state/get-current-repo)
        edit-block-id (:block/uuid (state/get-edit-block))
        start-context (move-scroll-context)
        ;; `container-id`: the view the block is moved in (it can also be
        ;; drawn in an embed, a query or the sidebar), from the row being
        ;; edited or selected
        move-nodes (fn [blocks container-id]
                     (let [blocks' (block-handler/get-top-level-blocks blocks)
                           block-id (str (:block/uuid (first blocks)))]
                       (p/let [result (ui-outliner-tx/transact!
                                       (merge {:outliner-op :move-blocks}
                                              (block-handler/outliner-tx-meta (first blocks')))
                                       (outliner-op/move-blocks-up-down! blocks' up?))]
                         ;; the moved row is drawn in its new place on the
                         ;; next frame; scroll that place into view, if the
                         ;; page and graph are still the ones moved in
                         (js/requestAnimationFrame
                          (fn []
                            (when (= start-context (move-scroll-context))
                              (when-let [block-node (moved-row block-id container-id)]
                                (.scrollIntoView block-node #js {:behavior "smooth" :block "nearest"})))))
                         result)))]
    (p/let [root-block (get-focused-root-block)]
      (if edit-block-id
        (p/let [block (db-async/<get-block repo edit-block-id {:children? false})]
          (let [blocks [(assoc block :block/title (state/get-edit-content))]
                blocks (filter #(block-eligible-for-move-up-down? % root-block) blocks)
                container-id (get-new-container-id (if up? :move-up :move-down) {})
                edit-container-id (edit-row-container-id)]
            (when (seq blocks)
              (p/do!
               (save-current-block!)
               (move-nodes blocks edit-container-id)
               (if container-id
                 (state/set-editing-block-id! [container-id edit-block-id])
                 (when-let [input (some-> (state/get-edit-input-id) gdom/getElement)]
                   (.focus input)
                   (util/scroll-editor-cursor input)))))))
        (let [ids (state/get-selection-block-ids)
              direction (state/get-selection-direction)
              selected-before (state/get-unsorted-selection-blocks)
              container-ids (row-container-ids selected-before)
              new-row #(row-in-container (str %) (util/get-blocks-by-id %) container-ids)]
          (when (seq ids)
            (p/let [results (db-async/<get-blocks repo ids {:children? false})
                    loaded-blocks (unwrap-block-results results)
                    blocks (filter #(block-eligible-for-move-up-down? % root-block) loaded-blocks)]
              (when (seq blocks)
                (p/do!
                 (move-nodes blocks (selection-container-id container-ids blocks))
                 ;; The transaction flushes its delta before settling, so moved
                 ;; rows can be resolved in their original view.
                 (let [nodes (keep new-row ids)
                       nodes (if (= direction :up) (reverse nodes) nodes)]
                   (when (reselect-moved-rows? ids nodes selected-before
                                             (state/get-unsorted-selection-blocks))
                     (state/set-selection-blocks! nodes direction))))))))))))

(defonce ^:private *move-up-down-tail (atom nil))

(defn move-up-down
  [up?]
  (fn [event]
    (util/stop event)
    (state/pub-event! [:editor/hide-action-bar])
    ;; An Enter, Backspace join or Delete join still running names the
    ;; block it split or deleted as the edited one; the move waits for it
    ;; and moves the block the editor lands in
    (let [previous (or @*move-up-down-tail (p/resolved nil))
          result (p/then previous (fn [_]
                                    (p/do (<pending-block-delete)
                                          (<pending-new-block)
                                          (<move-up-down! up?))))
          tail (p/catch result (constantly nil))]
      ;; Register the whole task before its first async read. Later shortcuts
      ;; wait for both the transaction and the selection update.
      (reset! *move-up-down-tail tail)
      (p/finally tail
                 (fn []
                   (when (identical? @*move-up-down-tail tail)
                     (reset! *move-up-down-tail nil))))
      result)))

(defn- after-pending-move
  "Runs `f` once a running Alt+Shift+Up/Down has reselected the moved rows,
  right away when none runs. Until then the selection holds the rows drawn
  before the move, which are no longer in the page, so a Shift+Up/Down or
  Up/Down read from them found no neighbour and did nothing."
  [f]
  (if-let [pending @*move-up-down-tail]
    (p/then pending (fn [_] (f)))
    (f)))

(defn get-selected-ordered-blocks
  []
  (let [repo (state/get-current-repo)
        ids (state/get-selection-block-ids)]
    (p/let [results (db-async/<get-blocks repo ids {:children? false})]
      (unwrap-block-results results))))

(defn on-tab
  "`direction` = :left | :right."
  [direction]
  (p/let [blocks (get-selected-ordered-blocks)
          root-block (get-focused-root-block)]
    (let [indent? (= direction :right)
          blocks (filter #(block-eligible-for-indent-outdent? % indent? root-block) blocks)]
      (when (seq blocks)
        (when indent?
          (expand-collapsed-indent-target! (first blocks)))
        (block-handler/indent-outdent-blocks! blocks indent? nil)))))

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
             (not (editor-autopair/wrapped-by? input page-ref/left-brackets page-ref/right-brackets))
             (not (editor-autopair/wrapped-by? input block-ref/left-parens block-ref/right-parens))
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

(defn- current-edit-block?
  [block]
  (= (:block/uuid block) (:block/uuid (state/get-edit-block))))

(declare handle-last-input)

(defn edit-box-on-change!
  [e block id]
  (when (current-edit-block? block)
    (let [value (util/evalue e)
          repo (state/get-current-repo)]
      (state/set-edit-content! id value false)
      (clear-block-auto-save-timeout!)
      (block-handler/mark-last-input-time! repo)
      (reset! *auto-save-timeout
              (js/setTimeout
               (fn []
                 (when (and (state/input-idle? repo :diff 450)
                          ;; don't auto-save block if it has tags
                            (not (re-find #"#\S+" value)))
                   ; don't auto-save for page's properties block
                   (save-current-block! {:skip-properties? true})))
               450))
      ;; Command / page-search triggers for the character just typed. This ran
      ;; in an effect of the editor box, which re-rendered on every keystroke.
      (if (state/get-state :editor/on-paste?)
        (state/set-state! :editor/on-paste? false)
        (handle-last-input e)))))

(defn- start-of-new-word?
  [input pos]
  (contains? #{" " "\t"} (get (.-value input) (- pos 2))))

(defn- org-directive-hashtag?
  "True when the `#` at or before `pos` starts an org keyword such as `#+BEGIN_NOTE`."
  [content pos]
  (boolean
   (when (and (string? content) (number? pos) (>= pos 2))
     (let [from-start (subs content 0 pos)
           hash-idx (string/last-index-of from-start commands/hashtag)]
       (and (number? hash-idx)
            (= "+" (util/nth-safe from-start (inc hash-idx))))))))

(defn org-directive-hashtag-query?
  "True when a hashtag-search query is an org keyword (`+BEGIN_NOTE`, `#+END_QUOTE`)."
  [q]
  (boolean
   (when (string? q)
     (re-find #"^#?\+[A-Za-z]" (string/trim q)))))

(defn handle-last-input [e]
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
      (and (= content number-list-prefix) (= last-input-char " ") input-id edit-block
           (not (own-order-number-list? (latest-renderer-block edit-block))))
      (do
        ;; Consume the marker before the worker round trip so subsequent input
        ;; is never cleared by the completed property transaction.
        (state/set-edit-content! input-id "" true 0)
        (make-block-as-own-order-list! edit-block))

      (and (not (:comment-editor? config))
           (= last-input-char commands/command-trigger)
           (or (re-find #"(?m)^/" (str (.-value input))) (start-of-new-word? input pos)))
      (do
        (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)})
        (commands/reinit-matched-commands!)
        (state/set-editor-show-commands!))

      (or (= last-input-char last-prev-input-char commands/hashtag)
          (and (= last-prev-input-char commands/hashtag)
               (= last-input-char " "))
          (org-directive-hashtag? content pos))
      (state/clear-editor-action!)

      ;; Open "Search page or New page" auto-complete
      (and (not (:comment-editor? config))
           (= last-input-char commands/hashtag)
           ;; `#+WORD` is org keyword syntax, not a hashtag
           (not= "+" (util/nth-safe content pos))
             ;; Only trigger at beginning of a line, before whitespace or after a reference
           (or (re-find #"(?m)^#" (str (.-value input)))
               (start-of-new-word? input pos)
               (= page-ref/right-brackets (common-util/safe-subs (str (.-value input)) (- pos 3) (dec pos)))))
      (do
        (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)})
        (state/set-editor-last-pos! pos)
        (state/set-editor-action! :page-search-hashtag))

      ;; Enter can select a command before the last character's keyup.
      (and (= :commands (state/get-editor-action))
           (not (util/native-event-is-composing? e)))
      (update-command-matches! input)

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
  [_repo block page _exclude-properties _format content-update-fn]
  (let [new-content
        (if content-update-fn
          (content-update-fn (:block/title block))
          (:block/title block))]
    (assoc block
           :block/page {:db/id [:block/uuid (:block/uuid page)]}
           :block/title new-content)))

(defn- edit-last-block-after-inserted!
  [result]
  (util/schedule
   (fn []
     (when-let [last-block (last (:blocks result))]
       (clear-when-saved!)
       ;; Unsaved edits were already flushed by the caller before the insert;
       ;; saving the stale buffer here would overwrite a replaced target's title.
       (edit-block! last-block :max {:save-current-block? false})))))

(defn- nested-blocks
  [blocks]
  (let [ids (set (map :db/id blocks))]
    (some? (some #(ids (block-parent-id %)) blocks))))

(defn paste-blocks
  "Given a vec of blocks, insert them into the target page.
   keep-uuid?: if true, keep the uuid provided in the block structure."
  [blocks {:keys [content-update-fn
                  exclude-properties
                  target-block
                  sibling?
                  keep-uuid?
                  cut?
                  revert-cut-txs
                  skip-empty-target?
                  ops-only?
                  ordered-list?
                  outliner-real-op]
           :or {exclude-properties []}
           :as opts}]
  (let [editing-block (when-let [editing-block (state/get-edit-block)]
                        (assoc editing-block :block/title (state/get-edit-content)))
        has-unsaved-edits (and editing-block
                               (not= (:block/title (state/get-edit-block))
                                     (state/get-edit-content)))
        target-block (or target-block editing-block)
        block target-block
        page (if (:block/name block) block
                 (when target-block (:block/page target-block)))
        empty-target? (if (true? skip-empty-target?) false
                          (string/blank? (:block/title target-block)))
        paste-nested-blocks? (nested-blocks blocks)
        target-block-has-children? (block-map-has-children? target-block)
        replace-empty-target? (and empty-target?
                                   (or (not target-block-has-children?)
                                       (and target-block-has-children? (= (count blocks) 1))))]
    (p/let [target-block' (if (and empty-target? target-block-has-children? paste-nested-blocks?)
                            (<left-sibling-or-parent (state/get-current-repo) target-block)
                            target-block)
            current-blocks (when cut?
                             (db-async/<get-blocks (state/get-current-repo)
                                                  (keep :block/uuid blocks) {:children? false}))]
      (let [existing-blocks (filter :block/uuid
                                   (if cut? (unwrap-block-results current-blocks) blocks))
            move-from-recycle? (and keep-uuid?
                                    (seq existing-blocks)
                                    (or (seq revert-cut-txs)
                                        (every? ldb/recycled? (block-handler/get-top-level-blocks existing-blocks))))
            sibling? (cond
                       (and paste-nested-blocks? empty-target?)
                       (= (block-parent-id target-block') (block-parent-id target-block))

                       (some? sibling?)
                       sibling?

                       target-block-has-children?
                       false

                       :else
                       true)
            transact-blocks! #(if move-from-recycle?
                                (ui-outliner-tx/transact!
                                 {:outliner-op :move-blocks
                                  :additional-tx revert-cut-txs
                                  :ui/page-id (:ui/page-id opts)}
                                 (when target-block'
                                   (let [top-level-blocks (block-handler/get-top-level-blocks existing-blocks)]
                                     (doseq [block top-level-blocks
                                             :when (ldb/recycled? block)]
                                       (outliner-op/restore-recycled! (:block/uuid block)))
                                     (outliner-op/move-blocks! top-level-blocks target-block'
                                                               {:sibling? sibling?
                                                                :outliner-op :paste}))))
                                (ui-outliner-tx/transact!
                                 {:outliner-op :insert-blocks
                                  :additional-tx revert-cut-txs
                                  :ui/page-id (:ui/page-id opts)}
                                 (when target-block'
                                   (let [format (get target-block' :block/format :markdown)
                                         repo (state/get-current-repo)
                                         blocks' (map (fn [block]
                                                        (paste-block-cleanup repo block page exclude-properties format content-update-fn))
                                                      blocks)]
                                     (outliner-op/insert-blocks! blocks' target-block' {:sibling? sibling?
                                                                                        :outliner-op :paste
                                                                                        :outliner-real-op outliner-real-op
                                                                                        :ordered-list? ordered-list?
                                                                                        :replace-empty-target? replace-empty-target?
                                                                                        :keep-uuid? keep-uuid?})))))]
        (if ops-only?
          (transact-blocks!)
          (p/let [_ (when has-unsaved-edits
                      (save-block-inner! editing-block (:block/title editing-block) {}))
                  result (transact-blocks!)]
            (state/set-block-op-type! nil)
            (when result
              (edit-last-block-after-inserted! result)
              result)))))))

(defn- block-tree->blocks
  "keep-uuid? - maintain the existing :uuid in tree vec"
  [tree-vec format keep-uuid? page-name]
  (->> (outliner-core/tree-vec-flatten tree-vec)
       (map (fn [block]
              (let [content (:content block)
                    content* (str (if (= :markdown format) "- " "* ") content)
                    ast (mldoc/->edn content* format)
                    blocks (->> (block/extract-blocks ast content* format {:page-name page-name})
                                ;; These refs came from parsing without a DB. Treating
                                ;; them as cached refs drops their new-page metadata.
                                (map #(wrap-parse-block (dissoc % :block/refs))))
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
  (let [page-id (or (block-page-id target-block)
                    (when (or (entity/page? target-block)
                              (:block/name target-block))
                      (or (:block/uuid target-block)
                          (:block/name target-block))))
        page-name (some-> (or (:block/page target-block)
                              (when (entity/page? target-block) target-block))
                          :block/name)
        blocks (block-tree->blocks tree-vec format keep-uuid? page-name)
        blocks (gp-block/with-parent-and-order page-id blocks)]

    ;; The tree is parsed text, so its :block/refs must be kept and resolved
    ;; against the db like pasted text, not dropped like a clipboard copy.
    (paste-blocks blocks (merge opts {:ops-only? true
                                      :outliner-real-op :insert-block-tree
                                      :ui/page-id page-id}))))

(defn insert-block-tree-after-target
  "`tree-vec`: a vector of blocks.
   A block element: {:content :properties :children [block-1, block-2, ...]}"
  [target-block-id sibling? tree-vec format keep-uuid?]
  (p/let [target-block (db-async/<get-block (state/get-current-repo) target-block-id {:children? false})]
    (insert-block-tree tree-vec format
                       {:target-block       target-block
                        :keep-uuid?         keep-uuid?
                        :skip-empty-target? true
                        :sibling?           sibling?})))

(defn insert-template!
  ([element-id db-id]
   (insert-template! element-id db-id {}))
  ([element-id db-id {:keys [target] :as opts}]
   (let [repo (state/get-current-repo)]
     (p/let [block (db-async/<get-block repo db-id {:children? false})]
       (when (:db/id block)
         (let [journal? (entity/journal? target)
               target (or target (state/get-edit-block))
               format (get block :block/format :markdown)]
           (when element-id
             (insert-command! element-id "" format {:end-pattern commands/command-trigger}))
           (try
             (p/let [result (ui-outliner-tx/transact!
                             {:outliner-op :apply-template
                              :created-from-journal-template? journal?}
                             (when-not (string/blank? (state/get-edit-content))
                               (save-current-block!))
                             (outliner-op/apply-template! (:block/uuid block) target opts))]
               (when result (edit-last-block-after-inserted! result)))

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
  [{:keys [id page]} block]
  (let [parent (:block/parent block)
        page-id (:db/id page)
        id (str id)]
    (and parent
         (or (= page-id (:db/id parent))
             (= id (str (:block/uuid parent)))
             (= (common-util/page-name-sanity-lc id) (:block/name parent))))))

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
    (let [{:keys [block config value]} state]
      (when block
        (cond
          (blank-library-entry? config block value)
          (escape-editing)

          (not (string/blank? value))
          (insert-new-block! state value nil)

          :else
          (let [repo (state/get-current-repo)
                top-level? (last-top-level-child? config block)
                ordered? (own-order-number-list? (latest-renderer-block block))]
            (if top-level?
              (if ordered?
                (remove-block-own-order-list-type! block)
                (insert-new-block! state value nil))
              (p/let [parent (when ordered?
                               (db-async/<get-block repo (block-parent-id block) {:children? false}))]
                (if (and ordered? (not (own-order-number-list? parent)))
                  (remove-block-own-order-list-type! block)
                  (p/let [right-sibling (when-let [block-id (:db/id block)]
                                          (db-async/<get-block-sibling repo block-id :right))]
                    (if right-sibling
                      (insert-new-block! state value right-sibling)
                      (indent-outdent false))))))))))))

(defn- inside-of-single-block
  "When we are in a single block wrapper, we should always insert a new line instead of new block"
  [el]
  (some? (dom/closest el ".single-block")))

(defn- inside-of-editor-block
  [el]
  (some? (dom/closest el ".block-editor")))

(defn keydown-new-block-handler [^js e]
  (let [target (when e (.-target e))
        state (cond-> (get-state)
                target
                (assoc :node target
                       :value (gobj/get target "value")
                       :pos (util/get-selection-start target)))]
    (when (and (not (auto-complete?))
               (or (nil? target)
                   (inside-of-editor-block target)))
      (if (pending-new-block?)
        (when e (.preventDefault e))
        (let [new-line? (or (state/doc-mode-enter-for-new-line?)
                            (inside-of-single-block (:node state)))]
          (cond
            (or (get-in state [:config :page-title?])
                (leaf-property-value-insert-blocked? (:config state) (:block state)))
            (do
              (when e (.preventDefault e))
              (escape-editing))

            new-line?
            (keydown-new-line)

            :else
            (do
              (when e (.preventDefault e))
              (keydown-new-block state))))))))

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
  (util/property-value-inner-block node))

(defn- property-value-container-node
  [node]
  (or (when (property-value-node? node)
        node)
      (some-> node (.closest ".property-value-container"))))

(defn- bottom-properties-row-node
  [node]
  (some-> node (.closest ".bottom-properties-row")))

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

(defn- bottom-properties-row-in-block
  "Find the bottom-properties row owned by this block, not a descendant child."
  [block-node]
  (when-let [block-id (node-attr block-node "blockid")]
    (some-> block-node
            (.querySelector (str "[data-bottom-properties-row=\"" block-id "\"]")))))

(defn- comment-item-node?
  [node]
  (= "true" (node-attr node "data-comment-item")))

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
  (boolean (gdom/contains parent child)))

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
              block {:block/uuid (cljs.core/uuid sibling-block-id)}]
          (edit-block! block 0 {:container-id container-id
                                :direction direction}))))))

(defn- stay-at-block-edge!
  "ArrowUp/Down with no block to move to: the cursor goes to the start or end of
  the block, or the block is selected when nothing is edited."
  [direction input current-block]
  (case direction
    :up (if input
          (cursor/move-cursor-to input 0)
          (when current-block
            (util/scroll-to-block current-block)
            (state/exit-editing-and-set-selected-blocks! [current-block])))
    :down (when input
            (cursor/move-cursor-to-end input))))

(defn move-cross-boundary-up-down
  [direction move-opts]
  (let [input (if (contains? move-opts :input)
                (:input move-opts)
                (state/get-input))
        active-element js/document.activeElement
        input-or-active-element (or input active-element)]
    (when input-or-active-element
      (let [repo (state/get-current-repo)
            f (case direction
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
          (let [value (state/get-edit-content)]
            (track-editor-move!
             (p/do!
             (when (and
                    uuid
                    (not (state/block-component-editing?))
                    (not= title (string/trim value)))
               ;; This save replaces the auto-save the last keystroke scheduled.
               ;; Left pending, that timer saves the same text again when this
               ;; save is refused (e.g. a duplicate page title) and the editor stays.
               (clear-block-auto-save-timeout!)
               (save-block! repo uuid value))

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
                       block {:block/uuid new-uuid}
                       edit! #(edit-block! block
                                           (or (:pos move-opts)
                                               (when input [direction (util/get-line-pos (.-value input) (util/get-selection-start input))])
                                               0)
                                           {:container-id container-id
                                            :direction direction})]
                   (if (util/rec-get-node sibling-block "ls-page-title")
                     ;; Journal titles are read-only (date-derived), as on click and on
                     ;; Backspace into them: select the title instead of editing it, or
                     ;; the edit is refused by the worker.
                     (p/let [page (db-async/<get-block repo new-uuid {:children? false})]
                       (if (entity/journal? page)
                         (state/exit-editing-and-set-selected-blocks! [sibling-block])
                         (edit!)))
                     (edit!))))))))
          (stay-at-block-edge! direction input current-block))))))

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
          (save-block! repo uuid value)))
      (let [sibling-block-id (node-attr sibling-block "blockid")]
        (cond
          sibling-block-id
          (let [container-id (some-> (node-attr sibling-block "containerid") js/parseInt)
                block {:block/uuid (cljs.core/uuid sibling-block-id)}]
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
        block (state/get-edit-block)
        property? (entity/property? block)]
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

(defn- delete-concat
  "Joins the block after `input`'s row into `current-block`. `input` and
  `editor-state` are the editor's at the keypress: the block lookups wait for
  the worker, and a click meanwhile moves the editor to another block, whose
  next block must not be joined into this one."
  [current-block ^js input editor-state]
  ;; tracked from the start, the block lookups included (see
  ;; delete-block-when-zero-pos!)
  (track-block-delete!
   (p/let [repo (state/get-current-repo)
          current-block-id (or (some-> input
                                       (util/rec-get-node "ls-block")
                                       (dom/attr "blockid")
                                       uuid)
                               (:block/uuid current-block))
          current-block-result (db-async/<get-block-with-children
                                repo
                                current-block-id
                                {:children? true})
          hydrated-current-block (worker-block-with-children current-block-result)
          collapsed? (util/collapsed? hydrated-current-block)
          next-node (when-not collapsed?
                      (util/get-next-block-non-collapsed
                       (util/rec-get-node input "ls-block")
                       {:exclude-property? true}))
          next-block (when-let [next-block-id (some-> (dom/attr next-node "blockid") uuid)]
                       (p/let [result (db-async/<get-block-with-children
                                              repo next-block-id {:children? true})]
                         (worker-block-with-children result)))]
    (cond
      collapsed?
      nil

      (nil? next-block)
      nil

      :else
      (let [repo (state/get-current-repo)
            editor-state (assoc editor-state
                                :block-id (:block/uuid next-block)
                                :value (:block/title next-block)
                                :block-container next-node
                                :current-block hydrated-current-block
                                :next-block next-block
                                :delete-concat? true)]
        (delete-block-inner! repo editor-state))))))

(defn keydown-delete-handler
  [_e]
  (when-let [^js input (state/get-input)]
    (let [current-pos (cursor/pos input)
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
              (delete-concat current-block input editor-state)))

          :else
          (delete-and-update
           input current-pos (util/safe-inc-current-pos-from-start (.-value input) current-pos)))))))

(defn delete-block-when-zero-pos!
  [^js e]
  (let [^js input (state/get-input)
        current-pos (cursor/pos input)]
    (when (zero? current-pos)
      (util/stop e)
      (let [repo (state/get-current-repo)
            block (state/get-edit-block)
            value (gobj/get input "value")
            editor-state (get-state)
            editor-config (:config editor-state)
            previous-block (some-> (previous-block-node (:block-container editor-state)
                                                        editor-config)
                                   mounted-block)
            custom-query? (:custom-query? editor-config)]
        ;; tracked from here: a move during the sibling lookup would still
        ;; see the block being joined as the edited block
        (track-block-delete!
         (p/let [left-or-parent (<left-sibling-or-parent repo block previous-block)]
          (let [top-block? (= (:db/id left-or-parent) (block-page-id block))
                single-block? (if e (inside-of-single-block (.-target e)) false)
                root-block? (= (:block.temp/container block) (str (:block/uuid block)))]
            (when (and (not (editor-block-preserved-on-empty-title-merge? block))
                       (not root-block?)
                       (not single-block?)
                       (not custom-query?))
              (cond
                (own-order-number-list? (latest-renderer-block block))
                (p/do!
                 (save-current-block!)
                 (remove-block-own-order-list-type! block))

                (not (and top-block?
                          (or (entity/journal? left-or-parent)
                              (not (string/blank? value)))))
                (delete-block-inner! repo editor-state))))))))))

(defn keydown-backspace-handler
  [cut? e]
  (let [^js input (state/get-input)
        element js/document.activeElement]
    (cond
      (pending-new-block?)
      (do
        (util/stop e)
        (backspace-pending-new-block!
         (pending-new-block-delete-on-backspace?
          (pending-new-block)
          (:block/uuid (state/get-edit-block))
          e)))

      (= input element)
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
            (set (keys editor-autopair/delete-map))
            deleted)
           (>= (count value) (inc current-pos))
           (= (util/nth-safe value current-pos)
              (get editor-autopair/delete-map deleted)))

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

      :else
      false)))

(defn- moved-block-edit-fn
  [block pos content container-id]
  (fn [rows]
    (let [block' (or (some #(when (= (:block/uuid block) (:block/uuid %)) %) rows)
                     block)]
      (edit-block! block' pos {:container-id container-id
                               :custom-content content
                               :save-code-editor? false
                               :save-current-block? false
                               :skip-load? true}))))

(defn indent-outdent
  [indent?]
  (let [{:keys [block pos value config]} (get-state)
        container-id (get-new-container-id (if indent? :indent :outdent) {})]
    (when block
      (p/let [root-block (get-focused-root-block)]
        (when (block-eligible-for-indent-outdent? block indent? root-block)
          (let [block (current-block-with-title block value)
                edit-block-fn (moved-block-edit-fn block pos value
                                                   (or container-id (:container-id config)))]
            (when indent?
              (expand-collapsed-indent-target! block))
            (block-handler/indent-outdent-blocks! [block] indent? save-current-block!
                                                  edit-block-fn)))))))

(defn keydown-tab-handler
  [direction]
  (fn [e]
    (when-not (focus-in-shui-menu?)
      (cond
        (pending-new-block?)
        (do
          (util/stop e)
          (queue-pending-new-block-tab! (not= :left direction)))

        (state/editing?)
        (when-not (state/get-editor-action)
          (util/stop e)
          (indent-outdent (not (= :left direction))))

        (state/selection?)
        (do
          (util/stop e)
          (state/pub-event! [:editor/hide-action-bar])
          (on-tab direction))))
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

(defn- last-backtick-runs
  [value]
  (let [pattern (js/RegExp. "`+" "g")]
    (loop [positions {}]
      (if-let [match (.exec pattern value)]
        (recur (assoc positions (count (aget match 0)) (.-index match)))
        positions))))

(defn- closing-display-math-dollar?
  "Check whether `pos` is on the second dollar of a display math closer."
  [value pos]
  (let [delimiters (js/RegExp. #"\\[\s\S]|`+|\$+" "g")
        ticks (js/RegExp. "`+" "g")
        last-backticks (delay (last-backtick-runs value))]
    (loop [from 0 code-width nil display-math? false]
      ;; Inside code, only a backtick run of the opening width can close it.
      (let [pattern (if code-width ticks delimiters)]
        (set! (.-lastIndex pattern) from)
        (when-let [match (.exec pattern value)]
          (let [token (aget match 0)
                start (.-index match)
                end (.-lastIndex pattern)
                width (count token)]
            (cond
              (> start pos) false
              code-width (recur end (when-not (= width code-width) code-width) false)
              (= "`" (.charAt token 0))
              (let [opens-code? (and (not display-math?) (< start (get @last-backticks width start)))]
                (recur end (when opens-code? width) display-math?))
              (= "$" (.charAt token 0))
              (if (< pos end)
                (and display-math? (= pos (inc start)))
                (recur end nil (case width
                                 1 display-math?
                                 2 (not display-math?)
                                 false)))
              :else (recur end nil display-math?))))))))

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
          hashtag? (or (editor-autopair/surround-by? input "#" " ")
                       (editor-autopair/surround-by? input "#" :end)
                       (= key "#"))]
      (when (or (not (state/get-state :editor/start-pos))
                (and key (string/starts-with? key "Arrow")))
        (state/set-state! :editor/start-pos pos))

      (cond
        (and (= :page-search (state/get-editor-action))
             (= key commands/hashtag))
        (do
          (util/stop e)
          (notification/show! (t :page.validation/name-no-hash) :warning))
        ;; Control/Meta chords type nothing: Control+z must reach the undo
        ;; shortcut, not become a "z" in the block the pending Enter makes
        (and (pending-new-block?) (not (or ctrlKey metaKey)))
        (do
          (when (= 1 (count (str key)))
            (append-pending-new-block-text! key))
          (util/stop e))

        (contains? #{"ArrowLeft" "ArrowRight"} key)
        (state/clear-editor-action!)

        (and (util/native-event-is-composing? e) ;; #3218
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
          ;; Between two dollars, distinguish an empty pair from a display closer.
          (if (and (= "$" (get-current-input-char input))
                   (or (not= "$" (util/nth-safe value (dec pos)))
                       (closing-display-math-dollar? value pos)))
            (cursor/move-cursor-to input (inc pos))
            (commands/simple-insert! input-id "$$" {:backward-pos 1})))

        (and (contains? (set/difference (set (keys editor-autopair/reversed-autopair-map))
                                        #{"`"})
                        key)
             (= (get-current-input-char input) key))
        (do
          (util/stop e)
          (cursor/move-cursor-forward input))

        (and (editor-autopair/autopair-when-selected key) (string/blank? (util/get-selected-text)))
        nil

        (some? (state/get-state :editor/action))
        nil

        (and (not (string/blank? (util/get-selected-text)))
             (contains? keycode/left-square-brackets-keys key))
        (do
          (editor-autopair/autopair input-id "[" format nil)
          (util/stop e))

        (and (not (string/blank? (util/get-selected-text)))
             (contains? keycode/left-paren-keys key))
        (do (util/stop e)
            (editor-autopair/autopair input-id "(" format nil))

          ;; If you type `xyz`, the last backtick should close the first and not add another autopair
          ;; If you type several backticks in a row, each one should autopair to accommodate multiline code (```)
        (-> (keys editor-autopair/autopair-map)
            set
            (disj "(")
            (contains? key)
            (or (editor-autopair/autopair-left-paren? input key)))
        (let [curr (get-current-input-char input)
              prev (util/nth-safe value (dec pos))]
          (util/stop e)
          (if (and (= key "`") (= "`" curr) (not= "`" prev))
            (cursor/move-cursor-forward input)
            (editor-autopair/autopair input-id key format nil)))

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
               (not (editor-autopair/wrapped-by? input page-ref/left-brackets page-ref/right-brackets)))
          (apply-bracket-trigger! input block-ref-edit [:editor/search-page])

          ;; When you type text inside square brackets
          (and (not non-enter-processed?)
               (not (contains? #{"ArrowDown" "ArrowLeft" "ArrowRight" "ArrowUp" "Escape"} k))
               (editor-autopair/wrapped-by? input page-ref/left-brackets page-ref/right-brackets))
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
            [_key-code k code is-processed?]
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
          ;; turn this block into a code block, but only when the released key
          ;; can produce backticks: "`" for normal typing, Space/Dead/Process/
          ;; Unidentified for dead-key and IME commits, where the released key
          ;; is not the inserted char. This avoids converting an existing block
          ;; that merely contains the text on an unrelated key release.
          (and (contains? #{"```" "``````"} value)
               (contains? #{"`" " " "Dead" "Process" "Unidentified"} k))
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

          (and (= :commands (state/get-editor-action)) (not= k commands/command-trigger))
          (update-command-matches! input)

          :else
          (default-case-for-keyup-handler input current-pos k code is-processed?))

        (close-autocomplete-if-outside input)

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

(defn- context-menu-popup?
  [popup]
  (let [class (some-> popup :content-props :class)]
    (and (string? class)
         (string/includes? class "ls-context-menu-content"))))

(defn- hide-block-context-popup!
  "Close the block context menu after cut/delete so it cannot act on a removed block."
  []
  (state/hide-custom-context-menu!)
  (doseq [{:keys [id] :as popup} (shui-popup/get-popups)]
    (when (context-menu-popup? popup)
      (shui/popup-hide! id))))

(defn- cut-blocks-and-clear-selections!
  [copy?]
  (when-not (:active? (state/get-state :ui/find-in-page))
    ;; Capture selection first; hiding the context menu also clears selection.
    (let [cut-p (cut-selection-blocks copy?)]
      (hide-block-context-popup!)
      (p/do! cut-p
             (clear-selection!)))))

(defn shortcut-copy-selection
  [e]
  (when e
    (util/stop e))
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
        (p/do!
         (save-current-block!)
         (util/copy-to-clipboard! (ref/->page-ref block-id)
                                  {:graph (state/get-current-repo)
                                   :blocks [{:block/uuid (:block/uuid current-block)}]
                                   :embed-block? true}))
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

      (and (state/editing?) (nil? (state/get-state :editor/code-block-context)))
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
  (when (and (state/editing?) (state/get-input))
    (util/stop e)
    (after-pending-editor-move #(keydown-delete-handler e))))

(defn editor-backspace
  [e]
  (when (state/editing?)
    (if @*pending-editor-move
      (do (util/stop e)
          ;; the native Backspace is stopped: its handler deletes on its own
          (after-pending-editor-move #(when (state/editing?) (keydown-backspace-handler false e))))
      (keydown-backspace-handler false e))))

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
                   (not (focus-in-shui-popup?)))
               (not (state/get-timestamp-block)))
      (util/stop e)
      (cond
        (state/editing?)
        (keydown-up-down-handler direction {})

        (state/selection?)
        (after-pending-move #(select-up-down direction))

        ;; if there is an edit-input-id set, we are probably still on editing mode,
        ;; that is not fully initialized
        (not (state/get-edit-input-id))
        (select-first-last direction)))
    nil))

(defn shortcut-select-up-down [direction]
  (fn [e]
    (util/stop e)
    (if (state/editing?)
      (let [input (state/get-input)
            selected-start (util/get-selection-start input)
            selected-end (util/get-selection-end input)
            [anchor cursor] (case (util/get-selection-direction input)
                              "backward" [selected-end selected-start]
                              [selected-start selected-end])
            cursor-rect (cursor/get-caret-pos input cursor)]
        (if (or (and (= direction :up) (cursor/textarea-cursor-rect-first-row? cursor-rect input))
                (and (= direction :down) (cursor/textarea-cursor-rect-last-row? cursor-rect input)))
          ;; if the move is to cross block boundary, select the whole block
          (select-block-up-down direction)
          ;; simulate text selection
          (cursor/select-up-down input direction anchor cursor-rect)))
      (after-pending-move #(select-block-up-down direction)))))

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
      (cond
        (some-> node (dom/has-class? "block-add-button"))
        (.click node)

        ;; Journal titles are read-only — opening them creates the page's first
        ;; block instead of editing the title.
        (and (entity/journal? (mounted-block node))
             (util/rec-get-node node "ls-page-title"))
        (do
          (util/stop e)
          (api-insert-new-block! "" {:page (:block/uuid (mounted-block node))}))

        :else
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

(defn db-collapsable?
  [block & _opts]
  (let [property-keys (or (seq (:block.temp/property-keys block))
                          (filter db-property/property? (keys block)))
        properties (->> property-keys
                        (remove db-property/db-attribute-properties)
                        (remove #{:logseq.property/created-by-ref
                                  :logseq.property/created-from-property})
                        (remove nil?))]
    (or (seq properties)
        (:logseq.property/query block))))

(defn- block-has-children?
  [block node]
  (or (worker-has-children? block)
      (= "true" (node-attr node "haschild"))
      (some? (some-> node (.querySelector "[data-has-children='true']")))))

(defn- block-node-for-id
  [block-id]
  (first (dom/sel (util/format "[blockid='%s']" block-id))))

(defn collapsable?
  ([block-id]
   (collapsable? block-id {}))
  ([block-id {:keys [block semantic? ignore-children? page-title?]
              :or {semantic? false
                   ignore-children? false}}]
   (when block-id
     (let [node (block-node-for-id block-id)
           title (or (:block/title block)
                     (node-attr node "data-block-title"))
           format (or (:block/format block)
                      (some-> (node-attr node "data-block-format") keyword)
                      :markdown)]
       (or (and (not ignore-children?)
                (block-has-children? block node))
           (db-collapsable? block {:page-title? page-title?})
           (= "true" (node-attr node "data-db-collapsable"))
           (and
            (:outliner/block-title-collapse-enabled? (state/get-config))
            (block-with-title? format title semantic?)))))))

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
  (p/let [repo (state/get-current-repo)
          today-page-title (when-not (or page (state/get-current-page))
                             (db-async/<get-today-journal-title repo))]
    (when-let [page (or page
                        (state/get-current-page)
                        today-page-title)]
      (p/let [target-id (or root-block
                            (when (util/uuid-string? page) (parse-uuid page))
                            page)
              result (db-async/<get-block-with-children repo target-id {:include-collapsed-children? true})
              entity (:block result)
              child-blocks (:children result)
              page? (entity/page? entity)
              blocks (if page? child-blocks (cons entity child-blocks))
              root-id (:block/uuid entity)
              root-block (when-not page? root-id)]
        (if incremental?
          (let [blocks (tree/blocks->vec-tree blocks root-id)]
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
               (filter (fn [b] (collapsable? (:block/uuid b) {:block b})))

               true
               (map (fn [x] (dissoc x :block/children))))
             (remove nil?)))

          (cond->> blocks
            collapse?
            (filter util/collapsed?)

            expanded?
            (filter (fn [b] (collapsable? (:block/uuid b) {:block b})))

            true
            (remove nil?)))))))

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
       (merge {:outliner-op :collapse-expand-blocks}
              (block-handler/outliner-tx-meta (state/get-edit-block)))
       (outliner-op/collapse-expand-blocks! block-ids value))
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
     (cond
       ;; Display-only expand (zoom/root load) must stay on the given container.
       ;; Falling back to the current editor container writes `:ui/collapsed-blocks`
       ;; onto the parent page, so the subtree stays open after navigate-back.
       skip-db-collpsing?
       (when container-id
         (state/set-collapsed-block! block-id false container-id))

       :else
       (state/set-collapsed-block! block-id false (or container-id (current-editor-container-id)))))))

(defn- blocks-at-shallowest-collapsed-level
  [blocks]
  (:blocks
   (reduce
    (fn [{:keys [level] :as result} block]
      (let [block-level (:block/level block)]
        (cond
          (not (and (pos-int? block-level)
                    (util/collapsed? block)))
          result

          (or (nil? level) (< block-level level))
          {:level block-level
           :blocks [block]}

          (= block-level level)
          (update result :blocks conj block)

          :else
          result)))
    {:level nil
     :blocks []}
    blocks)))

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
     (p/let [blocks-with-level (<all-blocks-with-level {})]
       (doseq [{:block/keys [uuid]}
               (blocks-at-shallowest-collapsed-level blocks-with-level)]
         (expand-block! uuid))))))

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
                      (filter (fn [b] (collapsable? (:block/uuid b) {:block b}))))]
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
             repo (state/get-current-repo)]
         (p/let [block (db-async/<get-block repo block-id {:children? false})]
           (if (:block/collapsed? block)
             (expand! e clear-selection?)
             (collapse! e clear-selection?)))))

     (state/selection?)
     (do
       (let [block-ids (distinct (keep util/selection-node-block-id (get-selected-blocks)))
             first-block-id (first block-ids)]
         (when first-block-id
           ;; If multiple blocks are selected, they may not have all the same collapsed state.
           ;; For simplicity, use the first block's state to decide whether to collapse/expand all.
           (p/let [first-block (db-async/<get-block (state/get-current-repo) first-block-id {:children? false})]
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
  (p/let [select-ids (get-selected-toplevel-block-uuids)
          result (p/all
                  (map #(<all-blocks-with-level {:incremental? false
                                                 :expanded? true
                                                 :root-block %})
                       select-ids))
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
            (map (fn [b] (or (:block/link b) b)))
            (mapcat (fn [b] (util/get-blocks-by-id (:block/uuid b))))
            state/exit-editing-and-set-selected-blocks!)))
   (state/set-state! :selection/selected-all? true)))

(defn- select-parent-page?
  "True when `parent` is a page. DB worker ref summaries omit the parent's own
  :block/parent, so page-ness cannot be inferred from a nested parent link."
  [parent]
  (boolean
   (or (:block/name parent)
       (entity/page? parent))))

(defn- select-parent-target
  "Next Mod+A expansion from a selected block's worker/file entity.
   Returns nil to stop, {:select-block uuid}, or {:select-all-page page}."
  [block current-page]
  (let [parent (:block/parent block)
        parent-uuid (or (:block/uuid parent) (:block/parent-uuid block))]
    (cond
      (= current-page (str (:block/uuid block)))
      nil

      (and parent-uuid (not (select-parent-page? parent)))
      {:select-block parent-uuid}

      (select-parent-page? parent)
      {:select-all-page (or (:block/name parent)
                            (some-> (:block/uuid parent) str))})))

(defn- select-parent-block-node
  "Parent row in the selected child's view. An embed or sidebar copy of the
   same uuid is ignored; if this view has no parent row, keep the selection."
  [selected-node parent-uuid]
  (when (and selected-node parent-uuid)
    (let [parent-id (str parent-uuid)
          visual (get-node-parent selected-node)
          container-id (row-container-id selected-node)
          rows (util/get-blocks-by-id parent-uuid)]
      (or (when (= parent-id (dom/attr visual "blockid"))
            visual)
          (when container-id
            (some #(when (= container-id (row-container-id %)) %) rows))))))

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
        (when-not (state/get-state :selection/selected-all?)
          (if-let [selected (first (state/get-selection-blocks))]
            (if-let [block-id (some-> selected (dom/attr "blockid") uuid)]
              (p/let [block (db-async/<get-block (state/get-current-repo) block-id)]
                (when block
                  (let [target (select-parent-target block (state/get-current-page))]
                    (cond
                      (:select-block target)
                      (when-let [parent-node (select-parent-block-node selected (:select-block target))]
                        (state/exit-editing-and-set-selected-blocks! [parent-node]))

                      (:select-all-page target)
                      (select-all-blocks! {:page (:select-all-page target)})))))
              (select-all-blocks! {}))
            (select-all-blocks! {})))))))

(defn escape-editing
  [& {:keys [select? save-block? editing-another-block?]
      :or {save-block? true}}]
  (let [input-id (state/get-edit-input-id)
        [_ _ config] (state/get-editor-args)
        block (state/get-edit-block)
        discard? (and save-block? (:library? config)
                      (not (state/editor-in-composition?))
                      (blank-library-entry? config block (or (editor-input-value input-id)
                                                             (state/get-edit-content))))]
    (p/do!
     (when save-block?
       (if discard?
         (delete-block-aux! block)
         (save-current-block!)))
     ;; a click during the save opened another editor: it stays open
     (when (still-editing? input-id)
       (if (and select? (not discard?))
         (when-let [node (some-> (state/get-input) (util/rec-get-node "ls-block"))]
           (state/exit-editing-and-set-selected-blocks! [node]))
         (when-not editing-another-block?
           (state/clear-edit!)))))))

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
    (p/let [ref-block (db-async/<get-block (state/get-current-repo) ref-id {:children? false})]
      (let [match (ref/->block-ref ref-id)
            block-ref-content (or (:block/title ref-block) "")
            content (string/replace-first (:block/title block) match
                                          block-ref-content)]
        (save-block! (state/get-current-repo)
                     (:block/uuid block)
                     content)))))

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
  (let [block block]
    (if (:bidirectional? config)
      (if (:ref-query-child? config)
        (and (not (:ignore-block-collapsed? config))
             (util/collapsed? block))
        true)
      (or
       (and (not (:ignore-block-collapsed? config))
            (util/collapsed? block))
       (and (util/mobile?) (:logseq.property/query block))
       (and (or (:list-view? config) (:ref? config))
            (worker-has-children? block)
            (integer? (:block-level config))
            (>= (:block-level config) (state/get-ref-open-blocks-level)))
       (:default-collapsed? config)
       (and (or (:view? config) (:popup? config))
            (or (entity/page? block)
                (:table-block-title? config)))
       ;; Nested pages stay collapsed on a parent page so their blocks do not
       ;; dump into the outline. Library is the page tree, so keep those expanded.
       ;; Node embeds render the target page via :original-block; keep those open.
       (and (entity/page? block)
            (not (:library? config))
            (not (:page-title? config))
            (not (:original-block config))
            (not (:embed? config)))))))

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
  (when-let [block (state/get-edit-block)]
    (p/do!
     (save-current-block!)
     (state/clear-edit!)
     (p/let [query-block (or (:logseq.property/query block)
                             (p/do!
                              (property-handler/set-block-property! (:db/id block) :logseq.property/query "")
                              (p/let [block' (db-async/<get-block (state/get-current-repo) (:db/id block) {:children? false})]
                                (:logseq.property/query block'))))
             current-query (:block/title block)]
       (p/do!
        (ui-outliner-tx/transact!
         {:outliner-op :save-block}
         (property-handler/set-block-property! (:db/id block) :block/tags :logseq.class/Query)
         (when query-block
           (save-block-inner! query-block current-query {}))
         (save-block-inner! block "" {})))))))
