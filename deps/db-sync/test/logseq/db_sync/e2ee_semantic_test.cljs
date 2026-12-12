(ns logseq.db-sync.e2ee-semantic-test
  (:require [cljs.test :refer [async deftest is]]
            [datascript.core :as d]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db :as ldb]
            [logseq.db-sync.index :as index]
            [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.test-sql :as test-sql]
            [logseq.db-sync.worker.handler.e2ee :as e2ee]
            [logseq.db-sync.worker.handler.sync :as sync]
            [logseq.db.sqlite.export :as sqlite-export]
            [logseq.outliner.page :as outliner-page]
            [promesa.core :as p]))

(defn- request [path method body]
  (js/Request. (str "http://localhost" path "?graph-id=graph-1&graph-e2ee=true")
               (clj->js {:method method
                         :headers {"content-type" "application/json"}
                         :body (js/JSON.stringify (clj->js body))})))

(defn- <encrypt [key value]
  (p/let [iv (js/crypto.getRandomValues (js/Uint8Array. 12))
          payload (.encrypt js/crypto.subtle #js {:name "AES-GCM" :iv iv} key
                            (.encode (js/TextEncoder.) (ldb/write-transit-str value)))]
    (ldb/write-transit-str [iv (js/Uint8Array. payload)])))

(defn- <decrypt [key package]
  (let [[iv payload] (ldb/read-transit-str package)]
    (p/let [plain (.decrypt js/crypto.subtle #js {:name "AES-GCM" :iv iv} key payload)]
      (ldb/read-transit-str (.decode (js/TextDecoder.) plain)))))

(defn- <key []
  (.generateKey js/crypto.subtle #js {:name "AES-GCM" :length 256} true #js ["encrypt" "decrypt"]))

(defn- self [conn & [bucket]]
  #js {:conn conn :sql (test-sql/make-sql) :schema-ready true
       :env #js {"LOGSEQ_SYNC_ASSETS" bucket}})

(deftest synced-delete-preserves-the-client-encrypted-title-test
  (async done
    (-> (p/let [key (<key)
                sql (test-sql/make-sql)
                conn (storage/open-conn sql)
                page (random-uuid)
                target (random-uuid)
                kept (random-uuid)
                source (random-uuid)
                page-title (<encrypt key "Journal")
                page-name (<encrypt key "journal")
                target-title (<encrypt key "A")
                kept-title (<encrypt key "C")
                old-title (<encrypt key (str "B [[" target "]] [[" kept "]]"))
                new-title (<encrypt key (str "B A [[" kept "]]"))]
          (d/transact! conn [(ldb/kv :logseq.kv/graph-rtc-e2ee? true)
                             {:block/uuid page :block/title page-title :block/name page-name}
                             {:block/uuid target :block/title target-title :block/order "a0"
                              :block/page [:block/uuid page] :block/parent [:block/uuid page]}
                             {:block/uuid kept :block/title kept-title :block/order "a1"
                              :block/page [:block/uuid page] :block/parent [:block/uuid page]}
                             {:block/uuid source :block/title old-title :block/order "a2"
                              :block/page [:block/uuid page] :block/parent [:block/uuid page]
                              :block/refs [[:block/uuid target] [:block/uuid kept]]}])
          (let [before @conn
                entry {:outliner-op :delete-blocks
                       :tx (protocol/tx->transit
                            [[:db/retractEntity [:block/uuid target]]
                             [:db/add [:block/uuid source] :block/title new-title]])}
                ctx #js {:conn conn :sql sql :schema-ready true}
                result (sync/handle-tx-batch! ctx nil [entry] (storage/get-t sql))
                replayed (reduce (fn [db {:keys [tx]}]
                                   (:db-after (d/with db (protocol/transit->tx tx))))
                                 before (:txs result))]
            (is (= "tx/batch/ok" (:type result)))
            (doseq [db [@conn replayed]]
              (let [block (d/entity db [:block/uuid source])]
                (is (nil? (d/entity db [:block/uuid target])))
                (is (= new-title (:block/title block)))
                (is (= #{kept} (set (map :block/uuid (:block/refs block)))))))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-api-delete-protects-referenced-entities-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Secret page")
                page-name (<encrypt key "secret page")
                [_ page] (outliner-page/create! conn page-title
                                                {:encrypted-title? true :encrypted-name page-name})
                [_ other-page] (outliner-page/create! conn "Other page" {})
                parent (random-uuid)
                target (random-uuid)
                source (random-uuid)
                now (js/Date.now)
                title (<encrypt key "A")
                source-title (<encrypt key (str "B [[" target "]]"))]
          (d/transact! conn [{:block/uuid parent :block/title title :block/order "a0"
                             :block/created-at now :block/updated-at now
                             :block/page [:block/uuid page] :block/parent [:block/uuid page]}
                            {:block/uuid target :block/title title :block/order "a0"
                             :block/created-at now :block/updated-at now
                             :block/page [:block/uuid page] :block/parent [:block/uuid parent]}
                            {:block/uuid source :block/title source-title :block/order "a0"
                             :block/created-at now :block/updated-at now
                             :block/page [:block/uuid other-page] :block/parent [:block/uuid other-page]
                             :block/refs [[:block/uuid target]]}])
          (let [ctx (self conn)
                before @conn]
            (p/let [responses (p/all (map #(sync/handle-http ctx (request % "DELETE" nil))
                                         [(str "/semantic/blocks/" target)
                                          (str "/semantic/blocks/" parent)
                                          (str "/semantic/blocks/" page)
                                          (str "/semantic/pages/" page)]))]
              (is (= [409 409 409 409] (mapv #(.-status %) responses)))
              (is (identical? before @conn) "rejected writes leave the graph unchanged")
              (d/transact! conn [{:db/id [:block/uuid source]
                                 :block/page [:block/uuid page]
                                 :block/parent [:block/uuid parent]
                                 :block/order "a1"}])
              (p/let [deleted (sync/handle-http ctx (request (str "/semantic/blocks/" parent) "DELETE" nil))]
                (is (= 204 (.-status deleted)))
                (doseq [id [parent target source]]
                  (is (nil? (d/entity @conn [:block/uuid id]))))))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-api-delete-protects-referenced-comment-replies-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Page")
                page-name (<encrypt key "page")
                [_ page] (outliner-page/create! conn page-title
                                                {:encrypted-title? true :encrypted-name page-name})
                target (random-uuid)
                thread (random-uuid)
                reply (random-uuid)
                source (random-uuid)
                value (<encrypt key "Content")
                source-title (<encrypt key (str "[[" reply "]]"))
                now (js/Date.now)
                block {:block/title value :block/page [:block/uuid page] :block/parent [:block/uuid page]
                       :block/created-at now :block/updated-at now}]
          (d/transact! conn [{:db/ident :logseq.class/Comments :block/uuid (random-uuid)}
                             (assoc block :block/uuid target :block/order "a0")
                             (assoc block :db/id "thread" :block/uuid thread :block/order "a1"
                                    :block/tags #{:logseq.class/Comments}
                                    :logseq.property.comments/blocks #{[:block/uuid target]})
                             (assoc block :block/uuid reply :block/order "a0" :block/parent "thread")
                             (assoc block :block/uuid source :block/order "a2" :block/title source-title
                                    :block/refs [[:block/uuid reply]])])
          (p/let [response (sync/handle-http (self conn) (request (str "/semantic/blocks/" target) "DELETE" nil))]
            (is (= 409 (.-status response)))
            (is (some? (d/entity @conn [:block/uuid target])))
            (is (= reply (-> (d/entity @conn [:block/uuid source]) :block/refs first :block/uuid)))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-api-delete-can-truncate-a-referenced-todays-journal-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Journal")
                page-name (<encrypt key "journal")
                [_ page] (outliner-page/create! conn page-title
                                                {:encrypted-title? true :encrypted-name page-name})
                [_ other] (outliner-page/create! conn "Other page" {})
                child (random-uuid)
                source (random-uuid)
                child-title (<encrypt key "A")
                source-title (<encrypt key (str "[[" page "]]"))
                now (js/Date.now)]
          (d/transact! conn [[:db/add [:block/uuid page] :block/journal-day
                             (date-time-util/ms->journal-day (js/Date.))]
                            {:block/uuid child :block/title child-title :block/order "a0"
                             :block/created-at now :block/updated-at now
                             :block/page [:block/uuid page] :block/parent [:block/uuid page]}
                            {:block/uuid source :block/title source-title :block/order "a0"
                             :block/created-at now :block/updated-at now
                             :block/page [:block/uuid other] :block/parent [:block/uuid other]
                             :block/refs [[:block/uuid page]]}])
          (p/let [response (sync/handle-http (self conn) (request (str "/semantic/pages/" page) "DELETE" nil))]
            (is (= 204 (.-status response)))
            (is (nil? (d/entity @conn [:block/uuid child])))
            (is (= page (-> (d/entity @conn [:block/uuid source]) :block/refs first :block/uuid)))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-page-tag-and-property-names-round-trip-test
  (async done
         (-> (p/let [key (<key)
                     title (<encrypt key "Secret 名称")
                     name (<encrypt key "secret 名称")
                     renamed-title (<encrypt key "Renamed 名称")
                     renamed-name (<encrypt key "renamed 名称")]
               (p/loop [routes [["pages" "page"] ["tags" "tag"] ["properties" "property"]]]
                 (when-let [[route kind] (first routes)]
                   (let [conn (sqlite-export/create-conn)
                         ctx (self conn)]
                     (p/let [response (sync/handle-http ctx (request (str "/semantic/" route) "POST"
                                                                     {:title title :name name :type "number"}))
                             body (.json response)
                             entity (d/entity @conn [:block/uuid (uuid (aget body "uuid"))])
                             decrypted-title (<decrypt key (:block/title entity))
                             decrypted-name (<decrypt key (:block/name entity))]
                       (is (= 201 (.-status response)) kind)
                       (is (= "Secret 名称" decrypted-title) kind)
                       (is (= "secret 名称" decrypted-name) kind)
                       (p/let [updated (sync/handle-http ctx
                                                         (request (str "/semantic/" route "/" (aget body "uuid"))
                                                                  "PATCH" {:title renamed-title :name renamed-name}))
                               entity (d/entity @conn [:block/uuid (uuid (aget body "uuid"))])
                               decrypted-title (<decrypt key (:block/title entity))
                               decrypted-name (<decrypt key (:block/name entity))]
                         (is (= 200 (.-status updated)) kind)
                         (is (= "Renamed 名称" decrypted-title) kind)
                         (is (= "renamed 名称" decrypted-name) kind))
                       (p/recur (next routes)))))))
             (p/catch #(is false (str %)))
             (p/finally done))))

(deftest encrypted-page-writes-require-name-and-reject-invalid-packages-test
  (async done
         (-> (p/let [key (<key)
                     title (<encrypt key "Secret")
                     name (<encrypt key "secret")
                     conn (sqlite-export/create-conn)
                     ctx (self conn)
                     before @conn
                     invalid-bodies [{:title title}
                                     {:title title :name "plaintext"}
                                     {:title (ldb/write-transit-str {:logseq.e2ee/keys {}}) :name name}
                                     {:title (ldb/write-transit-str [(js/Uint8Array. 11) (js/Uint8Array. 16)]) :name name}
                                     {:title (ldb/write-transit-str [(js/Uint8Array. 12) (js/Uint8Array. 15)]) :name name}]]
               (p/loop [bodies invalid-bodies]
                 (when-let [body (first bodies)]
                   (p/let [response (sync/handle-http ctx (request "/semantic/pages" "POST" body))]
                     (is (= 400 (.-status response)))
                     (is (true? (= before @conn)) "rejected writes do not mutate the graph")
                     (p/recur (next bodies))))))
             (p/catch #(is false (str %)))
             (p/finally done))))

(deftest encrypted-titles-cannot-be-edited-through-property-routes-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                title (<encrypt key "Secret")
                name (<encrypt key "secret")
                [_ id] (outliner-page/create! conn title {:encrypted-title? true :encrypted-name name})
                ctx (self conn)
                property-path (str "/semantic/blocks/" id "/properties/block%2Ftitle")
                entry {:block-id (str id) :property-id "block/title" :value "replacement"}]
          (p/loop [requests [[property-path "PUT" {:value "replacement"}]
                            [property-path "DELETE" nil]
                            ["/semantic/block-properties/batch-set" "POST" {:entries [entry]}]
                            ["/semantic/block-properties/batch-delete" "POST" {:entries [(dissoc entry :value)]}]]]
            (when-let [[path method body] (first requests)]
              (p/let [response (sync/handle-http ctx (request path method body))
                      entity (d/entity @conn [:block/uuid id])]
                (is (= 400 (.-status response)) (str method " " path))
                (is (= [title name] [(:block/title entity) (:block/name entity)]))
                (p/recur (next requests))))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(defn- ref-uuids [conn id]
  (set (map :block/uuid (:block/refs (d/entity @conn [:block/uuid id])))))

(defn- json-error [response]
  (p/let [body (.json response)]
    (aget body "error")))

(deftest encrypted-api-stores-explicit-title-refs-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Page")
                page-name (<encrypt key "page")
                ctx (self conn)
                page-response (sync/handle-http ctx (request "/semantic/pages" "POST"
                                                             {:title page-title :name page-name}))
                page-body (.json page-response)
                page (uuid (aget page-body "uuid"))
                target-title (<encrypt key "target block A")
                target-response (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                               {:position "append"
                                                                :blocks [{:title target-title}]}))
                target-body (.json target-response)
                target (uuid (aget target-body "blocks" 0 "uuid"))
                other-page-title (<encrypt key "Other")
                other-page-name (<encrypt key "other")
                other-page-response (sync/handle-http ctx (request "/semantic/pages" "POST"
                                                                  {:title other-page-title :name other-page-name}))
                other-page-body (.json other-page-response)
                other-page (uuid (aget other-page-body "uuid"))
                missing (random-uuid)
                _ (do (is (= 201 (.-status page-response)))
                      (is (= 201 (.-status target-response)))
                      (is (empty? (ref-uuids conn target))))
                plain-ref (str "api ref to [[" target "]]")
                ref-title (<encrypt key plain-ref)
                no-refs (sync/handle-http ctx (request "/semantic/block-trees" "POST"
                                                       {:target-id (str page)
                                                        :position "append"
                                                        :blocks [{:title ref-title}]}))
                no-refs-body (.json no-refs)
                without-refs (uuid (aget no-refs-body "blocks" 0 "uuid"))
                with-refs (sync/handle-http ctx (request "/semantic/block-trees" "POST"
                                                         {:target-id (str page)
                                                          :position "append"
                                                          :blocks [{:title ref-title
                                                                    :refs [(str target)]
                                                                    :children [{:title ref-title
                                                                                :refs [(str other-page)]}]}]}))
                with-refs-body (.json with-refs)
                parent (uuid (aget with-refs-body "blocks" 0 "uuid"))
                child (uuid (aget with-refs-body "blocks" 0 "children" 0 "uuid"))
                page-ref-title (<encrypt key (str "page ref [[" other-page "]]"))
                page-ref-response (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                                 {:position "append"
                                                                  :blocks [{:title page-ref-title
                                                                            :refs [(str other-page)]}]}))
                page-ref-body (.json page-ref-response)
                page-ref-block (uuid (aget page-ref-body "blocks" 0 "uuid"))
                decrypted (<decrypt key (:block/title (d/entity @conn [:block/uuid parent])))
                _ (do (is (= 201 (.-status no-refs)))
                      (is (empty? (ref-uuids conn without-refs)))
                      (is (= 201 (.-status with-refs)))
                      (is (= #{target} (ref-uuids conn parent)))
                      (is (= #{other-page} (ref-uuids conn child)))
                      (is (= 201 (.-status page-ref-response)))
                      (is (= #{other-page} (ref-uuids conn page-ref-block)))
                      (is (= plain-ref decrypted)))
                before-null @conn
                null-refs (sync/handle-http ctx (request (str "/semantic/blocks/" parent) "PATCH"
                                                         {:title ref-title :refs nil}))
                null-error (json-error null-refs)
                _ (do (is (= 400 (.-status null-refs)))
                      (is (= "invalid refs" null-error))
                      (is (identical? before-null @conn))
                      (is (= #{target} (ref-uuids conn parent))))
                patched-title (<encrypt key (str "now [[" other-page "]]"))
                kept-title (<encrypt key "same refs omitted")
                cleared-title (<encrypt key "cleared")
                patched (sync/handle-http ctx (request (str "/semantic/blocks/" parent) "PATCH"
                                                       {:title patched-title
                                                        :refs [(str other-page)]}))
                _ (do (is (= 200 (.-status patched)))
                      (is (= #{other-page} (ref-uuids conn parent))))
                kept (sync/handle-http ctx (request (str "/semantic/blocks/" parent) "PATCH"
                                                    {:title kept-title}))
                _ (do (is (= 200 (.-status kept)))
                      (is (= #{other-page} (ref-uuids conn parent))))
                cleared (sync/handle-http ctx (request (str "/semantic/blocks/" parent) "PATCH"
                                                       {:title cleared-title
                                                        :refs []}))
                _ (do (is (= 200 (.-status cleared)))
                      (is (empty? (ref-uuids conn parent))))
                snapshot @conn
                invalid (sync/handle-http ctx (request "/semantic/block-trees" "POST"
                                                      {:target-id (str page)
                                                       :blocks [{:title ref-title :refs [(str missing)]}]}))
                malformed (sync/handle-http ctx (request "/semantic/block-trees" "POST"
                                                        {:target-id (str page)
                                                         :blocks [{:title ref-title :refs "not-an-array"}]}))
                nested-invalid (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                              {:position "append"
                                                               :blocks [{:title ref-title
                                                                         :children [{:title ref-title
                                                                                     :refs ["bad"]}]}]}))
                invalid-error (json-error invalid)
                malformed-error (json-error malformed)
                nested-error (json-error nested-invalid)]
          (is (= 400 (.-status invalid)))
          (is (= "invalid refs" invalid-error))
          (is (= 400 (.-status malformed)))
          (is (= "invalid refs" malformed-error))
          (is (= 400 (.-status nested-invalid)))
          (is (= "invalid refs" nested-error))
          (is (identical? snapshot @conn) "rejected writes leave the graph unchanged")
          (is (nil? (d/entity @conn [:block/uuid missing]))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-update-keeps-structured-refs-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Page")
                page-name (<encrypt key "page")
                ctx (self conn)
                page-response (sync/handle-http ctx (request "/semantic/pages" "POST"
                                                             {:title page-title :name page-name}))
                page-body (.json page-response)
                page (uuid (aget page-body "uuid"))
                project-title (<encrypt key "Project")
                project-name (<encrypt key "project")
                project-response (sync/handle-http ctx (request "/semantic/pages" "POST"
                                                               {:title project-title :name project-name}))
                project-body (.json project-response)
                project (uuid (aget project-body "uuid"))
                target-title (<encrypt key "A")
                target-response (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                               {:position "append"
                                                                :blocks [{:title target-title}]}))
                target-body (.json target-response)
                target (uuid (aget target-body "blocks" 0 "uuid"))
                ref-title (<encrypt key (str "api ref to [[" target "]]"))
                created (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                       {:position "append"
                                                        :blocks [{:title ref-title :refs [(str target)]}]}))
                created-body (.json created)
                block (uuid (aget created-body "blocks" 0 "uuid"))
                _ (d/transact! conn [[:db/add [:block/uuid block] :block/link [:block/uuid project]]
                                     [:db/add [:block/uuid block] :block/refs [:block/uuid project]]])
                replaced-title (<encrypt key (str "now [[" target "]]"))
                replaced (sync/handle-http ctx (request (str "/semantic/blocks/" block) "PATCH"
                                                        {:title replaced-title :refs [(str target)]}))
                _ (do (is (= 201 (.-status created)))
                      (is (= 200 (.-status replaced)))
                      (is (= #{target project} (ref-uuids conn block)))
                      (is (= project (:block/uuid (:block/link (d/entity @conn [:block/uuid block]))))))
                cleared-title (<encrypt key "cleared title")
                cleared (sync/handle-http ctx (request (str "/semantic/blocks/" block) "PATCH"
                                                       {:title cleared-title :refs []}))]
          (is (= 200 (.-status cleared)))
          (is (= #{project} (ref-uuids conn block)))
          (is (= project (:block/uuid (:block/link (d/entity @conn [:block/uuid block]))))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-capture-and-task-store-explicit-title-refs-test
  (async done
    (-> (p/let [key (<key)
                conn (sqlite-export/create-conn)
                page-title (<encrypt key "Page")
                page-name (<encrypt key "page")
                ctx (self conn)
                page-response (sync/handle-http ctx (request "/semantic/pages" "POST"
                                                             {:title page-title :name page-name}))
                page-body (.json page-response)
                page (uuid (aget page-body "uuid"))
                target-title (<encrypt key "A")
                target-response (sync/handle-http ctx (request (str "/semantic/blocks/" page "/children") "POST"
                                                               {:position "append"
                                                                :blocks [{:title target-title}]}))
                target-body (.json target-response)
                target (uuid (aget target-body "blocks" 0 "uuid"))
                ref-title (<encrypt key (str "ref [[" target "]]"))]
          (p/let [captured (sync/handle-http ctx (request "/semantic/capture" "POST"
                                                          {:blocks [{:title ref-title :refs [(str target)]}]}))
                  captured-body (.json captured)
                  captured-id (uuid (aget captured-body "blocks" 0 "uuid"))
                  task (sync/handle-http ctx (request "/semantic/tasks" "POST"
                                                      {:title ref-title
                                                       :page-id (str page)
                                                       :refs [(str target)]}))
                  task-body (.json task)
                  task-id (uuid (aget task-body "uuid"))]
            (is (= 201 (.-status captured)))
            (is (= #{target} (ref-uuids conn captured-id)))
            (is (= 201 (.-status task)))
            (is (contains? (ref-uuids conn task-id) target))))
        (p/catch #(is false (str %)))
        (p/finally done))))

(deftest encrypted-block-route-can-rename-page-test
  (async done
         (-> (p/let [key (<key)
                     conn (sqlite-export/create-conn)
                     [_ id] (outliner-page/create! conn "Disposable" {})
                     title (<encrypt key "Renamed")
                     name (<encrypt key "renamed")
                     response (sync/handle-http (self conn)
                                                (request (str "/semantic/blocks/" id) "PATCH"
                                                         {:title title :name name}))
                     entity (d/entity @conn [:block/uuid id])
                     decrypted-title (<decrypt key (:block/title entity))
                     decrypted-name (<decrypt key (:block/name entity))]
               (is (= 200 (.-status response)))
               (is (= "Renamed" decrypted-title))
               (is (= "renamed" decrypted-name)))
             (p/catch #(is false (str %)))
             (p/finally done))))

(deftest encrypt-helper-requires-a-256-bit-graph-key-test
  (async done
         (-> (p/let [pair (.generateKey js/crypto.subtle
                                        #js {:name "RSA-OAEP" :modulusLength 2048
                                             :publicExponent (js/Uint8Array. #js [1 0 1]) :hash "SHA-256"}
                                        true #js ["encrypt" "decrypt"])
                     public (.exportKey js/crypto.subtle "spki" (.-publicKey pair))]
               (p/with-redefs [index/<graph-member-public-keys
                              (fn [_ _] (p/resolved [{:user-id "user-1"
                                                     :public-key (ldb/write-transit-str (js/Uint8Array. public))}]))]
                 (p/loop [keys [nil (js/btoa (apply str (repeat 16 "a")))
                                (js/btoa (apply str (repeat 24 "a"))) "bad base64"]]
                   (when (seq keys)
                     (p/let [response (e2ee/handle
                                       {:request (request "/api/v1/graphs/graph-1/e2ee/encrypt" "POST"
                                                          (cond-> {:texts ["Secret"]} (first keys) (assoc :key (first keys))))
                                        :env #js {"DB" #js {}}
                                        :graph-id "graph-1" :handler :semantic/e2ee-encrypt})]
                       (is (= 400 (.-status response)))
                       (p/recur (next keys)))))))
             (p/catch #(is false (str %)))
             (p/finally done))))

(defn- <asset-upload [ctx page-id title payload size checksum encoding]
  (let [params (js/URLSearchParams.
                (clj->js (cond-> {:graph-id "graph-1" :graph-e2ee "true"
                                 :file-name "secret.txt" :title title :page-id (str page-id)
                                 :size (str size) :checksum checksum}
                           encoding (assoc :encoding encoding))))
        body (if (string? payload) (.encode (js/TextEncoder.) payload) payload)
        chunks (js/ReadableStream.
                #js {:start (fn [controller]
                              (dotimes [offset (.-length body)]
                                (.enqueue controller (.slice body offset (inc offset))))
                              (.close controller))})]
    (sync/handle-http ctx (js/Request. (str "http://localhost/semantic/assets?" params)
                                       #js {:method "POST" :duplex "half"
                                            :headers #js {"content-type" "application/octet-stream"}
                                            :body chunks}))))

(deftest encrypted-assets-reject-plaintext-and-stream-canonical-packages-test
  (async done
         (let [original-fixed-stream (.-FixedLengthStream js/globalThis)
               fixed-stream (fn [size]
                              (let [received (atom 0)
                                    stream (js/TransformStream.
                                            #js {:transform
                                                 (fn [chunk controller]
                                                   (swap! received + (.-byteLength chunk))
                                                   (when (> @received size)
                                                     (throw (js/RangeError. "fixed-length overflow")))
                                                   (.enqueue controller chunk))
                                                 :flush
                                                 (fn [_]
                                                   (when-not (= size @received)
                                                     (throw (js/RangeError. "fixed-length underflow"))))})]
                                #js {:readable (.-readable stream) :writable (.-writable stream)}))
               stored (atom {})
               bucket #js {:put (fn [key payload _]
                                  (p/let [buf (.arrayBuffer (js/Response. payload))]
                                    (swap! stored assoc key buf)
                                    #js {}))
                           :delete (fn [key] (swap! stored dissoc key) (p/resolved nil))}]
           (aset js/globalThis "FixedLengthStream" fixed-stream)
           (-> (p/let [key (<key)
                       title (<encrypt key "Secret asset")
                       conn (sqlite-export/create-conn)
                       [_ page-id] (outliner-page/create! conn "Disposable" {})
                       ctx (self conn bucket)
                       before @conn
                       rejected (<asset-upload ctx page-id title "private data" 12 (apply str (repeat 64 "a")) nil)]
                 (is (= 400 (.-status rejected)))
                 (is (empty? @stored))
                 (is (true? (= before @conn)))
                 (p/let [iv (js/crypto.getRandomValues (js/Uint8Array. 12))
                         plaintext (.encode (js/TextEncoder.) "private data")
                         ciphertext (.encrypt js/crypto.subtle #js {:name "AES-GCM" :iv iv} key plaintext)
                         package (ldb/write-transit-str [iv (js/Uint8Array. ciphertext)])
                         response (<asset-upload ctx page-id title package 12 (apply str (repeat 64 "b")) nil)
                         body (.json response)
                         entity (d/entity @conn [:block/uuid (uuid (aget body "uuid"))])
                         uploaded (get @stored (str "graph-1/" (aget body "uuid") ".txt"))
                         [uploaded-iv uploaded-data] (ldb/read-transit-str (.decode (js/TextDecoder.) uploaded))
                         decrypted (.decrypt js/crypto.subtle #js {:name "AES-GCM" :iv uploaded-iv} key uploaded-data)]
                   (is (= 201 (.-status response)))
                   (is (= 12 (:logseq.property.asset/size entity)))
                   (is (= "private data" (.decode (js/TextDecoder.) decrypted)))
                   (p/let [encoded (js/btoa package)
                           response (<asset-upload ctx page-id title encoded 12 (apply str (repeat 64 "c")) "base64")]
                     (is (= 201 (.-status response))))
                   (p/let [count-before (count @stored)
                           invalid (<asset-upload ctx page-id title (str package "junk") 12
                                                  (apply str (repeat 64 "d")) nil)
                           truncated-utf8 (.encode (js/TextEncoder.) package)
                           malformed (js/Uint8Array. (inc (.-length truncated-utf8)))
                           _ (.set malformed truncated-utf8)
                           _ (aset malformed (.-length truncated-utf8) 195)
                           invalid-utf8 (<asset-upload ctx page-id title malformed 12
                                                       (apply str (repeat 64 "f")) nil)
                           too-small (<asset-upload ctx page-id title package 0
                                                    (apply str (repeat 64 "1")) nil)
                           wrong-size (<asset-upload ctx page-id title package 13
                                                     (apply str (repeat 64 "e")) nil)]
                     (is (= 400 (.-status invalid)))
                     (is (= 400 (.-status wrong-size)))
                     (is (= 400 (.-status invalid-utf8)))
                     (is (= 400 (.-status too-small)))
                     (is (= count-before (count @stored))))))
               (p/catch #(is false (str %)))
               (p/finally (fn []
                            (aset js/globalThis "FixedLengthStream" original-fixed-stream)
                            (done)))))))
