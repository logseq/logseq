(ns logseq.db-sync.node-assets-test
  (:require [logseq.test-text :refer [sample]]
            ["fs" :as fs]
            ["os" :as os]
            ["path" :as node-path]
            [cljs.test :refer [async deftest is]]
            [logseq.db-sync.node.assets :as assets]
            [logseq.db-sync.node.graph :as graph]
            [logseq.db-sync.node.server :as server]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.protocol :as protocol]
            [logseq.db-sync.worker.asset-link :as asset-link]
            [logseq.db-sync.worker.handler.sync :as sync]
            [promesa.core :as p]))

(defn- temp-dir []
  (.mkdtempSync fs (node-path/join (os/tmpdir) "db-sync-assets-")))

(deftest deleted-assets-wait-for-retention-and-follow-graph-lifetime
  (async done
         (let [dir (temp-dir)
               bucket (assets/make-bucket (node-path/join dir "assets"))
               deps {:config {:data-dir dir} :assets-bucket bucket}
               registry (atom {})
               graph-id (str (random-uuid))
               ctx (graph/get-or-create-graph registry deps graph-id)
               pending (atom [])
               id (random-uuid)
               asset-type "p ng"
               raw-key (str graph-id "/" id "." asset-type)
               encoded-key (str graph-id "/" id "." (js/encodeURIComponent asset-type))
               put! #(.put bucket % (js/Uint8Array. #js [7]) #js {})
               exists? #(.existsSync fs (node-path/join dir "assets" %))
               submit! (fn [tx]
                         (sync/handle-tx-batch! ctx nil [{:tx (protocol/tx->transit tx)}]
                                                (sync/t-now ctx) {:graph-id graph-id}))]
           (aset (.-state ctx) "waitUntil" #(swap! pending conj %))
           (-> (p/let [_ (put! raw-key)
                       _ (put! encoded-key)
                       _ (put! (str graph-id "/other.png"))
                       _ (put! "another/other.png")
                       created (submit! [{:block/uuid id :logseq.property.asset/type asset-type}])
                       removed (submit! [[:db/retractEntity [:block/uuid id]]])
                       _ (p/all @pending)
                       _ (do
                           (is (= "tx/batch/ok" (:type created) (:type removed)))
                           (is (exists? raw-key))
                           (is (exists? encoded-key))
                           (is (exists? (str raw-key ".meta.json")))
                           (reset! pending []))
                       _ (p/with-redefs [common/now-ms (fn [] (+ (.now js/Date) 2592000000 1000))]
                           (p/let [trigger (submit! [{:block/uuid (random-uuid) :block/title (sample "cleanup trigger")}])
                                   _ (p/all @pending)]
                             (is (= "tx/batch/ok" (:type trigger)))
                             (is (not (exists? raw-key)))
                             (is (not (exists? encoded-key)))
                             (is (not (exists? (str raw-key ".meta.json"))))
                             (is (exists? (str graph-id "/other.png")))))
                       _ (graph/delete-graph! registry deps graph-id)]
                 (is (not (exists? graph-id)))
                 (is (exists? "another/other.png")))
               (p/catch #(is false (str %)))
               (p/finally (fn []
                            (graph/close-graphs! registry)
                            (.rmSync fs dir #js {:recursive true :force true})
                            (done)))))))

(deftest stale-cleanup-preserves-new-deletions-and-restored-assets
  (async done
         (let [dir (temp-dir)
               bucket (assets/make-bucket dir)
               registry (atom {})
               graph-id (str (random-uuid))
               ^js ctx (graph/get-or-create-graph registry {:config {:data-dir dir} :assets-bucket bucket} graph-id)
               [restored same changed expired] (repeatedly 4 random-uuid)
               key-for (fn [id ext] (str graph-id "/" id "." ext))
               exists? #(.existsSync fs (node-path/join dir (key-for %1 %2)))
               asset (fn [id ext] {:block/uuid id :logseq.property.asset/type ext})
               remove-asset (fn [id] [:db/retractEntity [:block/uuid id]])
               submit! (fn [tx]
                         (is (= "tx/batch/ok"
                                (:type (sync/handle-tx-batch! ctx nil [{:tx (protocol/tx->transit tx)}]
                                                              (sync/t-now ctx) {:graph-id graph-id})))))
               clock (atom (.now js/Date))
               retention 2592000000
               trigger! (fn []
                          (submit! [{:block/uuid (random-uuid) :block/title (sample "cleanup trigger")}])
                          (.-assetCleanup ctx))
               delete! (.-delete bucket)]
           ;; Re-delete two restored assets while the first cleanup awaits a different object.
           (set! (.-delete bucket)
                 (fn [key]
                   (p/let [result (delete! key)]
                     (when (= key (key-for expired "png"))
                       (submit! (mapv remove-asset [same changed])))
                     result)))
           (-> (p/with-redefs [common/now-ms (fn [] @clock)]
                 (p/let [_ (p/all (for [[id ext] [[restored "png"] [same "png"] [changed "jpg"] [expired "png"]]]
                                    (.put bucket (key-for id ext) (js/Uint8Array. #js [7]) #js {})))
                         _ (submit! (mapv #(asset % "png") [restored same changed expired]))
                         _ (submit! (mapv remove-asset [restored same changed expired]))
                         _ (submit! [(asset restored "png") (asset same "png") (asset changed "jpg")])
                         _ (swap! clock + (dec retention))
                         _ (trigger!)
                         _ (is (exists? expired "png"))
                         _ (swap! clock inc)
                         _ (trigger!)
                         _ (.-assetCleanup ctx)
                         _ (do
                             (is (not (exists? expired "png")))
                             (is (exists? restored "png"))
                             (is (exists? same "png"))
                             (is (exists? changed "jpg")))
                         _ (swap! clock + retention)
                         _ (trigger!)]
                   (is (exists? restored "png"))
                   (is (not (exists? same "png")))
                   (is (not (exists? changed "jpg")))))
               (p/catch #(is false (str %)))
               (p/finally (fn []
                            (graph/close-graphs! registry)
                            (.rmSync fs dir #js {:recursive true :force true})
                            (done)))))))

(deftest streamed-asset-roundtrip
  (async done
         (let [dir (temp-dir)
               bucket (assets/make-bucket dir)
               body (js/ReadableStream.
                     #js {:start (fn [controller]
                                   (.enqueue controller (js/Uint8Array. #js [0 255]))
                                   (.enqueue controller (js/Uint8Array. #js [128 7]))
                                   (.close controller))})]
           (-> (p/let [_ (.put bucket "graph/image.png" body
                               #js {:httpMetadata #js {:contentType "image/png"}
                                    :customMetadata #js {:checksum "test-checksum"}})
                       ^js stored (.get bucket "graph/image.png")]
                 (is (= [0 255 128 7] (vec (array-seq (.-body stored)))))
                 (is (= "image/png" (aget (.-httpMetadata stored) "contentType")))
                 (is (= "test-checksum" (aget (.-customMetadata stored) "checksum"))))
               (p/catch #(is false (str %)))
               (p/finally (fn [] (.rmSync fs dir #js {:recursive true :force true}) (done)))))))

(deftest signed-asset-download-without-bearer-token
  (async done
         (let [dir (temp-dir)
               stop-server! (atom nil)
               secret "local-asset-link-test-secret"
               graph-id (str (random-uuid))
               asset-id (random-uuid)]
           (-> (p/let [{:keys [base-url stop!]} (server/start! (assoc {:port 0 :data-dir dir}
                                                                  :asset-link-secret secret))
                       _ (reset! stop-server! stop!)
                       bucket (assets/make-bucket (node-path/join dir "assets"))
                       _ (.put bucket (str graph-id "/" asset-id ".png")
                               (js/Uint8Array. #js [0 255 7]) #js {})
                       link (asset-link/<temporary-url (js/Request. base-url)
                                                       #js {:ASSET_LINK_SECRET secret}
                                                       graph-id asset-id "png")
                       response (js/fetch (:url link))
                       payload (.arrayBuffer response)
                       invalid (js/fetch (str (:url link) "0"))]
                 (is (= 200 (.-status response)))
                 (is (= [0 255 7] (vec (array-seq (js/Uint8Array. payload)))))
                 (is (= 401 (.-status invalid))))
               (p/catch #(is false (str %)))
               (p/finally (fn []
                            (p/let [_ (when-let [stop! @stop-server!] (stop!))]
                              (.rmSync fs dir #js {:recursive true :force true})
                              (done))))))))

(deftest failed-stream-does-not-publish-an-asset
  (async done
         (let [dir (temp-dir)
               bucket (assets/make-bucket dir)
               body (js/ReadableStream.
                     #js {:start (fn [controller]
                                   (.enqueue controller (js/Uint8Array. #js [1 2]))
                                   (.error controller (js/Error. "upload failed")))})]
           (-> (p/let [result (-> (.put bucket "graph/broken.png" body #js {})
                                  (p/then (fn [_] :accepted))
                                  (p/catch (fn [error] (.-message error))))
                       stored (.get bucket "graph/broken.png")]
                 (is (= "upload failed" result))
                 (is (nil? stored))
                 (is (empty? (.readdirSync fs (node-path/join dir "graph")))))
               (p/catch #(is false (str %)))
               (p/finally (fn [] (.rmSync fs dir #js {:recursive true :force true}) (done)))))))

(deftest graph-close-cancels-snapshot-validation
  (let [dir (temp-dir)
        registry (atom {})
        deps {:config {:data-dir dir}}
        ctx (graph/get-or-create-graph registry deps (str (random-uuid)))
        validation (js/AbortController.)]
    (try
      (set! (.-snapshot-checksum-validation ctx) validation)
      (graph/close-graphs! registry)
      (is (.-aborted (.-signal validation)))
      (is (nil? (.-sql ctx)))
      (finally
        (.rmSync fs dir #js {:recursive true :force true})))))
