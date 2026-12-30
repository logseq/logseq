(ns logseq.db-sync.index
  (:require [clojure.string :as string]
            [logseq.db-sync.common :as common]
            [promesa.core :as p]))

(def ^:private user-upsert-cache-ttl-ms (* 60 60 1000))
(def ^:private user-upsert-cache-max 1024)
(defonce ^:private *user-upsert-cache (atom {}))
(def ^:private activity-touch-cache-max 8192)
(defonce ^:private *activity-touch-cache (atom {}))

(defn- prune-user-upsert-cache! [now-ms]
  (swap! *user-upsert-cache
         (fn [cache]
           (let [cache (into {}
                             (remove (fn [[_ {:keys [cached-at]}]]
                                       (>= (- now-ms cached-at) user-upsert-cache-ttl-ms)))
                             cache)
                 count-cache (count cache)]
             (if (> count-cache user-upsert-cache-max)
               (into {}
                     (drop (- count-cache user-upsert-cache-max)
                           (sort-by (comp :cached-at val) cache)))
               cache)))))

(defn- cache-user-upsert! [user-id email email-verified username now-ms]
  (swap! *user-upsert-cache assoc user-id {:email email
                                           :email-verified email-verified
                                           :username username
                                           :cached-at now-ms})
  (prune-user-upsert-cache! now-ms))

(defn- graph-e2ee-sql->bool
  [v]
  (cond
    (nil? v) true
    (or (= 1 v) (= "1" v)) true
    (or (= 0 v) (= "0" v)) false
    :else (true? v)))

(defn- graph-e2ee-bool->sql
  [v]
  (if (false? v) 0 1))

(defn- graph-ready-for-use-sql->bool
  [v]
  (cond
    (nil? v) true
    (or (= 1 v) (= "1" v)) true
    (or (= 0 v) (= "0" v)) false
    :else (true? v)))

(defn- graph-ready-for-use-bool->sql
  [v]
  (if (false? v) 0 1))

(def ^:private graph-e2ee-migration-sql
  "alter table graphs add column graph_e2ee INTEGER DEFAULT 1")
(def ^:private graph-ready-for-use-migration-sql
  "alter table graphs add column graph_ready_for_use integer default 1")
(def ^:private user-created-at-migration-sql
  "alter table users add column created_at integer")
(def ^:private daily-active-entities-create-table-sql
  (str "create table if not exists daily_active_entities ("
       "day_utc TEXT,"
       "entity_type TEXT,"
       "entity_id TEXT,"
       "first_seen_at INTEGER,"
       "primary key (day_utc, entity_type, entity_id),"
       "check (entity_type in ('user', 'graph'))"
       ");"))
(def ^:private daily-active-entities-create-index-sql
  "create index if not exists idx_daily_active_entities_type_day on daily_active_entities (entity_type, day_utc)")
(def ^:private personal-access-tokens-create-table-sql
  (str "create table if not exists personal_access_tokens ("
       "id TEXT primary key,"
       "user_id TEXT not null,"
       "graph_id TEXT not null,"
       "token_hash TEXT not null unique,"
       "token_prefix TEXT not null,"
       "permission TEXT not null,"
       "created_at INTEGER not null,"
       "expires_at INTEGER not null,"
       "check (permission in ('read', 'write', 'both'))"
       ")"))
(def ^:private personal-access-tokens-user-index-sql
  "create index if not exists idx_personal_access_tokens_user_created_at on personal_access_tokens (user_id, created_at desc)")
(def ^:private personal-access-tokens-graph-index-sql
  "create index if not exists idx_personal_access_tokens_graph_id on personal_access_tokens (graph_id)")

(defn- duplicate-column-error?
  [error column-name]
  (let [message (-> (or (ex-message error) (some-> error .-message) (str error))
                    string/lower-case)]
    (and (string/includes? message "duplicate column")
         (string/includes? message (string/lower-case column-name)))))

(defn- <ensure-graph-e2ee-column!
  [db]
  (letfn [(<run-migration! []
            (-> (common/<d1-run db graph-e2ee-migration-sql)
                (p/catch (fn [error]
                           (if (duplicate-column-error? error "graph_e2ee")
                             nil
                             (p/rejected error))))))]
    (-> (p/let [result (common/<d1-all db
                                       "select name from pragma_table_info('graphs') where name = 'graph_e2ee'")
                rows (common/get-sql-rows result)]
          (when (empty? rows)
            (<run-migration!)))
        (p/catch (fn [_]
                   (<run-migration!))))))

