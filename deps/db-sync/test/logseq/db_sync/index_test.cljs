(ns logseq.db-sync.index-test
  (:require ["fs" :as fs]
            [cljs.test :refer [async deftest is]]
            [clojure.string :as string]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.node.storage :as node-storage]
            [promesa.core :as p]))

(def ^:private graph-e2ee-migration-sql
  "alter table graphs add column graph_e2ee integer default 1")
(def ^:private graph-ready-for-use-migration-sql
  "alter table graphs add column graph_ready_for_use integer default 1")
(def ^:private graph-members-graph-id-created-at-index-sql
  "create index if not exists idx_graph_members_graph_id_created_at on graph_members (graph_id, created_at)")
(def ^:private graphs-user-id-updated-at-index-sql
  "create index if not exists idx_graphs_user_id_updated_at on graphs (user_id, updated_at desc)")
(def ^:private users-email-index-sql
  "create index if not exists idx_users_email on users (email)")

(deftest index-list-includes-graph-e2ee-flag-test
  (async done
         (let [rows #js [#js {"graph_id" "graph-1"
                              "graph_name" "Graph 1"
                              "schema_version" "65"
                              "role" "manager"
                              "invited_by" nil
                              "created_at" 10
                              "updated_at" 20
                              "graph_e2ee" 0}
                         #js {"graph_id" "graph-2"
                              "graph_name" "Graph 2"
                              "schema_version" "65"
                              "role" "member"
                              "invited_by" "u1"
                              "created_at" 11
                              "updated_at" 21
                              "graph_e2ee" 1
                              "graph_ready_for_use" 0}]]
           (-> (p/with-redefs [common/<d1-all (fn [& _]
                                                (p/resolved #js {:results rows}))
                               common/get-sql-rows (fn [result]
                                                     (aget result "results"))]
                 (index/<index-list :db "user-1"))
               (p/then (fn [graphs]
                         (is (= 2 (count graphs)))
                         (is (= false (:graph-e2ee? (first graphs))))
                         (is (= true (:graph-e2ee? (second graphs))))
                         (is (= true (:graph-ready-for-use? (first graphs))))
                         (is (= false (:graph-ready-for-use? (second graphs))))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest semantic-graphs-list-is-bounded-and-includes-e2ee-test
  (async done
         (let [call (atom nil)
               rows #js [#js {"graph_id" "graph-1" "graph_name" "test-mcp"
                              "updated_at" 20 "created_at" 10 "schema_version" "65"
                              "graph_e2ee" 0 "graph_ready_for_use" 1 "role" "manager" "invited_by" nil}
                         #js {"graph_id" "graph-2" "graph_name" "test-mcp-2"
                              "updated_at" 19 "created_at" 11 "schema_version" "65"
                              "graph_e2ee" 1 "graph_ready_for_use" 1 "role" "member" "invited_by" "u2"}]]
           (-> (p/with-redefs [common/<d1-all
                               (fn [_db sql & args]
                                 (reset! call {:sql sql :args args})
                                 (p/resolved #js {:results rows}))
                               common/get-sql-rows (fn [result] (aget result "results"))]
                 (index/<semantic-graphs-list :db "user-1" {:name "test-mcp" :limit 1 :cursor nil}))
               (p/then (fn [{:keys [graphs next-cursor]}]
                         (is (= 1 (count graphs)))
                         (is (string? next-cursor))
                         (is (not (string/includes? (:sql @call) "g.graph_e2ee = 0")))
                         (is (string/includes? (:sql @call) "g.graph_e2ee"))
                         (is (string/includes? (:sql @call) "limit ?"))
                         (is (= 2 (last (:args @call))))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest snapshot-graph-reservation-is-idempotent-and-owner-scoped-test
  (async done
    (let [raw (new node-storage/sqlite ":memory:" nil)
          db (#'node-storage/wrap-db raw)]
      (-> (p/let [_ (index/<index-init! db)
                  first-create (index/<create-graph! db "graph-1" "Graph" "owner-1" "65" false false)
                  retry (index/<create-graph! db "graph-1" "Graph" "owner-1" "65" false false)
                  other-id (index/<create-graph! db "graph-2" "Graph" "owner-1" "65" false false)
                  other-owner (index/<create-graph! db "graph-1" "Graph" "owner-2" "65" false false)
                  changed-name (index/<create-graph! db "graph-1" "Other" "owner-1" "65" false false)
                  changed-e2ee (index/<create-graph! db "graph-1" "Graph" "owner-1" "65" true false)
                  changed-ready (index/<create-graph! db "graph-1" "Graph" "owner-1" "65" false true)
                  graphs (index/<index-list db "owner-1")
                  unrelated (index/<index-list db "owner-2")]
            (is (= [true true false false false false false]
                   [first-create retry other-id other-owner changed-name changed-e2ee changed-ready]))
            (is (= [{:graph-id "graph-1" :graph-name "Graph" :role "manager"
                     :graph-e2ee? false :graph-ready-for-use? false}]
                   (mapv #(select-keys % [:graph-id :graph-name :role :graph-e2ee? :graph-ready-for-use?]) graphs)))
            (is (empty? unrelated)))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn [] (.close raw) (done)))))))

(deftest d1-deleted-graph-reservations-outlive-asset-cleanup-test
  (async done
    (let [raw (new node-storage/sqlite ":memory:" nil)
          migrate! (fn [name] (.exec raw (fs/readFileSync (str "worker/migrations/" name) "utf8")))
          ;; Run the worker batch path against the migrated schema.
          db #js {:prepare (fn [sql] (.prepare raw sql))
                  :batch (fn [statements]
                           ((.transaction raw
                              (fn []
                                (.map statements
                                      (fn [^js stmt]
                                        (if (.-reader stmt)
                                          #js {:results (.all stmt)}
                                          (.run stmt))))))))}
          create! (fn [id] (index/<create-graph! db id "Graph" "owner" "65" false true))]
      (-> (p/let [_ (doseq [name ["0001_init.sql" "0002_add_graph_e2ee.sql"
                                   "0004_add_graph_ready_for_use.sql" "0011_graph_asset_cleanup.sql"]]
                      (migrate! name))
                  _ (.exec raw "insert into graphs (graph_id) values ('gone'), ('live');
                                delete from graphs;
                                insert into graphs (graph_id) values ('live');")
                  _ (migrate! "0012_graph_tombstones.sql")
                  queued (.all (.prepare raw "select graph_id from graph_asset_cleanup"))
                  ;; An older worker does not check tombstones before inserting.
                  legacy-insert (.run (.prepare raw "insert into graphs (graph_id) select 'gone' where true
                                                     on conflict(graph_id) do nothing"))
                  created (create! "new")
                  retry (create! "new")
                  _ (.exec raw "delete from graphs where graph_id = 'new'; delete from graph_asset_cleanup;")
                  old-retry (create! "gone")
                  new-retry (create! "new")
                  fresh (create! "replacement")
                  stale (create! "new")]
            (is (zero? (.-changes legacy-insert)))
            (is (= ["gone"] (mapv #(aget % "graph_id") queued)))
            (is (= [true true :deleted :deleted true :deleted]
                   [created retry old-retry new-retry fresh stale])))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn [] (.close raw) (done)))))))

(deftest index-init-runs-graph-e2ee-migration-test
  (async done
         (let [sql-calls (atom [])]
           (-> (p/with-redefs [common/<d1-all (fn [& _]
                                                (p/resolved #js {:results #js []}))
                               common/get-sql-rows (fn [result]
                                                     (aget result "results"))
                               common/<d1-run (fn [_db sql & _args]
                                                (swap! sql-calls conj (string/lower-case sql))
                                                (p/resolved {:ok true}))]
                 (index/<index-init! :db))
               (p/then (fn [_]
                         (is (some #(string/includes? % graph-e2ee-migration-sql)
                                   @sql-calls))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest index-init-runs-graph-ready-for-use-migration-test
  (async done
         (let [sql-calls (atom [])]
           (-> (p/with-redefs [common/<d1-all (fn [& _]
                                                (p/resolved #js {:results #js []}))
                               common/get-sql-rows (fn [result]
                                                     (aget result "results"))
                               common/<d1-run (fn [_db sql & _args]
                                                (swap! sql-calls conj (string/lower-case sql))
                                                (p/resolved {:ok true}))]
                 (index/<index-init! :db))
               (p/then (fn [_]
                         (is (some #(string/includes? % graph-ready-for-use-migration-sql)
                                   @sql-calls))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest index-init-ignores-duplicate-graph-e2ee-column-error-test
  (async done
         (let [sql-calls (atom [])]
           (-> (p/with-redefs [common/<d1-all (fn [& _]
                                                (p/resolved #js {:results #js []}))
                               common/get-sql-rows (fn [result]
                                                     (aget result "results"))
                               common/<d1-run (fn [_db sql & _args]
                                                (let [sql' (string/lower-case sql)]
                                                  (swap! sql-calls conj sql')
                                                  (if (string/includes? sql' graph-e2ee-migration-sql)
                                                    (p/rejected (ex-info "duplicate column name: graph_e2ee" {}))
                                                    (p/resolved {:ok true}))))]
                 (index/<index-init! :db))
               (p/then (fn [_]
                         (is (some #(string/includes? % graph-e2ee-migration-sql)
                                   @sql-calls))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))

(deftest index-init-creates-indexes-test
  (async done
         (let [sql-calls (atom [])]
           (-> (p/with-redefs [common/<d1-all (fn [& _]
                                                (p/resolved #js {:results #js []}))
                               common/get-sql-rows (fn [result]
                                                     (aget result "results"))
                               common/<d1-run (fn [_db sql & _args]
                                                (swap! sql-calls conj (string/lower-case sql))
                                                (p/resolved {:ok true}))]
                 (index/<index-init! :db))
               (p/then (fn [_]
                         (is (some #(string/includes? % graph-members-graph-id-created-at-index-sql)
                                   @sql-calls))
                         (is (some #(string/includes? % graphs-user-id-updated-at-index-sql)
                                   @sql-calls))
                         (is (some #(string/includes? % users-email-index-sql)
                                   @sql-calls))
                         (done)))
               (p/catch (fn [error]
                          (is false (str error))
                          (done)))))))
