(ns logseq.db-sync.node-graph-test
  (:require ["fs" :as fs]
            ["os" :as os]
            ["path" :as node-path]
            [cljs.test :refer [async deftest is testing]]
            [logseq.db.common.sqlite :as common-sqlite]
            [logseq.db-sync.node.assets :as assets]
            [logseq.db-sync.node.graph :as graph]
            [logseq.db-sync.node.storage :as storage]
            [promesa.core :as p]))

(defn- temp-dir []
  (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-graph-")))

(defn- sqlite-graph-dir [data-dir graph-id]
  (let [[_ db-path] (common-sqlite/get-db-full-path (node-path/join data-dir "graphs") graph-id)]
    (node-path/dirname db-path)))

(defn- write-asset!
  [data-dir graph-id filename contents]
  (let [assets-dir (node-path/join data-dir "assets" graph-id)
        file-path (node-path/join assets-dir filename)]
    (.mkdirSync fs assets-dir #js {:recursive true})
    (.writeFileSync fs file-path contents)
    (.writeFileSync fs (str file-path ".meta.json") "{\"contentType\":\"image/png\"}")
    file-path))

(defn- delete-graph-with-open-db!
  [data-dir graph-id]
  (let [{:keys [sql]} (storage/open-graph-db data-dir graph-id)
        graph-dir (sqlite-graph-dir data-dir graph-id)
        registry (atom {graph-id #js {:sql sql}})]
    (is (.existsSync fs graph-dir))
    (graph/delete-graph! registry {:config {:data-dir data-dir}} graph-id)
    (is (nil? (get @registry graph-id)))
    graph-dir))

(deftest delete-graph-removes-sqlite-dir-and-assets-prefix
  (async done
         (let [data-dir (temp-dir)
               graph-id (str (random-uuid))
               other-id (str (random-uuid))
               bucket (assets/make-bucket (node-path/join data-dir "assets"))]
           (-> (p/let [_ (.put bucket (str graph-id "/photo.png")
                               (js/Uint8Array. #js [1 2 3])
                               #js {:httpMetadata #js {:contentType "image/png"}})
                       _ (.put bucket (str other-id "/keep.png")
                               (js/Uint8Array. #js [4])
                               #js {})]
                 (let [graph-dir (delete-graph-with-open-db! data-dir graph-id)
                       file-path (node-path/join data-dir "assets" graph-id "photo.png")]
                   (is (not (.existsSync fs graph-dir)))
                   (is (not (.existsSync fs (node-path/join data-dir "assets" graph-id))))
                   (is (not (.existsSync fs file-path)))
                   (is (not (.existsSync fs (str file-path ".meta.json"))))
                   (is (.existsSync fs (node-path/join data-dir "assets" other-id "keep.png")))))
               (p/catch #(is false (str %)))
               (p/finally (fn []
                            (.rmSync fs data-dir #js {:recursive true :force true})
                            (done)))))))

(deftest delete-graph-succeeds-without-assets-dir
  (let [data-dir (temp-dir)
        graph-id (str (random-uuid))]
    (try
      (let [assets-dir (node-path/join data-dir "assets" graph-id)
            graph-dir (do (is (not (.existsSync fs assets-dir)))
                          (delete-graph-with-open-db! data-dir graph-id))]
        (is (not (.existsSync fs graph-dir)))
        (is (not (.existsSync fs assets-dir))))
      (finally
        (.rmSync fs data-dir #js {:recursive true :force true})))))

(deftest delete-graph-removes-assets-keyed-by-raw-graph-id
  (testing "assets live under the raw graph-id, not the encoded sqlite dir name"
    (let [data-dir (temp-dir)
          graph-id "graph+id"]
      (try
        (let [encoded-name (node-path/basename (sqlite-graph-dir data-dir graph-id))
              file-path (write-asset! data-dir graph-id "photo.png" "png-bytes")
              decoy-path (write-asset! data-dir encoded-name "decoy.png" "decoy")
              graph-dir (do (is (not= graph-id encoded-name))
                            (delete-graph-with-open-db! data-dir graph-id))]
          (is (not (.existsSync fs graph-dir)))
          (is (not (.existsSync fs (node-path/join data-dir "assets" graph-id))))
          (is (not (.existsSync fs file-path)))
          (is (.existsSync fs decoy-path)))
        (finally
          (.rmSync fs data-dir #js {:recursive true :force true}))))))