(defn- <ensure-graph-ready-for-use-column!
  [db]
  (letfn [(<run-migration! []
            (-> (common/<d1-run db graph-ready-for-use-migration-sql)
                (p/catch (fn [error]
                           (if (duplicate-column-error? error "graph_ready_for_use")
                             nil
                             (p/rejected error))))))]
    (-> (p/let [result (common/<d1-all db
                                       "select name from pragma_table_info('graphs') where name = 'graph_ready_for_use'")
                rows (common/get-sql-rows result)]
          (when (empty? rows)
            (<run-migration!)))
        (p/catch (fn [_]
                   (<run-migration!))))))

(defn- <ensure-user-created-at-column!
  [db]
  (letfn [(<run-migration! []
            (-> (common/<d1-run db user-created-at-migration-sql)
                (p/catch (fn [error]
                           (if (duplicate-column-error? error "created_at")
                             nil
                             (p/rejected error))))))]
    (-> (p/let [result (common/<d1-all db
                                       "select name from pragma_table_info('users') where name = 'created_at'")
                rows (common/get-sql-rows result)]
          (when (empty? rows)
            (<run-migration!)))
        (p/catch (fn [_]
                   (<run-migration!))))))

(defn <index-init! [db]
  (p/do!
   (common/<d1-run db
                   (str "create table if not exists graphs ("
                        "graph_id TEXT primary key,"
                        "graph_name TEXT,"
                        "user_id TEXT,"
                        "schema_version TEXT,"
                        "graph_e2ee INTEGER DEFAULT 1,"
                        "graph_ready_for_use INTEGER DEFAULT 1,"
                        "created_at INTEGER,"
                        "updated_at INTEGER"
                        ");"))
   (<ensure-graph-e2ee-column! db)
   (<ensure-graph-ready-for-use-column! db)
   (common/<d1-run db "create table if not exists retired_graph_reservations (graph_id text primary key)")
   (common/<d1-run db
                   (str "create table if not exists users ("
                        "id TEXT primary key,"
                        "email TEXT,"
                        "email_verified INTEGER,"
                        "username TEXT,"
                        "created_at INTEGER"
                        ");"))
   (<ensure-user-created-at-column! db)
   (common/<d1-run db
                   (str "create table if not exists user_rsa_keys ("
                        "user_id TEXT primary key,"
                        "public_key TEXT,"
                        "encrypted_private_key TEXT,"
                        "created_at INTEGER,"
                        "updated_at INTEGER"
                        ");"))
   (common/<d1-run db
                   (str "create table if not exists graph_members ("
                        "user_id TEXT,"
                        "graph_id TEXT,"
                        "role TEXT,"
                        "invited_by TEXT,"
                        "created_at INTEGER,"
                        "primary key (user_id, graph_id),"
                        "check (role in ('manager', 'member'))"
                        ");"))
   (common/<d1-run db
                   (str "create table if not exists graph_aes_keys ("
                        "graph_id TEXT,"
                        "user_id TEXT,"
                        "encrypted_aes_key TEXT,"
                        "created_at INTEGER,"
                        "updated_at INTEGER,"
                        "primary key (graph_id, user_id)"
                        ");"))
   (common/<d1-run db daily-active-entities-create-table-sql)
   (common/<d1-run db
                   "create index if not exists idx_graph_members_graph_id_created_at on graph_members (graph_id, created_at)")
   (common/<d1-run db
                   "create index if not exists idx_graphs_user_id_updated_at on graphs (user_id, updated_at desc)")
   (common/<d1-run db
                   "create index if not exists idx_users_email on users (email)")
   (common/<d1-run db daily-active-entities-create-index-sql)
   (common/<d1-run db personal-access-tokens-create-table-sql)
   (common/<d1-run db personal-access-tokens-user-index-sql)
   (common/<d1-run db personal-access-tokens-graph-index-sql)))

(defn- utc-day-str
  [timestamp-ms]
  (-> (.toISOString (js/Date. timestamp-ms))
      (subs 0 10)))

(defn- prune-activity-touch-cache!
  [cache]
  (if (<= (count cache) activity-touch-cache-max)
    cache
    (let [drop-count (- (count cache) activity-touch-cache-max)]
      (->> cache
           (sort-by val)
           (drop drop-count)
           (into {})))))

