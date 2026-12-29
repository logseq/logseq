(ns frontend.worker.handler.page-test
  "Worker page lookups used by Plugin API tag title resolution."
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.impl.entity :as de]
            [frontend.common.thread-api :as thread-api]
            [frontend.util.entity :as entity]
            [frontend.worker.handler.page]
            [frontend.worker.handler.property]
            [frontend.worker.state :as worker-state]
            [logseq.db :as ldb]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.test.helper :as db-test]))

(def ^:private test-repo "page-handler-get-tag-objects-test-repo")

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
  (testing "entity->map leaves nested tag Entities; transit then drops :db/ident"
    (let [conn (db-test/create-conn)
          task (ldb/get-case-page @conn "Task")
          payload (entity-util/entity->map task)
          roundtrip (transit-roundtrip payload)]
      (is (some de/entity? (:block/tags payload)))
      (is (not (entity/class? roundtrip))
          "frontend.util.entity/class? fails after transit, which is getTagObjects(title)'s Not a tag error"))))

(deftest get-tags-by-name-keeps-db-id-after-transit
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:ReproTagA {:block/title "ReproTagA"}}
               :pages-and-blocks [{:page {:block/title "repro-obj-1"
                                          :build/tags [:ReproTagA]}}]})
        get-tags-by-name (get-thread-api :thread-api/get-tags-by-name)
        get-class-objects (get-thread-api :thread-api/get-class-objects)]
    (with-test-conn
     conn
     (fn []
       (let [tags (transit-roundtrip (get-tags-by-name test-repo "ReproTagA"))
             tag (first tags)
             objects (transit-roundtrip (get-class-objects test-repo (:db/id tag)))]
         (is (= 1 (count tags)))
         (is (uuid? (:block/uuid tag)))
         (is (number? (:db/id tag)))
         (is (= "ReproTagA" (:block/title tag)))
         (is (= ["repro-obj-1"] (map :block/title objects))))))))
