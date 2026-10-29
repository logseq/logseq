(ns logseq.outliner.page
  "Page-related fns for DB graphs"
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [logseq.common.config :as common-config]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.namespace :as ns-util]
            [logseq.common.uuid :as common-uuid]
            [logseq.db :as ldb]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.malli-schema :as db-malli-schema]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.build :as db-property-build]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.text :as text]
            [logseq.outliner.recycle :as outliner-recycle]
            [logseq.outliner.tx-meta :as outliner-tx-meta]
            [logseq.outliner.validate :as outliner-validate]))

(defn- page-ref-rewrite-targets
  "Collect entities that reference `page-entity` via node refs and need title rewrite."
  [page-entity]
  (let [refs (->> (:block/_refs page-entity)
                  ;; remove child or self that refed this page
                  (remove (fn [ref]
                            (or (= (:db/id ref) (:db/id page-entity))
                                (= (:db/id (:block/page ref)) (:db/id page-entity))))))
        id-ref->page #(db-content/content-id-ref->page % [page-entity])]
    (->> refs
         (keep (fn [ref]
                 (let [raw-title (:block/raw-title ref)
                       block-uuid (:block/uuid ref)]
                   (when raw-title
                     (let [content' (id-ref->page raw-title)]
                       (when (not= raw-title content')
                         (let [remaining-refs (->> (:block/refs ref)
                                                   (remove (fn [ref']
                                                             (= (:db/id ref') (:db/id page-entity))))
                                                   vec)]
                           {:ref-id (:db/id ref)
                            :ref-uuid block-uuid
                            :title content'
                            :refs remaining-refs})))))))
         seq)))

(defn- db-refs->page
  "Replace [[page name]] with page name."
  [page-entity]
  (let [page-id (:db/id page-entity)]
    (some->> (page-ref-rewrite-targets page-entity)
             (mapcat (fn [{:keys [ref-id title]}]
                       [[:db/retract ref-id :block/refs page-id]
                        {:db/id ref-id
                         :block/title title}])))))

(defn- db-refs->page-save-ops
  [page-entity]
  (some->> (page-ref-rewrite-targets page-entity)
           (keep (fn [{:keys [ref-uuid title refs]}]
                   (when ref-uuid
                     [:save-block [{:block/uuid ref-uuid
                                    :block/title title
                                    :block/refs refs}
                                   {}]])))
           seq
           vec))

(defn ^:api build-page-retract-tx
  "Build cleanup tx-data for deleting a schema page.
   This is pure and can be reused by sync repair."
  [db page & [{:keys [include-page-retract? today-page? skip-ref-title-rewrite?]
               :or {include-page-retract? true}}]]
  (let [page-id (:db/id page)
        page-blocks-tx-data (->> (:block/_page page)
                                 (keep (fn [block]
                                         (when (d/entity db [:block/uuid (:block/uuid block)])
                                           [:db/retractEntity [:block/uuid (:block/uuid block)]]))))
        property-pair-tx-data (when (ldb/property? page)
                                (->> (d/datoms db :avet (:db/ident page))
                                     (map (fn [d] [:db/retract (:e d) (:a d) (:v d)]))))
        restore-class-parent-tx (when (ldb/class? page)
                                  (->> (filter ldb/class? (:logseq.property.class/_extends page))
                                       (map (fn [p]
                                              {:db/id (:db/id p)
                                               :logseq.property.class/extends :logseq.class/Root}))))
        page-tx (when (and include-page-retract?
                           (d/entity db page-id))
                  [[:db/retractEntity page-id]])]
    (if today-page?
      page-blocks-tx-data
      (concat page-blocks-tx-data
              property-pair-tx-data
              restore-class-parent-tx
              (when-not skip-ref-title-rewrite? (db-refs->page page))
              page-tx))))

(defn ^:api today-journal-page?
  "Whether deleting the page only clears its blocks."
  [page]
  (when-let [day (:block/journal-day page)]
    (= (date-time-util/ms->journal-day (js/Date.)) day)))

(defn delete!
  "Deletes a page. Returns true if able to delete page. If unable to delete,
  calls error-handler fn and returns false.
  Rules:
  1. today page content is truncated but the page itself can't be deleted
  2. properties and tags will be hard retracted
  3. other pages will be moved to Recycle"
  [conn page-uuid & {:keys [persist-op? rename? error-handler deleted-by-uuid now-ms skip-ref-title-rewrite?]
                     :or {persist-op? true
                          error-handler (fn [{:keys [msg]}] (js/console.error msg))}}]
  (assert (uuid? page-uuid) (str ::delete! " wrong page-uuid: " (if page-uuid page-uuid "nil")))
  (when page-uuid
    (when-let [page (d/entity @conn [:block/uuid page-uuid])]
      (let [tx-meta (cond-> (outliner-tx-meta/ensure-outliner-ops
                             {:outliner-op :delete-page
                              :deleted-page (:block/title page)
                              :persist-op? persist-op?}
                             [:delete-page [page-uuid {:deleted-by-uuid deleted-by-uuid
                                                       :now-ms now-ms}]])
                      rename?
                      (assoc :source-outliner-op :rename-page)
                      skip-ref-title-rewrite?
                      (assoc :skip-ref-title-rewrite? true))]
        ;; TODO: maybe we should add $$$favorites to built-in pages?
        (cond
          (or (ldb/built-in? page) (ldb/hidden? page))
          (do
            (error-handler {:msg "Built-in page cannot be deleted"})
            false)

          (today-journal-page? page)
          (let [tx-data (build-page-retract-tx @conn page {:today-page? true})]
            (when (seq tx-data)
              (ldb/transact! conn tx-data tx-meta))
            {:truncated? true})

          (or (ldb/class? page) (ldb/property? page))
          (let [tx-data (build-page-retract-tx @conn page {:skip-ref-title-rewrite? skip-ref-title-rewrite?})]
            (ldb/transact! conn tx-data tx-meta)
            true)

          :else
          (let [ref-rewrite-tx-data (when-not skip-ref-title-rewrite? (db-refs->page page))
                ref-rewrite-save-ops (when-not skip-ref-title-rewrite? (db-refs->page-save-ops page))
                tx-data (concat ref-rewrite-tx-data
                                (outliner-recycle/recycle-page-tx-data @conn page {:deleted-by-uuid deleted-by-uuid
                                                                                   :now-ms now-ms}))
                tx-meta' (cond-> tx-meta
                           (seq ref-rewrite-save-ops)
                           (update :outliner-ops (fnil into []) ref-rewrite-save-ops))]
            (when (seq tx-data)
              (ldb/transact! conn tx-data tx-meta'))
            true))))))

(defn- throw-private-create-page-tag
  [tag-title]
  (throw (ex-info (str "New page can't set built-in tags: " (pr-str tag-title))
                  {:type :notification
                   :payload {:message (str "New page can't set built-in tags: " (pr-str tag-title))
                             :i18n-key :page.validation/cant-set-built-in-tags
                             :i18n-args [(pr-str tag-title)]
                             :type :error}})))

(defn- disallowed-private-create-page-tag?
  "Private tags cannot be applied to a new page. #Page is allowed because new
  pages already have it as their type tag."
  [ent]
  (contains? (disj ldb/private-tags :logseq.class/Page) (:db/ident ent)))

(defn- existing-class-for-title
  [db title]
  (when (string? title)
    (some->> (ldb/page-exists? db title #{:logseq.class/Tag})
             first
             (d/entity db))))

(defn- resolve-create-page-tag
  "Resolve a tag passed to page create.

  Ctrl-K `Foo #Tag` parses the tag without a db, so the tag map has a new uuid
  and no :db/ident. Creating a user class from that map would duplicate the
  built-in Tag class and fail graph validation. Look up an existing class by
  uuid or ident first; fall back to title only when ident is missing; reject
  private built-in tags; reuse public classes."
  [db tag]
  (let [v (cond
            (uuid? tag) (d/entity db [:block/uuid tag])
            (keyword? tag) (d/entity db tag)
            :else tag)]
    (cond
      (de/entity? v)
      (do
        (when (disallowed-private-create-page-tag? v)
          (throw-private-create-page-tag (:block/title v)))
        (:db/id v))

      (map? v)
      (let [by-uuid (when (:block/uuid v)
                      (d/entity db [:block/uuid (:block/uuid v)]))
            by-ident (when-let [ident (:db/ident v)]
                       (d/entity db ident))
            existing (or by-uuid
                         by-ident
                         (when (nil? (:db/ident v))
                           (existing-class-for-title db (:block/title v))))]
        (cond
          existing
          (do
            (when (disallowed-private-create-page-tag? existing)
              (throw-private-create-page-tag (:block/title existing)))
            (if by-uuid v (:db/id existing)))

          :else
          ;; Parsed tags from a db-less frontend parse can carry file-graph
          ;; :block/type, which is invalid on a class page.
          (db-class/build-new-class db (dissoc v :block/type))))

      :else
      v)))

(defn- resolved-tag-ident
  [db tag]
  (cond
    (keyword? tag)
    tag

    (integer? tag)
    (:db/ident (d/entity db tag))

    (map? tag)
    (or (:db/ident tag)
        (:db/ident (d/entity db (:db/id tag)))
        (when-let [block-uuid (:block/uuid tag)]
          (:db/ident (d/entity db [:block/uuid block-uuid]))))

    :else
    nil))

(defn- resolve-create-page-tags
  [db tags]
  (let [normalized-tags (cond
                          (nil? tags) []
                          (and (seq tags) (every? uuid? tags))
                          (mapv (fn [id] (d/entity db [:block/uuid id])) tags)
                          :else (vec tags))]
    (mapv #(resolve-create-page-tag db %) normalized-tags)))

(defn- build-page-tx [db properties page {:keys [class? tags class-ident-namespace]}]
  (when (:block/uuid page)
    (let [type-tag (if class? :logseq.class/Tag :logseq.class/Page)
          tags' (if (:block/journal-day page)
                  (or tags [])
                  (conj (vec (or tags [])) type-tag))
          page' (update page :block/tags
                        (fnil into [])
                        tags')
          property-vals-tx-m
          ;; Builds property values for built-in properties like logseq.property.pdf/file
          (db-property-build/build-property-values-tx-m
           page'
           (->> properties
                (keep (fn [[k v]]
                        ;; TODO: Pass in property type in order to support property
                        ;; types other than :default
                        (when (db-property/built-in-has-ref-value? k)
                          [k v])))
                (into {})))]
      (cond-> (if class?
                [(merge (db-class/build-new-class db page' {:ident-namespace class-ident-namespace})
                        ;; FIXME: new pages shouldn't have db/ident but converting property to tag still relies on this
                        (select-keys page' [:db/ident]))
                 [:db/retract [:block/uuid (:block/uuid page)] :block/tags :logseq.class/Page]]
                [page'])
        (seq property-vals-tx-m)
        (into (vals property-vals-tx-m))
        true
        (conj (merge {:block/uuid (:block/uuid page)}
                     properties
                     (db-property-build/build-properties-with-ref-values property-vals-tx-m)))))))

;; TODO: Revisit title cleanup as this was copied from file implementation
(defn ^:api sanitize-title
  [title]
  (let [title (-> (string/trim title)
                  (text/page-ref-un-brackets!))
        title (common-util/remove-boundary-slashes title)]
    title))

(defn- get-page-by-parent
  [db parent-id child-title class?]
  (some->>
   (d/q
    '[:find [?b ...]
      :in $ ?attribute ?p ?child-name
      :where
      [?b ?attribute ?p]
      [?b :block/name ?child-name]]
    db
    (if class? :logseq.property.class/extends :block/parent)
    parent-id
    (common-util/page-name-sanity-lc child-title))
   first
   (d/entity db)))

(defn- get-recycled-page-by-original-parent
  "A page in the Recycle that was deleted from under `parent-id`."
  [db parent-id child-title]
  (some->>
   (d/q
    '[:find [?b ...]
      :in $ ?p ?child-name
      :where
      [?b :logseq.property.recycle/original-parent ?p]
      [?b :block/name ?child-name]
      [?b :logseq.property/deleted-at]]
    db
    parent-id
    (common-util/page-name-sanity-lc child-title))
   first
   (d/entity db)))

(defn- page-with-parent-and-order
  "Apply to namespace pages"
  [db page & {:keys [parent]}]
  (let [library (ldb/get-built-in-page db common-config/library-page-name)]
    (when (nil? library)
      (throw (ex-info "Library page doesn't exist" {})))
    (assoc page
           :block/parent (or parent (:db/id library))
           :block/order (db-order/gen-key))))

(defn- ^:large-vars/cleanup-todo split-namespace-pages
  [db page date-formatter create-class?]
  (let [{:block/keys [title] block-uuid :block/uuid} page]
    (->>
     (if (and (or (entity-util/class? page)
                  (entity-util/page? page))
              (ns-util/namespace-page? title))
       (let [class? (entity-util/class? page)
             parts (->> (string/split title ns-util/parent-re)
                        (map string/trim)
                        (remove string/blank?))
             pages (reduce
                    (fn [pages [idx part]]
                      (let [last-part? (= idx (dec (count parts)))
                            parent (peek pages)
                            ;; a part exists only under the page found for the
                            ;; part before it, not under any page with that name
                            page (cond
                                   (zero? idx)
                                   (ldb/get-page db part)

                                   (de/entity? parent)
                                   ;; a recycled page is found by its original
                                   ;; parent, and restored like a recycled root
                                   (or (get-page-by-parent db (:db/id parent) part create-class?)
                                       (when-not create-class?
                                         (get-recycled-page-by-original-parent db (:db/id parent) part))))
                            result (or page
                                       (gp-block/page-name->map part db true date-formatter
                                                                {:page-uuid (when last-part? block-uuid)
                                                                 :skip-existing-page-check? true
                                                                 :class? class?}))]
                        (conj pages result)))
                    []
                    (map-indexed vector parts))]
         (cond
           (and (not class?) (not (every? ldb/internal-page? pages)))
           (throw (ex-info "Cannot create this page unless all parents are pages"
                           {:type :notification
                            :payload {:message "Cannot create this page unless all parents are pages."
                                      :i18n-key :page.validation/parents-must-be-pages
                                      :type :warning}}))

           (and class? (not (every? ldb/class? pages)))
           (throw (ex-info "Cannot create this tag unless all parents are tags"
                           {:type :notification
                            :payload {:message "Cannot create this tag unless all parents are tags."
                                      :i18n-key :class.validation/parents-must-be-tags
                                      :type :warning}}))

           :else
           (map-indexed
            (fn [idx page]
              (let [parent-eid (when (> idx 0)
                                 (when-let [id (:block/uuid (nth pages (dec idx)))]
                                   [:block/uuid id]))]
                (if class?
                  (cond
                    (and (de/entity? page) (ldb/class? page))
                    (assoc page :logseq.property.class/extends parent-eid)

                    (de/entity? page) ; page exists but not a class, avoid converting here because this could be troublesome.
                    nil

                    (zero? idx)
                    (db-class/build-new-class db page)

                    :else
                    (db-class/build-new-class db (assoc page :logseq.property.class/extends parent-eid)))
                  (if (de/entity? page)
                    page
                    (page-with-parent-and-order db page {:parent parent-eid})))))
            pages)))
       [page])
     (remove nil?))))

(defn- recycled-root
  "The entity in `entity`'s parent chain, itself included, that was put in the Recycle."
  [entity]
  (loop [entity entity
         seen #{}]
    (when (and entity (not (contains? seen (:db/id entity))))
      (if (:logseq.property/deleted-at entity)
        entity
        (recur (:block/parent entity) (conj seen (:db/id entity)))))))

(defn- split-namespace-pages-restoring-recycled
  "`split-namespace-pages`, after restoring the recycled trees its existing pages
  lie in, so a page created under them is not born inside the Recycle. Each
  restore is planned against the db as the restores before it leave it, and the
  pages are looked up again after it, so a page the restore brings back (or
  re-attaches under its parent) is found instead of created a second time.
  Returns `{:pages .. :restore-tx ..}`."
  [db page date-formatter create-class?]
  (loop [db' db
         restore-tx []]
    (let [pages (split-namespace-pages db' page date-formatter create-class?)
          recycled (some->> pages
                            (some #(when (and (de/entity? %) (ldb/recycled? %)) %))
                            recycled-root)
          tx (some->> recycled (outliner-recycle/restore-tx-data db') (remove nil?) seq)]
      (if tx
        (recur (:db-after (d/with db' tx)) (into restore-tx tx))
        {:pages pages
         :restore-tx restore-tx}))))

(defn ^:large-vars/cleanup-todo ^:api create
  "Pure function without side effects"
  [db title*
   {uuid' :uuid
    :keys [tags properties persist-op?
           class? journal? today-journal? split-namespace? class-ident-namespace
           encrypted-title? encrypted-name]
    :or   {properties               nil
           persist-op?              true}
    :as options}]
  (let [date-formatter (:logseq.property.journal/title-format (entity-plus/entity-memoized db :logseq.class/Journal))
        resolved-tags (resolve-create-page-tags db tags)
        class? (or class? (some (fn [t] (= :logseq.class/Tag (resolved-tag-ident db t))) resolved-tags))
        class-ident-namespace? (and class? class-ident-namespace (string? class-ident-namespace))
        title (if encrypted-title? title* (sanitize-title title*))
        _ (when-not encrypted-title?
            (outliner-validate/validate-page-title-no-hashtag title {:node {:block/title title}}))
        types (cond class?
                    #{:logseq.class/Tag}
                    (or journal? today-journal?)
                    #{:logseq.class/Journal}
                    (seq resolved-tags)
                    (set (keep #(resolved-tag-ident db %) resolved-tags))
                    :else
                    #{:logseq.class/Page})
        existing-names-page (ldb/page-exists? db title types)
        journal-page-uuid (some-> (gp-block/page-name->map title db false date-formatter
                                                           {:class? class?
                                                            :skip-existing-page-check? true})
                                  :block/uuid)
        existing-page-by-journal-uuid (when (uuid? journal-page-uuid)
                                        (d/entity db [:block/uuid journal-page-uuid]))
        existing-page-id (if class-ident-namespace?
                           (some->> existing-names-page
                                    (filter #(try (when-let [e (d/entity db %)]
                                                    (let [ns' (namespace (:db/ident e))]
                                                      (= (str ns') class-ident-namespace)))
                                                  (catch :default _ false)))
                                    (first))
                           (first existing-names-page))
        existing-page (or (some->> existing-page-id (d/entity db))
                          existing-page-by-journal-uuid)]
    (if (and existing-page
             (or (:block/journal-day existing-page)
                 (not (:block/parent existing-page))
                 (ldb/recycled? existing-page)))
      (let [tx-meta {:persist-op? persist-op?
                     :outliner-op :save-block}]
        (cond
          (and class?
               (not (ldb/class? existing-page))
               (ldb/internal-page? existing-page))
          ;; Convert existing page to class
          (let [tx-data [(merge (db-class/build-new-class db
                                                          (select-keys existing-page [:block/title :block/uuid :block/created-at])
                                                          (when class-ident-namespace?
                                                            {:ident-namespace class-ident-namespace}))
                                (select-keys existing-page [:db/ident]))
                         [:db/retract [:block/uuid (:block/uuid existing-page)] :block/tags :logseq.class/Page]]]
            {:tx-meta tx-meta
             :tx-data tx-data
             :page-uuid (:block/uuid existing-page)
             :title (:block/title existing-page)})

          (ldb/recycled? existing-page)
          (let [options' (assoc options :uuid (:block/uuid existing-page))
                tx-meta' (outliner-tx-meta/ensure-outliner-ops
                          {:persist-op? persist-op?
                           :outliner-op :create-page}
                          [:create-page [title options']])]
            {:tx-meta tx-meta'
             :tx-data (outliner-recycle/restore-tx-data db existing-page)
             :page-uuid (:block/uuid existing-page)
             :title (:block/title existing-page)})

          ;; Just return existing page info
          :else
          {:page-uuid (:block/uuid existing-page)
           :title (:block/title existing-page)}))
      (let [page (cond-> (gp-block/page-name->map title db true date-formatter
                                                {:class? class?
                                                 :page-uuid (when (uuid? uuid') uuid')
                                                 :skip-existing-page-check? true})
                   encrypted-title? (assoc :block/name encrypted-name))
            [page parents' restore-tx] (if (and (not (:block/journal-day page))
                                                (not encrypted-title?)
                                                (text/namespace-page? title)
                                                split-namespace?)
                                         (let [{:keys [pages restore-tx]}
                                               (split-namespace-pages-restoring-recycled db page date-formatter class?)]
                                           [(last pages) (butlast pages) restore-tx])
                                         [page nil nil])]
        (when (and page (or (nil? (:db/ident page))
                            ;; New page creation must not override built-in entities
                            (not (db-malli-schema/internal-ident? (:db/ident page)))))
          ;; Don't validate journal names because they can have '/', nor
          ;; encrypted titles which are opaque ciphertext packages
          (when-not (or encrypted-title?
                        (contains? types :logseq.class/Journal)
                        (contains? (set (:block/tags page)) :logseq.class/Journal))
            (outliner-validate/validate-page-title-characters (str (:block/title page)) {:node page})
            (doseq [parent parents']
              (outliner-validate/validate-page-title-characters (str (:block/title parent)) {:node parent})))

          (let [page-uuid (if-let [journal-day (:block/journal-day page)]
                            (common-uuid/gen-uuid :journal-page-uuid journal-day)
                            (:block/uuid page))
                ;; the namespaced page already exists under its parents
                existing-page? (de/entity? page)
                page (if existing-page? page (assoc page :block/uuid page-uuid))
                page-txs (when-not existing-page?
                           (build-page-tx db properties page
                                          {:class? class?
                                           :tags resolved-tags
                                           :class-ident-namespace class-ident-namespace}))
                txs (concat
                     restore-tx
                     ;; transact doesn't support entities
                     (remove de/entity? parents')
                     page-txs)
                tx-meta (cond-> (outliner-tx-meta/ensure-outliner-ops
                                 {:persist-op? persist-op?
                                  :outliner-op :create-page}
                                 [:create-page [title options]])
                          today-journal?
                          (assoc :create-today-journal? true
                                 :today-journal-name title))]
            {:tx-meta tx-meta
             :tx-data txs
             :title title
             :page-uuid page-uuid}))))))

(defn create!
  [conn title opts]
  (let [{:keys [tx-meta tx-data title page-uuid]} (create @conn title opts)]
    (when (seq tx-data)
      (ldb/transact! conn tx-data tx-meta))
    [title page-uuid]))
