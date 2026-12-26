(ns frontend.worker.handler.page-test
  "Worker page APIs must keep class/property identity after transit."
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.impl.entity :as de]
            [frontend.common.thread-api :as thread-api]
            [frontend.util.entity :as entity]
            [frontend.worker.a-test-env]
            [frontend.worker.handler.page]
            [frontend.worker.state :as worker-state]
            [logseq.db :as ldb]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.test.helper :as db-test]))

(def ^:private test-repo "page-handler-test-repo")

(defn- get-thread-api
  [k]
  (let [f (get @thread-api/*thread-apis k)]
    (assert (fn? f) (str "thread api not registered: " k))
    f))

(defn- transit-roundtrip
  [value]
  (-> value ldb/write-transit-str ldb/read-transit-str))

(defn- with-test-conn
  [conn f]
  (let [prev @worker-state/*datascript-conns]
    (reset! worker-state/*datascript-conns {test-repo conn})
    (try
      (f)
      (finally
        (reset! worker-state/*datascript-conns prev)))))

(deftest get-case-page-entity-map-loses-tag-idents-across-transit
  (testing "Current worker payload: nested tag entities serialize as {:db/id} without :db/ident"
    (let [conn (db-test/create-conn)
          task (ldb/get-case-page @conn "Task")
          payload (entity-util/entity->map task)
          roundtrip (transit-roundtrip payload)]
      (is (some de/entity? (:block/tags payload)))
      (is (not (entity/class? roundtrip))
          "frontend.util.entity/class? fails after transit, which is addTagProperty's Not a valid tag error"))))

(deftest get-case-page-preserves-class-and-property-after-transit
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:isbn {:logseq.property/type :default}}
               :classes {:Book {}}})
        get-case-page (get-thread-api :thread-api/get-case-page)
        get-tags-by-name (get-thread-api :thread-api/get-tags-by-name)]
    (with-test-conn
     conn
     (fn []
       (testing "built-in Task by title"
         (let [task (transit-roundtrip (get-case-page test-repo "Task"))]
           (is (map? task))
           (is (not (some de/entity? (:block/tags task))))
           (is (entity/class? task))
           (is (= :logseq.class/Task (:db/ident task)))))
       (testing "user tag by title"
         (let [book (transit-roundtrip (get-case-page test-repo "Book"))]
           (is (entity/class? book))
           (is (= "Book" (:block/title book)))))
       (testing "user tag by uuid"
         (let [book (ldb/get-case-page @conn "Book")
               by-uuid (transit-roundtrip (get-case-page test-repo (:block/uuid book)))]
           (is (entity/class? by-uuid))
           (is (= (:block/uuid book) (:block/uuid by-uuid)))))
       (testing "user property by title"
         (let [isbn (transit-roundtrip (get-case-page test-repo "isbn"))]
           (is (entity/property? isbn))
           (is (= "isbn" (:block/title isbn)))))
       (testing "get-tags-by-name keeps class identity"
         (let [tags (transit-roundtrip (get-tags-by-name test-repo "Task"))]
           (is (seq tags))
           (is (every? entity/class? tags))))))))
