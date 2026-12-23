(ns logseq.db.common.initial-data
  "Provides db helper fns for graph initialization and lazy loading entities"
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [logseq.common.config :as common-config]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.db :as db-db]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.rules :as rules]))

;; FIXME: For DB graph built-in pages, look up by name -> uuid like
;; get-built-in-page instead of this approach which is more error prone
(defn get-first-page-by-name
  "Resolve a stored page name or an exact current/default-format journal title."
  [db page-name]
  (when (and db (string? page-name))
    (let [stored-ids (sort (map :e (entity-util/get-pages-by-name db page-name)))
          stored-id (first stored-ids)
          stored-page (when stored-id (d/entity db stored-id))]
      (or (when-not (entity-util/journal? stored-page)
            stored-id)
          ;; Preserve ordinary page lookup when a journal's custom name collides.
          (when-let [day (and (next stored-ids) (:block/journal-day stored-page))]
            (when (not= (:block/name stored-page)
                        (common-util/page-name-sanity-lc
                         (date-time-util/int->journal-title day date-time-util/default-journal-title-formatter)))
              (some #(when-not (entity-util/journal? (d/entity db %)) %) (next stored-ids))))
          (when-let [formatter (:logseq.property.journal/title-format (d/entity db :logseq.class/Journal))]
            (let [normalized-name (common-util/page-name-sanity-lc page-name)]
              (some (fn [format]
                      (let [journal-day (date-time-util/journal-title->int page-name [format])]
                        (when (and journal-day
                                   (= normalized-name
                                      (common-util/page-name-sanity-lc
                                       (date-time-util/int->journal-title journal-day format))))
                          (:e (first (d/datoms db :avet :block/journal-day journal-day))))))
                    (distinct [formatter date-time-util/default-journal-title-formatter]))))
          stored-id))))

(defn get-first-page-by-title
  "Return the oldest non-journal page's db id for :block/title.
  Journals are identified by :block/journal-day, not title."
  [db page-name]
  {:pre [(string? page-name)]}
  (->> (d/datoms db :avet :block/title page-name)
       (filter (fn [d]
                 (let [e (d/entity db (:e d))]
                   (and (entity-util/page? e)
                        (not (entity-util/journal? e))))))
       (map :e)
       sort
       first))

(defn get-block-alias
  [db eid]
  (->>
   (d/q
    '[:find [?e ...]
      :in $ ?eid %
      :where
      (alias ?eid ?e)]
    db
    eid
    (:alias rules/rules))
   distinct))

(defn- datom-v
  [db eid attr]
  (some-> (first (d/datoms db :eavt eid attr)) :v))

(defn- datom-vs
  [db eid attr]
  (map :v (d/datoms db :eavt eid attr)))

(defn- get-block-alias-ids
  [db eid]
  (distinct
   (concat
    (datom-vs db eid :block/alias)
    (map :e (d/datoms db :avet :block/alias eid)))))

(defn- hidden-eid-pred
  [db]
  (let [*cache (volatile! {})]
    (letfn [(hidden? [eid seen]
              (cond
                (nil? eid)
                false

                (contains? @*cache eid)
                (get @*cache eid)

                (contains? seen eid)
                false

                :else
                (let [result (boolean
                              (or (datom-v db eid :logseq.property/hide?)
                                  (datom-v db eid :logseq.property/deleted-at)
                                  (hidden? (datom-v db eid :block/parent) (conj seen eid))))]
                  (vswap! *cache assoc eid result)
                  result)))]
      (fn [eid]
        (hidden? eid #{})))))

(defn- hidden-ref-id-pred
  ([db id]
   (hidden-ref-id-pred db id (hidden-eid-pred db)))
  ([db id hidden-eid?]
   (let [entity (d/entity db id)
         entity-ident (:db/ident entity)
         page-ids (set (cons id (get-block-alias-ids db id)))
         class-ids (when (entity-util/class? entity)
                     (let [children (db-class/get-structured-children db id)]
                       (set (conj children id))))]
     (fn [ref-eid]
       (or
        (contains? page-ids ref-eid)
        (contains? page-ids (datom-v db ref-eid :block/page))
        (= id (datom-v db ref-eid :logseq.property/view-for))
        (hidden-eid? (datom-v db ref-eid :block/page))
        (hidden-eid? ref-eid)
        (and class-ids
             (some class-ids (datom-vs db ref-eid :block/tags)))
        (and entity-ident
             (seq (d/datoms db :eavt ref-eid entity-ident))))))))

(comment
  (defn- get-built-in-files
    [db]
    (let [files ["logseq/config.edn"
                 "logseq/custom.css"
                 "logseq/custom.js"]]
      (map #(d/pull db '[*] [:file/path %]) files))))

(defn- get-all-files
  [db]
  (->> (d/datoms db :avet :file/path)
       (mapcat (fn [e] (d/datoms db :eavt (:e e))))))

(defn- with-block-refs
  [db block]
  (update block :block/refs (fn [refs] (map (fn [ref] (d/pull db '[*] (:db/id ref))) refs))))

(defn with-parent
  [db block]
  (cond
    (:block/page block)
    (let [parent (when-let [e (d/entity db (:db/id (:block/parent block)))]
                   (select-keys e [:db/id :block/uuid]))]
      (->>
       (assoc block :block/parent parent)
       (common-util/remove-nils-non-nested)
       (with-block-refs db)))

    :else
    block))

(comment
  (defn- with-block-link
    [db block]
    (if (:block/link block)
      (update block :block/link (fn [link] (d/pull db '[*] (:db/id link))))
      block)))

(defn get-block-children-ids
  "Returns children ids, notice the result doesn't include property value children ids."
  [db block-eid & {:keys [include-collapsed-children?]
                   :or {include-collapsed-children? true}}]
  (when-let [eid (:db/id (d/entity db block-eid))]
    (let [seen (volatile! #{})]
      (loop [eids-to-expand [eid]]
        (when (seq eids-to-expand)
          (let [children
                (mapcat (fn [eid]
                          (let [e (d/entity db eid)]
                            (when (or include-collapsed-children?
                                      (not (:block/collapsed? e))
                                      (entity-util/page? e))
                              (:block/_parent e)))) eids-to-expand)
                ids-to-add (keep :db/id children)]
            (vswap! seen (partial apply conj) ids-to-add)
            (recur (keep :db/id children)))))
      @seen)))

(defn get-block-children
  "Including nested children, notice the result doesn't include property values."
  {:arglists '([db eid & {:keys [include-collapsed-children?]}])}
  [db eid & {:as opts}]
  (let [ids (get-block-children-ids db eid opts)]
    (when (seq ids)
      (map (fn [id] (d/entity db id)) ids))))

(defn get-block-full-children-ids
  "Including nested, collapsed and property value children."
  {:arglists '([db block-eid])}
  [db block-eid]
  (d/q
   '[:find [?c ...]
     :in $ ?id %
     :where
     (parent ?id ?c)]
   db
   block-eid
   (:parent rules/rules)))

(defn get-block-content-children-ids
  "Transitive :block/parent descent like get-block-full-children-ids, but the
   walk STOPS at nested pages: a child entity that is itself a page is not
   part of the enclosing block's content — the nested page is its own page
   and its content blocks belong to it. Returns
   {:content-ids [...] :page-ids [...]}:
   - :content-ids — non-page descendants, never reaching inside a nested page
   - :page-ids — page entities encountered as descendants of the walked
     content, so callers that delete or move the subtree can DETACH the
     pages (retract parent/order/page) rather than retract or reassign them.
   The visited set guards parent cycles."
  {:arglists '([db block-eid])}
  [db block-eid]
  ;; A nil value would scan every parent in the AVET index.
  (loop [eids-to-expand (when-let [eid (:db/id (d/entity db block-eid))] [eid])
         seen #{}
         content-ids []
         page-ids []]
    (if (seq eids-to-expand)
      (let [children (->> eids-to-expand
                          ;; Read the parent index so property and closed values are
                          ;; included even when Entity extensions are unavailable.
                          (mapcat #(d/datoms db :avet :block/parent %))
                          (remove #(contains? seen (:e %)))
                          (map #(d/entity db (:e %))))
            pages (filter entity-util/page? children)
            content (remove entity-util/page? children)]
        (recur (mapv :db/id content)
               (into seen (map :db/id) children)
               (into content-ids (map :db/id) content)
               (into page-ids (map :db/id) pages)))
      {:content-ids content-ids
       :page-ids page-ids})))

(defn- with-raw-title
  [m entity]
  (if-let [raw-title (:block/raw-title entity)]
    (assoc m :block/title raw-title)
    m))

(defn- entity->map
  [entity & {:keys [level properties]
             :or {level 0}}]
  (let [opts {:level (inc level)}
        f (if (> level 0)
            identity
            (fn [e]
              (keep (fn [[k v]]
                      (when (or (empty? properties) (properties k))
                        (let [v' (cond
                                   (= k :block/parent)
                                   (:db/id v)
                                   (= k :block/tags)
                                   (map #(select-keys % [:db/id]) v)
                                   (= k :logseq.property/created-by-ref)
                                   (:db/id v)
                                   (de/entity? v)
                                   (entity->map v opts)
                                   (and (coll? v) (every? de/entity? v))
                                   (map #(entity->map % opts) v)
                                   :else
                                   v)]
                          [k v'])))
                    e)))
        m (->> (f entity)
               (into {}))]
    (-> m
        (with-raw-title entity)
        (assoc :db/id (:db/id entity)))))

(defn hidden-ref-pred
  "Build a predicate that determines if a ref block should be hidden for `id`.
   Reuses cached class/tag context so callers can check many refs efficiently."
  [db id]
  (let [entity (d/entity db id)
        entity-ident (:db/ident entity)
        page-ids (set (cons id (get-block-alias db id)))
        class-ids (when (entity-util/class? entity)
                    (let [children (db-class/get-structured-children db id)]
                      (set (conj children id))))]
    (fn [ref-block]
      (or
       (contains? page-ids (:db/id ref-block))
       (contains? page-ids (:db/id (:block/page ref-block)))
       (= id (:db/id (:logseq.property/view-for ref-block)))
       (entity-util/hidden? (:block/page ref-block))
       (entity-util/hidden? ref-block)
       (and class-ids
            (some class-ids (map :db/id (:block/tags ref-block))))
       (and entity-ident
            (some? (get ref-block entity-ident)))))))

(defn get-block-refs
  [db id]
  (let [with-alias (->> (get-block-alias db id)
                        (cons id)
                        distinct)
        hidden-ref?* (hidden-ref-pred db id)]
    (some->> with-alias
             (map #(d/entity db %))
             (mapcat :block/_refs)
             (remove hidden-ref?*))))

(defn get-block-refs-count
  "Exact inbound refs count. With `limit`, returns nil once the count would
   exceed it, so callers can defer heavy pages to an on-demand count instead
   of scanning the block's whole inbound ref set during rendering."
  ([db id]
   (get-block-refs-count db id nil))
  ([db id limit]
   (let [with-alias (->> (get-block-alias-ids db id)
                         (cons id)
                         distinct)
         hidden-ref?* (hidden-ref-id-pred db id)]
     (reduce
      (fn [total alias-id]
        (let [n (reduce (fn [n datom]
                          (if (and limit (> n limit))
                            (reduced n)
                            (if (hidden-ref?* (:e datom))
                              n
                              (inc n))))
                        total
                        (d/datoms db :avet :block/refs alias-id))]
          (if (and limit (> n limit))
            (reduced nil)
            n)))
      0
      with-alias))))

(defn ^:large-vars/cleanup-todo get-block-and-children
  [db id-or-page-name {:keys [children? properties include-collapsed-children?]
                       :or {include-collapsed-children? false}}]
  (let [block (let [eid (cond (uuid? id-or-page-name)
                              [:block/uuid id-or-page-name]
                              (integer? id-or-page-name)
                              id-or-page-name
                              :else nil)]
                (cond
                  eid
                  (d/entity db eid)
                  (string? id-or-page-name)
                  (d/entity db (get-first-page-by-name db (name id-or-page-name)))
                  :else
                  nil))
        block-refs-count? (some #{:block.temp/refs-count} properties)]
    (when block
      ;; (prn :debug :get-block (:db/id block) (:block/title block) :children? children?
      ;;      :include-collapsed-children? include-collapsed-children?)
      (let [children (when children?
                       (let [children-blocks (get-block-children db (:db/id block) {:include-collapsed-children? include-collapsed-children?})
                             large-page? (>= (count children-blocks) 100)
                             children (let [children' (if large-page?
                                                        (:block/_parent block)
                                                        children-blocks)]
                                        (->> children'
                                             (remove (fn [e] (:block/closed-value-property e)))))
                             children-ids (set (map :db/id children))]
                         (map
                          (fn [block]
                            (let [collapsed? (:block/collapsed? block)]
                              (-> block
                                  (entity->map)
                                  (assoc :block.temp/has-children? (some? (:block/_parent block))
                                         :block.temp/load-status (if (and (not collapsed?)
                                                                          (or (and large-page?
                                                                                   (every? children-ids (map :db/id (:block/_parent block))))
                                                                              (not large-page?)))
                                                                   :full
                                                                   :self)))))
                          children)))
            block' (cond-> (entity->map block {:properties (set properties)})
                     block-refs-count?
                     (assoc :block.temp/refs-count (get-block-refs-count db (:db/id block)))
                     true
                     (assoc :block.temp/load-status (cond
                                                      (and children? include-collapsed-children? (empty? properties))
                                                      :full
                                                      (and children? (empty? properties))
                                                      :children
                                                      :else
                                                      :self)
                            :block.temp/has-children? (some? (first (d/datoms db :avet :block/parent (:db/id block))))))]
        (cond->
         {:block block'}
          children?
          (assoc :children children))))))

(defn get-latest-journals
  "Returns journal entities ordered by journal-day descending, lazily.
   Callers can `(take n)` to bound the work to the requested page size."
  [db]
  (let [today (date-time-util/date->int (js/Date.))]
    (->> (d/rseek-datoms db :avet :block/journal-day today)
         (take-while #(= :block/journal-day (:a %)))
         (keep (fn [d]
                 (when (<= (:v d) today)
                   (let [e (d/entity db (:e d))]
                     (when (and (entity-util/journal? e)
                                (:db/id e)
                                (not (entity-util/recycled? e)))
                       e)))))
         (common-util/distinct-by :db/id))))

(defn- get-structured-datoms
  [db]
  (let [class-property-id (:db/id (d/entity db :logseq.class/Property))]
    (->> (concat
          (d/datoms db :avet :block/tags :logseq.class/Tag)
          (d/datoms db :avet :block/tags :logseq.class/Property)
          (d/datoms db :avet :block/closed-value-property))
         (mapcat (fn [d]
                   (let [block-datoms (d/datoms db :eavt (:e d))
                         property-description-datoms
                         (when (= (:v d) class-property-id)
                           (when-let [desc (:logseq.property/description (d/entity db (:e d)))]
                             (d/datoms db :eavt (:db/id desc))))]
                     (if (seq property-description-datoms)
                       (concat block-datoms property-description-datoms)
                       block-datoms)))))))

(defn- get-favorites
  "Favorites page and its blocks"
  [db]
  (let [page-id (get-first-page-by-name db common-config/favorites-page-name)
        block (d/entity db page-id)
        children (:block/_page block)]
    (when block
      (concat (d/datoms db :eavt (:db/id block))
              (->> (keep :block/link children)
                   (mapcat (fn [l]
                             (d/datoms db :eavt (:db/id l)))))
              (mapcat (fn [child]
                        (d/datoms db :eavt (:db/id child)))
                      children)))))

(defn get-recent-updated-pages
  [db]
  (when db
    (some->>
     (d/datoms db :avet :block/updated-at)
     rseq
     (keep (fn [datom]
             (let [page (first (d/datoms db :eavt (:e datom) :block/page))]
               (when-not (or page
                             (let [title (:v (first (d/datoms db :eavt (:e datom) :block/title)))]
                               (string/blank? title)))
                 (let [e (d/entity db (:e datom))]
                   (when (and
                          (entity-util/page? e)
                          (not (entity-util/hidden? e)))
                     e))))))
     (take 15))))

(defn- get-all-user-datoms
  [db]
  (when (d/entity db :logseq.property.user/email)
    (->> (d/datoms db :avet :logseq.property.user/email)
         (mapcat
          (fn [d] (d/datoms db :eavt (:e d)))))))

(defn- get-list-style-values
  [db]
  (->> (d/datoms db :avet :logseq.property/order-list-type)
       (map :v)
       (distinct)
       (mapcat (fn [v] (d/datoms db :eavt v)))))

(defn get-initial-data
  "Returns current database schema and initial data"
  [db]
  (let [_ (reset! db-order/*max-key (db-order/get-max-order db))
        schema (:schema db)
        idents (mapcat (fn [id]
                         (when-let [e (d/entity db id)]
                           (d/datoms db :eavt (:db/id e))))
                       [:logseq.kv/db-type
                        :logseq.kv/schema-version
                        :logseq.kv/graph-uuid
                        :logseq.kv/local-graph-uuid
                        :logseq.kv/graph-rtc-e2ee?
                        :logseq.kv/graph-remote?
                        :logseq.kv/latest-code-lang
                        :logseq.kv/graph-backup-folder
                        :logseq.property/empty-placeholder])
        favorites (get-favorites db)
        recent-updated-pages (let [pages (get-recent-updated-pages db)]
                               (mapcat (fn [p] (d/datoms db :eavt (:db/id p))) pages))
        all-files (get-all-files db)
        structured-datoms (get-structured-datoms db)
        user-datoms (get-all-user-datoms db)
        list-style-datoms (get-list-style-values db)
        pages-datoms (let [contents-id (get-first-page-by-title db "Contents")
                           capture-page-id (:db/id (db-db/get-built-in-page db common-config/quick-add-page-name))
                           views-id (get-first-page-by-title db common-config/views-page-name)
                           recycle-id (get-first-page-by-title db "Recycle")]
                       (mapcat #(d/datoms db :eavt %)
                               (remove nil? [contents-id capture-page-id views-id recycle-id])))
        data (->> (concat idents
                          structured-datoms
                          user-datoms
                          list-style-datoms
                          favorites
                          recent-updated-pages
                          all-files
                          pages-datoms)
                  distinct
                  (remove (fn [d]
                            (contains? #{:block/created-at :block/updated-at
                                         :block/tx-id :logseq.property/created-by-ref}
                                       (:a d)))))]
    {:schema schema
     :initial-data data}))