(defn- cache-activity-touch!
  [cache-key now-ms]
  (swap! *activity-touch-cache
         (fn [cache]
           (-> cache
               (assoc cache-key now-ms)
               (prune-activity-touch-cache!)))))

(defn- activity-touch-cached?
  [cache-key]
  (contains? @*activity-touch-cache cache-key))

(defn- <activity-touch!
  [db entity-type entity-id]
  (if (and (string? entity-id) (contains? #{"user" "graph"} entity-type))
    (let [now (common/now-ms)
          day-utc (utc-day-str now)
          cache-key [day-utc entity-type entity-id]]
      (if (activity-touch-cached? cache-key)
        (p/resolved nil)
        (p/let [_ (common/<d1-run db
                                  (str "insert into daily_active_entities (day_utc, entity_type, entity_id, first_seen_at) "
                                       "values (?, ?, ?, ?) "
                                       "on conflict(day_utc, entity_type, entity_id) do nothing")
                                  day-utc
                                  entity-type
                                  entity-id
                                  now)]
          (cache-activity-touch! cache-key now)
          nil)))
    (p/resolved nil)))

(defn <user-activity-touch!
  [db user-id]
  (<activity-touch! db "user" user-id))

(defn <graph-activity-touch!
  [db graph-id]
  (<activity-touch! db "graph" graph-id))

(defn <index-list [db user-id]
  (if (string? user-id)
    (p/let [result (common/<d1-all db
                                   (str "select g.graph_id, g.graph_name, g.schema_version, g.graph_e2ee, g.graph_ready_for_use, g.created_at, g.updated_at, "
                                        "m.role, m.invited_by "
                                        "from graphs g "
                                        "left join graph_members m on g.graph_id = m.graph_id and m.user_id = ? "
                                        "where g.user_id = ? or m.user_id = ? "
                                        "order by g.updated_at desc")
                                   user-id
                                   user-id
                                   user-id)
            rows (common/get-sql-rows result)]
      (mapv (fn [row]
              {:graph-id (aget row "graph_id")
               :graph-name (aget row "graph_name")
               :schema-version (aget row "schema_version")
               :graph-e2ee? (graph-e2ee-sql->bool (aget row "graph_e2ee"))
               :graph-ready-for-use? (graph-ready-for-use-sql->bool (aget row "graph_ready_for_use"))
               :role (aget row "role")
               :invited-by (aget row "invited_by")
               :created-at (aget row "created_at")
               :updated-at (aget row "updated_at")})
            rows))
    []))

(defn decode-semantic-graph-cursor [cursor]
  (when (string? cursor)
    (try
      (let [value (js->clj (js/JSON.parse (js/atob cursor)))]
        (when (and (vector? value)
                   (= 2 (count value))
                   (number? (first value))
                   (string? (second value)))
          value))
      (catch :default _
        nil))))

(defn- encode-semantic-graph-cursor [updated-at graph-id]
  (js/btoa (js/JSON.stringify (clj->js [updated-at graph-id]))))

(defn <semantic-graphs-list
  [db user-id {:keys [name limit cursor]}]
  (let [cursor-key (when cursor (decode-semantic-graph-cursor cursor))
        [cursor-updated-at cursor-graph-id] cursor-key
        conditions (cond-> [(str "(g.user_id = ? or m.user_id = ?) ")
                            "g.graph_ready_for_use = 1"]
                     (string? name) (conj "lower(g.graph_name) = lower(?)")
                     cursor-key (conj "(g.updated_at < ? or (g.updated_at = ? and g.graph_id > ?))"))
        args (cond-> [user-id user-id user-id]
               (string? name) (conj name)
               cursor-key (conj cursor-updated-at cursor-updated-at cursor-graph-id)
               true (conj (inc limit)))
        sql (str "select g.graph_id, g.graph_name, g.schema_version, g.graph_e2ee, g.graph_ready_for_use, "
                 "g.created_at, g.updated_at, m.role, m.invited_by "
                 "from graphs g "
                 "left join graph_members m on g.graph_id = m.graph_id and m.user_id = ? "
                 "where " (string/join " and " conditions) " "
                 "order by g.updated_at desc, g.graph_id asc limit ?")]
    (p/let [result (apply common/<d1-all db sql args)
            rows (vec (common/get-sql-rows result))
            more? (> (count rows) limit)
            selected (take limit rows)
            graphs (mapv (fn [row]
                           {:graph-id (aget row "graph_id")
                            :graph-name (aget row "graph_name")
                            :schema-version (aget row "schema_version")
                            :graph-e2ee? (graph-e2ee-sql->bool (aget row "graph_e2ee"))
                            :graph-ready-for-use? (graph-ready-for-use-sql->bool (aget row "graph_ready_for_use"))
                            :role (aget row "role")
                            :invited-by (aget row "invited_by")
                            :created-at (aget row "created_at")
                            :updated-at (aget row "updated_at")})
                         selected)]
      (cond-> {:graphs graphs}
        more? (assoc :next-cursor
                     (let [row (nth rows (dec limit))]
                       (encode-semantic-graph-cursor (aget row "updated_at")
                                                     (aget row "graph_id"))))))))

(defn <semantic-graph-get
  [db user-id graph-id]
  (when (and (string? user-id) (string? graph-id))
    (p/let [result (common/<d1-all
                           db
                           (str "select g.graph_id, g.graph_name, g.schema_version, g.graph_e2ee, g.graph_ready_for_use, "
                                "g.created_at, g.updated_at, m.role, m.invited_by "
                                "from graphs g "
                                "left join graph_members m on g.graph_id = m.graph_id and m.user_id = ? "
                                "where g.graph_id = ? and (g.user_id = ? or m.user_id = ?) "
                                "and g.graph_ready_for_use = 1")
                           user-id graph-id user-id user-id)
            row (first (common/get-sql-rows result))]
      (when row
        {:graph-id (aget row "graph_id")
         :graph-name (aget row "graph_name")
         :schema-version (aget row "schema_version")
         :graph-e2ee? (graph-e2ee-sql->bool (aget row "graph_e2ee"))
         :graph-ready-for-use? (graph-ready-for-use-sql->bool (aget row "graph_ready_for_use"))
         :role (aget row "role")
         :invited-by (aget row "invited_by")
         :created-at (aget row "created_at")
         :updated-at (aget row "updated_at")}))))

(defn <owned-ready-graphs
  [db user-id graph-id]
  (let [sql (str "select graph_id, graph_name, graph_e2ee from graphs where user_id = ? and graph_ready_for_use = 1"
                 (when graph-id " and graph_id = ?")
                 " order by updated_at desc, graph_id")
        args (cond-> [user-id] graph-id (conj graph-id))]
    (p/let [result (apply common/<d1-all db sql args)]
      (mapv (fn [row]
              {:graph-id (aget row "graph_id")
               :graph-name (aget row "graph_name")
               :graph-e2ee? (graph-e2ee-sql->bool (aget row "graph_e2ee"))})
            (common/get-sql-rows result)))))

(defn <personal-access-token-create!
  [db {:keys [id user-id graph-id token-hash token-prefix permission created-at expires-at]}]
  (common/<d1-run
   db
   (str "insert into personal_access_tokens "
        "(id, user_id, graph_id, token_hash, token_prefix, permission, created_at, expires_at) "
        "values (?, ?, ?, ?, ?, ?, ?, ?)")
   id user-id graph-id token-hash token-prefix permission created-at expires-at))

(defn <personal-access-tokens-list
  [db user-id]
  (p/let [result (common/<d1-all
                         db
                         (str "select p.id, p.graph_id, g.graph_name, p.token_prefix, p.permission, "
                              "p.created_at, p.expires_at "
                              "from personal_access_tokens p "
                              "left join graphs g on g.graph_id = p.graph_id "
                              "where p.user_id = ? order by p.created_at desc")
                         user-id)
          rows (common/get-sql-rows result)]
    (mapv (fn [row]
            {:id (aget row "id")
             :graph-id (aget row "graph_id")
             :graph-name (aget row "graph_name")
             :token-prefix (aget row "token_prefix")
             :permission (aget row "permission")
             :created-at (aget row "created_at")
             :expires-at (aget row "expires_at")})
          rows)))

(defn <personal-access-token-delete!
  [db id user-id]
  (common/<d1-run db
                  "delete from personal_access_tokens where id = ? and user_id = ?"
                  id user-id))

(defn <personal-access-token-by-hash
  [db token-hash]
  (p/let [result (common/<d1-all
                         db
                         (str "select id, user_id, graph_id, token_prefix, permission, "
                              "created_at, expires_at "
                              "from personal_access_tokens where token_hash = ?")
                         token-hash)
          row (first (common/get-sql-rows result))]
    (when row
      {:id (aget row "id")
       :user-id (aget row "user_id")
       :graph-id (aget row "graph_id")
       :token-prefix (aget row "token_prefix")
       :permission (aget row "permission")
       :created-at (aget row "created_at")
       :expires-at (aget row "expires_at")})))

(defn <create-graph!
  [^js db graph-id graph-name user-id schema-version graph-e2ee? graph-ready-for-use?]
  (let [now (common/now-ms)
        e2ee (graph-e2ee-bool->sql graph-e2ee?)
        ready (graph-ready-for-use-bool->sql graph-ready-for-use?)
        ;; A snapshot may have been published since the original reservation.
        match-graph (str "where graph_id = ? and graph_name = ? and user_id = ? and graph_e2ee = ? "
                         "and graph_ready_for_use >= ? "
                         "and not exists (select 1 from retired_graph_reservations r where r.graph_id = graphs.graph_id)")
        insert (.bind (.prepare db
                                (str "insert into graphs (graph_id, graph_name, user_id, schema_version, graph_e2ee, graph_ready_for_use, created_at, updated_at) "
                                     "select ?, ?, ?, ?, ?, ?, ?, ? "
                                     "where not exists (select 1 from graphs where graph_name = ? and user_id = ?) "
                                     "and not exists (select 1 from retired_graph_reservations where graph_id = ?) "
                                     "on conflict(graph_id) do nothing"))
                      graph-id graph-name user-id schema-version e2ee ready now now graph-name user-id graph-id)
        membership (.bind (.prepare db
                                    (str "insert into graph_members (user_id, graph_id, role, invited_by, created_at) "
                                         "select user_id, graph_id, 'manager', user_id, ? from graphs "
                                         match-graph " on conflict(user_id, graph_id) do nothing"))
                          now graph-id graph-name user-id e2ee ready)
        lookup (.bind (.prepare db (str "select graph_ready_for_use from graphs " match-graph))
                      graph-id graph-name user-id e2ee ready)]
    ;; Create the graph and owner membership atomically. Return current readiness
    ;; so a late retry cannot mistake a published graph for an empty staging area.
    (p/let [rows (if (fn? (.-transaction db))
                   (.transaction db
                                 (fn []
                                   (.run insert)
                                   (.run membership)
                                   (.all lookup)))
                   (p/let [results (.batch db #js [insert membership lookup])]
                     (common/get-sql-rows (aget results 2))))]
      (when-let [row (first rows)]
        {:graph-id graph-id
         :graph-e2ee? graph-e2ee?
         :graph-ready-for-use? (graph-ready-for-use-sql->bool (aget row "graph_ready_for_use"))}))))

(defn <retired-reservation? [db graph-id]
  (p/let [rows (common/<d1-all db "select 1 from retired_graph_reservations where graph_id = ?" graph-id)]
    (boolean (seq (common/get-sql-rows rows)))))

(defn <graph-sync-settings
  [db graph-id]
  (when (string? graph-id)
    (p/let [result (common/<d1-all db
                                   "select graph_ready_for_use, graph_e2ee from graphs where graph_id = ?"
                                   graph-id)]
      (when-let [row (first (common/get-sql-rows result))]
        {:graph-ready-for-use? (graph-ready-for-use-sql->bool (aget row "graph_ready_for_use"))
         :graph-e2ee? (graph-e2ee-sql->bool (aget row "graph_e2ee"))}))))

(defn <graph-e2ee?
  [db graph-id]
  (when (string? graph-id)
    (p/let [result (common/<d1-all db
                                   "select graph_e2ee from graphs where graph_id = ?"
                                   graph-id)
            row (first (common/get-sql-rows result))]
      (graph-e2ee-sql->bool (some-> row (aget "graph_e2ee"))))))

(defn <graph-ready-for-use-set!
  [db graph-id graph-ready-for-use?]
  (when (string? graph-id)
    (common/<d1-run db
                    "update graphs set graph_ready_for_use = ?, updated_at = ? where graph_id = ?"
                    (graph-ready-for-use-bool->sql graph-ready-for-use?)
                    (common/now-ms)
                    graph-id)))

(defn <graph-delete-metadata! [db graph-id]
  (p/do!
   ;; Block reservation retries before removing membership or resetting storage.
   (common/<d1-run db (str "insert or ignore into retired_graph_reservations (graph_id) "
                           "select graph_id from graphs where graph_id = ? and substr(graph_id, 15, 1) = '8'")
                   graph-id)
   (common/<d1-run db "delete from personal_access_tokens where graph_id = ?" graph-id)
   (common/<d1-run db "delete from graph_aes_keys where graph_id = ?" graph-id)
   (common/<d1-run db "delete from graph_members where graph_id = ?" graph-id)))

(defn <graph-delete-index-entry! [db graph-id]
  (common/<d1-run db "delete from graphs where graph_id = ?" graph-id))

(defn <user-upsert! [db claims]
  (let [user-id (aget claims "sub")]
    (when (string? user-id)
      ;; Optional profile claims must bind as SQL NULL, never JavaScript undefined.
      (let [email (or (aget claims "email") nil)
            email-verified (aget claims "email_verified")
            username (or (aget claims "cognito:username") nil)
            email-verified (cond
                             (true? email-verified) 1
                             (false? email-verified) 0
                             :else nil)
            now (common/now-ms)
            cached (get @*user-upsert-cache user-id)]
        (if (and cached
                 (= email (:email cached))
                 (= email-verified (:email-verified cached))
                 (= username (:username cached))
                 (< (- now (:cached-at cached)) user-upsert-cache-ttl-ms))
          (cache-user-upsert! user-id email email-verified username now)
          (p/let [result (common/<d1-run db
                                         (str "insert into users (id, email, email_verified, username, created_at) "
                                              "values (?, ?, ?, ?, ?) "
                                              "on conflict(id) do update set "
                                              "email = coalesce(excluded.email, users.email), "
                                              "email_verified = case "
                                              "when excluded.email is null then users.email_verified "
                                              "when excluded.email is not users.email then excluded.email_verified "
                                              "else coalesce(excluded.email_verified, users.email_verified) end, "
                                              "username = coalesce(excluded.username, users.username), "
                                              "created_at = coalesce(users.created_at, excluded.created_at)")
                                         user-id
                                         email
                                         email-verified
                                         username
                                         now)]
            (cache-user-upsert! user-id email email-verified username now)
            result))))))

(defn <user-id-by-email [db email]
  (when (string? email)
    (p/let [result (common/<d1-all db {:session "first-primary"}
                                   "select id from users where email = ?"
                                   email)
            rows (common/get-sql-rows result)
            row (first rows)]
      (when row
        (aget row "id")))))

(defn <user-rsa-key-pair-upsert!
  [db user-id public-key encrypted-private-key]
  (when (string? user-id)
    (let [now (common/now-ms)]
      (common/<d1-run db
                      (str "insert into user_rsa_keys (user_id, public_key, encrypted_private_key, created_at, updated_at) "
                           "values (?, ?, ?, ?, ?) "
                           "on conflict(user_id) do update set "
                           "public_key = excluded.public_key, "
                           "encrypted_private_key = excluded.encrypted_private_key, "
                           "updated_at = excluded.updated_at")
                      user-id
                      public-key
                      encrypted-private-key
                      now
                      now))))

(defn <user-rsa-key-pair
  [db user-id]
  (when (string? user-id)
    (p/let [result (common/<d1-all db {:session "first-primary"}
                                   "select public_key, encrypted_private_key from user_rsa_keys where user_id = ?"
                                   user-id)
            rows (common/get-sql-rows result)
            row (first rows)]
      (when row
        {:public-key (aget row "public_key")
         :encrypted-private-key (aget row "encrypted_private_key")}))))

(defn <user-rsa-public-key-by-email
  [db email]
  (when (string? email)
    (p/let [result (common/<d1-all db {:session "first-primary"}
                                   (str "select k.public_key from user_rsa_keys k "
                                        "left join users u on k.user_id = u.id "
                                        "where u.email = ?")
                                   email)
            rows (common/get-sql-rows result)
            row (first rows)]
      (when row
        (aget row "public_key")))))

(defn <graph-encrypted-aes-key-upsert!
  [db graph-id user-id encrypted-aes-key]
  (when (and (string? graph-id) (string? user-id))
    (let [now (common/now-ms)]
      (common/<d1-run db
                      (str "insert into graph_aes_keys (graph_id, user_id, encrypted_aes_key, created_at, updated_at) "
                           "values (?, ?, ?, ?, ?) "
                           "on conflict(graph_id, user_id) do update set "
                           "encrypted_aes_key = excluded.encrypted_aes_key, "
                           "updated_at = excluded.updated_at")
                      graph-id
                      user-id
                      encrypted-aes-key
                      now
                      now))))

(defn <graph-encrypted-aes-key
  [db graph-id user-id]
  (when (and (string? graph-id) (string? user-id))
    (p/let [result (common/<d1-all db
                                   "select encrypted_aes_key from graph_aes_keys where graph_id = ? and user_id = ?"
                                   graph-id
                                   user-id)
            rows (common/get-sql-rows result)
            row (first rows)]
      (when row
        (aget row "encrypted_aes_key")))))

(defn <graph-member-upsert! [db graph-id user-id role invited-by]
  (let [now (common/now-ms)]
    (common/<d1-run db
                    (str "insert into graph_members (user_id, graph_id, role, invited_by, created_at) "
                         "values (?, ?, ?, ?, ?) "
                         "on conflict(user_id, graph_id) do update set "
                         "role = excluded.role, "
                         "invited_by = excluded.invited_by")
                    user-id
                    graph-id
                    role
                    invited-by
                    now)))

(defn <graph-members-list [db graph-id]
  (p/let [result (common/<d1-all db {:session "first-primary"}
                                 (str "select m.user_id, m.graph_id, m.role, m.invited_by, m.created_at, "
                                      "u.email, u.username "
                                      "from graph_members m "
                                      "left join users u on m.user_id = u.id "
                                      "where m.graph_id = ? order by m.created_at asc")
                                 graph-id)
          rows (common/get-sql-rows result)]
    (mapv (fn [row]
            {:user-id (aget row "user_id")
             :graph-id (aget row "graph_id")
             :role (aget row "role")
             :invited-by (aget row "invited_by")
             :created-at (aget row "created_at")
             :email (aget row "email")
             :username (aget row "username")})
          rows)))

(defn <graph-member-public-keys
  "RSA public keys of every graph member that has uploaded a user key pair."
  [db graph-id]
  (when (string? graph-id)
    (p/let [result (common/<d1-all db
                                  (str "select k.user_id, k.public_key "
                                       "from graph_members m "
                                       "join user_rsa_keys k on k.user_id = m.user_id "
                                       "where m.graph_id = ?")
                                  graph-id)
            rows (common/get-sql-rows result)]
      (mapv (fn [row]
              {:user-id (aget row "user_id")
               :public-key (aget row "public_key")})
            rows))))

(defn <graph-member-update-role! [db graph-id user-id role]
  (common/<d1-run db
                  (str "update graph_members set role = ? "
                       "where graph_id = ? and user_id = ?")
                  role
                  graph-id
                  user-id))

(defn <graph-member-delete! [db graph-id user-id]
  (common/<d1-run db
                  "delete from graph_members where graph_id = ? and user_id = ?"
                  graph-id
                  user-id))

(defn <graph-member-role [db graph-id user-id]
  (when (and (string? graph-id) (string? user-id))
    (p/let [result (common/<d1-all db
                                   "select role from graph_members where graph_id = ? and user_id = ?"
                                   graph-id
                                   user-id)
            rows (common/get-sql-rows result)
            row (first rows)]
      (when row
        (aget row "role")))))

(defn <user-has-access-to-graph? [db graph-id user-id]
  (when (and (string? graph-id) (string? user-id))
    (p/let [result (common/<d1-all db
                                   (str "select graph_id from graphs where graph_id = ? and user_id = ? "
                                        "union select graph_id from graph_members where graph_id = ? and user_id = ?")
                                   graph-id
                                   user-id
                                   graph-id
                                   user-id)
            rows (common/get-sql-rows result)]
      (boolean (seq rows)))))

(defn <user-is-manager? [db graph-id user-id]
  (when (and (string? graph-id) (string? user-id))
    (p/let [result (common/<d1-all db
                                   (str "select graph_id from graphs where graph_id = ? and user_id = ? "
                                        "union select graph_id from graph_members where graph_id = ? and user_id = ? and role = 'manager'")
                                   graph-id
                                   user-id
                                   graph-id
                                   user-id)
            rows (common/get-sql-rows result)]
      (boolean (seq rows)))))
