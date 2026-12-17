(ns logseq.db.common.normalize-test
  (:require [cljs.test :refer [deftest is]]
            [datascript.core :as d]
            [logseq.db.common.normalize :as normalize]))

(deftest normalize-schema-only-refs-across-replicas
  (let [schema {:block/uuid {:db/unique :db.unique/identity}
                :block/parent {:db/valueType :db.type/ref}
                :block/page {:db/valueType :db.type/ref}}
        page (random-uuid)
        block (random-uuid)
        source (d/db-with (d/empty-db schema) [{:block/uuid page}])
        replica (d/db-with (d/empty-db schema) [{:block/uuid (random-uuid)} {:block/uuid page}])
        page-id (:db/id (d/entity source [:block/uuid page]))
        {:keys [db-after tx-data]} (d/with source [{:block/uuid block
                                                    :block/parent page-id
                                                    :block/page page-id
                                                    :block/created-at page-id}])
        replayed (d/db-with replica (normalize/normalize-tx-data db-after source tx-data))
        result (d/entity replayed [:block/uuid block])]
    (is (not= page-id (:db/id (d/entity replica [:block/uuid page]))))
    (is (= page (get-in result [:block/parent :block/uuid])))
    (is (= page (get-in result [:block/page :block/uuid])))
    (is (= page-id (:block/created-at result)))))
