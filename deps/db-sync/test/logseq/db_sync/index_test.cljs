(ns logseq.db-sync.index-test
  (:require [logseq.test-text :refer [sample]]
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
                              "graph_name" (sample "Graph 1")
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
               rows #js [#js {"graph_id" "graph-1" "graph_name" (sample "test-mcp")
                              "updated_at" 20 "created_at" 10 "schema_version" "65"
                              "graph_e2ee" 0 "graph_ready_for_use" 1 "role" "manager" "invited_by" nil}
                         #js {"graph_id" "graph-2" "graph_name" (sample "test-mcp-2")
                              "updated_at" 19 "created_at" 11 "schema_version" "65"
                              "graph_e2ee" 1 "graph_ready_for_use" 1 "role" "member" "invited_by" "u2"}]]
           (-> (p/with-redefs [common/<d1-all
                               (fn [_db sql & args]
                                 (reset! call {:sql sql :args args})
                                 (p/resolved #js {:results rows}))
                               common/get-sql-rows (fn [result] (aget result "results"))]
                 (index/<semantic-graphs-list :db "user-1" {:name (sample "test-mcp") :limit 1 :cursor nil}))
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

(deftest graph-creation-is-idempotent-and-owner-scoped-test
  (async done
         (let [raw (new node-storage/sqlite ":memory:" nil)
               db (#'node-storage/wrap-db raw)]
           (-> (p/let [_ (index/<index-init! db)
                       first-create (index/<create-graph! db "graph-1" (sample "Graph") "owner-1" "65" false false)
                       retry (index/<create-graph! db "graph-1" (sample "Graph") "owner-1" "65" false false)
                       other-id (index/<create-graph! db "graph-2" (sample "Graph") "owner-1" "65" false false)
                       other-owner (index/<create-graph! db "graph-1" (sample "Graph") "owner-2" "65" false false)
                       changed-name (index/<create-graph! db "graph-1" "Other" "owner-1" "65" false false)
                       changed-e2ee (index/<create-graph! db "graph-1" (sample "Graph") "owner-1" "65" true false)
                       changed-ready (index/<create-graph! db "graph-1" (sample "Graph") "owner-1" "65" false true)
                       graphs (index/<index-list db "owner-1")
                       unrelated (index/<index-list db "owner-2")]
                 (is (= {:graph-id "graph-1" :graph-e2ee? false :graph-ready-for-use? false}
                        first-create retry))
                 (is (every? nil? [other-id other-owner changed-name changed-e2ee changed-ready]))
                 (is (= [{:graph-id "graph-1" :graph-name (sample "Graph") :role "manager"
                          :graph-e2ee? false :graph-ready-for-use? false}]
                        (mapv #(select-keys % [:graph-id :graph-name :role :graph-e2ee? :graph-ready-for-use?]) graphs)))
                 (is (empty? unrelated)))
               (p/catch (fn [error]
                          (is false (str error))))
               (p/finally (fn []
                            (.close raw)
                            (done)))))))

(deftest published-and-retired-graph-reservation-retries-test
  (async done
    (let [raw (new node-storage/sqlite ":memory:" nil)
          db (#'node-storage/wrap-db raw)
          id "dc4981ed-79e8-8ff3-aa9f-2480bde4538f"
          create #(index/<create-graph! db % (sample "Graph") "owner" "65" false false)]
      (-> (p/let [_ (index/<index-init! db)
                  initial (create id)
                  _ (index/<graph-ready-for-use-set! db id true)
                  published (create id)
                  _ (index/<graph-delete-metadata! db id)
                  deleting (create id)
                  _ (index/<graph-delete-index-entry! db id)
                  deleted (create id)
                  replacement (create "0e18dfba-125c-8d38-a66c-0b33705950c3")]
            (is (false? (:graph-ready-for-use? initial)))
            (is (= (assoc initial :graph-ready-for-use? true) published))
            (is (nil? deleting))
            (is (nil? deleted))
            (is (empty? (.all (.prepare raw "select * from graph_members where graph_id = ?") id)))
            (is (some? replacement)))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn [] (.close raw) (done)))))))

(deftest partial-profile-claims-preserve-invitations-and-scope-verification-to-email-test
  (async done
    (let [raw (new node-storage/sqlite ":memory:" nil)
          db (#'node-storage/wrap-db raw)
          id (str (random-uuid))
          email "owner@example.org"
          profile #(js->clj (.get (.prepare raw "select email, email_verified, username from users where id = ?") id)
                            :keywordize-keys true)]
      (-> (p/let [_ (index/<index-init! db)
                  _ (index/<user-upsert! db #js {"sub" id "email" email "email_verified" true "cognito:username" (sample "owner")})
                  _ (index/<user-upsert! db #js {:sub id})
                  invited (index/<user-id-by-email db email)
                  retained (profile)
                  _ (index/<user-upsert! db #js {:sub id :email email :email_verified false})
                  unverified (profile)
                  _ (index/<user-upsert! db #js {:sub id :email email :email_verified true})
                  _ (index/<user-upsert! db #js {:sub id :email "new@example.org"})]
            (is (= id invited))
            (is (= {:email email :email_verified 1 :username (sample "owner")} retained))
            (is (= 0 (:email_verified unverified)))
            (is (= {:email "new@example.org" :email_verified nil :username (sample "owner")} (profile))))
          (p/catch (fn [error] (is false (str error))))
          (p/finally (fn [] (.close raw) (done)))))))

(deftest user-upsert-binds-absent-profile-claims-as-sql-null-test
  (async done
    (let [user-id (str (random-uuid))]
      (-> (p/with-redefs [common/<d1-run
                          (fn [_ _ & [id email verified username]]
                            (is (= user-id id))
                            (is (every? #(and (nil? %) (not (undefined? %))) [email verified username]))
                            (p/resolved true))]
            (index/<user-upsert! :db #js {:sub user-id}))
          (p/catch (fn [error] (is false (str error))))
          (p/finally done)))))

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
