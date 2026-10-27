(ns frontend.worker.pipeline
  "Pipeline work after transaction"
  (:require [clojure.set :as set]
            [clojure.string :as string]
            [datascript.core :as d]
            [frontend.worker-common.util :as worker-util]
            [frontend.worker.commands :as commands]
            [frontend.worker.plain-value :as worker-plain]
            [frontend.worker.render-affected-keys :as render-affected-keys]
            [frontend.worker.state :as worker-state]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.common.uuid :as common-uuid]
            [logseq.db :as ldb]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.common.journal :as db-journal]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.property.build :as db-property-build]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]
            [logseq.db.sqlite.export :as sqlite-export]
            [logseq.graph-parser.exporter :as gp-exporter]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.datascript-report :as ds-report]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.pipeline :as outliner-pipeline]
            [logseq.outliner.template :as outliner-template]))

(def ^:private rtc-tx-or-download-graph?
  (let [p (some-fn :rtc-op? :rtc-tx? :rtc-download-graph? :transact-remote?)]
    (fn [tx-meta]
      (p tx-meta))))

(defn- refs-need-recalculated?
  [tx-meta]
  (let [outliner-op (:outliner-op tx-meta)]
    (not (or
          (contains? #{:collapse-expand-blocks :delete-blocks} outliner-op)
          (:undo? tx-meta) (:redo? tx-meta)))))

(defn- imported-data?
  [tx-meta]
  (or (::gp-exporter/imported-data? tx-meta)
      (::sqlite-export/imported-data? tx-meta)))

(defn- rebuild-block-refs
  [{:keys [tx-meta db-after db-before]} blocks]
  (when (or (and (:outliner-op tx-meta) (refs-need-recalculated? tx-meta))
            (:rtc-tx? tx-meta)
            (:rtc-op? tx-meta)
            (imported-data? tx-meta))
    (mapcat (fn [block]
              (when (and (d/entity db-after (:db/id block))
                         ;; don't compute refs for reactions
                         (not (:logseq.property.reaction/target (d/entity db-after (:db/id block)))))
                (let [refs (->> (outliner-core/rebuild-block-refs db-after block) set)
                      old-refs (->> (:block/refs (d/entity db-before (:db/id block)))
                                    (map :db/id)
                                    set)
                      added-refs (when (and (seq refs) (not= refs old-refs))
                                   (set/difference refs old-refs))
                      retracted-refs (when (and (seq old-refs) (not= refs old-refs))
                                       (set/difference old-refs refs))]
                  (concat
                   (map (fn [id]
                          [:db/retract (:db/id block) :block/refs id])
                        retracted-refs)
                   (map (fn [id]
                          [:db/add (:db/id block) :block/refs id])
                        added-refs)))))
            blocks)))

(defn- journal-title
  [db journal-day]
  (date-time-util/int->journal-title
   journal-day
   (:logseq.property.journal/title-format (d/entity db :logseq.class/Journal))))

(defn- ensure-template-journal-pages
  [db blocks]
  (reduce
   (fn [{:keys [db tx-data] :as result} journal-day]
     (if (ldb/get-journal-page-by-day db journal-day)
       result
       (let [{page-tx-data :tx-data} (outliner-page/create db (journal-title db journal-day) {:journal? true})]
         (when-not (seq page-tx-data)
           (throw (ex-info "failed to create template journal page" {:journal-day journal-day})))
         {:db (:db-after (d/with db page-tx-data))
          :tx-data (concat tx-data page-tx-data)})))
   {:db db
    :tx-data []}
   (outliner-template/dynamic-template-journal-days blocks)))

(defn- insert-tag-templates
  [tx-report]
  (let [db (:db-after tx-report)
        journal-id (:db/id (d/entity db :logseq.class/Journal))
        journal-page (some (fn [d] (when (and (= :block/journal-day (:a d)) (:added d))
                                     (d/entity db (:e d))))
                           (:tx-data tx-report))
        journal-template? (some (fn [d] (and (:added d)
                                             (= (:a d) :block/tags)
                                             (= (:v d) journal-id)))
                                (:tx-data tx-report))
        tag->templates (fn [id]
                         (let [tag (d/entity db id)
                               parents (ldb/get-class-extends tag)
                               templates (mapcat :logseq.property/_template-applied-to (conj parents tag))]
                           (cond->> templates
                             journal-page
                             (map (fn [t] (assoc t :journal journal-page))))))
        raw-template-blocks (fn [template]
                              ;; Skip childless templates; (assoc nil ...) would create a nil-title block.
                              (when-let [template-children (next (ldb/get-block-and-children db (:block/uuid template)
                                                                                            {:include-property-block? true}))]
                                (->> (cons (assoc (first template-children)
                                                  :logseq.property/used-template (:db/id template))
                                           (rest template-children))
                                     (map (fn [block]
                                            (cond->
                                             (assoc (into {} block) :db/id (:db/id block))
                                              (:journal template)
                                              (assoc :block/uuid
                                                     (common-uuid/gen-journal-template-block
                                                      (:block/uuid (:journal template))
                                                      (:block/uuid block)))))))))
        tag-additions (->> (:tx-data tx-report)
                           (filter (fn [d] (and (= (:a d) :block/tags) (:added d))))
                           (group-by :e))
        insertion-inputs (mapcat
                          (fn [[e datoms]]
                            (let [templates (->> (set (map :v datoms))
                                                 (mapcat tag->templates)
                                                 distinct
                                                 (sort-by :block/created-at))]
                              (map (fn [template]
                                     {:object-id e
                                      :blocks (raw-template-blocks template)})
                                   templates)))
                          tag-additions)
        {db-with-pages :db page-tx-data :tx-data} (ensure-template-journal-pages db (mapcat :blocks insertion-inputs))
        insert-tx-data (mapcat
                        (fn [{:keys [object-id blocks]}]
                          (let [object (d/entity db-with-pages object-id)
                                blocks-to-insert (outliner-template/resolve-dynamic-template-blocks db-with-pages object blocks)]
                            (when (seq blocks-to-insert)
                              (let [result (outliner-core/insert-blocks
                                            db-with-pages blocks-to-insert object
                                            {:sibling? false
                                             :keep-uuid? journal-template?
                                             :outliner-op :insert-template-blocks})]
                                (concat
                                 (:tx-data result)
                                 (mapcat (fn [block]
                                           (when-let [refs (seq (outliner-pipeline/block-content-refs db-with-pages block))]
                                             [{:db/id (:db/id block)
                                               :block/refs refs}]))
                                         (:blocks result)))))))
                        insertion-inputs)]
    (concat page-tx-data insert-tx-data)))

(defn- fix-page-tags
  "Add missing attributes and remove #Page when inserting or updating block/title with inline tags"
  [{:keys [db-after tx-data tx-meta]}]
  (when-not (:rtc-tx? tx-meta)
    (let [page-tag (d/entity db-after :logseq.class/Page)
          tag (d/entity db-after :logseq.class/Tag)]
      (assert page-tag "Page tag doesn't exist")
      (mapcat
       (fn [datom]
         (when (and (= :block/tags (:a datom))
                    (:added datom))
           (let [entity (d/entity db-after (:e datom))
                 v-entity (d/entity db-after (:v datom))]
             (cond
             ;; add missing :db/ident and :logseq.property.class/extends for new tag
               (and (= (:v datom) (:db/id tag))
                    (not (ldb/inline-tag? (:block/raw-title entity) tag))
                    (not (:db/ident entity)))
               (let [eid (:db/id entity)]
                 (if (:block/page entity)
                   ;; Built-in #Tag should never turn a page child block into a class.
                   [[:db/retract eid :block/tags :logseq.class/Tag]]
                   [[:db/add eid :db/ident (db-class/create-user-class-ident-from-name db-after (:block/title entity))]
                    [:db/add eid :logseq.property.class/extends :logseq.class/Root]
                    [:db/retract eid :block/tags :logseq.class/Page]]))

             ;; remove #Page from tags/journals etc.
               (= (:db/id page-tag) (:v datom))
               (let [tags (->> entity
                               :block/tags
                               (map :db/ident)
                               (remove #{:logseq.class/Page}))]
                 (when (and (seq tags)
                          ;; has other page-classes other than `:logseq.class/Page`
                            (some db-class/page-classes tags))
                   [[:db/retract (:e datom) :block/tags :logseq.class/Page]]))

             ;; Add other page classes to an existing page
             ;; Caused by invalid tags data from server
             ;; TODO: remove this case
             ;; DEADLINE: 2025-11-30
               (and (contains? (disj db-class/page-classes :logseq.class/Page) (:db/ident v-entity))
                    (ldb/internal-page? entity))
               [[:db/retract (:e datom) :block/tags :logseq.class/Page]]

               :else
               nil))))
       tx-data))))

(defn- remove-inline-page-class-from-title
  "Remove inline page tag from title"
  [block page-tag]
  (-> (string/replace (:block/raw-title block) (str "#" (page-ref/->page-ref (:block/uuid page-tag))) "")
      string/trim))

(defn- fix-inline-built-in-page-classes
  [{:keys [db-after tx-data tx-meta]}]
  (when-not (rtc-tx-or-download-graph? tx-meta)
    (let [classes (->> (remove #{:logseq.class/Page} db-class/page-classes)
                       (map #(d/entity db-after %)))
          class-ids (set (map :db/id classes))]
      (->>
       (keep
        (fn [datom]
          (when (and (= :block/tags (:a datom))
                     (:added datom)
                     (contains? class-ids (:v datom)))
            (let [id (:e datom)
                  entity (d/entity db-after id)
                  title (or (:block/raw-title entity) (:block/title entity))
                  page-tag (d/entity db-after (:v datom))]
              (when (and title
                         (string/includes? title "#[[")
                         (ldb/inline-tag? title page-tag))
                (let [title (remove-inline-page-class-from-title entity page-tag)]
                  [{:db/id id
                    :block/title title}
                   [:db/retract id :block/tags (:v datom)]
                   [:db/retract id :block/tags :logseq.class/Page]])))))
        tx-data)
       (apply concat)))))

(defn- toggle-page-and-block
  [db {:keys [db-before db-after tx-data tx-meta]}]
  (when-not (rtc-tx-or-download-graph? tx-meta)
    (let [page-tag (d/entity db :logseq.class/Page)
          library-page (ldb/get-library-page db-after)
          ;; Climb to the topmost page ancestor: namespaces created before
          ;; registration existed can have a parentless root higher up.
          move-parent-to-library-tx (fn [block-parent]
                                      (let [root (loop [parent block-parent]
                                                   (if (and (ldb/page? parent)
                                                            (ldb/page? (:block/parent parent)))
                                                     (recur (:block/parent parent))
                                                     parent))]
                                        (when (and (ldb/page? root)
                                                   (nil? (:block/parent root))
                                                   (not= (:db/id root) (:db/id library-page))
                                                   (not (:db/ident root))
                                                   (not (ldb/built-in? root)))
                                          [{:db/id (:db/id root)
                                            :block/parent (:db/id library-page)
                                            :block/order (db-order/gen-key)}])))]
      (mapcat
       (fn [datom]
         (let [id (:e datom)
               page-tag-update? (and (= :block/tags (:a datom))
                                     (= (:db/id page-tag) (:v datom)))
               added-parent? (and (= :block/parent (:a datom))
                                  (:added datom))
               move-to-library? (and added-parent?
                                     (= (:db/id library-page) (:v datom)))
               ;; A page moved under another page creates a namespace
               ;; whose root page should be registered in Library.
               move-under-page? (and added-parent?
                                     (not move-to-library?)
                                     (ldb/internal-page? (d/entity db-after (:v datom))))]
           (when (or page-tag-update? move-to-library? move-under-page?)
             (let [block-before (d/entity db-before id)
                   block-after (d/entity db-after id)
                   ;; Re-point descendant :block/page at the surviving page.
                   ;; block->page / move-to-library: descendants still point at the
                   ;; old page. page->block: they still point at the demoted page.
                   ;; The walk stops at a nested page: its blocks belong to it.
                   children-page-tx (fn [page-id]
                                      (loop [parent-ids [id]
                                             tx []]
                                        (if-let [parent-id (first parent-ids)]
                                          (let [child-ids (->> (d/datoms db-after :avet :block/parent parent-id)
                                                               (map :e)
                                                               (remove #(ldb/page? (d/entity db-after %))))]
                                            (recur (into (rest parent-ids) child-ids)
                                                   (into tx (map (fn [child-id]
                                                                   {:db/id child-id
                                                                    :block/page page-id})
                                                                 child-ids))))
                                          tx)))]
               (when block-after
                 (cond
                   ;; move non-page block to Library
                   (and move-to-library? (not (ldb/page? block-after)))
                   (concat
                    [{:db/id id
                      :block/name (common-util/page-name-sanity-lc (:block/title block-after))
                      :block/tags :logseq.class/Page}
                     [:db/retract id :block/page]]
                    (children-page-tx id))

                   ;; page moved under another page
                   (and move-under-page? (ldb/internal-page? block-after))
                   (move-parent-to-library-tx (:block/parent block-after))

                   ;; block->page
                   (and (not move-under-page?)
                        (:added datom)
                        (or (nil? block-before) (not (ldb/page? block-before))))
                   (let [block (d/entity db-after (:e datom))
                         block-parent (:block/parent block)
                         ;; remove inline #Page from title
                         page-title (remove-inline-page-class-from-title block page-tag)
                         ->page-tx (concat
                                    [{:db/id id
                                      :block/name (common-util/page-name-sanity-lc page-title)
                                      :block/title page-title}
                                     [:db/retract id :block/page]]
                                    (when (or (ldb/class? block-parent) (ldb/property? block-parent))
                                      [[:db/retract id :block/parent]
                                       [:db/retract id :block/order]]))]
                     (concat ->page-tx (move-parent-to-library-tx block-parent) (children-page-tx id)))

                   ;; page->block
                   (and block-before (not (:added datom)) (ldb/internal-page? block-before))
                   (let [parent (:block/parent block-after)
                         parent-page (when parent
                                       (loop [parent parent]
                                         (if (ldb/page? parent)
                                           parent
                                           (recur (:block/parent parent)))))]
                     (when parent-page
                       (concat
                        [[:db/retract id :block/name]
                         [:db/add id :block/page (:db/id parent-page)]]
                        (children-page-tx (:db/id parent-page)))))))))))
       tx-data))))

(defn- add-missing-properties-to-typed-display-blocks
  "Add missing properties for these cases:
  1. Add corresponding tag when invoking commands like /code block.
  2. Add properties when tagging a block.
  3. Add properties when removing a tag from a block"
  [db datoms tx-meta]
  (when-not (rtc-tx-or-download-graph? tx-meta)
    (mapcat
     (fn [d]
       (cond
         (and (= (:a d) :logseq.property.node/display-type) (keyword? (:v d)) (:added d))
         (when-let [tag (ldb/get-class-ident-by-display-type (:v d))]
           [[:db/add (:e d) :block/tags tag]])

         (and (= (:a d) :block/tags)
              (contains? ldb/node-display-type-classes (:db/ident (d/entity db (:v d))))
              (false? (:added d)))
         [[:db/retract (:e d) :logseq.property.node/display-type]]

         (and (= (:a d) :block/tags)
              (contains? ldb/node-display-type-classes (:db/ident (d/entity db (:v d))))
              (:added d))
         (when-let [display-type (ldb/get-display-type-by-class-ident (:db/ident (d/entity db (:v d))))]
           (let [block (d/entity db (:e d))
                 latest-code-lang (:kv/value (d/entity db :logseq.kv/latest-code-lang))]
             [(cond->
               {:db/id (:e d)
                :logseq.property.node/display-type display-type}
                (and (= display-type :code)
                     (nil? (:logseq.property.code/lang block))
                     latest-code-lang)
                (assoc :logseq.property.code/lang latest-code-lang))]))))
     datoms)))

(defn- ensure-query-property-on-tag-additions
  [tx-report]
  (let [{:keys [db-after tx-data tx-meta]} tx-report
        query-class (entity-plus/entity-memoized db-after :logseq.class/Query)
        query-property (d/entity db-after :logseq.property/query)]
    (when (and query-class
               query-property
               (not (rtc-tx-or-download-graph? tx-meta))
               (not (:undo? tx-meta))
               (not (:redo? tx-meta)))
      (let [tagged-block-ids (->> tx-data
                                  (filter (fn [d] (and (= :block/tags (:a d)) (:added d))))
                                  (map :e)
                                  (distinct))]
        (mapcat
         (fn [eid]
           (when-let [block (d/entity db-after eid)]
             (when (ldb/class-instance? query-class block)
               (let [query-entity (:logseq.property/query block)]
                 (when-not (and query-entity (:block/uuid query-entity))
                   (let [query-text (if (string? query-entity) query-entity "")
                         value-block (db-property-build/build-property-value-block
                                      block
                                      query-property
                                      query-text
                                      {:block-uuid (common-uuid/gen-uuid)})
                         value-uuid (:block/uuid value-block)]
                     [value-block
                      (outliner-core/block-with-updated-at
                       {:db/id (:db/id block)
                        :logseq.property/query [:block/uuid value-uuid]})]))))))
         tagged-block-ids)))))

(defn- ensure-comments-blocks-property-on-tag-additions
  [tx-report]
  (let [{:keys [db-after tx-data tx-meta]} tx-report
        comments-class (d/entity db-after :logseq.class/Comments)]
    (when (and comments-class
               (not (rtc-tx-or-download-graph? tx-meta))
               (not (:undo? tx-meta))
               (not (:redo? tx-meta)))
      (->> tx-data
           (keep (fn [datom]
                   (when (and (= :block/tags (:a datom))
                              (:added datom)
                              (= (:db/id comments-class) (:v datom)))
                     (:e datom))))
           distinct
           (keep (fn [eid]
                   (when-let [block (d/entity db-after eid)]
                     (when (and (:block/parent block)
                                (not (seq (:logseq.property.comments/blocks block))))
                       (outliner-core/block-with-updated-at
                        {:db/id eid
                         :logseq.property.comments/blocks (:db/id (:block/parent block))})))))))))

(defn- gen-created-by-block
  [decoded-id-token]
  (let [user-uuid (:sub decoded-id-token)
        user-name (:cognito:username decoded-id-token)
        email (:email decoded-id-token)
        now (common-util/time-ms)]
    {:block/uuid (uuid user-uuid)
     :block/name user-name
     :block/title user-name
     :block/tags :logseq.class/Page
     :block/created-at now
     :block/updated-at now
     :logseq.property.user/name user-name
     :logseq.property.user/email email}))

(defn- add-created-by-ref-hook
  [db-before db-after tx-data tx-meta]
  (when (and (not (or (:undo? tx-meta) (:redo? tx-meta) (rtc-tx-or-download-graph? tx-meta)))
             (seq tx-data))
    (when-let [decoded-id-token (some-> (worker-state/get-id-token) worker-util/parse-jwt)]
      (let [created-by-ent (d/entity db-after [:block/uuid (uuid (:sub decoded-id-token))])
            created-by-block (when (nil? created-by-ent)
                               (assoc (gen-created-by-block decoded-id-token) :db/id "created-by-id"))
            created-by-id (or (:db/id created-by-ent) "created-by-id")
            add-created-by-tx-data
            (keep
             (fn [datom]
               (let [attr (:a datom)
                     value (:v datom)
                     e (:e datom)]
                 (cond
                   ;; add created-by for new-block
                   (and (keyword-identical? :block/uuid attr)
                        (:added datom))
                   (when-let [ent (d/entity db-after e)]
                     (when-not (:logseq.property/created-by-ref ent)
                       [:db/add e :logseq.property/created-by-ref created-by-id]))

                   ;; update created-by when block change from empty-block-title to non-empty
                   (and (keyword-identical? :block/title attr)
                        (not (string/blank? value))
                        (let [origin-title (:block/title (d/entity db-before e))]
                          (and (some? origin-title)
                               (string/blank? origin-title))))
                   (when (d/entity db-after e)
                     [:db/add e :logseq.property/created-by-ref created-by-id]))))
             tx-data)]
        (cond->> add-created-by-tx-data
          (and (nil? created-by-ent) (seq add-created-by-tx-data))
          (cons created-by-block))))))

(defn- revert-disallowed-changes
  [{:keys [tx-meta tx-data db-before db-after]}]
  (when-not (or (rtc-tx-or-download-graph? tx-meta)
                (:fix-db? tx-meta))
    (let [built-in-page? (fn [id]
                           (let [block (d/entity db-after id)]
                             (and (contains? sqlite-create-graph/built-in-pages-names
                                             (:block/title block))
                                  (ldb/built-in? block))))
          tx-data' (mapcat
                    (fn [datom]
                      (let [[e a v _t added] datom]
                        (when added
                          (cond
                            ;; using built-in pages as tags
                            (and (= a :block/tags) (built-in-page? v))
                            [[:db/retract v :db/ident]
                             [:db/retract v :logseq.property.class/extends]
                             [:db/retract v :block/tags :logseq.class/Tag]
                             [:db/add v :block/tags :logseq.class/Page]
                             [:db/retract e a v]]

                            ;; built-in block protected properties updated
                            (and (contains? #{:db/ident :block/title :block/name :block/uuid
                                              :logseq.property/type :db/cardinality
                                              :logseq.property/built-in? :logseq.property.class/extends} a)
                                 (some? (d/entity db-before e))
                                 (let [block (d/entity db-after e)]
                                   (and (ldb/built-in? block)
                                        (not= (get block a) (get (d/entity db-before e) a)))))
                            (if-some [prev-v (get (d/entity db-before e) a)]
                              (if (= a :logseq.property.class/extends)
                                [[:db/retract e a]
                                 {:db/id e
                                  a (map :db/id prev-v)}]
                                [[:db/add e a prev-v]])
                              [[:db/retract e a v]])

                            ;; user class extends unexpected built-in classes
                            (and (= a :logseq.property.class/extends)
                                 (let [block (d/entity db-after v)]
                                   (and (ldb/built-in? block)
                                        (not (contains? #{:logseq.class/Root :logseq.class/Page :logseq.class/Property
                                                          :logseq.class/Task :logseq.class/Card}
                                                        (:db/ident block))))))
                            (let [prev-v (get (d/entity db-before e) a)]
                              [[:db/retract e a v]
                               (if (seq prev-v)
                                 {:db/id e
                                  a (map :db/id prev-v)}
                                 [:db/add e a :logseq.class/Root])])

                            :else
                            nil))))
                    tx-data)]
      (distinct tx-data'))))

(defn- compute-extra-tx-data
  [tx-report]
  (let [{:keys [db-before db-after tx-data tx-meta]} tx-report
        db db-after
        revert-tx-data (revert-disallowed-changes tx-report)
        fix-page-tags-tx-data (fix-page-tags tx-report)
        fix-inline-page-tx-data (fix-inline-built-in-page-classes tx-report)
        toggle-page-and-block-tx-data (when (empty? fix-inline-page-tx-data)
                                        (toggle-page-and-block db tx-report))
        display-blocks-tx-data (add-missing-properties-to-typed-display-blocks db-after tx-data tx-meta)
        ensure-query-tx-data (ensure-query-property-on-tag-additions tx-report)
        ensure-comments-tx-data (ensure-comments-blocks-property-on-tag-additions tx-report)
        ;; Verbatim replay of recorded tx-data already includes repeating-task
        ;; side effects (reschedule + status reset); re-running commands would
        ;; double-apply them. Semantic-ops replay contains no derived data, so
        ;; commands must still run there.
        commands-tx (when-not (or (:undo? tx-meta)
                                  (:db-sync/replayed-tx-data? tx-meta)
                                  (= :rebase (:outliner-op tx-meta))
                                  (rtc-tx-or-download-graph? tx-meta))
                      (commands/run-commands tx-report))
        before-template-tx-data (concat revert-tx-data
                                        toggle-page-and-block-tx-data
                                        display-blocks-tx-data
                                        ensure-query-tx-data
                                        ensure-comments-tx-data
                                        commands-tx)
        ;; insert-tag-templates keys off :tx-data tag additions, including
        ;; pages created by commands (repeating-task reschedule).
        template-result (when (seq before-template-tx-data)
                          (d/with db-after before-template-tx-data))
        template-db (or (:db-after template-result) db-after)
        insert-templates-tx (when-not (or (rtc-tx-or-download-graph? tx-meta)
                                          (:undo? tx-meta)
                                          (:db-sync/replayed-tx-data? tx-meta))
                              (insert-tag-templates
                               (cond-> (assoc tx-report :db-after template-db)
                                 template-result
                                 (update :tx-data concat (:tx-data template-result)))))
        created-by-tx (add-created-by-ref-hook db-before db-after tx-data tx-meta)]
    (concat before-template-tx-data
            insert-templates-tx
            created-by-tx
            fix-page-tags-tx-data
            fix-inline-page-tx-data)))

(def ^:private journal-protected-update-attrs
  #{:block/title :block/name})

(defn- stored-attr-value
  [db eid attr]
  (:v (first (d/datoms db :eavt eid attr))))

(defn- journal-title-format-changed?
  [{:keys [db-before db-after]}]
  (not= (:logseq.property.journal/title-format (d/entity db-before :logseq.class/Journal))
        (:logseq.property.journal/title-format (d/entity db-after :logseq.class/Journal))))

(defn- created-or-restored-journal-ids
  "Journals created (`:block/journal-day` added) or restored from Recycle
  (`:logseq.property/deleted-at` retracted). Recycle restore keeps the old
  title/name pair; those stored values must be rewritten to the current
  title-format so every view shows the same heading."
  [{:keys [db-after tx-data]}]
  (into #{}
        (keep (fn [{:keys [e a added]}]
                (when (or (and added (= a :block/journal-day))
                          (and (not added) (= a :logseq.property/deleted-at)))
                  (let [ent (d/entity db-after e)]
                    (when (and ent (ldb/journal? ent))
                      e)))))
        tx-data))

(defn- journal-title-format-tx
  "Rewrite stored journal title/name when the preferred format changes, and
  also when a journal is created or restored so recycle/create cannot leave a
  stale default-format name behind."
  [{:keys [db-after] :as tx-report}]
  (if (journal-title-format-changed? tx-report)
    (db-journal/title-format-tx db-after)
    (when-let [ids (not-empty (created-or-restored-journal-ids tx-report))]
      (db-journal/title-format-tx db-after ids))))

(defn- ensure-journal-page-protected-attrs-not-updated!
  [{:keys [db-before db-after tx-data] :as tx-report}]
  (let [formatted-values (when (journal-title-format-changed? tx-report)
                           (db-journal/title-format-values db-after))]
    (when-let [violation
             (some (fn [{:keys [e a v added]}]
                     (when (and added
                                (contains? journal-protected-update-attrs a))
                       (let [before-ent (d/entity db-before e)
                             before-v (stored-attr-value db-before e a)]
                         (when (and before-ent
                                    (ldb/journal? before-ent)
                                    (not= before-v v)
                                    (not= v (get-in formatted-values [e a])))
                           {:type :journal-page-protected-attr-updated
                            :entity-id e
                            :attr a
                            :before before-v
                            :after v
                            :journal-day (:block/journal-day before-ent)}))))
                   tx-data)]
      (throw (ex-info "journal page protected attr updated" violation)))))

(defn- projected-reference-content-datom?
  [datom]
  (not (contains? #{:block/tx-id :block/updated-at} (:a datom))))

(defn- reference-attrs
  [db]
  (let [schema (d/schema db)
        property-class-id (d/entid db :logseq.class/Property)
        private-property-ids (into #{}
                                   (map :e)
                                   (d/datoms db :avet :logseq.property/public? false))]
    (into #{:block/refs}
          (keep (fn [datom]
                  (let [property-id (:e datom)
                        ident (some-> (first (d/datoms db :eavt property-id :db/ident))
                                      :v)]
                    (when (and ident
                               (not (contains? private-property-ids property-id))
                               (= :db.type/ref
                                  (get-in schema [ident :db/valueType])))
                      ident))))
          (if property-class-id
            (d/datoms db :avet :block/tags property-class-id)
            []))))

(def ^:private reference-attr-definition-attrs
  #{:db/ident
    :db/valueType
    :block/tags
    :logseq.property/public?})

(defonce ^:private reference-attrs-cache (js/WeakMap.))

(defn- reference-owner-ids-at
  [db reference-attrs' target-id]
  (into #{}
        (mapcat (fn [attr]
                  (map :e (d/datoms db :avet attr target-id))))
        reference-attrs'))

(defn- projected-reference-owner-ids
  [{:keys [db-before db-after tx-data]}]
  (let [reference-attrs-changed?
        (some #(contains? reference-attr-definition-attrs (:a %)) tx-data)
        target-ids (into #{}
                         (comp
                          (filter projected-reference-content-datom?)
                          (map :e)
                          (filter #(d/entity db-before %)))
                         tx-data)]
    (if (empty? target-ids)
      (do (when-not reference-attrs-changed?
            (when-let [attrs (.get reference-attrs-cache db-before)]
              (.set reference-attrs-cache db-after attrs)))
          #{})
      (let [before-reference-attrs (or (.get reference-attrs-cache db-before)
                                     (reference-attrs db-before))
            after-reference-attrs (or (.get reference-attrs-cache db-after)
                                     (if reference-attrs-changed?
                                       (reference-attrs db-after)
                                       before-reference-attrs))]
        (.set reference-attrs-cache db-before before-reference-attrs)
        (.set reference-attrs-cache db-after after-reference-attrs)
        (into #{}
              (mapcat (fn [target-id]
                        (concat
                         (reference-owner-ids-at db-before before-reference-attrs target-id)
                         (reference-owner-ids-at db-after after-reference-attrs target-id)
                         (map :db/id
                              (keep #(some-> (d/entity % target-id)
                                             :block/closed-value-property)
                                    [db-before db-after])))))
              target-ids)))))

(def ^:private list-position-attrs
  #{:block/parent :block/order :block/closed-value-property
    :logseq.property/created-from-property :logseq.property/order-list-type})

(defn- outline-sibling?
  [block]
  (and (:block/order block)
       (not (:block/closed-value-property block))
       (not (:logseq.property/created-from-property block))))

(defn- dependent-list-sibling-ids
  [blocks changed-ids]
  (loop [[block & more] blocks
         previous-type nil
         affected? false
         result #{}]
    (if block
      (let [id (:db/id block)
            list-type (worker-plain/order-list-type block)
            affected-item? (and list-type affected?
                                (or (nil? previous-type) (= previous-type list-type)))]
        (recur more
               list-type
               (or (changed-ids id) affected-item?)
               (cond-> result affected-item? (conj id))))
      result)))

(defn- dependent-list-descendant-ids
  [db changed-ids]
  (loop [pending (vec (keep #(d/entity db %) changed-ids))
         seen #{}
         result #{}]
    (if-let [block (peek pending)]
      (let [id (:db/id block)
            pending (pop pending)]
        (if (seen id)
          (recur pending seen result)
          (let [children (when-let [list-type (worker-plain/order-list-type block)]
                           (filter #(= list-type (worker-plain/order-list-type %))
                                   (:block/_parent block)))]
            (recur (into pending children)
                   (conj seen id)
                   (into result (map :db/id) children)))))
      result)))

(defn- dependent-list-ids
  [{:keys [db-before db-after tx-data]} reference-owner-ids]
  (let [list-type-changed-ids
        (into #{}
              (filter #(not= (worker-plain/order-list-type (d/entity db-before %))
                             (worker-plain/order-list-type (d/entity db-after %))))
              reference-owner-ids)
        position-ids (into list-type-changed-ids
                           (comp (filter #(list-position-attrs (:a %))) (map :e))
                           tx-data)
        depth-ids (into list-type-changed-ids
                        (comp (filter #(#{:block/parent :logseq.property/order-list-type} (:a %)))
                              (map :e))
                        tx-data)]
    ;; A move can change the numbering in both the source and destination.
    (reduce
     (fn [result db]
       (let [parents (into #{}
                           (comp (keep #(d/entity db %))
                                 (filter outline-sibling?)
                                 (keep :block/parent))
                           position-ids)]
         (into (into result (dependent-list-descendant-ids db depth-ids))
               (mapcat (fn [parent]
                         (let [siblings (filter outline-sibling? (:block/_parent parent))]
                           (when (some :logseq.property/order-list-type siblings)
                             (dependent-list-sibling-ids (ldb/sort-by-order siblings) position-ids)))))
               parents)))
     #{}
     [db-before db-after])))

(defn- revision-owner-ids
  [{:keys [tx-data tx-meta] :as tx-report}]
  (let [revision-datom? (if (:fix-db? tx-meta)
                          #(not= :block/tx-id (:a %))
                          projected-reference-content-datom?)
        reference-owner-ids (projected-reference-owner-ids tx-report)]
    (into (into reference-owner-ids (dependent-list-ids tx-report reference-owner-ids))
          (comp
           (filter revision-datom?)
           (map :e))
          tx-data)))

(defn transact-pipeline
  "Compute extra tx-data and block refs, then stamp changed block entities and
  projected reference owners. This function must stay pure and must not call
  `d/transact!` or `ldb/transact!`."
  [{:keys [db-after tx-meta _tx-data] :as tx-report}]
  (let [derive-extra-data? (not (or (:sync-download-graph? tx-meta)
                                    (:reverse? tx-meta)
                                    (:transact-remote? tx-meta)
                                    (imported-data? tx-meta)))
        _ (when (and derive-extra-data?
                     (not (rtc-tx-or-download-graph? tx-meta)))
            (ensure-journal-page-protected-attrs-not-updated! tx-report))
        extra-tx-data (when derive-extra-data?
                        (concat
                         (compute-extra-tx-data tx-report)
                         (when-not (rtc-tx-or-download-graph? tx-meta)
                           (journal-title-format-tx tx-report))))
        tx-report* (if (seq extra-tx-data)
                     (let [result (d/with db-after extra-tx-data)]
                       (assoc tx-report
                              :tx-data (concat (:tx-data tx-report) (:tx-data result))
                              :db-after (:db-after result)))
                     tx-report)
        {:keys [blocks]} (ds-report/get-blocks-and-pages tx-report*)
        deleted-blocks (outliner-pipeline/filter-deleted-blocks (:tx-data tx-report*))
        deleted-block-ids (set (map :db/id deleted-blocks))
        surviving-blocks (remove (fn [block]
                                   (deleted-block-ids (:db/id block)))
                                 blocks)
        block-refs (when (and (or derive-extra-data?
                                  (imported-data? tx-meta))
                              (seq surviving-blocks))
                     (rebuild-block-refs tx-report* surviving-blocks))
        revision-owner-ids' (revision-owner-ids tx-report*)
        tx-id-data (let [db-after (:db-after tx-report*)
                         tx-id (inc (:max-tx db-after))]
                     (into []
                           (keep (fn [db-id]
                                   (when (and (not (contains? deleted-block-ids db-id))
                                              (:block/uuid (d/entity db-after db-id)))
                                     {:db/id db-id
                                      :block/tx-id tx-id})))
                           revision-owner-ids'))
        block-refs-tx-id-data (concat block-refs tx-id-data)
        replace-tx-report (when (seq block-refs-tx-id-data)
                            (d/with (:db-after tx-report*) block-refs-tx-id-data))
        tx-report' (or replace-tx-report tx-report*)
        ;; Reference stamping does not change reference-attribute definitions.
        _ (when-let [attrs (.get reference-attrs-cache (:db-after tx-report*))]
            (.set reference-attrs-cache (:db-after tx-report') attrs))
        full-tx-data (concat (:tx-data tx-report*)
                             (:tx-data replace-tx-report))]
    (assoc tx-report'
           :tx-data full-tx-data
           :tx-meta (cond-> tx-meta
                      (journal-title-format-changed? tx-report)
                      (assoc :gen-undo-ops? false))
           :db-before (:db-before tx-report)
           :db-after (or (:db-after tx-report')
                         (:db-after tx-report)))))

(defn- invoke-hooks-default
  [tx-report _context]
  (try
    (let [{:keys [pages blocks]} (ds-report/get-blocks-and-pages tx-report)
          deleted-blocks (outliner-pipeline/filter-deleted-blocks (:tx-data tx-report))
          deleted-block-uuids (set (map :block/uuid deleted-blocks))
          deleted-block-ids (set (map :db/id deleted-blocks))
          _ (when (seq deleted-block-uuids)
              (swap! worker-state/*deleted-block-uuid->db-id merge
                     (zipmap (map :block/uuid deleted-blocks)
                             (map :db/id deleted-blocks))))
          deleted-assets (keep (fn [id]
                                 (let [e (d/entity (:db-before tx-report) id)]
                                   (when (ldb/asset? e)
                                     {:block/uuid (:block/uuid e)
                                      :ext (:logseq.property.asset/type e)}))) deleted-block-ids)
          affected-keys (render-affected-keys/affected-keys tx-report)]
      {:tx-report tx-report
       :affected-keys affected-keys
       :deleted-block-uuids deleted-block-uuids
       :deleted-assets deleted-assets
       :pages pages
       :blocks blocks})
    (catch :default e
      (js/console.error e)
      (throw e))))

(defn invoke-hooks
  [_conn tx-report context]
  (invoke-hooks-default tx-report context))
