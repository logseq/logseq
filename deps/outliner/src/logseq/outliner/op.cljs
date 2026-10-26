(ns logseq.outliner.op
  "Transact outliner ops"
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [logseq.common.defkeywords :refer [defkeywords]]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db :as ldb]
            [logseq.db.sqlite.export :as sqlite-export]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.template :as outliner-template]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.property :as outliner-property]
            [logseq.outliner.recycle :as outliner-recycle]
            [malli.core :as m]
            [logseq.outliner.op.construct :as op-construct]))

(defkeywords
  ::missing-parent-original {:doc "The linked-reference parent supplied to an outdent no longer exists."})

(def ^:private ^:large-vars/data-var op-schema
  [:multi {:dispatch first}
   ;; blocks
   [:save-block
    [:catn
     [:op :keyword]
     [:args [:tuple ::block ::option]]]]
   [:insert-blocks
    [:catn
     [:op :keyword]
     [:args [:tuple ::blocks ::block-id ::option]]]]
   [:apply-template
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-id ::block-id ::option]]]]
   [:delete-blocks
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids ::option]]]]
   [:move-blocks
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids ::block-id ::option]]]]
   [:move-blocks-up-down
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids :boolean]]]]
   [:indent-outdent-blocks
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids :boolean ::option]]]]
   [:collapse-expand-blocks
    [:catn
     [:op :keyword]
     [:args [:tuple ::blocks ::option]]]]

   ;; properties
   [:upsert-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::maybe-property-id ::schema ::option]]]]
   [:set-block-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-id ::property-id ::value]]]]
   [:remove-block-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-id ::property-id]]]]
   [:delete-property-value
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-id ::property-id ::value]]]]
   [:batch-delete-property-value
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids ::property-id ::value]]]]
   [:create-property-text-block
    [:catn
     [:op :keyword]
     [:args [:tuple ::maybe-block-id ::property-id ::value ::option]]]]
   [:collapse-expand-block-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-id ::property-id :boolean]]]]
   [:batch-set-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids ::property-id ::value ::option]]]]
   [:batch-remove-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::block-ids ::property-id]]]]
   [:class-add-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::class-id ::property-id]]]]
   [:class-remove-property
    [:catn
     [:op :keyword]
     [:args [:tuple ::class-id ::property-id]]]]
   [:upsert-closed-value
    [:catn
     [:op :keyword]
     [:args [:tuple ::property-id ::option]]]]
   [:delete-closed-value
    [:catn
     [:op :keyword]
     [:args [:tuple ::property-id ::block-id]]]]
   [:add-existing-values-to-closed-values
    [:catn
     [:op :keyword]
     [:args [:tuple ::property-id ::values]]]]

   [:batch-import-edn
    [:catn
     [:op :keyword]
     [:args [:tuple ::import-edn ::option]]]]

   ;; transact
   [:transact
    [:catn
     [:op :keyword]
     [:args [:tuple ::tx-data ::tx-meta]]]]

   ;; page ops
   [:create-page
    [:catn
     [:op :keyword]
     [:args [:tuple ::title ::option]]]]

   [:rename-page
    [:catn
     [:op :keyword]
     [:args [:tuple ::uuid ::title]]]]

   [:delete-page
    [:catn
     [:op :keyword]
     [:args [:tuple ::uuid ::option]]]]

   [:restore-recycled
    [:catn
     [:op :keyword]
     [:args [:tuple ::uuid]]]]

   [:recycle-delete-permanently
    [:catn
     [:op :keyword]
     [:args [:tuple ::uuid]]]]

   [:toggle-reaction
    [:catn
     [:op :keyword]
     [:args [:tuple ::uuid ::emoji-id ::maybe-uuid]]]]])

(def ^:private ops-schema
  [:schema {:registry {::block map?
                       ::schema map?
                       ::block-id uuid?
                       ::maybe-block-id [:maybe ::block-id]
                       ::block-ids [:sequential ::block-id]
                       ::class-id ::block-id
                       ::emoji-id string?
                       ::property-id qualified-keyword?
                       ::maybe-property-id [:maybe ::property-id]
                       ::maybe-uuid [:maybe :uuid]
                       ::value :any
                       ::values [:sequential ::value]
                       ::option [:maybe map?]
                       ::import-edn map?
                       ::blocks [:sequential ::block]
                       ::uuid uuid?
                       ::title string?
                       ::tx-data [:sequential :any]
                       ::tx-meta [:maybe map?]}}
   [:sequential op-schema]])

(def ^:private ops-validator (m/validator ops-schema))

