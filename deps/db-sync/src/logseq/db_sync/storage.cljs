(ns logseq.db-sync.storage
  (:require
   [cljs-bean.core :as bean]
   [clojure.string :as string]
   [clojure.walk :as walk]
   [datascript.core :as d]
   [datascript.storage :refer [IStorage]]
   [logseq.db-sync.checksum :as sync-checksum]
   [logseq.db-sync.common :as common]
   [logseq.db.common.normalize :as db-normalize]
   [logseq.db.common.sqlite :as common-sqlite]
   [logseq.db.frontend.schema :as db-schema]))

(defn- duplicate-column-error?
  [error column-name]
  (let [message (-> (or (ex-message error) (some-> error .-message) (str error))
                    string/lower-case)]
    (and (string/includes? message "duplicate column")
         (string/includes? message (string/lower-case column-name)))))

(defn- ensure-tx-log-column!
  [sql column-name]
  (try
    (common/sql-exec sql (str "alter table tx_log add column " column-name " TEXT"))
    (catch :default error
      (when-not (duplicate-column-error? error column-name)
        (throw error)))))

(defn- ensure-history-entity-column!
  [sql column-definition]
  (let [column-name (first (string/split column-definition #" "))]
    (try
      (common/sql-exec sql (str "alter table history_entity_version add column " column-definition))
      (catch :default error
        (when-not (duplicate-column-error? error column-name)
          (throw error))))))

(defn- tx-log-column? [sql column-name]
  (boolean
   (seq (common/get-sql-rows
         (common/sql-exec sql
                          "select name from pragma_table_info('tx_log') where name = ?"
                          column-name)))))

(defn init-schema! [sql]
  (common/sql-exec sql "create table if not exists kvs (addr INTEGER primary key, content TEXT, addresses JSON)")
  (common/sql-exec sql
                   (str "create table if not exists tx_log ("
                        "t INTEGER primary key,"
                        "tx TEXT not null,"
                        "created_at INTEGER"
                        ");"))
  (ensure-tx-log-column! sql "outliner_op")
  (ensure-tx-log-column! sql "tx_id")
  (ensure-tx-log-column! sql "username")
  (common/sql-exec sql
                   (str "create table if not exists tx_page ("
                        "t INTEGER not null,"
                        "page_uuid TEXT not null,"
                        "primary key (t, page_uuid)"
                        ");"))
  (common/sql-exec sql "create index if not exists tx_page_page_t on tx_page(page_uuid, t desc)")
  (common/sql-exec sql "create index if not exists tx_log_created_at on tx_log(created_at)")
  (common/sql-exec sql
                   (str "create table if not exists history_entity_version ("
                        "version INTEGER not null,"
                        "eid INTEGER not null,"
                        "uuid TEXT,"
                        "page_eid INTEGER,"
                        "parent_eid INTEGER,"
                        "page_uuid TEXT,"
                        "parent_uuid TEXT,"
                        "payload TEXT,"
                        "baseline_page_eid INTEGER,"
                        "baseline_parent_eid INTEGER,"
                        "baseline_page_uuid TEXT,"
                        "baseline_parent_uuid TEXT,"
                        "baseline_payload TEXT,"
                        "title TEXT,"
                        "block_order TEXT,"
                        "baseline_title TEXT,"
                        "baseline_block_order TEXT,"
                        "outline_excluded INTEGER not null default 0,"
                        "baseline_outline_excluded INTEGER not null default 0,"
                        "primary key (version, eid)"
                        ");"))
  (ensure-history-entity-column! sql "uuid TEXT")
  (ensure-history-entity-column! sql "page_uuid TEXT")
  (ensure-history-entity-column! sql "parent_uuid TEXT")
  (ensure-history-entity-column! sql "baseline_page_eid INTEGER")
  (ensure-history-entity-column! sql "baseline_parent_eid INTEGER")
  (ensure-history-entity-column! sql "baseline_page_uuid TEXT")
  (ensure-history-entity-column! sql "baseline_parent_uuid TEXT")
  (ensure-history-entity-column! sql "baseline_payload TEXT")
  (ensure-history-entity-column! sql "title TEXT")
  (ensure-history-entity-column! sql "block_order TEXT")
  (ensure-history-entity-column! sql "baseline_title TEXT")
  (ensure-history-entity-column! sql "baseline_block_order TEXT")
  (ensure-history-entity-column! sql "outline_excluded INTEGER not null default 0")
  (ensure-history-entity-column! sql "baseline_outline_excluded INTEGER not null default 0")
  (common/sql-exec sql "delete from history_entity_version where uuid is null")
  (common/sql-exec sql "create index if not exists history_entity_asof on history_entity_version(uuid, version desc)")
  (common/sql-exec sql "create index if not exists history_entity_page on history_entity_version(page_uuid, version)")
  (common/sql-exec sql "create index if not exists history_entity_baseline_page on history_entity_version(baseline_page_uuid, version)")
  (common/sql-exec sql "create index if not exists history_entity_parent on history_entity_version(parent_uuid, version)")
  (common/sql-exec sql "create index if not exists history_entity_baseline_parent on history_entity_version(baseline_parent_uuid, version)")
  (common/sql-exec sql
                   (str "create table if not exists sync_meta ("
                        "key TEXT primary key,"
                        "value TEXT"
                        ");")))

(defn- select-one [sql sql-str & args]
  (first (common/get-sql-rows (apply common/sql-exec sql sql-str args))))

(defn- kvs-rows [sql query & args]
  (mapv (fn [row] [(aget row "addr") (aget row "content") (aget row "addresses")])
        (common/get-sql-rows (apply common/sql-exec sql query args))))

(def ^:private reachable-index-addresses-sql
  (str "with recursive reachable(addr) as ("
       " select cast(value as integer) from json_each(?)"
       " union"
       " select cast(child.value as integer) from reachable"
       " join kvs on kvs.addr = reachable.addr"
       " join json_each(kvs.addresses) as child"
       ") select addr from reachable"))

(defn- index-address [value]
  ;; OCaml DataScript writes decimal strings. CLJS DataScript writes integers.
  (let [addr (if (and (string? value) (re-matches #"[1-9][0-9]*" value))
               (js/Number value)
               value)]
    (when (and (js/Number.isSafeInteger addr) (pos? addr))
      addr)))

(defn- index-roots [metadata-content]
  (when metadata-content
    (let [{:keys [eavt aevt avet]} (common/read-transit metadata-content)
          roots (mapv index-address [eavt aevt avet])]
      (when (every? some? roots)
        (js/JSON.stringify (to-array roots))))))

(defn snapshot-index-complete?
  "Check the stored root and every reachable index address without decoding the nodes."
  [sql]
  (let [content (some-> (select-one sql "select content from kvs where addr = 0")
                        (aget "content"))
        roots (try (index-roots content)
                   (catch :default _ nil))]
    (and (some? roots)
         (nil? (select-one sql
                           (str "select reachable.addr from (" reachable-index-addresses-sql ") as reachable"
                                " left join kvs as node on node.addr = reachable.addr"
                                " where node.content is null limit 1")
                           roots)))))

(defn snapshot-index
  "Capture DataScript's mutable metadata rows and the immutable node addresses they reference."
  [sql]
  (let [metadata-rows (kvs-rows sql "select addr, content, addresses from kvs where addr in (0, 1) order by addr")
        roots (index-roots (some (fn [[addr content]] (when (= addr 0) content)) metadata-rows))]
    {:metadata-rows metadata-rows
     :node-addresses (if roots
                       (mapv #(aget % "addr")
                             (common/get-sql-rows
                              (common/sql-exec sql
                                               (str "select addr from (" reachable-index-addresses-sql ") order by addr")
                                               roots)))
                       [])}))

(def ^:private snapshot-node-page-sql
  ;; Walk the pinned addresses in order. The first row can exceed the budget
  ;; so snapshots with a large existing node still make progress.
  (str "select addr, content, addresses from kvs where addr in ("
       " with recursive config(addresses, max_bytes) as (values (?, ?)),"
       " page(idx, addr, byte_count) as ("
       "   values (-1, null, 0)"
       "   union all"
       "   select page.idx + 1, node.addr, page.byte_count"
       "          + length(cast(node.content as blob))"
       "          + coalesce(length(cast(node.addresses as blob)), 0) as next_byte_count"
       "   from page cross join config"
       "   join kvs as node on node.addr = json_extract(config.addresses, '$[' || (page.idx + 1) || ']')"
       "   where page.idx = -1 or next_byte_count <= config.max_bytes"
       " ) select addr from page where idx >= 0"
       ") order by addr"))

(defn snapshot-node-page [sql addresses max-bytes]
  (let [rows (kvs-rows sql snapshot-node-page-sql (js/JSON.stringify (to-array addresses)) max-bytes)]
    (when (and (seq addresses) (empty? rows))
      (throw (ex-info "Missing DataScript snapshot node" {:addr (first addresses)})))
    rows))

(defn collect-unused-index-rows!
  "Reclaim nodes outside the persisted indexes. Call only between graph operations."
  [sql]
  (when-let [roots (some-> (select-one sql "select content from kvs where addr = 0")
                          (aget "content")
                          index-roots)]
    (common/sql-exec sql
                     (str "delete from kvs where addr > 1 and addr not in (" reachable-index-addresses-sql ")")
                     roots)))

(defn get-meta [sql k]
  (when-let [row (select-one sql "select value from sync_meta where key = ?" (name k))]
    (aget row "value")))

(defn set-meta! [sql k v]
  (common/sql-exec sql
                   (str "insert into sync_meta (key, value) values (?, ?)"
                        " on conflict(key) do update set value = excluded.value")
                   (name k)
                   (str v)))

(defn get-checksum [sql]
  (get-meta sql :checksum))

(defn set-checksum! [sql checksum]
  (set-meta! sql :checksum checksum))

(defn get-t [sql]
  (let [value (get-meta sql :t)]
    (if (string? value)
      (js/parseInt value 10)
      0)))

(defn set-t! [sql t]
  (set-meta! sql :t t))

(def ^:dynamic *in-sql-transaction?* false)

(defn with-sql-transaction!
  [sql f]
  (if *in-sql-transaction?*
    (f)
    (.transaction sql
                  (fn []
                    (binding [*in-sql-transaction?* true]
                      (f))))))

(defn verified-checksum? [sql]
  (and (= "1" (get-meta sql :checksum-format))
       (string? (get-checksum sql))))

(defn set-verified-checksum! [sql checksum]
  (with-sql-transaction!
    sql
    (fn []
      (set-checksum! sql checksum)
      (set-meta! sql :checksum-format 1))))

(defn set-initial-checksum! [sql checksum]
  (with-sql-transaction!
    sql
    (fn []
      (let [existing-checksum (get-checksum sql)
            current-t (get-t sql)]
        (cond
          (and (some? existing-checksum)
               (not= existing-checksum checksum))
          (throw (ex-info "Cannot overwrite existing checksum with snapshot checksum"
                          {:type :db-sync/stale-snapshot-checksum
                           :existing-checksum existing-checksum
                           :snapshot-checksum checksum}))

          (and (nil? existing-checksum)
               (pos? current-t))
          (throw (ex-info "Cannot initialize checksum after tx history advanced"
                          {:type :db-sync/snapshot-checksum-after-tx-log
                           :t current-t
                           :snapshot-checksum checksum}))

          :else
          (set-verified-checksum! sql checksum))))))

(defn- outliner-op->sql [outliner-op]
  (cond
    (keyword? outliner-op) (name outliner-op)
    (string? outliner-op) outliner-op
    :else nil))

(defn- sql->outliner-op [value]
  (when (string? value)
    (keyword value)))

(defn append-tx!
  ([sql t tx-str created-at outliner-op tx-id]
   (append-tx! sql t tx-str created-at outliner-op tx-id [] nil))
  ([sql t tx-str created-at outliner-op tx-id page-uuids]
   (append-tx! sql t tx-str created-at outliner-op tx-id page-uuids nil))
  ([sql t tx-str created-at outliner-op tx-id page-uuids username]
   (common/sql-exec sql
                    (str "insert into tx_log (t, tx, created_at, outliner_op, tx_id, username) values (?, ?, ?, ?, ?, ?)"
                         " on conflict(t) do update set tx = excluded.tx, created_at = excluded.created_at, outliner_op = excluded.outliner_op, tx_id = excluded.tx_id, username = excluded.username")
                    t
                    tx-str
                    created-at
                    (outliner-op->sql outliner-op)
                    (when tx-id (str tx-id))
                    (when (string? username) username))
   (common/sql-exec sql "delete from tx_page where t = ?" t)
   (doseq [page-uuid (distinct page-uuids)]
     (common/sql-exec sql "insert or ignore into tx_page (t, page_uuid) values (?, ?)" t page-uuid))))

(defn- ref-attr? [db-before db-after attr]
  (or (= :db.type/ref (get-in (d/schema db-after) [attr :db/valueType]))
      (= :db.type/ref (get-in (d/schema db-before) [attr :db/valueType]))))

(defn- ref-entity-id [value]
  (cond
    (integer? value) value
    (and (map? value) (integer? (:db/id value))) (:db/id value)
    :else nil))

(defn- ref-entity-uuid [value]
  (some-> value :block/uuid str))

(defn- has-tag? [entity tag-ident]
  (some (fn [tag]
          (or (= (:db/ident tag) tag-ident)
              (= tag tag-ident)))
        (:block/tags entity)))

(defn- page-entity? [entity]
  (or (some? (:block/name entity))
      (some? (:db/ident entity))
      (has-tag? entity :logseq.class/Page)
      (has-tag? entity :logseq.class/Journal)
      (has-tag? entity :logseq.class/Tag)
      (has-tag? entity :logseq.class/Property)))

(defn- containing-page-ids [db entity-id]
  (let [entity (d/entity db entity-id)
        direct-page-id (some-> entity :block/page ref-entity-id)]
    (loop [current-id entity-id
           seen #{}
           depth 0
           pages (if (integer? direct-page-id) #{direct-page-id} #{})]
      (if (and (integer? current-id)
               (not (contains? seen current-id))
               (< depth 64))
        (if-let [entity (d/entity db current-id)]
          (let [parent-id (ref-entity-id (:block/parent entity))
                pages (if (page-entity? entity) (conj pages current-id) pages)]
            (recur parent-id (conj seen current-id) (inc depth) pages))
          pages)
        pages))))

(defn- tx-page-uuids
  "User-page ownership touched by a raw tx report, in either direction.

  The index is derived at write time because Time Machine reads need page
  membership as it changed across moves, creation, and deletion."
  [db-before db-after tx-data]
  (let [touched (reduce
                 (fn [ids datom]
                   (let [ids (conj ids (:e datom))]
                     (if (and (integer? (:v datom))
                              (ref-attr? db-before db-after (:a datom)))
                       (conj ids (:v datom))
                       ids)))
                 #{}
                 tx-data)
        page-ids (reduce
                  (fn [pages entity-id]
                    (reduce
                     (fn [pages db]
                       (into pages (containing-page-ids db entity-id)))
                     pages
                     [db-before db-after]))
                  #{}
                  touched)]
    (into []
          (keep (fn [page-id]
                  (let [before-page (d/entity db-before page-id)
                        after-page (d/entity db-after page-id)
                        page-uuid (or (:block/uuid after-page) (:block/uuid before-page))]
                    (when page-uuid (str page-uuid)))))
          page-ids)))

(defn- outline-excluded-entity? [entity]
  (boolean
   (and entity
        (or (some? (:logseq.property/created-from-property entity))
            (some? (:block/closed-value-property entity))))))

(defn- enrich-ref-identities
  "Add stable UUID/ident identity to bare pull ref stubs.

  Wildcard pulls encode references as only {:db/id n}. Server eids are not
  stable client-side identity after hydration, while UUIDs and idents are.
  The read-side temporal resolver uses these fields to resolve the referenced
  entity as of the requested version instead of accidentally reading live
  state."
  [db pulled]
  (walk/postwalk
   (fn [x]
     (if (and (map? x) (= 1 (count x)) (some? (:db/id x)))
       (let [entity (d/entity db (:db/id x))]
         (cond-> x
           (:block/uuid entity) (assoc :block/uuid (:block/uuid entity))
           (:db/ident entity) (assoc :db/ident (:db/ident entity))))
       x))
   pulled))

(defn- temporal-property-key? [k]
  (and (keyword? k)
       (let [s (str k)]
         (or (string/starts-with? s ":logseq.property/")
             (string/starts-with? s ":user.property/")
             (string/starts-with? s ":user.property.")
             (string/starts-with? s ":plugin.property/")
             (string/starts-with? s ":plugin.property.")))))

(defn- add-property-ref-metadata
  "Attach stable property-definition identities for property attribute keys.

  Property attributes are map keys rather than reference values, so the normal
  ref-stub enrichment cannot carry their identity. The UUID lets a temporal
  reader find the definition after the property was deleted from the live db."
  [db pulled]
  (if (map? pulled)
    (let [refs (into []
                     (keep (fn [[k _]]
                             (when (temporal-property-key? k)
                               (when-let [uuid (:block/uuid (d/entity db [:db/ident k]))]
                                 {:db/ident k :block/uuid uuid}))))
                     pulled)]
      (cond-> pulled
        (seq refs) (assoc :logseq.temporal/property-refs refs)))
    pulled))

(defn- temporal-payload
  [db eid]
  (add-property-ref-metadata db
                             (enrich-ref-identities db (d/pull db '[*] eid))))

(defn- entity-version-rows
  "Changed entity states at one transaction boundary.

  This is the write-time temporal projection consumed by Time Machine. Every
  change to a pre-existing entity also stores its pre-change baseline, avoiding
  an upfront whole-graph backfill and keeping retention pruning safe."
  [version db-before db-after tx-data]
  (into []
        (keep (fn [eid]
                (let [after-entity (d/entity db-after eid)
                      before-entity (d/entity db-before eid)
                      indexed-entity (or after-entity before-entity)
                      uuid (some-> indexed-entity :block/uuid str)]
                  (when uuid
                    ;; Every row carries its pre-change state. Besides being
                    ;; the lazy baseline for first observed entities, this makes
                    ;; time-based pruning safe without a compaction pass.
                    (let [baseline-entity before-entity]
                      {:version version
                       :eid eid
                       :uuid uuid
                       :page-eid (some-> indexed-entity :block/page ref-entity-id)
                       :parent-eid (some-> indexed-entity :block/parent ref-entity-id)
                       :page-uuid (some-> indexed-entity :block/page ref-entity-uuid)
                       :parent-uuid (some-> indexed-entity :block/parent ref-entity-uuid)
                       :payload (when after-entity
                                  (common/write-transit
                                   (temporal-payload db-after eid)))
                       :baseline-page-eid (some-> baseline-entity :block/page ref-entity-id)
                       :baseline-parent-eid (some-> baseline-entity :block/parent ref-entity-id)
                       :baseline-page-uuid (some-> baseline-entity :block/page ref-entity-uuid)
                       :baseline-parent-uuid (some-> baseline-entity :block/parent ref-entity-uuid)
                       :baseline-payload (when baseline-entity
                                           (common/write-transit
                                            (temporal-payload db-before eid)))
                       :title (some-> after-entity :block/title)
                       :block-order (some-> after-entity :block/order)
                       :baseline-title (some-> baseline-entity :block/title)
                       :baseline-block-order (some-> baseline-entity :block/order)
                       :outline-excluded (outline-excluded-entity? after-entity)
                       :baseline-outline-excluded (outline-excluded-entity? baseline-entity)})))))
        (distinct (map :e tx-data))))

(defn- insert-history-entity-versions! [sql rows]
  (doseq [{:keys [version eid uuid page-eid parent-eid page-uuid parent-uuid payload
                  baseline-page-eid baseline-parent-eid baseline-page-uuid baseline-parent-uuid
                  baseline-payload title block-order baseline-title baseline-block-order
                  outline-excluded baseline-outline-excluded]} rows]
    (common/sql-exec sql
                     (str "insert into history_entity_version "
                          "(version, eid, uuid, page_eid, parent_eid, page_uuid, parent_uuid, payload, "
                          "baseline_page_eid, baseline_parent_eid, baseline_page_uuid, baseline_parent_uuid, baseline_payload, "
                          "title, block_order, baseline_title, baseline_block_order, "
                          "outline_excluded, baseline_outline_excluded) "
                          "values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
                          "on conflict(version, eid) do update set uuid = excluded.uuid, "
                          "page_eid = excluded.page_eid, parent_eid = excluded.parent_eid, "
                          "page_uuid = excluded.page_uuid, parent_uuid = excluded.parent_uuid, payload = excluded.payload, "
                          "baseline_page_eid = excluded.baseline_page_eid, "
                          "baseline_parent_eid = excluded.baseline_parent_eid, "
                          "baseline_page_uuid = excluded.baseline_page_uuid, "
                          "baseline_parent_uuid = excluded.baseline_parent_uuid, "
                          "baseline_payload = excluded.baseline_payload, title = excluded.title, "
                          "block_order = excluded.block_order, baseline_title = excluded.baseline_title, "
                          "baseline_block_order = excluded.baseline_block_order, "
                          "outline_excluded = excluded.outline_excluded, "
                          "baseline_outline_excluded = excluded.baseline_outline_excluded")
                     version eid uuid page-eid parent-eid page-uuid parent-uuid payload
                     baseline-page-eid baseline-parent-eid baseline-page-uuid baseline-parent-uuid
                     baseline-payload title block-order baseline-title baseline-block-order
                     (if outline-excluded 1 0) (if baseline-outline-excluded 1 0))))

(defn- tx-log-entry [row]
  (cond-> {:t (aget row "t")
           :tx (aget row "tx")
           :outliner-op (sql->outliner-op (aget row "outliner_op"))}
    (some? (aget row "tx_id")) (assoc :tx-id (uuid (aget row "tx_id")))))

(defn fetch-tx-since [sql since-t]
  (mapv tx-log-entry
        (common/get-sql-rows
         (common/sql-exec sql
                          "select t, tx, outliner_op, tx_id from tx_log where t > ? order by t asc"
                          since-t))))

(defn prune-history-before!
  "Expire Time Machine data without deleting the forward sync journal."
  [sql created-before]
  (with-sql-transaction!
   sql
   (fn []
     (when (tx-log-column? sql "reverse_tx")
       (common/sql-exec sql
                        "update tx_log set reverse_tx = null where created_at < ? and reverse_tx is not null"
                        created-before))
     (common/sql-exec sql
                      "delete from tx_page where t in (select t from tx_log where created_at < ?)"
                      created-before)
     (common/sql-exec sql
                      "delete from history_entity_version where version in (select t from tx_log where created_at < ?)"
                      created-before)
)))

(def history-retention-ms (* 365 24 60 60 1000))
(def ^:private history-prune-interval-ms (* 24 60 60 1000))

(defn prune-history-if-due!
  [sql retention-ms now-ms]
  (let [last-prune (some-> (get-meta sql :history-last-prune-at) (js/parseInt 10))]
    (when (or (not (js/Number.isFinite last-prune))
              (>= (- now-ms last-prune) history-prune-interval-ms))
      (prune-history-before! sql (- now-ms retention-ms))
      (set-meta! sql :history-last-prune-at now-ms))))

(defn fetch-page-history-versions [sql page-uuid before-t min-created-at limit]
  (mapv (fn [row]
          (cond-> {:t (aget row "t")
                   :created-at (aget row "created_at")
                   :outliner-op (sql->outliner-op (aget row "outliner_op"))}
            (some? (aget row "tx_id")) (assoc :tx-id (uuid (aget row "tx_id")))
            (some? (aget row "username")) (assoc :username (aget row "username"))))
        (common/get-sql-rows
         (common/sql-exec sql
                          (str "select tx_log.t, tx_log.created_at, tx_log.outliner_op, tx_log.tx_id, tx_log.username"
                               " from tx_page join tx_log on tx_log.t = tx_page.t"
                               " where tx_page.page_uuid = ? and tx_page.t <= ? and tx_log.created_at >= ?"
                               " and tx_page.t >= coalesce((select min(version) from history_entity_version), 9223372036854775807)"
                               " order by tx_page.t desc limit ?")
                          page-uuid before-t min-created-at limit))))

(defn history-retention-before [sql created-before]
  (or (some-> (common/sql-exec sql "select max(t) as version from tx_log where created_at < ?" created-before)
              (common/get-sql-rows)
              (first)
              (aget "version"))
      0))

(defn- projection-row-wire [row]
  {:version (aget row "version")
   :eid (aget row "eid")
   :uuid (aget row "uuid")
   :page-eid (aget row "page_eid")
   :parent-eid (aget row "parent_eid")
   :page-uuid (aget row "page_uuid")
   :parent-uuid (aget row "parent_uuid")
   :payload (aget row "payload")
   :baseline-page-eid (aget row "baseline_page_eid")
   :baseline-parent-eid (aget row "baseline_parent_eid")
   :baseline-page-uuid (aget row "baseline_page_uuid")
   :baseline-parent-uuid (aget row "baseline_parent_uuid")
   :baseline-payload (aget row "baseline_payload")
   :title (aget row "title")
   :block-order (aget row "block_order")
   :baseline-title (aget row "baseline_title")
   :baseline-block-order (aget row "baseline_block_order")
   :outline-excluded (aget row "outline_excluded")
   :baseline-outline-excluded (aget row "baseline_outline_excluded")})

(def ^:private projection-columns
  (str "version, eid, uuid, page_eid, parent_eid, page_uuid, parent_uuid, payload, "
       "baseline_page_eid, baseline_parent_eid, baseline_page_uuid, baseline_parent_uuid, baseline_payload, "
       "title, block_order, baseline_title, baseline_block_order, "
       "outline_excluded, baseline_outline_excluded"))

(defn fetch-page-projection-rows [sql page-uuid after-version]
  (mapv projection-row-wire
        (common/get-sql-rows
         (common/sql-exec sql
                          (str "select version, eid, uuid, page_eid, parent_eid, page_uuid, parent_uuid, payload, "
                               "baseline_page_eid, baseline_parent_eid, baseline_page_uuid, baseline_parent_uuid, baseline_payload, "
                               "title, block_order, baseline_title, baseline_block_order, "
                               "outline_excluded, baseline_outline_excluded "
                               "from history_entity_version "
                               "where version > ? and uuid in ("
                               "with recursive frontier(uuid) as ("
                               "select uuid from history_entity_version "
                               "where uuid = ? "
                               "union "
                               "select uuid from history_entity_version "
                               "where page_uuid = ? "
                               "union "
                               "select uuid from history_entity_version "
                               "where baseline_page_uuid = ? "
                               "union "
                               "select uuid from history_entity_version "
                               "where parent_uuid = ? "
                               "union "
                               "select uuid from history_entity_version "
                               "where baseline_parent_uuid = ? "
                               "union "
                               "select h.uuid from frontier f cross join history_entity_version h "
                               "where h.parent_uuid = f.uuid and h.uuid is not null "
                               "union "
                               "select h.uuid from frontier f cross join history_entity_version h "
                               "where h.baseline_parent_uuid = f.uuid and h.uuid is not null) "
                               "select uuid from frontier) "
                               "order by version asc, eid asc")
                          after-version page-uuid page-uuid page-uuid page-uuid page-uuid))))

(defn fetch-entity-projection-rows [sql uuids after-version]
  (mapv projection-row-wire
        (common/get-sql-rows
         (common/sql-exec sql
                          (str "select " projection-columns " from history_entity_version "
                               "where version > ? and uuid in (select value from json_each(?)) "
                               "order by version asc, eid asc")
                          after-version (js/JSON.stringify (clj->js uuids))))))

(defn fetch-tx-receipts [sql through tx-ids]
  (if (zero? through)
    []
    ;; Build the covering index on demand. Snapshot repair needs receipt
    ;; positions without reading or decoding any journal payloads.
    (do
      (common/sql-exec sql "create index if not exists tx_log_receipts on tx_log(tx_id, t) where tx_id is not null")
      (into []
            (keep (fn [row]
                    (when-some [t (aget row "t")]
                      {:tx-id (aget row "tx_id") :t t})))
            (common/get-sql-rows
             (common/sql-exec sql
                              (str "select ids.value as tx_id, ("
                                   "select max(t) from tx_log where tx_id = ids.value and t <= ?"
                                   ") as t from json_each(?) as ids")
                              through (js/JSON.stringify (clj->js tx-ids))))))))

(def ^:private tx-page-sql
  ;; Bound the prefix in SQLite before copying its payloads into JavaScript.
  ;; Always return the first row so a single large entry can make progress.
  (str "select t, tx, outliner_op, tx_id from tx_log where t in ("
       " with recursive page(t, byte_count, row_count) as ("
       "   values (?, 0, 0)"
       "   union all"
       "   select next.t, page.byte_count + length(cast(next.tx as blob)), page.row_count + 1"
       "   from page join tx_log as next on next.t = ("
       "     select t from tx_log where t > page.t order by t limit 1)"
       "   where next.t <= ? and page.row_count < ?"
       "     and (page.row_count = 0 or page.byte_count + length(cast(next.tx as blob)) <= ?)"
       " ) select t from page where row_count > 0"
       ") order by t"))

(defn fetch-tx-page [sql since-t head-t]
  (let [rows (common/get-sql-rows (common/sql-exec sql tx-page-sql since-t head-t 128 (* 1024 1024)))
        entries (mapv tx-log-entry rows)
        {last-t :t last-id :tx-id} (peek entries)
        split-id? (and last-id (< last-t head-t)
                       (= (str last-id)
                          (some-> (select-one sql
                                              "select tx_id from tx_log where t > ? and t <= ? order by t limit 1"
                                              last-t head-t)
                                  (aget "tx_id"))))]
    (if split-id?
      ;; One accepted upload can span several journal rows. Its trailing
      ;; run acts as a receipt only on the page that finishes that run.
      (let [split-start (- (count entries) (count (take-while #(= last-id (:tx-id %)) (rseq entries))))]
        (into (subvec entries 0 split-start) (map #(dissoc % :tx-id)) (subvec entries split-start)))
      entries)))

(defn- upsert-addr-content! [sql data]
  (doseq [item data]
    (common/sql-exec sql
                     (str "insert into kvs (addr, content, addresses) values (?, ?, ?)"
                          " on conflict(addr) do update set content = excluded.content, addresses = excluded.addresses")
                     (aget item "addr")
                     (aget item "content")
                     (aget item "addresses"))))

(defn- restore-data-from-addr [sql addr]
  (when-let [row (select-one sql "select content, addresses from kvs where addr = ?" addr)]
    (let [{:keys [content addresses]} (bean/->clj row)
          addresses (when addresses (js/JSON.parse addresses))
          data (common/read-transit content)]
      (if (and addresses (map? data))
        (assoc data :addresses addresses)
        data))))

(defn- raise-address-high-water!
  "DataScript hands out node addresses from a counter that a restore sets from the
  root's :max-addr. A store interrupted after some node rows were written but
  before the root was, leaves rows above that :max-addr; a fresh process would
  then give new nodes those addresses and overwrite rows the restored indexes
  may read (logseq/db-test#1525). Start the counter above every stored row."
  [sql]
  (when-let [max-stored (some-> (select-one sql "select max(addr) as m from kvs") (aget "m"))]
    (when (number? max-stored)
      (vswap! @#'datascript.storage/*max-addr max max-stored))))

(defn new-sqlite-storage [sql]
  (reify IStorage
    (-store [_ addr+data-seq _delete-addrs]
      (let [data (map
                  (fn [[addr data]]
                    (let [data' (if (map? data) (dissoc data :addresses) data)
                          addresses (when (map? data)
                                      (when-let [addresses (:addresses data)]
                                        (js/JSON.stringify (bean/->js addresses))))]
                      #js {"addr" addr
                           "content" (common/write-transit data')
                           "addresses" addresses}))
                  addr+data-seq)]
        ;; one transaction: an interrupted store leaves no part of itself on disk
        (with-sql-transaction! sql #(upsert-addr-content! sql data))))
    (-restore [_ addr]
      (restore-data-from-addr sql addr))))

(def ^:private asset-deletion-prefix "delete-asset:")

(defn- queue-asset-deletions! [sql db-before tx-data]
  ;; Journal cleanup in the same SQLite transaction as the deletion. Moving
  ;; a block to the recycle bin keeps its UUID and therefore its file.
  (doseq [datom tx-data
          :when (and (= :block/uuid (:a datom)) (not (:added datom)))
          :let [asset-type (:logseq.property.asset/type (d/entity db-before (:e datom)))]
          :when (and (uuid? (:v datom)) (string? asset-type)
                     (re-matches #"[^/\\]+" asset-type))]
    (set-meta! sql (str asset-deletion-prefix (:v datom)) asset-type)))

(defn pending-asset-deletions [sql]
  (let [rows (common/sql-exec sql "select key, value from sync_meta where key glob ? limit 16"
                              (str asset-deletion-prefix "*"))]
    (mapv (fn [row]
            [(uuid (subs (aget row "key") (count asset-deletion-prefix))) (aget row "value")])
          (common/get-sql-rows rows))))

(defn complete-asset-deletions! [sql deletions]
  (with-sql-transaction!
    sql
    (fn []
      (doseq [[id ext] deletions]
        (common/sql-exec sql "delete from sync_meta where key = ? and value = ?"
                         (str asset-deletion-prefix id) ext)))))

(defn- append-tx-for-tx-report
  [sql {:keys [db-after db-before tx-data tx-meta] :as tx-report}]
  (when-not (or (:db-sync/skip-tx-log? tx-meta)
                (empty? tx-data))
    (let [created-at (common/now-ms)
          _ (prune-history-if-due! sql history-retention-ms created-at)
          normalized-data (->> tx-data
                               (db-normalize/normalize-tx-data db-after db-before)
                               vec)
          tx-str (common/write-transit normalized-data)
          page-uuids (tx-page-uuids db-before db-after tx-data)]
      (with-sql-transaction!
        sql
        (fn []
          (let [new-t (inc (get-t sql))]
            (append-tx! sql new-t tx-str created-at (:outliner-op tx-meta) (:tx-id tx-meta) page-uuids (:username tx-meta))
            (insert-history-entity-versions! sql (entity-version-rows new-t db-before db-after tx-data))
            (queue-asset-deletions! sql db-before tx-data)
            (set-t! sql new-t)
            ;; The report describes the graph mutation, including datoms
            ;; omitted or rewritten for transport.
            (let [previous (get-checksum sql)
                  checksum (sync-checksum/update-checksum previous tx-report)]
              (if (nil? previous)
                (set-verified-checksum! sql checksum)
                (set-checksum! sql checksum)))))))))

(defn- listen-db-updates!
  [sql conn]
  (d/listen! conn ::listen-db-updates
             (fn [tx-report]
               (append-tx-for-tx-report sql tx-report))))

(defn open-conn [sql]
  (init-schema! sql)
  (raise-address-high-water! sql)
  (let [conn (common-sqlite/get-storage-conn (new-sqlite-storage sql) db-schema/schema)]
    (listen-db-updates! sql conn)
    conn))
