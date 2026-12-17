(ns frontend.handler.common.page-test
  (:require [clojure.test :refer [async is use-fixtures]]
            [datascript.core :as d]
            [frontend.db :as db]
            [frontend.handler.common.page :as page-common-handler]
            [frontend.state :as state]
            [frontend.test.helper :as test-helper :include-macros true :refer [deftest-async]]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [logseq.db.common.initial-data :as common-initial-data]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.page :as outliner-page]
            [promesa.core :as p]))

(defn- test-db-worker
  "Stands in for the db-worker. In the Node test env outliner ops are applied
  directly to the test db, so `:thread-api/get-blocks` is answered from that db
  the same way the worker answers it. Any other worker call fails the test."
  [thread-api repo & args]
  (case thread-api
    :thread-api/get-blocks
    (let [db (db/get-db repo)
          requests (ldb/read-transit-str (first args))]
      (p/resolved
       (ldb/write-transit-str
        (mapv (fn [{:keys [id opts]}]
                (let [id' (if (and (string? id) (common-util/uuid-string? id)) (uuid id) id)]
                  (assoc (common-initial-data/get-block-and-children db id' opts) :id id)))
              requests))))
    (throw (ex-info "Unexpected db-worker call in test" {:thread-api thread-api}))))

(use-fixtures :each
  {:before (fn []
             (async done
                    (test-helper/start-test-db!)
                    (done)))
   :after test-helper/destroy-test-db!})

(deftest-async create-page-restores-recycled-page
  (test-helper/load-test-files [{:page {:block/title "foo"}
                                 :blocks [{:block/title "child block"}]}])
  (p/let [conn (db/get-db test-helper/test-db false)
          page (db-test/find-page-by-title @conn "foo")
          page-uuid (:block/uuid page)
          _ (outliner-page/delete! conn page-uuid {})
          recycled-page (d/entity @conn [:block/uuid page-uuid])
          _ (is (ldb/recycled? recycled-page)
                "Page should be recycled after deletion")
          restored-page (p/with-redefs [state/<invoke-db-worker test-db-worker]
                          (page-common-handler/<create! "foo" {:redirect? false}))]
    (is (= (:db/id restored-page) (:db/id page))
        "create! should return the restored page")
    (let [page' (d/entity @conn [:block/uuid page-uuid])]
      (is (not (ldb/recycled? page'))
          "Page should no longer be recycled after re-creation")
      (is (= "foo" (get-in (db-test/find-block-by-content @conn "child block") [:block/page :block/title]))
          "Restored page still has its block(s)"))))