(defn validate-ops!
  "Validates canonical operation shapes before any graph changes."
  [ops]
  (assert (ops-validator ops) ops))

(defn- reaction-user-id
  [reaction]
  (:db/id (:logseq.property/created-by-ref reaction)))

(defn- toggle-reaction!
  [conn target-uuid emoji-id user-uuid]
  (when-let [target (d/entity @conn [:block/uuid target-uuid])]
    (let [user-id (when user-uuid
                    (:db/id (d/entity @conn [:block/uuid user-uuid])))
          reactions (:logseq.property.reaction/_target target)
          match? (fn [reaction]
                   (and (= emoji-id (:logseq.property.reaction/emoji-id reaction))
                        (if user-id
                          (= user-id (reaction-user-id reaction))
                          (nil? (reaction-user-id reaction)))))
          existing (some (fn [reaction] (when (match? reaction) reaction)) reactions)]
      (if existing
        (do
          (ldb/transact! conn [[:db/retractEntity (:db/id existing)]]
                         {:outliner-op :toggle-reaction})
          true)
        (let [now (common-util/time-ms)
              reaction-tx (cond-> {:block/uuid (d/squuid)
                                   :block/created-at now
                                   :logseq.property.reaction/emoji-id emoji-id
                                   :logseq.property.reaction/target (:db/id target)}
                            user-id
                            (assoc :logseq.property/created-by-ref user-id))]
          (ldb/transact! conn [reaction-tx]
                         {:outliner-op :toggle-reaction})
          true)))))

(defn- import-edn-data
  [conn *result export-map {:keys [tx-meta validate-scope] :as import-options}]
  (let [{:keys [error] :as txs}
        (try (sqlite-export/build-import export-map @conn (dissoc import-options :tx-meta :validate-scope))
             (catch :default e
               (js/console.error "Import EDN error: " e)
               {:error "An unexpected error occurred building the import. See the javascript console for details."}))
        validation (when-not error
                     (sqlite-export/validate-import-txs
                      txs
                      @conn
                      (cond-> {:edn-label "Imported EDN"}
                        validate-scope (assoc :validate-scope validate-scope))))]
    ;; (cljs.pprint/pprint txs)
    (if (or error (:error validation))
      (reset! *result {:error (or error (:error validation))})
      (try
        (ldb/transact! conn (:tx-data validation)
                       (merge {::sqlite-export/imported-data? true} tx-meta))
        (catch :default e
          (js/console.error "Unexpected Import EDN error:" e)
          (reset! *result {:error (str "Unexpected Import EDN error: " (pr-str (ex-message e)))}))))))

(defn- view-for-gone?
  "A view block whose :logseq.property/view-for node no longer exists, e.g. a references view created by a
  page's section after an undo removed the page; the write would fail validation."
  [db block]
  (when-let [view-for (:logseq.property/view-for block)]
    (let [eid (cond
                (map? view-for) (:db/id view-for)
                (integer? view-for) view-for
                :else (:db/id (d/entity db view-for)))]
      (not (and eid (seq (d/datoms db :eavt eid)))))))

(defn- apply-insert-blocks-op!
  [conn *result [blocks target-block-id opts]]
  (when-let [target-block (d/entity @conn [:block/uuid target-block-id])]
    (let [blocks (remove #(view-for-gone? @conn %) blocks)]
      (when (seq blocks)
        (let [result (outliner-core/insert-blocks! conn blocks target-block opts)]
          (reset! *result result))))))

(defn- template-children-blocks
  [db template-id]
  (when-let [template (d/entity db template-id)]
    (let [template-blocks (some->> (ldb/get-block-and-children db (:block/uuid template)
                                                               {:include-property-block? true})
                                   rest)]
      (when (seq template-blocks)
        (cons (assoc (into {} (first template-blocks))
                     :db/id (:db/id (first template-blocks))
                     :logseq.property/used-template (:db/id template))
              (map (fn [block]
                     (assoc (into {} block) :db/id (:db/id block)))
                   (rest template-blocks)))))))

(defn- journal-title
  [db journal-day]
  (date-time-util/int->journal-title
   journal-day
   (:logseq.property.journal/title-format (d/entity db :logseq.class/Journal))))

(defn- ensure-template-journal-pages!
  [conn blocks]
  (doseq [journal-day (outliner-template/dynamic-template-journal-days blocks)]
    (when-not (ldb/get-journal-page-by-day @conn journal-day)
      (outliner-page/create! conn (journal-title @conn journal-day) {:journal? true}))))

(defn- apply-template-op!
  [conn *result [template-id target-block-id opts]]
  (when-let [target (d/entity @conn [:block/uuid target-block-id])]
    (let [blocks (or (some-> (:template-blocks opts) seq vec)
                     (template-children-blocks @conn [:block/uuid template-id]))
          _ (ensure-template-journal-pages! conn blocks)
          blocks (outliner-template/resolve-dynamic-template-blocks @conn target blocks)]
      (when (seq blocks)
        (let [sibling? (:sibling? opts)
              sibling?' (cond
                          (some? sibling?)
                          sibling?

                          (seq (:block/_parent target))
                          false

                          :else
                          true)
              result (outliner-core/insert-blocks! conn blocks target
                                                   (assoc opts
                                                          :sibling? sibling?'
                                                          :insert-template? true
                                                          :outliner-op :insert-template-blocks))]
          (reset! *result result))))))

(defn- resolve-indent-outdent-opts
  [db opts]
  (if-let [parent-original-uuid (get-in opts [:parent-original :block/uuid])]
    (let [parent-original (or (d/entity db [:block/uuid parent-original-uuid])
                              (throw (ex-info "Missing outdent parent original"
                                              {:type ::missing-parent-original
                                               :block/uuid parent-original-uuid})))]
      (assoc opts :parent-original parent-original))
    opts))

(defn- live-block?
  [db id]
  (some? (d/entity db (if (uuid? id) [:block/uuid id] id))))

(defn- live-property-target-args
  "With :skip-missing-targets? (set by the app's editor, never by the CLI or API, which keep their
  'block or property doesn't exist' errors), a property write whose block or property was removed
  after the editor sent it (an undo, a delete or a cut landing first) is dropped instead of
  failing the whole batch. Returns the args to apply, or nil to skip the op."
  [db opts' op args]
  (if-not (:skip-missing-targets? opts')
    args
    (case op
      :set-block-property
      (let [[block-id property-id] args]
        (when (and (live-block? db block-id) (d/entity db property-id))
          args))
      :batch-set-property
      (let [[block-ids property-id & more] args
            block-ids' (filterv #(live-block? db %) block-ids)]
        (when (and (seq block-ids') (d/entity db property-id))
          (into [block-ids' property-id] more)))
      args)))

(defn- ^:large-vars/cleanup-todo apply-op!
  [conn opts' *result [op args]]
  (case op
    ;; blocks
    :save-block
    (apply outliner-core/save-block! conn args)

    :insert-blocks
    (apply-insert-blocks-op! conn *result args)

    :apply-template
    (apply-template-op! conn *result args)

    :delete-blocks
    (let [[block-ids opts] args
          blocks (keep #(d/entity @conn [:block/uuid %]) block-ids)]
      (outliner-core/delete-blocks! conn blocks (merge opts opts')))

    :move-blocks
    (let [[block-ids target-block-id opts] args
          blocks (keep #(d/entity @conn [:block/uuid %]) block-ids)
          target-block (d/entity @conn [:block/uuid target-block-id])]
      (when (and target-block (seq blocks))
        (outliner-core/move-blocks! conn blocks target-block opts)))

    :move-blocks-up-down
    (let [[block-ids up?] args
          blocks (keep #(d/entity @conn [:block/uuid %]) block-ids)]
      (when (seq blocks)
        (outliner-core/move-blocks-up-down! conn blocks up?)))

    :indent-outdent-blocks
    (let [[block-ids indent? opts] args
          blocks (keep #(d/entity @conn [:block/uuid %]) block-ids)
          opts (resolve-indent-outdent-opts @conn opts)]
      (when (seq blocks)
        (outliner-core/indent-outdent-blocks! conn blocks indent? opts)))

    :collapse-expand-blocks
    ;; A block that is gone (deleted, or a new block whose insert hasn't landed when
    ;; Ctrl+Up/Down follows Enter) would be created as a bare {:block/uuid :block/collapsed?}
    ;; entity, which fails validation and the whole transaction.
    (let [[blocks opts] args
          blocks (filterv #(d/entity @conn [:block/uuid (:block/uuid %)]) blocks)]
      (when (seq blocks)
        (ldb/transact! conn blocks opts)))

    ;; properties
    :upsert-property
    (reset! *result (apply outliner-property/upsert-property! conn args))

    :set-block-property
    (when-let [args (live-property-target-args @conn opts' op args)]
      (apply outliner-property/set-block-property! conn args))

    :remove-block-property
    (apply outliner-property/remove-block-property! conn args)

    :delete-property-value
    (apply outliner-property/delete-property-value! conn args)

    :create-property-text-block
    (let [[block-id property-id v opts] args
          block-id' (when block-id [:block/uuid block-id])]
      (outliner-property/create-property-text-block! conn block-id' property-id v opts))

    :batch-set-property
    (when-let [args (live-property-target-args @conn opts' op args)]
      (apply outliner-property/batch-set-property! conn args))

    :batch-remove-property
    (apply outliner-property/batch-remove-property! conn args)

    :batch-delete-property-value
    (apply outliner-property/batch-delete-property-value! conn args)

    :class-add-property
    (let [[class-id property-id] args]
      (outliner-property/class-add-property! conn [:block/uuid class-id] property-id))

    :class-remove-property
    (let [[class-id property-id] args]
      (outliner-property/class-remove-property! conn [:block/uuid class-id] property-id))

    :upsert-closed-value
    (apply outliner-property/upsert-closed-value! conn args)

    :delete-closed-value
    (let [[property-id value-block-id] args]
      (outliner-property/delete-closed-value! conn property-id [:block/uuid value-block-id]))

    :add-existing-values-to-closed-values
    (apply outliner-property/add-existing-values-to-closed-values! conn args)

    :batch-import-edn
    (apply import-edn-data conn *result args)

    :transact
    (apply ldb/transact! conn args)

    :create-page
    (let [[title options] args
          result (outliner-page/create! conn title (dissoc (or options {}) :require-planned-uuid?))]
      (when (and (:require-planned-uuid? options) (not= (:uuid options) (second result)))
        (throw (ex-info "Referenced page changed during insert. Retry the request." {:title title})))
      (reset! *result result))

    :rename-page
    (let [[page-uuid new-title] args]
      (if (string/blank? new-title)
        (throw (ex-info "Page name shouldn't be blank" {:block/uuid page-uuid
                                                        :block/title new-title}))
        (outliner-core/save-block! conn
                                   {:block/uuid page-uuid
                                    :block/title new-title})))

    :delete-page
    (let [[page-uuid opts] args]
      (reset! *result (outliner-page/delete! conn page-uuid (merge opts opts'))))

    :restore-recycled
    (let [[root-uuid] args]
      (reset! *result (outliner-recycle/restore! conn root-uuid)))

    :recycle-delete-permanently
    (let [[root-uuid] args]
      (reset! *result (outliner-recycle/permanently-delete! conn root-uuid)))

    :toggle-reaction
    (reset! *result (apply toggle-reaction! conn args))
    nil))

(defn- selection-delete-ops
  "Resolves a selection delete, a `:delete-blocks` op whose options carry
  `:selection`, into the ops to apply. `block-ids` are the block uuids of the
  selected rows in selection order.
  - A block under another selected block is dropped: one whose parent comes
    earlier in the selection by `outliner-core/blocks-with-level`, and one
    with any selected ancestor, as `handler.block/get-top-level-blocks` does.
  - `:original-ids` maps the uuid of a rendered linked block to its linking
    block, which is deleted in its place.
  - A selection whose remaining blocks are all recycle roots (each carries
    `:logseq.property/deleted-at`) resolves to no op.
  - With `:delete-journals?` (mobile), journal pages are deleted as pages."
  [db [block-ids {:keys [selection] :as opts}]]
  (let [{:keys [original-ids delete-journals?]} selection
        opts' (dissoc opts :selection)
        blocks (keep #(d/entity db [:block/uuid %]) block-ids)
        selected-ids (set (map :db/id blocks))
        selected-ancestor? (fn [entity]
                             (ldb/some-parent entity #(contains? selected-ids (:db/id %))))
        top-level (when (seq blocks)
                    (->> blocks
                         (mapv (fn [block]
                                 (cond-> {:db/id (:db/id block)
                                          :block/uuid (:block/uuid block)}
                                   (:block/parent block)
                                   (assoc :block/parent {:db/id (:db/id (:block/parent block))}))))
                         outliner-core/blocks-with-level
                         (keep (fn [block]
                                 (when (= 1 (:block/level block))
                                   (let [entity (d/entity db (:db/id block))]
                                     (when-not (selected-ancestor? entity)
                                       (if-let [original-id (get original-ids (:block/uuid block))]
                                         {:block/uuid original-id}
                                         {:block/uuid (:block/uuid block)
                                          :entity entity}))))))
                         vec))]
    (when-not (every? #(some? (:logseq.property/deleted-at (:entity %))) top-level)
      (let [journals (when delete-journals?
                       (filter #(some-> (:entity %) ldb/journal?) top-level))
            journal-ids (set (map :block/uuid journals))
            blocks (remove #(contains? journal-ids (:block/uuid %)) top-level)]
        (cond-> []
          (seq blocks)
          (conj [:delete-blocks [(mapv :block/uuid blocks) opts']])
          (seq journals)
          (into (map (fn [journal] [:delete-page [(:block/uuid journal) opts']]))
                journals))))))

(defn- resolve-op
  "The ops to apply for `op-entry`: itself, except for a selection delete."
  [db [op args :as op-entry]]
  (if (and (= :delete-blocks op)
           (:selection (second args)))
    (selection-delete-ops db args)
    [op-entry]))

(defn- import-edn-op?
  [[op _args]]
  (= :batch-import-edn op))

(defn operation-options
  "Builds common batch metadata while preserving caller execution options.

  | Option | Meaning |
  | --- | --- |
  | `:outliner-op` | Transaction label; defaults to the operation for a single-operation batch. |
  | `:db-sync/tx-id` | Transaction UUID; generated when absent. |
  | `:additional-tx` | Additional datoms to apply once after the operations. |
  | `:current-block` | Execution context excluded from committed metadata. |

  Other caller options are forwarded. Connection, local-transaction and import
  metadata are derived here for both canonical and raw-content batches."
  [conn ops opts]
  (let [default-outliner-op (when (= 1 (count ops)) (ffirst ops))
        options (cond-> (assoc opts
                             :transact-opts {:conn conn}
                             :local-tx? true
                             :db-sync/tx-id (or (:db-sync/tx-id opts) (random-uuid)))
                (and default-outliner-op
                     (nil? (:outliner-op opts)))
                (assoc :outliner-op default-outliner-op)

                (some import-edn-op? ops)
                (assoc ::sqlite-export/imported-data? true))]
    options))

(defn- resolve-relative-position
  "Resolve against the transaction snapshot and record the concrete op for replay."
  [db [op args :as entry]]
  (if-let [position (when (#{:insert-blocks :move-blocks} op)
                      (:relative-position (nth args 2)))]
    (let [[items target-id opts] args
          live-node (fn [id]
                      (let [node (d/entity db [:block/uuid id])]
                        (when (or (nil? node) (ldb/recycled? node))
                          (throw (ex-info "Block no longer exists" {:block/uuid id})))
                        node))
          target (live-node target-id)
          moving (when (= op :move-blocks) (mapv live-node items))
          moving-ids (set (map :db/id moving))
          [anchor placement] (outliner-core/resolve-position db target position moving-ids)]
      (when-not (and anchor
                     (if moving
                       (and (not-any? #(contains? moving-ids (:db/id %))
                                      (ldb/get-block-parents db target-id {}))
                            (outliner-core/move-allowed? db moving anchor placement))
                       (outliner-core/insert-allowed? db anchor placement)))
        (throw (ex-info "Invalid block position" {:target target-id :position position})))
      [op [items (:block/uuid anchor) (merge (dissoc opts :relative-position) placement)]])
    entry))

(defn apply-ops!
  [conn ops opts]
  (validate-ops! ops)
  (let [semantic-ops (atom [])
        opts' (operation-options conn ops opts)
        *result (atom nil)]

    (ldb/batch-transact-with-temp-conn!
     conn (dissoc opts' :additional-tx :transact-opts :current-block)
     (fn [temp-conn _tx-data]
       (doseq [sent-op-entry ops
               entry (resolve-op @temp-conn sent-op-entry)]
         (let [[op args :as op-entry] (resolve-relative-position @temp-conn entry)
               result (apply-op! temp-conn opts' *result op-entry)
               [_ [blocks target-id insert-opts]] (first (get-in result [:tx-meta :outliner-ops]))
               op-entry (case op
                          :upsert-property (let [[_ schema property-opts] args]
                                             [:upsert-property [(:db/ident result) schema property-opts]])
                          :create-page (let [[title page-opts] args]
                                         [:create-page [title (-> page-opts
                                                                  (dissoc :require-planned-uuid?)
                                                                  (assoc :uuid (second result)))]])
                          :insert-blocks (when result [:insert-blocks [blocks target-id insert-opts]])
                          :apply-template (when result [:apply-template [(first args) target-id
                                                                         (assoc insert-opts :template-blocks blocks)]])
                          op-entry)]
           (when (and op-entry (contains? op-construct/semantic-outliner-ops op))
             (swap! semantic-ops conj op-entry))))
       (when (seq (:additional-tx opts'))
         (ldb/transact! temp-conn (:additional-tx opts') {})))
     :transform-tx-meta #(assoc % :outliner-ops @semantic-ops))

    @*result))
